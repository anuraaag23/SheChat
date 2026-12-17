import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var bleMeshManager: BleMeshManager?
  private var mediaQrManager: MediaQrManager?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.title = "SheChat"
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    let messenger = flutterViewController.engine.binaryMessenger
    bleMeshManager = BleMeshManager(messenger: messenger)
    let media = MediaQrManager(messenger: messenger, window: self)
    mediaQrManager = media
    (NSApp.delegate as? AppDelegate)?.mediaQrManager = media

    super.awakeFromNib()
  }
}
