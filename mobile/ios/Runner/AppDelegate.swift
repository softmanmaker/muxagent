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
  private let download = DownloadDestination()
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
      FlutterMethodChannel(name: "muxagent/download", binaryMessenger: messenger)
        .setMethodCallHandler { [weak self] call, result in
          guard let self = self, let presenter = self.window?.rootViewController else {
            result(FlutterError(code: "picker", message: nil, details: nil))
            return
          }
          self.download.handle(call, result, presenter)
        }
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

private final class DownloadDestination: NSObject, UIDocumentPickerDelegate {
  private var selection: FlutterResult?
  private var name = ""
  private let worker = DispatchQueue(label: "muxagent.download")
  private var folder: URL?
  private var partial: URL?
  private var file: FileHandle?

  func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult, _ presenter: UIViewController) {
    if call.method == "pick" {
      guard selection == nil, let filename = call.arguments as? String,
            !filename.isEmpty, filename != ".", filename != "..", !filename.contains("/"),
            presenter.presentedViewController == nil else {
        result(FlutterError(code: "picker", message: nil, details: nil))
        return
      }
      name = filename
      selection = result
      let picker = UIDocumentPickerViewController(documentTypes: ["public.folder"], in: .open)
      picker.delegate = self
      presenter.present(picker, animated: true)
      return
    }
    worker.async { [self] in
      do {
        switch call.method {
        case "write":
          guard let bytes = call.arguments as? FlutterStandardTypedData, let file = file else {
            throw CocoaError(.fileWriteUnknown)
          }
          try file.write(contentsOf: bytes.data)
        case "finish":
          guard let partial = partial, let folder = folder, let file = file else {
            throw CocoaError(.fileWriteUnknown)
          }
          try file.close()
          self.file = nil
          try FileManager.default.moveItem(at: partial, to: folder.appendingPathComponent(name))
          self.partial = nil
          reset()
        case "abort": reset()
        default: result(FlutterMethodNotImplemented); return
        }
        result(nil)
      } catch {
        reset()
        result(FlutterError(code: "write", message: error.localizedDescription, details: nil))
      }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    selection?(false)
    selection = nil
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = selection else { return }
    selection = nil
    guard let url = urls.first, url.startAccessingSecurityScopedResource() else {
      result(FlutterError(code: "permission", message: nil, details: nil))
      return
    }
    worker.async { [self] in
      folder = url
      let temp = url.appendingPathComponent(UUID().uuidString + ".part")
      do {
        try Data().write(to: temp, options: .withoutOverwriting)
        partial = temp
        file = try FileHandle(forWritingTo: temp)
        result(true)
      } catch {
        reset()
        result(FlutterError(code: "write", message: error.localizedDescription, details: nil))
      }
    }
  }

  private func reset() {
    try? file?.close()
    if let partial = partial { try? FileManager.default.removeItem(at: partial) }
    folder?.stopAccessingSecurityScopedResource()
    file = nil
    partial = nil
    folder = nil
  }
}
