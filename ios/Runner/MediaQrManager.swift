import AVFoundation
import Flutter
import Foundation
import PhotosUI
import Security
import UIKit
import UniformTypeIdentifiers
import UserNotifications

final class MediaQrManager: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate, UIDocumentPickerDelegate, PHPickerViewControllerDelegate, AVCaptureMetadataOutputObjectsDelegate, AVAudioPlayerDelegate, UIDocumentInteractionControllerDelegate {
  static let channelName = "com.shechat.app/media_qr"

  private let methodChannel: FlutterMethodChannel
  private let vaultChannel: FlutterMethodChannel
  private weak var hostViewController: UIViewController?
  private var pendingResult: FlutterResult?
  private var audioRecorder: AVAudioRecorder?
  private var recordedURL: URL?
  private var audioPlayer: AVAudioPlayer?
  private var playingPath: String?
  private var docController: UIDocumentInteractionController?
  private var captureSession: AVCaptureSession?
  private weak var scannerVC: UIViewController?

  init(messenger: FlutterBinaryMessenger) {
    self.methodChannel = FlutterMethodChannel(
      name: MediaQrManager.channelName,
      binaryMessenger: messenger
    )
    self.vaultChannel = FlutterMethodChannel(
      name: "com.shechat.app/vault_store",
      binaryMessenger: messenger
    )
    super.init()
    self.hostViewController = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }?
      .rootViewController
    methodChannel.setMethodCallHandler(handleMethodCall)
    vaultChannel.setMethodCallHandler(handleVaultCall)
  }

  private func handleVaultCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let service = "com.shechat.app.vault"
    switch call.method {
    case "read":
      guard let args = call.arguments as? [String: Any], let key = args["key"] as? String else {
        result(nil); return
      }
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: key,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
      ]
      var item: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &item)
      if status == errSecSuccess, let data = item as? Data, let str = String(data: data, encoding: .utf8) {
        result(str)
      } else {
        result(nil)
      }
    case "write":
      guard let args = call.arguments as? [String: Any],
            let key = args["key"] as? String,
            let val = args["value"] as? String,
            let data = val.data(using: .utf8) else {
        result(nil); return
      }
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: key,
      ]
      let attrs: [String: Any] = [
        kSecValueData as String: data,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
      ]
      if SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
      }
      result(nil)
    case "deleteAll":
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
      ]
      SecItemDelete(query as CFDictionary)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func resolveTopController() -> UIViewController? {
    if let root = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .flatMap({ $0.windows })
      .first(where: { $0.isKeyWindow })?.rootViewController {
      var top = root
      while let presented = top.presentedViewController {
        top = presented
      }
      return top
    }
    return hostViewController
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "scanQr":
      startQrScanner(result: result)
    case "pickImage":
      presentImagePicker(result: result)
    case "pickFile":
      presentDocumentPicker(result: result)
    case "startVoiceRecord":
      result(startVoiceRecord())
    case "stopVoiceRecord":
      result(stopVoiceRecord())
    case "playAudio":
      if let args = call.arguments as? [String: Any], let path = args["path"] as? String {
        result(playAudio(path: path))
      } else {
        result(false)
      }
    case "stopAudio":
      audioPlayer?.stop()
      audioPlayer = nil
      playingPath = nil
      result(nil)
    case "getMediaDir":
      let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory
      let dir = support.appendingPathComponent("shechat_media", isDirectory: true)
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      result(dir.path)
    case "openFile":
      if let args = call.arguments as? [String: Any],
         let path = args["path"] as? String {
        result(openManagedFile(path: path))
      } else {
        result("NOT_FOUND")
      }
    case "saveToDownloads":
      if let args = call.arguments as? [String: Any],
         let path = args["path"] as? String {
        let mime = (args["mimeType"] as? String) ?? ""
        result(saveManagedFileToDevice(path: path, mimeType: mime))
      } else {
        result(nil)
      }
    case "showMessageNotification":
      if let args = call.arguments as? [String: Any] {
        let title = (args["title"] as? String) ?? "SheChat"
        let body = (args["body"] as? String) ?? "New message"
        let roomId = (args["roomId"] as? String) ?? "#mesh"
        postMessageNotification(title: title, body: body, roomId: roomId, result: result)
      } else {
        result(false)
      }
    case "getInitialNotificationRoom":
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func postMessageNotification(
    title: String,
    body: String,
    roomId: String,
    result: @escaping FlutterResult
  ) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    content.userInfo = ["roomId": roomId]
    let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
    let req = UNNotificationRequest(
      identifier: "shechat-\(roomId)-\(Int(Date().timeIntervalSince1970))",
      content: content,
      trigger: trigger
    )
    UNUserNotificationCenter.current().add(req) { error in
      DispatchQueue.main.async {
        result(error == nil)
      }
    }
  }

  func notifyRoomOpened(_ roomId: String) {
    DispatchQueue.main.async { [weak self] in
      self?.methodChannel.invokeMethod("onNotificationOpened", arguments: roomId)
    }
  }

  private func resolveManagedURL(path: String) -> URL? {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let tmp = FileManager.default.temporaryDirectory.standardizedFileURL.path
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
      .first?.standardizedFileURL.path ?? tmp
    guard url.path.hasPrefix(tmp) || url.path.hasPrefix(support) else { return nil }
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return url
  }

  private func openManagedFile(path: String) -> String {
    guard let url = resolveManagedURL(path: path) else { return "NOT_FOUND" }
    guard let presenter = resolveTopController() else { return "ERROR" }
    let controller = UIDocumentInteractionController(url: url)
    controller.delegate = self
    self.docController = controller
    if controller.presentPreview(animated: true) {
      return "OK"
    }
    if controller.presentOptionsMenu(from: presenter.view.bounds, in: presenter.view, animated: true) {
      return "OK"
    }
    return "NO_APP"
  }

  func documentInteractionControllerViewControllerForPreview(_ controller: UIDocumentInteractionController) -> UIViewController {
    return resolveTopController() ?? hostViewController ?? UIViewController()
  }

  private func saveManagedFileToDevice(path: String, mimeType: String) -> String? {
    guard let url = resolveManagedURL(path: path) else { return nil }
    if mimeType.lowercased().hasPrefix("image/"), let img = UIImage(contentsOfFile: url.path) {
      UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
      return "Photos Album"
    }
    guard let presenter = resolveTopController() else { return nil }
    let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    presenter.present(share, animated: true)
    return "Files / Share Sheet"
  }

  private func startQrScanner(result: @escaping FlutterResult) {
    guard pendingResult == nil, let presenter = resolveTopController() else {
      result(nil)
      return
    }
    pendingResult = result
    let vc = UIViewController()
    vc.view.backgroundColor = .black
    let session = AVCaptureSession()
    guard let device = AVCaptureDevice.default(for: .video),
          let input = try? AVCaptureDeviceInput(device: device),
          session.canAddInput(input) else {
      pendingResult = nil
      result(nil)
      return
    }
    session.addInput(input)
    let output = AVCaptureMetadataOutput()
    guard session.canAddOutput(output) else {
      pendingResult = nil
      result(nil)
      return
    }
    session.addOutput(output)
    output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
    output.metadataObjectTypes = [.qr]

    let previewLayer = AVCaptureVideoPreviewLayer(session: session)
    previewLayer.frame = vc.view.layer.bounds
    previewLayer.videoGravity = .resizeAspectFill
    vc.view.layer.addSublayer(previewLayer)

    let closeBtn = UIButton(type: .system)
    closeBtn.setTitle("Cancel", for: .normal)
    closeBtn.tintColor = .white
    closeBtn.frame = CGRect(x: 20, y: 52, width: 80, height: 36)
    closeBtn.addTarget(self, action: #selector(dismissScanner), for: .touchUpInside)
    vc.view.addSubview(closeBtn)

    self.captureSession = session
    self.scannerVC = vc
    presenter.present(vc, animated: true) {
      DispatchQueue.global(qos: .userInitiated).async {
        session.startRunning()
      }
    }
  }

  @objc private func dismissScanner() {
    captureSession?.stopRunning()
    captureSession = nil
    scannerVC?.dismiss(animated: true)
    scannerVC = nil
    pendingResult?(nil)
    pendingResult = nil
  }

  func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
    guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
          let text = obj.stringValue else { return }
    captureSession?.stopRunning()
    captureSession = nil
    scannerVC?.dismiss(animated: true)
    scannerVC = nil
    pendingResult?(text)
    pendingResult = nil
  }

  private func presentImagePicker(result: @escaping FlutterResult) {
    guard pendingResult == nil, let presenter = resolveTopController() else {
      result(nil)
      return
    }
    pendingResult = result
    var config = PHPickerConfiguration()
    config.filter = .images
    config.selectionLimit = 1
    let picker = PHPickerViewController(configuration: config)
    picker.delegate = self
    presenter.present(picker, animated: true)
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let provider = results.first?.itemProvider,
          provider.canLoadObject(ofClass: UIImage.self) else {
      pendingResult?(nil)
      pendingResult = nil
      return
    }
    provider.loadObject(ofClass: UIImage.self) { [weak self] obj, _ in
      DispatchQueue.main.async {
        guard let self = self, let img = obj as? UIImage else {
          self?.pendingResult?(nil)
          self?.pendingResult = nil
          return
        }
        var jpegData = img.jpegData(compressionQuality: 0.72)
        if let current = jpegData, current.count > 200_000 {
          jpegData = img.jpegData(compressionQuality: 0.52) ?? current
        }
        guard let finalJpeg = jpegData else {
          self.pendingResult?(nil)
          self.pendingResult = nil
          return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("img_\(Int(Date().timeIntervalSince1970)).jpg")
        try? finalJpeg.write(to: url)
        self.pendingResult?([
          "fileName": url.lastPathComponent,
          "mimeType": "image/jpeg",
          "bytes": FlutterStandardTypedData(bytes: finalJpeg),
          "path": url.path,
        ])
        self.pendingResult = nil
      }
    }
  }

  private func presentDocumentPicker(result: @escaping FlutterResult) {
    guard pendingResult == nil, let presenter = resolveTopController() else {
      result(nil)
      return
    }
    pendingResult = result
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .item])
    picker.delegate = self
    picker.allowsMultipleSelection = false
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let url = urls.first, url.startAccessingSecurityScopedResource() else {
      pendingResult?(nil)
      pendingResult = nil
      return
    }
    defer { url.stopAccessingSecurityScopedResource() }
    guard let data = try? Data(contentsOf: url), data.count <= 10_485_760 else {
      pendingResult?(FlutterError(code: "FILE_TOO_LARGE", message: "Exceeds 10 MB transfer cap", details: nil))
      pendingResult = nil
      return
    }
    pendingResult?([
      "fileName": url.lastPathComponent,
      "mimeType": "application/octet-stream",
      "bytes": FlutterStandardTypedData(bytes: data),
    ])
    pendingResult = nil
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingResult?(nil)
    pendingResult = nil
  }

  private func startVoiceRecord() -> Bool {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playAndRecord, mode: .default)
      try session.setActive(true)
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice_\(Int(Date().timeIntervalSince1970)).m4a")
      let settings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
        AVSampleRateKey: 16000,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 24000,
      ]
      let rec = try AVAudioRecorder(url: url, settings: settings)
      rec.record()
      audioRecorder = rec
      recordedURL = url
      return true
    } catch {
      return false
    }
  }

  private func stopVoiceRecord() -> [String: Any]? {
    audioRecorder?.stop()
    audioRecorder = nil
    guard let url = recordedURL, let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= 1_048_576 else {
      recordedURL = nil
      return nil
    }
    recordedURL = nil
    return [
      "fileName": url.lastPathComponent,
      "mimeType": "audio/mp4",
      "bytes": FlutterStandardTypedData(bytes: data),
      "path": url.path,
    ]
  }

  private func playAudio(path: String) -> Bool {
    audioPlayer?.stop()
    guard let url = resolveManagedURL(path: path) else { return false }
    do {
      let player = try AVAudioPlayer(contentsOf: url)
      player.delegate = self
      player.play()
      audioPlayer = player
      playingPath = path
      return true
    } catch {
      return false
    }
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    let finishedPath = playingPath
    audioPlayer = nil
    playingPath = nil
    DispatchQueue.main.async { [weak self] in
      self?.methodChannel.invokeMethod("onAudioCompleted", arguments: finishedPath)
    }
  }
}
