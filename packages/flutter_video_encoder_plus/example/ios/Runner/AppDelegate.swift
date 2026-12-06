import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ChannelSink") {
      ChannelSink.attach(registrar.messenger())
    }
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
