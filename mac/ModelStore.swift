import CryptoKit
import Foundation

enum ModelStore {
  // Keep these pins in sync with model.sh. A redirect, CDN or release server
  // cannot change the bytes we pass to the native parser.
  static let nano = ModelCache.Pin(
    url: URL(string: "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/cohere-transcribe-2.0-nano-Q8_0.gguf")!,
    bytes: 527_797_280,
    sha256: "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89"
  )

  static let silero = ModelCache.Pin(
    url: URL(string: "https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/resolve/a9b2d61c20ae4ddf3644edb34969e8185a485448/silero-vad-v6.2-F32.gguf")!,
    bytes: 1_241_056,
    sha256: "0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6"
  )

  private static func bundled(_ pin: ModelCache.Pin) -> URL? {
    Bundle.main.url(forResource: pin.url.deletingPathExtension().lastPathComponent, withExtension: "gguf")
  }

  private static func directory() throws -> URL {
    guard let bundle = Bundle.main.bundleIdentifier else { throw AudioFailure("Couldn’t locate Steno’s model folder.") }
    return URL.applicationSupportDirectory.appendingPathComponent(bundle, isDirectory: true)
      .appendingPathComponent("Models", isDirectory: true)
  }

  static let detectorShare = Double(silero.bytes) / Double(nano.bytes + silero.bytes)
  static let checkingFile = 0.999

  static func prepare(progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
    try Task.checkCancellation()
    if let local = bundled(nano), bundled(silero) != nil { progress(1); return local }
    return try await prepare(in: directory(), progress: progress)
  }

  private static func decoder(_ root: URL) -> ModelCache {
    ModelCache(root: root.appendingPathComponent("Nano", isDirectory: true), pin: nano)
  }

  private static func detector(_ root: URL) -> ModelCache {
    ModelCache(root: root.appendingPathComponent("Silero", isDirectory: true), pin: silero)
  }

  static func prepare(in root: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
    let fraction = detectorShare
    // On cached launches keep the UI in "checking" until both models pass.
    _ = try await detector(root).prepare(progress: { value in
      if value < 1 { progress(value * fraction) }
    }, open: VoiceDetector.checkDownloadedModel)
    return try await decoder(root).prepare(progress: { progress(fraction + $0 * (1 - fraction)) },
                                           open: DecoderSession.checkDownloadedModel)
  }

  static func decoderURL() throws -> URL {
    try lookup(nano, override: "STENO_TEST_MODEL_PATH", cache: decoder)
  }

  static func detectorURL() throws -> URL {
    try lookup(silero, override: "STENO_TEST_VAD_PATH", cache: detector)
  }

  // Each new capture opens a decoder on a worker queue. Reuse the process's
  // digest check only while the file identity, size and change time still match.
  private static func lookup(_ pin: ModelCache.Pin, override: String, cache: (URL) -> ModelCache) throws -> URL {
    if let mode = CommandLine.arguments.dropFirst().first,
       mode == "--test-audio" || mode == "--test-closing-phrase",
       let path = ProcessInfo.processInfo.environment[override] {
      let test = URL(fileURLWithPath: path).resolvingSymlinksInPath()
      guard try pin.valid(test) else { throw AudioFailure("Test model failed verification.") }
      return test
    }
    if let url = bundled(pin) { return url }
    let file = cache(try directory()).file
    guard try pin.valid(file) else { throw AudioFailure("The speech model needs to download. Reopen Steno to retry.") }
    return file
  }
}

struct ModelCache {
  struct Pin {
    let url: URL
    let bytes: Int64
    let sha256: String

    private struct Stamp: Equatable {
      let device: dev_t
      let inode: ino_t
      let seconds, nanos: Int
      let digest: String

      init?(_ file: URL, pin: Pin) {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == pin.bytes else { return nil }
        device = info.st_dev
        inode = info.st_ino
        seconds = info.st_ctimespec.tv_sec
        nanos = info.st_ctimespec.tv_nsec
        digest = pin.sha256
      }
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var verified: [String: Stamp] = [:]

    func valid(_ file: URL) throws -> Bool {
      guard let stamp = Stamp(file, pin: self) else { return false }
      if Self.lock.withLock({ Self.verified[sha256] == stamp }) { return true }
      let handle = try FileHandle(forReadingFrom: file)
      defer { try? handle.close() }
      var hash = SHA256()
      while let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty {
        try Task.checkCancellation()
        hash.update(data: block)
      }
      guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256,
            Stamp(file, pin: self) == stamp else { return false }
      Self.lock.withLock { Self.verified[sha256] = stamp }
      return true
    }
  }

