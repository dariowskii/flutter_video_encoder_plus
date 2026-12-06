import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    ChannelSink.attach(flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}

/// Benchmark only: receives RGBA frames over a method channel, the way
/// a method-channel encoder plugin does, and drops them. Measures what
/// the channel alone costs.
enum ChannelSink {
  static var channel: FlutterMethodChannel?

  static func attach(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "benchmark/sink", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any]
      let data = args?["rgba"] as? FlutterStandardTypedData
      result(data?.data.count ?? 0)
    }
    self.channel = channel
  }
}
