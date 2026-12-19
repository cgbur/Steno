import CryptoKit
import Foundation

struct PilotMember: Codable, Identifiable {
  let id, name, key: String
  // Optional directory metadata only. Device verification and addressing use id and key.
  var handle: String? = nil
  var alias: String? {
    guard let handle, handle.range(of:"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$",options:.regularExpression) != nil else { return nil }
    return "@" + handle
  }
  var searchNames: [String] { [name] + (alias.map { [$0,String($0.dropFirst())] } ?? []) }
}
struct PilotRoom: Codable, Identifiable {
  let room: String
  let readers, joined: [String]
  var recorder: String? = nil
  var id: String { room }
}
struct PilotRoster: Codable {
  let version: UInt64
  let me: String
  let owner: Bool
  let members: [PilotMember]
  let rooms: [PilotRoom]
  var documents: Int? = nil
  var retentionDays: Int? = nil
  var recovery:Int? = nil
  var scopedSync:Int? = nil
  var subscribed:Bool? = nil
  var received:UInt64? = nil
  var guardedRemoval:Bool? = nil
  var sessionUntil:UInt64? = nil
  var interrupted: String? = nil
  // Only count newly visible recordings. A gap means at least one entire
  // share started and ended without appearing in this client's live list.
  func missedRecording(since old:PilotRoster?) -> Bool {
    guard let old, old.me == me, let before = old.received, let received, received > before else { return false }
    let new = rooms.filter { room in
      room.recorder != nil && room.recorder != me && !old.rooms.contains { $0.id == room.id }
    }
    return received - before > UInt64(new.count)
  }
  func display(_ m:PilotMember) -> String {
    if let alias = m.alias { return m.name + " " + alias }
    if members.contains(where:{ $0.id != m.id && Fuzzy.fold($0.name) == Fuzzy.fold(m.name) }) {
      return m.name + " · " + String(m.id.prefix(6))
    }
    return m.name
  }
  func displayName(_ id:String) -> String? { member(id).map(display) }
  func member(_ id: String) -> PilotMember? { members.first { $0.id == id } }
  var joined: PilotRoom? { rooms.first { $0.joined.contains(me) } }
}
struct PilotPacket: Codable {
  let id, room, sender, recipient, sealed: String
}
struct PilotLine: Codable, Identifiable {
  let nonce, room, sender, text: String
  let date: Date
  let readers: [String]
  // The optional title travels inside the encrypted payload.
  var title: String? = nil
  // A nil revision denotes a legacy immutable mailbox entry.
  var revision: UInt64? = nil
  var order: UInt64? = nil
  var editor: String? = nil
  var expires: UInt64? = nil
  var id: String { fingerprint(sender + room + nonce) }
}

// Durable delivery intent. An insert keeps the local ID and a digest instead
// of a second transcript. A correction keeps only its proposed replacement.
struct PendingDelivery: Codable {
  let line: PilotLine
  let recordID: UInt64?
  let digest: String?
  let edit: String?
  let redact: Bool
  var ref:String { line.room + "." + line.id }

  init(_ source:PilotLine, recordID:UInt64?, edit:String? = nil, redact:Bool = false) {
    self.recordID = recordID
    self.edit = edit
    self.redact = redact
    digest = recordID == nil ? nil : fingerprint(source.text)
    line = PilotLine(nonce:source.nonce,room:source.room,sender:source.sender,text:"",
      date:source.date,readers:source.readers,title:source.title,revision:source.revision,
      order:source.order,editor:source.editor,expires:source.expires)
  }
}

