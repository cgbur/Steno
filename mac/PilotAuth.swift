import AppKit
import CryptoKit
import Network

enum PilotError: Error { case invalid, cancelled, expired, unverified }
private let lowerHex = Array("0123456789abcdef".utf8)
private func hexString(_ bytes:UnsafeRawBufferPointer) -> String {
  var result = [UInt8]()
  result.reserveCapacity(bytes.count * 2)
  for byte in bytes {
    result.append(lowerHex[Int(byte >> 4)])
    result.append(lowerHex[Int(byte & 15)])
  }
  return String(decoding:result,as:UTF8.self)
}

func fingerprint(_ value: String) -> String {
  SHA256.hash(data: Data(value.utf8)).withUnsafeBytes { hexString($0) }
}
func freshCode() -> String {
  SymmetricKey(size:.bits256).withUnsafeBytes { hexString($0) }
}

// Enabled only for a specifically configured pilot. No sign-in in a local build.
struct PilotConfig: Codable {
  let api: String
  let installed: Credentials
  struct Credentials: Codable { let client_id, client_secret: String }
  var endpoint: URL { URL(string: "wss://\(api).execute-api.us-west-2.amazonaws.com/pilot")! }
  var valid: Bool {
    func matches(_ value:String, _ pattern:String) -> Bool {
      value.range(of:pattern,options:.regularExpression) == value.startIndex..<value.endIndex
    }
    return matches(api,"^[a-z0-9]{10}$")
      && matches(installed.client_id,#"^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$"#)
      && matches(installed.client_secret,"^GOCSPX-[A-Za-z0-9_-]{20,48}$")
  }
  static func parse(_ data:Data) -> Self? {
    guard data.count <= 16384, let config = try? JSONDecoder().decode(Self.self,from:data),
          config.valid else { return nil }
    return config
  }
  #if STENO_UI_CHECK
  static let current: PilotConfig? = PilotConfig(api:"simulation",installed:Credentials(client_id:"",client_secret:""))
  #else
  static let current: PilotConfig? = {
    let local = URL.applicationSupportDirectory.appendingPathComponent("Steno Pilot/Pilot.json")
    guard let url = Bundle.main.url(forResource: "Pilot", withExtension: "json")
      ?? ProcessInfo.processInfo.environment["STENO_PILOT_FILE"].map({ URL(fileURLWithPath: $0) })
      ?? (FileManager.default.fileExists(atPath:local.path) ? local : nil),
      let data = try? Data(contentsOf: url) else { return nil }
    return parse(data)
  }()
  #endif
}

private func form(_ fields: [String:String]) -> String {
  let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
  return fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed)!)" }.joined(separator: "&")
}

// One ephemeral IPv4 loopback callback. The listener never binds to an external interface.
@MainActor final class DesktopLogin {
  private let state = freshCode()
  private let verifier = freshCode()
  private var pending: CheckedContinuation<String,Error>?
  private var listener: NWListener?
  private var redirect = ""
  #if STENO_UI_CHECK
  var fixtureBrowser: ((URL) -> Bool)?
  var fixtureTokenURL: URL?
  #endif
  private func finish(_ result: Result<String,Error>) {
    listener?.cancel()
    listener = nil
    let resume = pending
    pending = nil
    resume?.resume(with: result)
  }
  func cancel() { finish(.failure(PilotError.cancelled)) }

