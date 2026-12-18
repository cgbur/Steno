import SwiftUI
import Security

enum HistoryError: Error { case unavailable, missingKey, missingFile, access, invalid }

enum LocalKey {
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
  let people: [String]?
  let markCount: Int?
  let bookmarked: Bool?
  var date: Date { Date(timeIntervalSince1970: Double(unixMS) / 1000) }
  var title: String { text.isEmpty ? "Transcript" : text }
  var message: Message {
    Message(entry: Entry(id: id, ms: ms, unixMS: unixMS, pending: false,
      text: removed ? "Message redacted" : text, speech: kind == "phrase"),
      author: "", fixture: removed ? .removed : nil, sourceID: "recorded")
  }
}

struct HistoryReply: Decodable {
  var threads: [UInt64]?
  var labels: [String:[String]]?
  var reference: String?
  var lifetime: UInt64?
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
                   wall: UInt64? = nil, before: UInt64? = nil, names: [String]? = nil,
                   threads: [UInt64]? = nil, lines: [[String:Any]]? = nil, withPerson: String? = nil, captured: Bool = false) throws -> HistoryReply {
    var request: [String: Any] = ["op": op, "id": id, "text": text, "ms": ms,
      "unixMS": wall ?? UInt64(Date().timeIntervalSince1970 * 1000)]
    if captured { request["captured"] = true }
    if let before { request["before"] = before }
    if let names { request["names"] = names }
    if let threads { request["threads"] = threads }
    if let lines { request["lines"] = lines }
    if let withPerson { request["withPerson"] = withPerson }
    let data = try JSONSerialization.data(withJSONObject: request)
    guard let ptr = st_history(String(decoding: data, as: UTF8.self)) else { throw HistoryError.unavailable }
    defer { st_free(ptr) }
    return try JSONDecoder().decode(HistoryReply.self, from: Data(bytes: ptr, count: strlen(ptr)))
  }

  // Copy the whole transcript without expanding history or changing the scroll position.
  static func transcript(_ id: UInt64) throws -> [Message] {
    guard id > 0, let rows = try call("snapshot",id:id).rows else { throw HistoryError.invalid }
    return rows.map(\.message)
  }

  static func records(_ id: UInt64) throws -> [Record] {
    guard id > 0 else { throw HistoryError.invalid }
    var result: [Record] = []
    var cursor: UInt64?
    while true {
      try Task.checkCancellation()
      guard let rows = try call("page", id: id, before: cursor).rows else { throw HistoryError.invalid }
      result += rows
      guard rows.count == 51 else { return Array(result.reversed()) }
      cursor = rows.last?.id
    }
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

// Pair one mic result with one app result before storage, search and sharing.
// Onset is from the common capture clock. Decoder completion may be out of order.
// Keep only recent fingerprints so edits and redactions don't leave raw text here.
struct MeetingEchoFilter {
  private struct Sample {
    let source: String
    let onset: UInt64
    let digest: String
  }
  private var unmatched: [Sample] = []

  mutating func duplicate(_ body: String, at onset: UInt64, source: String) -> Bool {
    guard source == "Meeting audio" || source == "Microphone" else { return false }
    let tokens = body.lowercased().split { !$0.isLetter && !$0.isNumber }
    guard tokens.count >= 3 else { return false }
    let key = fingerprint(tokens.joined(separator:" "))
    if let pair = unmatched.lastIndex(where: {
      $0.source != source && $0.digest == key && max(onset,$0.onset) - min(onset,$0.onset) <= 1100
    }) {
      unmatched.remove(at:pair)
      return true
    }
    if unmatched.count >= 32 { unmatched.removeFirst() }
    unmatched.append(Sample(source:source,onset:onset,digest:key))
    return false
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
  @Published private(set) var revision = 0
  @Published private(set) var pending: [Message] = []
  @Published private(set) var marks: [UInt64: [Record]] = [:]
  @Published private(set) var waitingMarks = Set<UInt64>()
  // Preserve opening order so Escape closes the most recently viewed transcript.
  @Published private(set) var expanded: [UInt64] = []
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
    marks = [:]
    waitingMarks = []
    microphone?.stop()
    active = nil
    pending = []
  }

  @discardableResult
  private func write(_ op: String, id: UInt64 = 0, text: String = "", ms: UInt64 = 0,
                     wall: UInt64? = nil, captured: Bool = false) -> UInt64? {
    guard ready else { return nil }
    do { return try HistoryDB.call(op, id: id, text: text, ms: ms, wall: wall, captured: captured).id }
    catch { fail(); return nil }
  }

  func reload(_ parent: UInt64 = 0, older: Bool = false, refreshAll: Bool = false, through target: UInt64? = nil) {
    guard ready else { return }
    do {
      let prior = parent == 0 ? items : children[parent] ?? []
      var page = try HistoryDB.call("page", id: parent, before: older ? prior.last?.id : nil).rows!
      var records = (older ? prior : []) + page.prefix(50)
      // Appending must preserve earlier pages and the reader’s scroll target.
      // Edits can affect an older page or its parent preview, so refetch those pages.
      if target != nil || (!older && refreshAll) {
        // Materialize a search jump in one update. A phrase can have an older
        // onset but a newer ID, so advance via the database's actual cursor.
        var found = target == nil || records.contains { $0.id == target }
        while page.count > 50 && (!found || (refreshAll && records.count < prior.count)) {
          guard let cursor = records.last?.id else { throw HistoryError.invalid }
          page = try HistoryDB.call("page", id:parent, before:cursor).rows!
          guard page.last?.id != cursor else { throw HistoryError.invalid }
          let batch = page.prefix(50)
          if !found { found = batch.contains { $0.id == target } }
          records += batch
        }
      } else if !older, let last = records.last, let pivot = prior.firstIndex(where: { $0.id == last.id }) {
        records += prior.dropFirst(pivot + 1)
        if !more.contains(parent) { page = [] }
      }
      if page.count > 50 { more.insert(parent) } else { more.remove(parent) }
      if parent == 0 {
        items = records
      } else { children[parent] = Array(records) }
      revision += 1
    } catch { fail() }
  }

  func saveNote(_ text: String) -> Bool {
    // The transcript owns submissions until its asynchronous drain completes.
    // Pausing freezes the elapsed clock but retains ownership and real wall time.
    let owner = active
    guard write("note", id: owner ?? 0, text: text, ms: owner == nil ? 0 : elapsed) != nil else { return false }
    if let owner { reload(owner) }
    reload()
    return true
  }

  private var echoes = MeetingEchoFilter()

  // Called on the main thread when capture actually starts. A failed
  // permission request must never create an empty transcript.
  func begin(title: String = "") {
    guard ready && origin == nil else { return }
    if active == nil {
      accumulated = 0
      guard let id = write("session", text: title) else { return }
      active = id
      reload()
    }
    echoes = MeetingEchoFilter()
    captureWall = UInt64(Date().timeIntervalSince1970 * 1000)
    origin = st_ms()
  }

  func pauseClock() {
    accumulated = elapsed
    origin = nil
    echoes = MeetingEchoFilter()
  }

  func finish() {
    pauseClock()
    guard let id = active else { return }
    let duration = max(accumulated, children[id]?.map(\.ms).max() ?? 0)
    guard write("stop", id: id, ms: duration) != nil else { return }
    active = nil
    collapse(id)
    pending = []
    waitingMarks = []
    st_reset()
    reload()
  }

  func refreshPending() {
    guard ready else { return }
    revision += 1
    let start = origin ?? 0
    waitingMarks.formIntersection(microphone?.pending.keys.map { $0 } ?? [])
    pending = (microphone?.pending ?? [:]).map { onset, id in
      let offset = onset - min(start, onset)
      return Message(entry: Entry(id: UInt64.max - id,
        ms: accumulated + offset, unixMS: captureWall + offset,
        pending: true, text: "", speech: true), author: "", sourceID: "recorded")
    }
  }

  // Both streams share the meeting clock. Ignore late callbacks after Stop.
  // Insert by onset, even when a decoder finishes outside the newest page.
  @discardableResult func meetingPhrase(_ text: String, _ onset: UInt64, source: String) -> UInt64? {
    guard ready, let parent = active, let origin else { return nil }
    let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !body.isEmpty else { return nil }
    if echoes.duplicate(body, at:onset, source:source) {
      waitingMarks.remove(onset)
      return nil
    }
    let offset = onset - min(onset, origin)
    let ms = accumulated + offset
    let wall = captureWall + offset
    guard let id = write("phrase", id: parent, text: body, ms: ms, wall: wall, captured: true) else { return nil }
    if source == "Microphone" && waitingMarks.remove(onset) != nil {
      guard write("mark",id:id) != nil else { return nil }
      loadMarks(parent)
    }
    let record = Record(id: id, parent: parent, kind: "phrase", text: body,
      unixMS: wall, ms: ms, removed: false, preview: nil, people: nil, markCount: nil, bookmarked: nil)
    let index = children[parent]?.firstIndex { ($0.ms, $0.unixMS, $0.id) < (ms, wall, id) }
    let position = index ?? children[parent]?.count ?? 0
    children[parent, default: []].insert(record, at: position)
    reload()
    return id
  }

  func applyRevision(_ id:UInt64, text:String?) -> Bool {
    guard ready else { return false }
    do {
      let reply = try HistoryDB.call(text == nil ? "syncRedaction" : "syncCorrection", id:id, text:text ?? "")
      guard let parent = reply.id else { return true }
      if children[parent] != nil { reload(parent,refreshAll:true); loadMarks(parent) }
      reload(refreshAll:true)
      return ready
    } catch { return false }
  }

  func append(_ text: String, ms: UInt64) {
    guard ready else { return }
    if origin == nil { begin() }
    guard let id = active, let origin else { return }
    let offset = ms - min(ms, origin)
    guard let phrase = write("phrase", id: id, text: text, ms: accumulated + offset, wall: captureWall + offset) else { return }
    if waitingMarks.remove(ms) != nil {
      guard write("mark", id: phrase) != nil else { return }
      loadMarks(id)
    }
    reload(id)
    reload()
  }

  private var lastPhrase: Record? {
    guard let active else { return nil }
    return children[active]?.first { $0.kind == "phrase" && !$0.removed }
  }

  var canMark: Bool { active != nil && (!pending.isEmpty || lastPhrase != nil) }

  var currentMarked: Bool {
    guard let active else { return false }
    if let onset = microphone?.pending.keys.max() { return waitingMarks.contains(onset) }
    return marks[active]?.contains { $0.id == lastPhrase?.id } == true
  }

  func markCurrent() {
    guard let active else { return }
    // Bind to the exact onset. Dropping noise must never mark the following phrase.
    if let onset = microphone?.pending.keys.max() {
      if !waitingMarks.insert(onset).inserted { waitingMarks.remove(onset) }
    } else if let lastPhrase { toggleMark(lastPhrase.id, in: active) }
  }

  func toggleMark(_ id: UInt64, in parent: UInt64) {
    let marked = marks[parent]?.contains { $0.id == id } == true
    guard marked || children[parent]?.contains(where: { $0.id == id && !$0.removed && $0.kind == "phrase" }) == true else { return }
    guard write(marked ? "unmark" : "mark", id: id) != nil else { return }
    loadMarks(parent)
    reload(refreshAll: true)
  }

  func loadMarks(_ parent: UInt64) {
    guard ready else { return }
    do { marks[parent] = try HistoryDB.call("marks", id: parent).rows ?? [] }
    catch { fail() }
  }

  func toggle(_ item: Record) {
    if expanded.contains(item.id) { collapse(item.id) }
    else { expanded.append(item.id); reload(item.id); loadMarks(item.id) }
  }

  func collapse(_ id: UInt64) {
    expanded.removeAll { $0 == id }
    // The live outline and its pending edits still need this recording's rows.
    // Finished transcripts can reopen from their newest encrypted page.
    guard active != id else { return }
    children[id] = nil
    marks[id] = nil
    more.remove(id)
  }

  func setPeople(_ names: [String], for id: UInt64) throws {
    guard ready, try HistoryDB.call("setPeople", id: id, names: names).id == id else {
      throw HistoryError.unavailable
    }
    reload(refreshAll: true)
  }

  func rename(_ id: UInt64, _ text: String) {
    if write("rename", id: id, text: text) != nil { reload(refreshAll: true) }
  }

  func removePreview(_ ids:[UInt64], before cutoff:UInt64) throws {
    guard ready, active == nil, !ids.isEmpty,
          try HistoryDB.call("deletePreview",before:cutoff,threads:ids).threads == ids else { throw HistoryError.invalid }
    discardRemoved(Set(ids))
  }

  func changeSaved(_ parent:UInt64, phrases:[Message], replacement:String? = nil) throws {
    guard ready, parent != active, !phrases.isEmpty else { throw HistoryError.invalid }
    let lines:[[String:Any]] = phrases.map { ["id":$0.id,"ms":$0.entry.ms,"text":$0.entry.text] }
    try applySaved(parent,op:replacement == nil ? "redactRange" : "editSaved",text:replacement ?? "",lines:lines)
  }

  func redactSelection(_ parent:UInt64, cut:TranscriptCut) throws {
    try applySaved(parent,op:"redactSelection",text:"",lines:cut.lines)
  }

  private func applySaved(_ parent:UInt64,op:String,text:String,lines:[[String:Any]]) throws {
    guard ready, parent != active, !lines.isEmpty,
          try HistoryDB.call(op,id:parent,text:text,lines:lines).id == parent else { throw HistoryError.invalid }
    if expanded.contains(parent) { reload(parent,refreshAll:true); loadMarks(parent) }
    else { collapse(parent) }
    reload(refreshAll:true)
  }

  func removeSelected(_ ids:[UInt64]) throws {
    let chosen = Set(ids)
    guard ready, active == nil, !ids.isEmpty, ids.count == chosen.count,
          chosen.isSubset(of:items.filter { $0.kind == "session" }.map(\.id)),
          try HistoryDB.call("deleteSelected",threads:ids).threads == ids else { throw HistoryError.invalid }
    discardRemoved(chosen)
  }

  private func discardRemoved(_ ids:Set<UInt64>) {
    children = children.filter { !ids.contains($0.key) }
    marks = marks.filter { !ids.contains($0.key) }
    expanded.removeAll(where:ids.contains)
    more.subtract(ids)
    waitingMarks.subtract(ids)
    target = nil
    reload(refreshAll:true)
  }

  func remove(_ id: UInt64) {
    guard id != active, write("delete", id: id) != nil else { return }
    children[id] = nil
    marks[id] = nil
    expanded.removeAll { $0 == id }
    reload(refreshAll: true)
  }

  func edit(_ id: UInt64, parent: UInt64?, text: String) {
    let current = parent.map { children[$0] ?? [] } ?? items
    guard current.contains(where: { $0.id == id && !$0.removed && $0.kind != "session" }),
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          write("edit", id: id, text: text) != nil else { return }
    if let parent { reload(parent, refreshAll: true); loadMarks(parent) }
    reload(refreshAll: true)
  }

  func redact(_ id: UInt64, parent: UInt64?) {
    guard write("redact", id: id) != nil else { return }
    if let parent { reload(parent, refreshAll: true); loadMarks(parent) }
    reload(refreshAll: true)
  }

  func reveal(_ record: Record) {
    let root = record.parent ?? record.id
    if !items.contains(where: { $0.id == root }) && more.contains(0) {
      reload(0, older:true, through:root)
    }
    guard ready, items.contains(where:{ $0.id == root }) else { return }
    if expanded.contains(root) || record.parent != nil {
      expanded.removeAll { $0 == root }
      expanded.append(root)
    }
    if let parent = record.parent {
      loadMarks(parent)
      reload(parent, refreshAll:true, through:record.id)
      guard children[parent]?.contains(where:{ $0.id == record.id }) == true else { return }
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
    precondition(book.saveNote("Independent typed note"))
    let mic = Microphone()
    book.connect(mic)
    mic.didBegin()
    let session = book.active!
    let onset = st_ms()
    mic.update(.speech, onset)
    mic.update(.processing, onset)
    precondition(book.pending.count == 1 && book.saveNote("Pending note"))
    mic.commit("First line", onset)
    mic.didFinish()
    precondition(book.pending.isEmpty && book.saveNote("Paused note"))
    mic.didBegin()
    let next = st_ms()
    mic.update(.speech, next)
    precondition(book.saveNote("Last note"))
    mic.commit("Second line", next)
    precondition(book.active == session && book.children[session]?.count == 5)
    let paused = book.children[session]!.first { $0.text == "Paused note" }!
    book.edit(paused.id, parent: session, text: "Revised note")
    book.redact(book.children[session]!.first { $0.text == "First line" }!.id, parent: session)
    mic.didFinish()
    book.finish()
    book.rename(session, "Meeting")
    precondition(book.active == nil && !book.expanded.contains(session))
    try HistoryDB.open(path.path, key, false)
    book.reload(refreshAll: true)
    precondition(book.items.count == 2 && book.items.first?.preview == "Second line" && book.items.first?.title == "Meeting")
    let hit = try HistoryDB.call("search", text: "Revised").rows!.first { $0.text == "Revised note" }!
    precondition(hit.parent == session && hit.kind == "note" && hit.unixMS == paused.unixMS && hit.ms == paused.ms)
    book.reveal(hit)
    precondition(book.expanded.contains(session) && book.target == hit.id)
    precondition(book.children[session]?.filter { $0.kind == "note" }.count == 3)
    book.redact(hit.id, parent: session)
    book.edit(hit.id, parent: session, text: "Must stay removed")
    precondition(book.children[session]!.first { $0.id == hit.id }!.removed)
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
    let full = TranscriptCopy.text(try HistoryDB.transcript(long))
    let expected = (1...64).map { "Segment \($0)" }.joined(separator:" ")
    precondition(full.split(separator:"\n").joined(separator:" ") == expected)
    book.reveal(first)
    precondition(book.children[long]?.count == 65)
    print("Pending/paused transcript notes, edits, redaction, stop, reopen, jump and independent note passed")

    book.begin(title: "Two sources")
    let meeting = book.active!
    let start = st_ms()
    book.meetingPhrase("Later", start + 1500, source: "Microphone")
    book.meetingPhrase("Earlier", start + 100, source: "Meeting audio")
    precondition(book.children[meeting]?.map(\.text) == ["Later", "Earlier"])
    book.finish()
    book.meetingPhrase("Late callback", start + 3000, source: "Microphone")
    try HistoryDB.open(path.path, key, false)
    book.reload(refreshAll: true)
    precondition(book.items.first?.title == "Two sources" && book.items.first?.preview == "Earlier")
    let spoken = try HistoryDB.transcript(meeting)
    precondition(spoken.allSatisfy { $0.author.isEmpty && $0.canRedact })
    precondition(spoken.map(\.entry.text) == ["Earlier", "Later"])
    print("Meeting title and decoder order survived encrypted reopen without attribution")

    book.begin(title:"Speaker test")
    let dual = book.active!
    let base = st_ms()
    let app = "Meeting audio", input = "Microphone"
    let phrase = "The footbridge is just past the mill."
    func add(_ text:String, _ offset:UInt64, _ source:String) -> Bool {
      book.meetingPhrase(text,base+offset,source:source) != nil
    }
    precondition(add(phrase,7000,app))
    precondition(add("What about Friday?",11000,input))
    precondition(!add("the footbridge is just past the mill",7200,input))
    precondition(!add("WHAT about Friday.",10800,app))
    precondition(add(phrase,7600,input)) // one match per capture
    precondition(add(phrase,7601,input)) // same-source repeat
    precondition(add(phrase,15100,app)) // outside the echo window
    precondition(add("Yes",19000,input) && add("Yes",19020,app))
    precondition(add("Take the red path",20100,input) && add("Take the blue path",20110,app))
    book.pauseClock()
    book.begin()
    precondition(add("Take the red path",20200,app))
    book.finish()
    try HistoryDB.open(path.path,key,false)
    let saved = try HistoryDB.transcript(dual)
    precondition(saved.count == 10 && saved.filter { $0.entry.text == phrase }.count == 4)
    print("Cross-input echoes paired once, preserving distinct speech, pauses and encrypted reopen")

  }
}
