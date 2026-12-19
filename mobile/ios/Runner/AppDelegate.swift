import Flutter
import UIKit
import Network

private final class NetworkEvents: NSObject, FlutterStreamHandler {
  private var monitor: NWPathMonitor?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    monitor?.cancel()
    let pathMonitor = NWPathMonitor()
    monitor = pathMonitor
    pathMonitor.pathUpdateHandler = { [weak self, weak pathMonitor] path in
      guard let current = pathMonitor, self?.monitor === current else { return }
      let active = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
      events(path.status == .satisfied ? active.map { $0.name }.sorted().joined(separator: ",") : "offline")
    }
    pathMonitor.start(queue: .main)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    monitor?.cancel()
    monitor = nil
    return nil
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let pendingPairingLinkDefaultsKey = "pending_pairing_deeplink_url"

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if let url = launchOptions?[.url] as? URL {
      storePendingPairingLink(url)
    }
    GeneratedPluginRegistrant.register(with: self)
    if let messenger = registrar(forPlugin: "MuxAgentNetworkEvents")?.messenger() {
      FlutterEventChannel(name: "muxagent/network", binaryMessenger: messenger)
        .setStreamHandler(NetworkEvents())
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ application: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    storePendingPairingLink(url)
    return super.application(application, open: url, options: options)
  }

  private func storePendingPairingLink(_ url: URL) {
    NSLog("[NativePreferencePairingLinkSource] storing native link %@", url.absoluteString)
    UserDefaults.standard.set(url.absoluteString, forKey: pendingPairingLinkDefaultsKey)
  }
}
