import Flutter
import UIKit
import UniformTypeIdentifiers

/// Backups in a folder the user picked in Files: On My iPhone, iCloud Drive or another provider.
/// Dart keeps an opaque id for it, and the security-scoped bookmark behind that id stays here.
final class BackupBridge: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
  private static let shared = BackupBridge()
  private static let idKey = "gymmane.backupFolder.id"
  private static let bookmarkKey = "gymmane.backupFolder.bookmark"

  private let worker = DispatchQueue(label: "com.gymmane.app.backup", qos: .utility)
  private var pending: FlutterResult?

  static func register(with messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "gymmane/backup", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        shared.handle(call, result)
      }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let id = args["uri"] as? String ?? ""
    let prefix = args["prefix"] as? String ?? ""
    switch call.method {
    case "pick":
      pick(result)
    case "check":
      run(id, result, otherwise: false) { FileManager.default.isWritableFile(atPath: $0.path) }
    case "list":
      run(id, result, otherwise: [String]()) { try Self.list($0, prefix: prefix) }
    case "write":
      guard let path = args["path"] as? String, let name = args["name"] as? String else {
        result(false)
        return
      }
      let keep = max(args["keep"] as? Int ?? 5, 1)
      run(id, result, otherwise: false) { folder in
        try Self.copy(URL(fileURLWithPath: path), to: folder.appendingPathComponent(name))
        if !prefix.isEmpty { Self.prune(folder, prefix: prefix, keep: keep) }
        return true
      }
    case "read":
      guard let path = args["path"] as? String, let name = args["name"] as? String else {
        result(false)
        return
      }
      run(id, result, otherwise: false) { folder in
        try Self.copy(folder.appendingPathComponent(name), to: URL(fileURLWithPath: path))
        return true
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: Picking

  private func pick(_ result: @escaping FlutterResult) {
    pending?(nil)
    pending = nil
    guard let presenter = Presenter.top else {
      result(nil)
      return
    }
    pending = result
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
    picker.delegate = self
    presenter.present(picker, animated: true)
    picker.presentationController?.delegate = self
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let folder = urls.first else {
      answer(nil)
      return
    }
    let scoped = folder.startAccessingSecurityScopedResource()
    defer {
      if scoped { folder.stopAccessingSecurityScopedResource() }
    }
    guard let bookmark = try? folder.bookmarkData() else {
      answer(nil)
      return
    }
    let id = "ios-folder:\(UUID().uuidString)"
    UserDefaults.standard.set(id, forKey: Self.idKey)
    UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
    let name = (try? folder.resourceValues(forKeys: [.localizedNameKey]))?.localizedName
    answer(["uri": id, "name": name ?? folder.lastPathComponent])
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    answer(nil)
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    answer(nil)
  }

  private func answer(_ value: [String: String]?) {
    pending?(value)
    pending = nil
  }

  // MARK: Access

  /// Runs the job off the main thread with the folder unlocked, and keeps the app awake until it
  /// ends: automatic backups start just as the app goes to the background.
  private func run<T>(
    _ id: String, _ result: @escaping FlutterResult, otherwise: T, _ job: @escaping (URL) throws -> T
  ) {
    var task = UIBackgroundTaskIdentifier.invalid
    let endTask = {
      guard task != .invalid else { return }
      UIApplication.shared.endBackgroundTask(task)
      task = .invalid
    }
    task = UIApplication.shared.beginBackgroundTask(withName: "backup", expirationHandler: { endTask() })
    worker.async {
      var value = otherwise
      do {
        if let folder = Self.folder(id), folder.startAccessingSecurityScopedResource() {
          defer { folder.stopAccessingSecurityScopedResource() }
          value = try job(folder)
        }
      } catch {
        NSLog("Backup folder: \(error.localizedDescription)")
      }
      DispatchQueue.main.async {
        result(value)
        endTask()
      }
    }
  }

  private static func folder(_ id: String) -> URL? {
    let defaults = UserDefaults.standard
    guard !id.isEmpty, defaults.string(forKey: idKey) == id,
          let bookmark = defaults.data(forKey: bookmarkKey)
    else { return nil }
    var stale = false
    guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale) else { return nil }
    if stale, url.startAccessingSecurityScopedResource() {
      defer { url.stopAccessingSecurityScopedResource() }
      if let fresh = try? url.bookmarkData() { defaults.set(fresh, forKey: bookmarkKey) }
    }
    return url
  }

  // MARK: Files

  private static func list(_ folder: URL, prefix: String) throws -> [String] {
    var names: [String] = []
    try coordinate(reading: folder) { url in
      names = try FileManager.default.contentsOfDirectory(atPath: url.path)
    }
    return names.map(realName).filter { $0.hasPrefix(prefix) && $0.hasSuffix(".zip") }
  }

  /// iCloud lists a file it has not downloaded yet as ".name.icloud".
  private static func realName(_ name: String) -> String {
    guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return name }
    return String(name.dropFirst().dropLast(".icloud".count))
  }

  private static func copy(_ source: URL, to target: URL) throws {
    // A coordinated read makes iCloud download the file first.
    try coordinate(reading: source) { from in
      try coordinate(writing: target, options: .forReplacing) { to in
        let data = try Data(contentsOf: from, options: .mappedIfSafe)
        do {
          try data.write(to: to)
        } catch {
          try? FileManager.default.removeItem(at: to)
          throw error
        }
      }
    }
  }

  private static func prune(_ folder: URL, prefix: String, keep: Int) {
    guard let names = try? list(folder, prefix: prefix) else { return }
    for name in names.sorted(by: >).dropFirst(keep) {
      try? coordinate(writing: folder.appendingPathComponent(name), options: .forDeleting) {
        try FileManager.default.removeItem(at: $0)
      }
    }
  }

  private static func coordinate(reading url: URL, _ body: (URL) throws -> Void) throws {
    var denied: NSError?
    var failure: Error?
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &denied) { actual in
      do { try body(actual) } catch { failure = error }
    }
    if let error = denied ?? failure { throw error }
  }

  private static func coordinate(
    writing url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void
  ) throws {
    var denied: NSError?
    var failure: Error?
    NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &denied) { actual in
      do { try body(actual) } catch { failure = error }
    }
    if let error = denied ?? failure { throw error }
  }
}