  let root: URL
  let pin: Pin
  private var marker: URL { root.appendingPathComponent("current.sha256") }
  private func managed(_ hash: String) -> URL { root.appendingPathComponent("model-\(hash).gguf") }
  var file: URL { managed(pin.sha256) }

  private func previous() -> String? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: marker.path),
          attrs[.type] as? FileAttributeType == .typeRegular, attrs[.size] as? Int == 64,
          let hash = try? String(contentsOf: marker, encoding: .ascii),
          hash.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
    return hash
  }

  func prepare(progress: @escaping @Sendable (Double) -> Void,
               configuration: URLSessionConfiguration = .ephemeral,
               open: (URL) throws -> Void) async throws -> URL {
    try Task.checkCancellation()
    let manager = FileManager.default
    try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let attrs = try manager.attributesOfItem(atPath: root.path)
    guard attrs[.type] as? FileAttributeType == .typeDirectory,
          attrs[.ownerAccountID] as? UInt32 == geteuid() else { throw AudioFailure("Unsafe model folder.") }
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)

    let old = previous()
    if try pin.valid(file) {
      if old == pin.sha256 { progress(1); return file }
      try open(file)
    } else {
      let stage = root.appendingPathComponent(".\(UUID().uuidString).part.gguf")
      defer { try? manager.removeItem(at: stage) }
      progress(0)
      try await ModelDownload(pin: pin, destination: stage, progress: progress).fetch(configuration)
      progress(ModelStore.checkingFile)
      try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stage.path)
      guard try pin.valid(stage) else { throw AudioFailure("The speech download failed verification. Please retry.") }
      try open(stage)
      try Task.checkCancellation()
      guard rename(stage.path, file.path) == 0 else { throw AudioFailure("Couldn’t install the speech model.") }
    }

    // A stale or malformed marker can never supply a path. Never sweep the
    // folder or remove an older installation before opening the replacement.
    try Task.checkCancellation()
    try pin.sha256.write(to: marker, atomically: true, encoding: .ascii)
    if let old, old != pin.sha256 {
      let retired = managed(old)
      if let attrs = try? manager.attributesOfItem(atPath: retired.path),
         attrs[.type] as? FileAttributeType == .typeRegular {
        try? manager.removeItem(at: retired)
      }
    }
    progress(1)
    return file
  }
}

// Keep request state off the main actor. URLSession serializes its delegate
// methods. Only cancellation can race with starting the request.
private final class ModelDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let pin: ModelCache.Pin
  private let destination: URL
  private let progress: @Sendable (Double) -> Void
  private let lock = NSLock()
  private var transfer: URLSessionDownloadTask?
  private var completion: CheckedContinuation<Void, Error>?
  private var failure: Error?
  private var percent = 0

  init(pin: ModelCache.Pin, destination: URL, progress: @escaping @Sendable (Double) -> Void) {
    self.pin = pin
    self.destination = destination
    self.progress = progress
  }

  func fetch(_ config: URLSessionConfiguration) async throws {
    guard pin.url.scheme == "https" else { throw AudioFailure("Invalid speech model address.") }
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 60
    config.timeoutIntervalForResource = 3600
    let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { done in
        completion = done
        let task = session.downloadTask(with: pin.url)
        lock.withLock { transfer = task }
        if Task.isCancelled { task.cancel() } else { task.resume() }
      }
    } onCancel: { self.lock.withLock { self.transfer?.cancel() } }
    try Task.checkCancellation()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                  completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(request.url?.scheme == "https" ? request : nil)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                  didWriteData bytesWritten: Int64, totalBytesWritten total: Int64,
                  totalBytesExpectedToWrite expected: Int64) {
    guard total <= pin.bytes, expected <= pin.bytes else {
      failure = AudioFailure("The speech download is larger than expected.")
      downloadTask.cancel()
      return
    }
    // Reserve completion for the digest check, decoder probe and atomic install.
    let value = min(99, Int(100 * total / pin.bytes))
    if value > percent { percent = value; progress(Double(value) / 100) }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                  didFinishDownloadingTo location: URL) {
    guard let response = downloadTask.response as? HTTPURLResponse,
          response.statusCode == 200, response.url?.scheme == "https" else {
      failure = AudioFailure("The speech model server did not return a complete download.")
      return
    }
    do { try FileManager.default.moveItem(at: location, to: destination) }
    catch { failure = error }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.withLock { transfer = nil }
    if let failure { completion?.resume(throwing: failure) }
    else if (error as? URLError)?.code == .cancelled { completion?.resume(throwing: CancellationError()) }
    else if let error { completion?.resume(throwing: error) }
    else { completion?.resume() }
    completion = nil
  }
}
