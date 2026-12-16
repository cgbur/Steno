import SwiftUI
import Security

enum HistoryError: Error { case unavailable, missingKey, missingFile, access, invalid }

private enum LocalKey {
  // One random database secret per bundle. Do not reuse this as an identity key.
  static func load(service: String, existing: Bool) throws -> Data {
    let item: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: "notes-db-v1",
      kSecAttrSynchronizable as String: false
    ]
    var query = item
    query[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecSuccess {
      guard existing else { throw HistoryError.missingFile }
      guard let data = result as? Data, data.count == 32 else { throw HistoryError.invalid }
      return data
    }
    guard status == errSecItemNotFound else { throw HistoryError.access }
    guard !existing else { throw HistoryError.missingKey }
    var data = Data(count: 32)
    guard data.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess
    else { throw HistoryError.unavailable }
    var create = item
    create[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    create[kSecValueData as String] = data
    guard SecItemAdd(create as CFDictionary, nil) == errSecSuccess else { throw HistoryError.access }
    return data
  }
}

struct Record: Decodable, Identifiable {
  let id: UInt64
  let parent: UInt64?
  let kind, text: String
  let unixMS, ms: UInt64
  let removed: Bool
  let preview: String?
  var date: Date { Date(timeIntervalSince1970: Double(unixMS) / 1000) }
  var title: String { text.isEmpty ? "Transcript" : text }
  var message: Message {
    Message(entry: Entry(id: id, ms: ms, unixMS: unixMS, pending: false,
      text: removed ? "Message redacted" : text, speech: kind == "phrase"),
      author: "You", fixture: removed ? .removed : nil)
  }
}

struct HistoryReply: Decodable {
  var id: UInt64?
  var rows: [Record]?
}

enum HistoryDB {
  static func open() throws {
    guard let identity = Bundle.main.bundleIdentifier else { throw HistoryError.invalid }
    let manager = FileManager.default
    let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true)
    let folder = support.appendingPathComponent(identity, isDirectory: true)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
    let path = folder.appendingPathComponent("notes.sqlite3").path
    let existing = manager.fileExists(atPath: path)
    var key = try LocalKey.load(service: identity + ".local-history", existing: existing)
    defer { key.resetBytes(in: 0..<key.count) }
    try open(path, key, !existing)
  }

  static func open(_ path: String, _ key: Data, _ create: Bool) throws {
    guard key.count == 32, key.withUnsafeBytes({
      st_history_open(path, $0.bindMemory(to: UInt8.self).baseAddress!, create)
    }) else { throw HistoryError.invalid }
  }

  static func call(_ op: String, id: UInt64 = 0, text: String = "", ms: UInt64 = 0,
                   wall: UInt64? = nil, before: UInt64? = nil) throws -> HistoryReply {
    var request: [String: Any] = ["op": op, "id": id, "text": text, "ms": ms,
      "unixMS": wall ?? UInt64(Date().timeIntervalSince1970 * 1000)]
    if let before { request["before"] = before }
    let data = try JSONSerialization.data(withJSONObject: request)
    guard let ptr = st_history(String(decoding: data, as: UTF8.self)) else { throw HistoryError.unavailable }
    defer { st_free(ptr) }
    return try JSONDecoder().decode(HistoryReply.self, from: Data(bytes: ptr, count: strlen(ptr)))
  }

  static func checkKeychain() throws {
    let service = "local.steno.test." + UUID().uuidString
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
      _ = try LocalKey.load(service: service, existing: true)
      throw HistoryError.invalid
    } catch HistoryError.missingKey {}
    let first = try LocalKey.load(service: service, existing: false)
    defer {
      let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
        kSecAttrAccount as String: "notes-db-v1", kSecAttrSynchronizable as String: false
      ]
      if SecItemDelete(item as CFDictionary) != errSecSuccess { print("Could not remove the disposable test key") }
      try? FileManager.default.removeItem(at: path)
    }
    try open(path.path, first, true)
    _ = try call("note", text: "Synthetic keychain fixture")
    let second = try LocalKey.load(service: service, existing: true)
    try open(path.path, second, false)
    let count = try call("page").rows?.count
    precondition(first == second && count == 1)
    print("Disposable Keychain creation, missing-key rejection and SQLCipher reopen passed")
  }

  static func check() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let key = Data(repeating: 28, count: 32)
    try open(path.path, key, true)
    _ = try call("note", text: "synthetic typed entry")
    let session = try call("session").id!
    _ = try call("phrase", id: session, text: "synthetic speech", ms: 42)
    _ = try call("stop", id: session, ms: 470)
    try open(path.path, key, false)
    let items = try call("page").rows!
    precondition(items.count == 2 && items[0].preview == "synthetic speech")
    let phrase = try call("page", id: session).rows![0]
    _ = try call("redact", id: phrase.id)
    let fresh = try call("page").rows!
    precondition(fresh[0].preview == nil)
    print("SQLCipher Swift bridge: reopen, preview and redaction passed")
  }
}