  // Only a valid callback for this attempt may end it. A browser denial
  // is a complete response, so the user can immediately try again.
  nonisolated static func callback(_ line:String, state:String) -> Result<String,Error>? {
    let tokens = line.split(separator:" ")
    guard tokens.count == 3, tokens[0] == "GET", tokens[1].hasPrefix("/?"),
          let query = URLComponents(string:String(tokens[1]))?.queryItems,
          query.filter({ $0.name == "state" }).count == 1,
          query.first(where:{ $0.name == "state" })?.value == state else { return nil }
    let codes = query.filter { $0.name == "code" }
    let errors = query.filter { $0.name == "error" }
    if codes.isEmpty, errors.count == 1, let error = errors.first?.value, !error.isEmpty {
      return .failure(error == "access_denied" ? PilotError.cancelled : PilotError.invalid)
    }
    guard errors.isEmpty, codes.count == 1, let code = codes.first?.value, !code.isEmpty else { return nil }
    return .success(code)
  }
  private func read(_ socket: NWConnection, _ data: Data = Data()) {
    socket.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] bytes, _, done, error in
      Task { @MainActor in
        guard let self, self.pending != nil, let bytes, error == nil, data.count + bytes.count <= 8192
        else { socket.cancel(); return }
        let packet = data + bytes
        guard let end = packet.range(of: Data("\r\n".utf8)) else {
          if done { socket.cancel() } else { self.read(socket, packet) }
          return
        }
        let line = String(decoding: packet[..<end.lowerBound], as: UTF8.self)
        guard let result = Self.callback(line,state:self.state) else { socket.cancel(); return }
        let message:String
        switch result {
        case .success: message = "Return to Steno to finish signing in."
        case .failure: message = "You’re still signed out. Return to Steno."
        }
        let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n" + message
        socket.send(content: Data(response.utf8), completion: .contentProcessed { _ in socket.cancel() })
        self.finish(result)
      }
    }
  }
  func signIn(_ config: PilotConfig, browserFinished: () -> Void) async throws -> String {
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let server = try NWListener(using: params)
    listener = server
    let code = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String,Error>) in
      pending = cont
      server.stateUpdateHandler = { [weak self] status in
        Task { @MainActor in
          guard let self, self.pending != nil else { return }
          switch status {
          case .ready:
            guard let port = self.listener?.port else { self.finish(.failure(PilotError.invalid)); return }
            self.redirect = "http://127.0.0.1:\(port.rawValue)/"
            let hash = Data(SHA256.hash(data: Data(self.verifier.utf8))).base64EncodedString()
              .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
              .replacingOccurrences(of: "=", with: "")
            let query = form(["client_id": config.installed.client_id, "redirect_uri": self.redirect,
                              "response_type":"code", "scope":"openid profile", "state":self.state,
                              "code_challenge":hash, "code_challenge_method":"S256", "access_type":"online"])
            guard let url = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?" + query) else {
              self.finish(.failure(PilotError.invalid)); return
            }
            #if STENO_UI_CHECK
            let opened = self.fixtureBrowser?(url) == true
            #else
            let opened = NSWorkspace.shared.open(url)
            #endif
            if !opened { self.finish(.failure(PilotError.invalid)) }
          case .failed: self.finish(.failure(PilotError.invalid))
          default: break
          }
        }
      }
      server.newConnectionHandler = { [weak self] connection in
        Task { @MainActor in
          connection.start(queue: .main)
          self?.read(connection)
          DispatchQueue.main.asyncAfter(deadline: .now() + 6) { connection.cancel() }
        }
      }
      server.start(queue: .main)
      DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in self?.finish(.failure(PilotError.expired)) }
    }
    try Task.checkCancellation()
    browserFinished()
    #if STENO_UI_CHECK
    guard let tokenURL = fixtureTokenURL, tokenURL.host == "127.0.0.1", tokenURL.scheme == "http" else {
      throw PilotError.invalid
    }
    #else
    let tokenURL = URL(string:"https://oauth2.googleapis.com/token")!
    #endif
    var request = URLRequest(url:tokenURL,timeoutInterval:30)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data(form(["client_id":config.installed.client_id, "client_secret":config.installed.client_secret,
      "code":code, "redirect_uri":redirect, "code_verifier":verifier, "grant_type":"authorization_code"]).utf8)
    let client = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    defer { client.invalidateAndCancel() }
    let (data,response) = try await client.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
      let fields = try JSONSerialization.jsonObject(with: data) as? [String:Any],
      let token = fields["id_token"] as? String, !token.isEmpty else { throw PilotError.invalid }
    return token
  }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}