// A pilot store is isolated from both personal transcripts and other workspaces.
struct PilotVault {
  struct Store: Codable {
    let secret: Data
    var pins: [String:String] = [:]
    var lines: [String:PilotLine] = [:]
    // Optional for older vaults. Redaction is terminal, even after restart.
    var tombstones: [String:UInt64]? = nil
    // Private, encrypted cross-reference only. Never send a personal database
    // identifier to the relay, even inside a payload readable by another device.
    var localRecordIDs: [String:UInt64]? = nil
    var pendingLocal: Set<String>? = nil
    var deliveries: [PendingDelivery]? = nil
    var me: String?
  }
  let api: String
  private let file: URL
  private let key: SymmetricKey
  private(set) var store: Store
  private let device: Curve25519.KeyAgreement.PrivateKey
  var publicKey: String { device.publicKey.rawRepresentation.base64EncodedString() }

  static func exists(_ api:String) -> Bool {
    guard let bundle = Bundle.main.bundleIdentifier else { return false }
    let url = URL.applicationSupportDirectory.appendingPathComponent(bundle)
      .appendingPathComponent("Pilot").appendingPathComponent(api + ".sealed")
    return FileManager.default.fileExists(atPath:url.path)
  }
  static func open(_ api: String) throws -> Self {
    guard let bundle = Bundle.main.bundleIdentifier else { throw PilotError.invalid }
    let folder = URL.applicationSupportDirectory.appendingPathComponent(bundle).appendingPathComponent("Pilot")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = folder.appendingPathComponent(api + ".sealed")
    let secret = try LocalKey.load(service: bundle + ".workspace." + api,
                                   existing: FileManager.default.fileExists(atPath: url.path))
    return try Self(api: api, file: url, key: SymmetricKey(data: secret))
  }
  init(api: String, file: URL, key: SymmetricKey) throws {
    self.api = api
    self.file = file
    self.key = key
    if FileManager.default.fileExists(atPath: file.path) {
      let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
      store = try JSONDecoder().decode(Store.self, from: AES.GCM.open(box, using: key, authenticating: Data(api.utf8)))
      device = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: store.secret)
    } else {
      device = Curve25519.KeyAgreement.PrivateKey()
      store = Store(secret: device.rawRepresentation)
      try save(store)
    }
  }
  private mutating func save(_ next: Store) throws {
    let data = try JSONEncoder().encode(next)
    guard let bytes = try AES.GCM.seal(data, using: key, authenticating: Data(api.utf8)).combined else { throw PilotError.invalid }
    try bytes.write(to: file, options: .atomic)
    store = next
  }
  mutating func identify(_ roster: PilotRoster) throws {
    guard roster.member(roster.me)?.key == publicKey, store.me == nil || store.me == roster.me,
          Set(roster.members.map(\.id)).count == roster.members.count else { throw PilotError.invalid }
    if store.me == nil { var next = store; next.me = roster.me; try save(next) }
  }
  func code(_ other: PilotMember) -> String {
    let pair = [publicKey, other.key].sorted().joined(separator: ".")
    let hex = fingerprint(api + "." + pair).prefix(16).uppercased()
    return stride(from: 0, to: 16, by: 4).map { String(hex.dropFirst($0).prefix(4)) }.joined(separator: " ")
  }
  func verified(_ m: PilotMember) -> Bool { store.pins[m.id] == m.key }
  mutating func trust(_ m: PilotMember) throws {
    guard store.pins[m.id] == nil, let bytes = Data(base64Encoded: m.key), bytes.count == 32,
          m.key != publicKey else { throw PilotError.invalid }
    var next = store; next.pins[m.id] = m.key; try save(next)
  }
  private func shared(_ other: PilotMember, _ context: String) throws -> SymmetricKey {
    guard verified(other), let raw = Data(base64Encoded: other.key) else { throw PilotError.unverified }
    let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
    let secret = try device.sharedSecretFromKeyAgreement(with: publicKey)
    return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("steno.v1.\(api)".utf8),
                                         sharedInfo: Data(context.utf8), outputByteCount: 32)
  }
  func documentKey(_ peer: PilotMember, _ context: String) throws -> SymmetricKey {
    guard peer.id == store.me else { return try shared(peer, context) }
    guard peer.key == publicKey else { throw PilotError.invalid }
    // Encrypt the editor's own copy with a device-only, domain-separated key.
    return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: device.rawRepresentation),
      salt: Data("steno.document.self.\(api)".utf8), info: Data(context.utf8), outputByteCount: 32)
  }

  func isRedacted(room: String, id: String) -> Bool {
    store.tombstones?[room + "." + id] != nil
  }

  mutating func stage(_ deliveries:[PendingDelivery]) throws {
    guard !deliveries.isEmpty else { return }
    var next = store
    var refs = Set((next.deliveries ?? []).map(\.ref))
    for delivery in deliveries {
      guard refs.insert(delivery.ref).inserted else { throw PilotError.invalid }
      if let id = delivery.recordID {
        guard delivery.line.sender == store.me, id > 0 else { throw PilotError.invalid }
        if next.localRecordIDs == nil { next.localRecordIDs = [:] }
        next.localRecordIDs?[delivery.ref] = id
      }
    }
    next.deliveries = (next.deliveries ?? []) + deliveries
    try save(next)
  }

  mutating func retire(_ refs:Set<String>) throws {
    guard store.deliveries?.contains(where:{ refs.contains($0.ref) }) == true else { return }
    var next = store
    for op in next.deliveries ?? [] where refs.contains(op.ref) && op.line.revision == nil {
      if next.lines[op.line.id] == nil && next.pendingLocal?.contains(op.ref) != true {
        next.localRecordIDs?[op.ref] = nil
      }
    }
    next.deliveries?.removeAll { refs.contains($0.ref) }
    try save(next)
  }

  mutating func finishLocal(_ refs:Set<String>) throws {
    guard !refs.isEmpty else { return }
    var next = store
    next.pendingLocal?.subtract(refs)
    for ref in refs where next.tombstones?[ref] != nil { next.localRecordIDs?[ref] = nil }
    try save(next)
  }

  // Commit a page and clear any superseded outbox entries in one replace.
  // Never expose a change to the UI or retire its receipt before save succeeds.
  mutating func persistDocuments(_ revisions:[VerifiedRevision]) throws {
    guard !revisions.isEmpty else { return }
    var next = store
    var committed = [String:UInt64]()
    for change in revisions {
      let phrase = change.phrase
      let ref = phrase.room + "." + phrase.id
      guard next.tombstones?[ref] == nil, (next.lines[phrase.id]?.revision ?? 0) < phrase.revision else {
        throw PilotError.invalid
      }
      if phrase.revision > 1, phrase.recorder == store.me, store.localRecordIDs?[ref] != nil {
        if next.pendingLocal == nil { next.pendingLocal = [] }
        next.pendingLocal?.insert(ref)
      }
      committed[ref] = phrase.revision
      next.lines[phrase.id] = change.line
      if change.line == nil {
        if next.tombstones == nil { next.tombstones = [:] }
        next.tombstones?[ref] = phrase.revision
      }
    }
    next.deliveries?.removeAll { (committed[$0.ref] ?? 0) > ($0.line.revision ?? 0) }
    try save(next)
  }

  mutating func send(_ line: PilotLine, to roster: PilotRoster) throws -> [String:String] {
    guard line.sender == store.me, let room = roster.joined, room.id == line.room,
          room.recorder == nil, line.revision == nil, !isRedacted(room: line.room, id: line.id),
          store.lines[line.id]?.revision == nil,
          line.readers.sorted() == room.readers.sorted(), line.readers.count >= 2 else { throw PilotError.invalid }
    let data = try JSONEncoder().encode(line)
    var boxes = [String:String]()
    for id in room.readers where id != line.sender {
      guard let m = roster.member(id) else { throw PilotError.invalid }
      let context = [line.room,line.sender,id,line.id].joined(separator: ".")
      let box = try ChaChaPoly.seal(data, using: shared(m,context), authenticating: Data(context.utf8))
      boxes[id] = box.combined.base64EncodedString()
    }
    guard boxes.values.allSatisfy({ $0.count <= 4096 }), boxes.values.map(\.count).reduce(0,+) < 23000 else { throw PilotError.invalid }
    var next = store; next.lines[line.id] = line; try save(next)
    return boxes
  }
  mutating func receive(_ packet: PilotPacket, from m: PilotMember) throws {
    guard packet.recipient == store.me, packet.sender == m.id, let data = Data(base64Encoded: packet.sealed) else { throw PilotError.invalid }
    let context = [packet.room,m.id,packet.recipient,packet.id].joined(separator: ".")
    let text = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: data), using: shared(m,context), authenticating: Data(context.utf8))
    let line = try JSONDecoder().decode(PilotLine.self, from: text)
    guard line.id == packet.id, line.sender == m.id, line.room == packet.room, line.readers.contains(packet.recipient),
          line.revision == nil, !isRedacted(room: line.room, id: line.id)
    else { throw PilotError.invalid }
    if store.lines[line.id] == nil { var next = store; next.lines[line.id] = line; try save(next) }
  }
}
#if STENO_UI_CHECK
extension PilotVault {
  static func check() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let aKey = SymmetricKey(size: .bits256), bKey = SymmetricKey(size: .bits256)
    let second = root.appendingPathComponent("b")
    var a = try PilotVault(api:"sample", file:root.appendingPathComponent("a"), key:aKey)
    var b = try PilotVault(api:"sample", file:second, key:bKey)
    let first = PilotMember(id:freshCode(),name:"A",key:a.publicKey)
    let recipient = PilotMember(id:freshCode(),name:"B",key:b.publicKey)
    let room = PilotRoom(room:freshCode(),readers:[first.id,recipient.id],joined:[first.id])
    let members = [first,recipient]
    let author = PilotRoster(version:1,me:first.id,owner:true,members:members,rooms:[room])
    try a.identify(author)
    try b.identify(PilotRoster(version:1,me:recipient.id,owner:false,members:members,rooms:[room]))
    let line = PilotLine(nonce:freshCode(),room:room.id,sender:first.id,text:"Confidential fixture",date:Date(),readers:room.readers)
    precondition((try? a.send(line,to:author)) == nil)
    precondition(a.code(recipient) == b.code(first))
    try a.trust(recipient)
    let boxes = try a.send(line,to:author)
    let packet = PilotPacket(id:line.id,room:room.id,sender:first.id,recipient:recipient.id,sealed:boxes[recipient.id]!)
    precondition((try? b.receive(packet,from:first)) == nil)
    try b.trust(first)
    let altered = PilotPacket(id:line.id,room:freshCode(),sender:first.id,recipient:recipient.id,sealed:packet.sealed)
    precondition((try? b.receive(altered,from:first)) == nil)
    try b.receive(packet,from:first)
    try b.receive(packet,from:first)
    let disk = try Data(contentsOf:second)
    precondition(disk.range(of:Data(line.text.utf8)) == nil)
    let reopened = try PilotVault(api:"sample",file:second,key:bKey)
    precondition(reopened.store.lines.count == 1 && reopened.store.lines[line.id]?.text == line.text)
    precondition((try? PilotVault(api:"sample",file:second,key:aKey)) == nil)
    let approved = DesktopLogin.callback("GET /?state=x&code=ok HTTP/1.1",state:"x")
    precondition((try? approved?.get()) == "ok")
    for query in ["state=y&code=ok","state=y&error=access_denied","state=x&code=",
                  "state=x&state=x&code=ok","state=x&code=a&code=b","state=x&code=a&error=access_denied",
                  "state=x&error=access_denied&error=other"] {
      precondition(DesktopLogin.callback("GET /?\(query) HTTP/1.1",state:"x") == nil)
    }
    print("Pilot verified two isolated stores, code comparison, altered room, duplicate delivery and sign-in state")
  }
}
#endif
