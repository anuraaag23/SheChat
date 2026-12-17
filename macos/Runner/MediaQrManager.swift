import AVFoundation
import Cocoa
import FlutterMacOS
import Foundation
import Security
import UniformTypeIdentifiers
import UserNotifications

final class MediaQrManager: NSObject, AVAudioPlayerDelegate {
  static let channelName = "com.shechat.app/media_qr"
  static let displayPerfChannelName = "com.shechat.app/display_perf"
  static let vaultChannelName = "com.shechat.app/vault_store"

  private let methodChannel: FlutterMethodChannel
  private let displayChannel: FlutterMethodChannel
  private let vaultChannel: FlutterMethodChannel
  private weak var window: NSWindow?
  private var audioRecorder: AVAudioRecorder?
  private var recordedURL: URL?
  private var audioPlayer: AVAudioPlayer?
  private var playingPath: String?
  private var pendingNotificationRoom: String?

  init(messenger: FlutterBinaryMessenger, window: NSWindow?) {
    self.window = window
    self.methodChannel = FlutterMethodChannel(
      name: MediaQrManager.channelName,
      binaryMessenger: messenger
    )
    self.displayChannel = FlutterMethodChannel(
      name: MediaQrManager.displayPerfChannelName,
      binaryMessenger: messenger
    )
    self.vaultChannel = FlutterMethodChannel(
      name: MediaQrManager.vaultChannelName,
      binaryMessenger: messenger
    )
    super.init()
    methodChannel.setMethodCallHandler(handleMethodCall)
    displayChannel.setMethodCallHandler(handleDisplayCall)
    vaultChannel.setMethodCallHandler(handleVaultCall)
  }

  func notifyRoomOpened(_ roomId: String) {
    pendingNotificationRoom = roomId
    DispatchQueue.main.async { [weak self] in
      self?.window?.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      self?.methodChannel.invokeMethod("onNotificationOpened", arguments: roomId)
    }
  }

