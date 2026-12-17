import CryptoKit
import Foundation

// Local HTTPS fixture. No network access, application data, microphones or Keychain.
private final class ModelFixture: URLProtocol, @unchecked Sendable {
  static let first = Data(repeating: 1, count: 256 * 1024)
  static let second = Data(repeating: 2, count: 256 * 1024)

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    let url = request.url!
    precondition(url.host == "fixture.test")
    if url.path == "/stall" { return }
    var content = url.path == "/first" || url.path == "/corrupt" ? Self.first : Self.second
    if url.path == "/oversized" { content.append(0) }
    if url.path == "/truncated" { content.removeLast() }
    let response = HTTPURLResponse(url: url, statusCode: url.path == "/forbidden" ? 403 : 200,
      httpVersion: nil, headerFields: ["Content-Length": String(content.count)])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: content.prefix(128 * 1024))
    client?.urlProtocol(self, didLoad: content.dropFirst(128 * 1024))
    client?.urlProtocolDidFinishLoading(self)
  }
}

private final class Observations: @unchecked Sendable {
  private let lock = NSLock()
  private var values = [Double]()
  func add(_ value: Double) { lock.withLock { values.append(value) } }
  var progress: [Double] { lock.withLock { values } }
}

@main enum ModelCheck {
  static func main() async throws {
    let fs = FileManager.default
    let root = fs.temporaryDirectory.appendingPathComponent("steno-model-" + UUID().uuidString)
    defer { try? fs.removeItem(at: root) }
    if CommandLine.arguments.dropFirst().first == "--download" {
      let observations = Observations()
      let installed = try await ModelStore.prepare(in:root) { observations.add($0) }
      let progress = observations.progress
      precondition(progress.first == 0 && progress.last == 1 && progress == progress.sorted())
      let reused = try await ModelStore.prepare(in:root) { precondition($0 == 1) }
      precondition(reused == installed)
      print("Downloaded both pinned weights and opened the native engines. Second launch reused both.")
      return
    }
    func store(_ path: String) -> ModelCache {
      let contents = path == "first" ? ModelFixture.first : ModelFixture.second
      let hash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
      return ModelCache(root: root, pin: .init(url: URL(string: "https://fixture.test/" + path)!,
                                             bytes: Int64(contents.count), sha256: hash))
    }
    func config() -> URLSessionConfiguration {
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [ModelFixture.self]
      return config
    }
    let first = store("first")
    let next = store("next")
    let observations = Observations()
    let installed = try await first.prepare(progress: { observations.add($0) }, configuration: config()) { stage in
      let content = try Data(contentsOf: stage)
      precondition(content == ModelFixture.first && !fs.fileExists(atPath: first.file.path))
    }
    let values = observations.progress
    precondition(values.first == 0 && values.last == 1 && values.count > 2 && values == values.sorted())
    precondition(values.dropLast().last == ModelStore.checkingFile)
    precondition(installed == first.file)
    let attrs = try fs.attributesOfItem(atPath: root.path)
    precondition(attrs[.posixPermissions] as? Int == 0o700)
    _ = try await first.prepare(progress: { precondition($0 == 1) }, configuration: config()) { _ in
      preconditionFailure("Cache hit should not reload the decoder.")
    }
    // Same length corruption must trigger repair even within the same process.
    try ModelFixture.second.write(to: installed)
    let valid = try first.pin.valid(installed)
    precondition(!valid)
    _ = try await first.prepare(progress: { _ in }, configuration: config()) { _ in }
    for path in ["forbidden", "oversized", "truncated", "corrupt"] {
      do {
        _ = try await store(path).prepare(progress: { precondition($0 < 1) }, configuration: config()) { _ in
          preconditionFailure("Bad or unauthorized data reached the decoder")
        }
        preconditionFailure("Installed an invalid model")
      } catch { }
    }
    let stalled = Task {
      try await store("stall").prepare(progress: { _ in }, configuration: config()) { _ in preconditionFailure() }
    }
    try await Task.sleep(for: .milliseconds(60))
    stalled.cancel()
    do { _ = try await stalled.value; preconditionFailure("Ignored cancellation") }
    catch is CancellationError {}
    do {
      _ = try await next.prepare(progress: { _ in }, configuration: config()) { _ in throw AudioFailure("probe") }
      preconditionFailure("Installed a model the decoder rejected")
    } catch let error as AudioFailure { precondition(error.errorDescription == "probe") }
    let oldData = try Data(contentsOf: first.file)
    precondition(oldData == ModelFixture.first && !fs.fileExists(atPath: next.file.path))
    let other = root.appendingPathComponent("model-" + String(repeating:"c", count:64) + ".gguf")
    try ModelFixture.second.write(to: other)
    _ = try await next.prepare(progress: { _ in }, configuration: config()) { stage in
      precondition(fs.fileExists(atPath: first.file.path))
      let content = try Data(contentsOf: stage)
      precondition(content == ModelFixture.second)
    }
    let names = try fs.contentsOfDirectory(atPath: root.path)
    precondition(Set(names) == [next.file.lastPathComponent, other.lastPathComponent, "current.sha256"])
    print("Model cache passed progress, reuse, corruption, HTTP rejection, cancellation, probe failure and safe retirement")
    if CommandLine.arguments.count == 3 {
      for (subdir, pin, fixture) in [("Nano", ModelStore.nano, CommandLine.arguments[1]),
                                     ("Silero", ModelStore.silero, CommandLine.arguments[2])] {
        let cache = ModelCache(root: root.appendingPathComponent(subdir), pin: pin)
        try fs.createDirectory(at: cache.root, withIntermediateDirectories: false)
        try fs.copyItem(at: URL(fileURLWithPath: fixture), to: cache.file)
        // Fail locally before attempting either installation with a bad sample.
        guard try pin.valid(cache.file) else { throw AudioFailure("Invalid local fixture.") }
      }
      let both = Observations()
      let loaded = try await ModelStore.prepare(in: root, progress: { both.add($0) })
      precondition(loaded.lastPathComponent.contains(ModelStore.nano.sha256))
      precondition(both.progress == [1])
      print("Pinned Nano and Silero fixtures opened successfully with the native CPU decoder and VAD")
    }
  }
}
