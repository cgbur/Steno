import SwiftUI
import Darwin

struct NearbySnapshot: Decodable {
  struct Row: Decodable {
    let id: UInt64
    let mine: Bool
    let wall: UInt64
    let text: String?
  }
  let phase: String
  var invite, address, code: String?
  var approved, remoteApproved, pending: Bool?
  var started: UInt64?
  var rows: [Row]?

  func messages(host: Bool) -> [Message] {
    (rows ?? []).map { row in
      let start = started ?? row.wall
      let entry = Entry(id: row.id, ms: max(row.wall, start) - start, unixMS: row.wall,
                        pending: false, text: row.text ?? "Phrase redacted", speech: true)
      return Message(entry: entry, author: row.mine ? "You" : (host ? "Guest" : "Host"),
                     fixture: row.text == nil ? .removed : nil)
    }
  }
}

enum NearbyBridge {
  static func run(_ command: String) -> String {
    guard let result = st_nearby(command) else { return #"{"phase":"closed"}"# }
    defer { st_free(result) }
    return String(cString: result)
  }

  // Invoked only by the two-process test runner. No microphone or personal store.
  static func check() {
    while let line = readLine() {
      let output = run(line)
      FileHandle.standardOutput.write(Data((output + "\n").utf8))
    }
    _ = run(#"{"op":"leave"}"#)
  }

  static func newWindow(joining: Bool = false) {
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.arguments = ["--nearby"] + (joining ? ["--join-view"] : [])
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, error in
      if let error { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
    }
  }

  // Enumerate only addresses already assigned to active interfaces. Never scan.
  static func interfaces() -> [String] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let head = first else { return [] }
    defer { freeifaddrs(first) }
    var ips = Set<String>()
    for pointer in sequence(first: head, next: { $0.pointee.ifa_next }) {
      let item = pointer.pointee
      guard item.ifa_flags & UInt32(IFF_UP) != 0,
            let address = item.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
      var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer,
                        socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
      let ip = String(cString: buffer)
      let octets = ip.split(separator: ".").compactMap { Int($0) }
      guard octets.count == 4 else { continue }
      if octets[0] == 10 || (octets[0] == 192 && octets[1] == 168) ||
        (octets[0] == 172 && (16...31).contains(octets[1])) { ips.insert(ip) }
    }
    return ips.sorted()
  }
}

@MainActor final class NearbyModel: ObservableObject {
  @Published private(set) var state = NearbySnapshot(phase: "idle")
  @Published private(set) var messages: [Message] = []
  @Published private(set) var host = false
  @Published private(set) var busy = false
  @Published private(set) var problem = ""
  @Published private(set) var copied = false
  private let jobs = DispatchQueue(label: "steno.nearby", qos: .userInitiated)
  private var generation = UUID()
  private var clipboardChange: Int?
  #if STENO_UI_CHECK
  let invitationBoard = NSPasteboard.withUniqueName()
  #else
  private let invitationBoard = NSPasteboard.general
  #endif
  private var polling = false
  private var submitted = 0
  let mic = Microphone()

  var connected: Bool { state.phase == "live" }

  func prepare() {
    mic.refreshInputs()
    mic.didFinish = { [weak self] in self?.objectWillChange.send() }
  }

  func startMic() {
    guard connected, !mic.active, !mic.finishing else { return }
    let token = generation
    mic.finalized = { [weak self] text, ms in
      guard let self, self.connected, self.generation == token else { return }
      let now = UInt64(Date().timeIntervalSince1970 * 1000)
      let elapsed = st_ms()
      self.share(text, wall: now - min(now, elapsed - min(elapsed, ms)))
    }
    mic.start()
  }

  func share(_ text: String, wall: UInt64 = 0) {
    guard connected, !text.isEmpty else { return }
    // Keep UTF-8 boundaries intact when a decoder emits a long phrase.
    var fragment = ""
    for scalar in text.unicodeScalars {
      if fragment.utf8.count + scalar.utf8.count > 1024 {
        if !fragment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          send("phrase", ["text": fragment, "wall": wall])
        }
        fragment = ""
      }
      fragment.unicodeScalars.append(scalar)
    }
    if !fragment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      send("phrase", ["text": fragment, "wall": wall])
    }
  }

  func poll() {
    guard ["waiting", "verify", "live"].contains(state.phase), !polling else { return }
    send("poll")
  }

  func send(_ op: String, _ extra: [String: Any] = [:]) {
    var args = extra
    args["op"] = op
    guard let data = try? JSONSerialization.data(withJSONObject: args) else { return }
    if op == "host" || op == "join" { host = op == "host" }
    if op == "poll" { polling = true }
    else { submitted += 1; busy = true }
    let token = generation
    jobs.async { [weak self] in
      let raw = NearbyBridge.run(String(decoding: data, as: UTF8.self))
      let update = try? JSONDecoder().decode(NearbySnapshot.self, from: Data(raw.utf8))
      DispatchQueue.main.async { [weak self] in
        guard let self, token == self.generation else { return }
        if op == "poll" { self.polling = false }
        else { self.submitted -= 1; self.busy = self.submitted > 0 }
        if let update { self.apply(update, op: op) }
      }
    }
  }

  private func apply(_ value: NearbySnapshot, op: String) {
    if value.phase != "waiting" { clearInvite() }
    if value.rows != nil { messages = value.messages(host: host) }
    if value.phase == "ended" {
      problem = "The other person left. Copy any words you want to keep before closing."
      stop()
    } else if value.phase == "closed" {
      switch op {
      case "host": problem = "Couldn’t listen on that address. Try a different interface."
      case "inspect": problem = "That invitation is invalid or expired. Ask for a new one."
      case "join": problem = "Couldn’t connect. Check the network and request a fresh invitation."
      default:
        problem = connected ? "Connection lost. Sharing stopped. Copy any words you want to keep before closing." :
          "Connection closed or invitation expired."
      }
      stop()
    }
    state = value
  }

  func copyInvite() {
    guard let invite = state.invite else { return }
    let board = invitationBoard
    let item = NSPasteboardItem()
    item.setString(invite, forType: .string)
    item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    board.prepareForNewContents(with: .currentHostOnly)
    copied = board.writeObjects([item])
    if copied { clipboardChange = board.changeCount }
  }

  private func clearInvite() {
    if let change = clipboardChange, change == invitationBoard.changeCount {
      invitationBoard.clearContents()
    }
    clipboardChange = nil
    copied = false
  }

  private func stop() {
    generation = UUID()
    polling = false
    submitted = 0
    busy = false
    clearInvite()
    mic.finalized = { _, _ in } // Discard any final decoder callback after leaving.
    if mic.active { mic.stop() }
    jobs.async { _ = NearbyBridge.run(#"{"op":"leave"}"#) }
  }

  func leave(keepCopy: Bool) {
    let pending = state.pending == true || busy || mic.active || mic.finishing
    state = NearbySnapshot(phase: keepCopy ? "ended" : "idle", pending: keepCopy && pending)
    stop()
    if !keepCopy { messages = []; problem = ""; host = false }
  }
}