  private func handleDisplayCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "getDisplayPerfInfo" || call.method == "requestPeakRefreshRate" else {
      result(FlutterMethodNotImplemented)
      return
    }
    var activeHz = 60.0
    if #available(macOS 12.0, *), let screen = window?.screen ?? NSScreen.main {
      activeHz = Double(screen.maximumFramesPerSecond)
    }
    result([
      "activeHz": activeHz,
      "maxSupportedHz": activeHz,
      "supportedHz": [activeHz],
      "targetCeilingHz": 240.0,
    ])
  }

  private func handleVaultCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let service = "com.shechat.app.mac.vault"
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
      let attrs: [String: Any] = [kSecValueData as String: data]
      if SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
        var add = query
        add[kSecValueData as String] = data
        SecItemAdd(add as CFDictionary, nil)
      }
      result(nil)
    case "deleteAll":
      SecItemDelete([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
      ] as CFDictionary)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getMediaDir":
      let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory
      let dir = support.appendingPathComponent("SheChat/media", isDirectory: true)
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      result(dir.path)
    case "pickImage":
      openPanel(imagesOnly: true, result: result)
    case "pickFile":
      openPanel(imagesOnly: false, result: result)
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
    case "openFile":
      if let args = call.arguments as? [String: Any], let path = args["path"] as? String {
        let allowExec = (args["allowExecutable"] as? Bool) ?? false
        let name = (args["fileName"] as? String) ?? URL(fileURLWithPath: path).lastPathComponent
        result(openManagedFile(path: path, fileName: name, allowExecutable: allowExec))
      } else {
        result("NOT_FOUND")
      }
    case "saveToDownloads":
      if let args = call.arguments as? [String: Any], let path = args["path"] as? String {
        let fileName = (args["fileName"] as? String) ?? URL(fileURLWithPath: path).lastPathComponent
        result(saveToDownloads(path: path, fileName: fileName))
      } else {
        result(nil)
      }
    case "showMessageNotification":
      if let args = call.arguments as? [String: Any] {
        let title = (args["title"] as? String) ?? "SheChat"
        let body = (args["body"] as? String) ?? "New message"
        let roomId = (args["roomId"] as? String) ?? "#mesh"
        postNotification(title: title, body: body, roomId: roomId, result: result)
      } else {
        result(false)
      }
    case "getInitialNotificationRoom":
      let r = pendingNotificationRoom
      pendingNotificationRoom = nil
      result(r)
    case "scanQr":
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func openPanel(imagesOnly: Bool, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      let panel = NSOpenPanel()
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.allowsMultipleSelection = false
      if imagesOnly {
        panel.allowedContentTypes = [.jpeg, .png, .webP, .gif]
      }
      guard panel.runModal() == .OK, let url = panel.url else {
        result(nil)
        return
      }
      if imagesOnly, let img = NSImage(contentsOf: url),
         let tiff = img.tiffRepresentation,
         let rep = NSBitmapImageRep(data: tiff) {
        var jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78])
        if let d = jpeg, d.count > 200 * 1024 {
          jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.52])
        }
        if let out = jpeg {
          let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
          let dir = support.appendingPathComponent("SheChat/media", isDirectory: true)
          try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          let cacheUrl = dir.appendingPathComponent("img_\(Int(Date().timeIntervalSince1970 * 1000)).jpg")
          try? out.write(to: cacheUrl)
          let base = url.deletingPathExtension().lastPathComponent
          result([
            "fileName": "\(base).jpg",
            "mimeType": "image/jpeg",
            "bytes": FlutterStandardTypedData(bytes: out),
            "path": cacheUrl.path,
          ])
          return
        }
      }
      guard let data = try? Data(contentsOf: url), data.count <= 10_485_760 else {
        result(FlutterError(code: "FILE_TOO_LARGE", message: "Exceeds 10 MB transfer cap", details: nil))
        return
      }
      let safeName = self?.sanitizeFileName(url.lastPathComponent) ?? url.lastPathComponent
      result([
        "fileName": safeName,
        "mimeType": "application/octet-stream",
        "bytes": FlutterStandardTypedData(bytes: data),
        "path": url.path,
      ])
    }
  }

  private func openManagedFile(path: String, fileName: String, allowExecutable: Bool) -> String {
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else { return "NOT_FOUND" }
    let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
    let blocked: Set<String> = ["app", "command", "sh", "pkg", "dmg", "exe", "bat", "apk"]
    if !allowExecutable && blocked.contains(ext) { return "BLOCKED_EXECUTABLE" }
    return NSWorkspace.shared.open(url) ? "OK" : "ERROR"
  }

  private func saveToDownloads(path: String, fileName: String) -> String? {
    let src = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: src.path),
          let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
      return nil
    }
    let dst = dl.appendingPathComponent(sanitizeFileName(fileName))
    try? FileManager.default.removeItem(at: dst)
    do {
      try FileManager.default.copyItem(at: src, to: dst)
      return dst.path
    } catch {
      return nil
    }
  }

  private func postNotification(title: String, body: String, roomId: String, result: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
      guard granted else {
        DispatchQueue.main.async { result(false) }
        return
      }
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      content.sound = .default
      content.userInfo = ["roomId": roomId]
      let req = UNNotificationRequest(identifier: "shechat-\(roomId)", content: content, trigger: nil)
      center.add(req) { err in
        DispatchQueue.main.async { result(err == nil) }
      }
    }
  }

  private func startVoiceRecord() -> Bool {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice_\(Int(Date().timeIntervalSince1970)).m4a")
    let settings: [String: Any] = [
      AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
      AVSampleRateKey: 16000,
      AVNumberOfChannelsKey: 1,
      AVEncoderBitRateKey: 24000,
    ]
    do {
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
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else { return false }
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

  private func sanitizeFileName(_ raw: String) -> String {
    let base = URL(fileURLWithPath: raw).lastPathComponent
    let cleaned = base.replacingOccurrences(of: "..", with: "_")
    return cleaned.isEmpty ? "file.bin" : cleaned
  }
}