// Only the personal destination instantiates this store. Demo rows never enter it.
final class Notebook: ObservableObject {
  @Published private(set) var ready = false
  @Published private(set) var problem = ""
  @Published private(set) var items: [Record] = []
  @Published private(set) var children: [UInt64: [Record]] = [:]
  @Published private(set) var more = Set<UInt64>()
  @Published private(set) var active: UInt64?
  @Published private(set) var activeItem: Record?
  @Published private(set) var revision = 0
  @Published private(set) var pending: [Message] = []
  @Published var expanded = Set<UInt64>()
  @Published var target: UInt64?
  @Published var jump = UUID()
  private var accumulated: UInt64 = 0
  private var origin: UInt64?
  private var captureWall: UInt64 = 0
  private var loading = false
  private weak var microphone: Microphone?

  var elapsed: UInt64 {
    guard let origin else { return accumulated }
    return accumulated + (st_ms() &- origin)
  }

  func connect(_ mic: Microphone) {
    microphone = mic
    mic.changed = { [weak self] in self?.refreshPending() }
    mic.finalized = { [weak self] text, ms in self?.append(text, ms: ms) }
    mic.didBegin = { [weak self] in self?.begin() }
    mic.didFinish = { [weak self] in self?.pauseClock() }
  }

  func open() {
    guard !ready && !loading else { return }
    activeItem = nil
    expanded.removeAll()
    more.removeAll()
    target = nil
    loading = true
    problem = ""
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result { try HistoryDB.open() }
      DispatchQueue.main.async {
        self.loading = false
        switch result {
        case .success: self.activate()
        case .failure(HistoryError.missingKey): self.problem = "Database key missing. Restore the original key. The file was left untouched."
        case .failure(HistoryError.missingFile): self.problem = "History file missing. Restore the original database before retrying."
        case .failure(HistoryError.access): self.problem = "Keychain access unavailable. Unlock your login keychain and retry."
        default: self.problem = "Couldn’t verify encrypted history. Check the database and its Keychain key."
        }
      }
    }
  }

  func activate() {
    ready = true
    reload()
  }

  private func fail() {
    guard ready else { return }
    ready = false
    problem = "History access failed. The last change may be unsaved. Capture stopped. Reopen Steno to retry."
    items = []
    children = [:]
    microphone?.stop()
    active = nil
    pending = []
  }

  @discardableResult
  private func write(_ op: String, id: UInt64 = 0, text: String = "", ms: UInt64 = 0,
                     wall: UInt64? = nil) -> UInt64? {
    guard ready else { return nil }
    do { return try HistoryDB.call(op, id: id, text: text, ms: ms, wall: wall).id }
    catch { fail(); return nil }
  }

  func reload(_ parent: UInt64 = 0, older: Bool = false, refreshAll: Bool = false) {
    guard ready else { return }
    do {
      let prior = parent == 0 ? items : children[parent] ?? []
      var page = try HistoryDB.call("page", id: parent, before: older ? prior.last?.id : nil).rows!
      var records = (older ? prior : []) + page.prefix(50)
      // Appending must preserve earlier pages and the reader’s scroll target.
      // Edits can affect an older page or its parent preview, so refetch those pages.
      if !older && refreshAll {
        while page.count > 50 && records.count < prior.count {
          page = try HistoryDB.call("page", id: parent, before: records.last?.id).rows!
          records += page.prefix(50)
        }
      } else if !older, let last = records.last, prior.contains(where: { $0.id == last.id }) {
        records += prior.filter { $0.id < last.id }
        if !more.contains(parent) { page = [] }
      }
      if page.count > 50 { more.insert(parent) } else { more.remove(parent) }
      if parent == 0 {
        items = records
        if let active, let row = records.first(where: { $0.id == active }) { activeItem = row }
      } else { children[parent] = Array(records) }
      revision += 1
    } catch { fail() }
  }

  func saveNote(_ text: String) -> Bool {
    guard write("note", text: text) != nil else { return false }
    reload()
    return true
  }

  // Called on the main thread when capture actually starts. A failed
  // permission request must never create an empty transcript.
  func begin() {
    guard ready && origin == nil else { return }
    if active == nil {
      accumulated = 0
      guard let id = write("session") else { return }
      active = id
      expanded.insert(id)
      reload()
    }
    captureWall = UInt64(Date().timeIntervalSince1970 * 1000)
    origin = st_ms()
  }

  func pauseClock() {
    accumulated = elapsed
    origin = nil
  }

  func finish() {
    pauseClock()
    guard let id = active else { return }
    guard write("stop", id: id, ms: accumulated) != nil else { return }
    expanded.remove(id)
    activeItem = nil
    children[id] = nil
    active = nil
    pending = []
    st_reset()
    reload()
  }

  func refreshPending() {
    guard ready else { return }
    revision += 1
    let start = origin ?? 0
    pending = Entry.read().filter(\.pending).map { row in
      Message(entry: Entry(id: UInt64.max - row.id,
        ms: accumulated + row.ms - min(start, row.ms), unixMS: row.unixMS,
        pending: true, text: "", speech: true), author: "You")
    }
  }

  func append(_ text: String, ms: UInt64) {
    guard ready else { return }
    if origin == nil { begin() }
    guard let id = active, let origin else { return }
    let offset = ms - min(ms, origin)
    guard write("phrase", id: id, text: text, ms: accumulated + offset, wall: captureWall + offset) != nil else { return }
    reload(id)
    reload()
  }

  func toggle(_ item: Record) {
    if expanded.contains(item.id) { expanded.remove(item.id) }
    else { expanded.insert(item.id); reload(item.id) }
  }

  func rename(_ id: UInt64, _ text: String) {
    if write("rename", id: id, text: text) != nil { reload(refreshAll: true) }
  }

  func remove(_ id: UInt64) {
    guard id != active, write("delete", id: id) != nil else { return }
    children[id] = nil
    expanded.remove(id)
    reload(refreshAll: true)
  }

  func redact(_ id: UInt64, parent: UInt64?) {
    guard write("redact", id: id) != nil else { return }
    if let parent { reload(parent, refreshAll: true) }
    reload(refreshAll: true)
  }

  func reveal(_ record: Record) {
    let root = record.parent ?? record.id
    while ready && !items.contains(where: { $0.id == root }) && more.contains(0) {
      reload(0, older: true)
    }
    if let parent = record.parent {
      expanded.insert(parent)
      reload(parent, refreshAll: true)
      while ready && children[parent]?.contains(where: { $0.id == record.id }) == false && more.contains(parent) {
        reload(parent, older: true)
      }
    }
    target = record.id
    jump = UUID()
  }

  static func check() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let key = Data(repeating: 76, count: 32)
    try HistoryDB.open(path.path, key, true)
    let book = Notebook()
    book.activate()
    book.begin()
    let session = book.active!
    book.append("First line", ms: st_ms())
    book.pauseClock()
    precondition(book.saveNote("Independent typed note"))
    book.begin()
    book.append("Second line", ms: st_ms())
    precondition(book.active == session && book.children[session]?.count == 2)
    book.redact(book.children[session]!.last!.id, parent: session)
    book.finish()
    book.rename(session, "Meeting")
    precondition(book.active == nil && !book.expanded.contains(session))
    try HistoryDB.open(path.path, key, false)
    book.reload(refreshAll: true)
    precondition(book.items.last?.preview == "Second line" && book.items.last?.title == "Meeting")
    book.remove(session)
    precondition(book.items.map(\.text) == ["Independent typed note"])
    book.begin()
    let long = book.active!
    for i in 0..<65 { book.append("Segment \(i)", ms: st_ms()) }
    precondition(book.children[long]?.count == 65)
    let first = book.children[long]!.last!
    book.redact(first.id, parent: long)
    precondition(book.children[long]!.last!.removed && book.items.first?.preview == "Segment 1")
    book.finish()
    book.reveal(first)
    precondition(book.children[long]?.count == 65)
    print("Start, pause, resume, collapse, rename, preview and independent note passed")
  }
}
