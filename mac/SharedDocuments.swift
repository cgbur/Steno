import CryptoKit
import Foundation

// Deleting a phrase requires a sealed marker from a trusted reader. Missing
// payloads, nulls, and a flipped deletion flag never authorize removal.
struct DocumentPhrase: Codable {
  let room, id: String
  let order, revision: UInt64
  let recorder, editor: String
  let readers: [String]
  let sealed: String
  let expires: UInt64
  var deleted: Bool? = nil

  fileprivate func context(for recipient: String) -> String {
    // IDs are fixed-width lowercase hex. Expiry is assigned by the relay
    // after sealing. Every other field affecting interpretation is bound.
    ["steno.document.v1", room, id, String(order), String(revision), recorder,
     editor, recipient, readers.joined(separator: "."), deleted == true ? "delete" : "text"].joined(separator: ".")
  }
}

private struct DocumentBody: Codable {
  let nonce, text: String
  let title: String?
}

private func documentID(_ s: String) -> Bool {
  s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

// Store just the routing metadata needed to surface an unopened share.
// The title and words are available only once each held change is verified.
struct HeldDocument {
  let recorder:String
  private(set) var date:Date
  private struct Pending {
    let revision:UInt64
    let devices:Set<String>
    let saveFailed:Bool
  }
  private var pending:[String:Pending] = [:]
  var devices:Set<String> { pending.values.reduce(into:[]) { $0.formUnion($1.devices) } }
  var saveFailed:Bool { pending.values.contains { $0.saveFailed } }
  var isEmpty:Bool { pending.isEmpty }

  init(_ phrase:DocumentPhrase) {
    recorder = phrase.recorder
    date = Date(timeIntervalSince1970:Double(phrase.order)/1000)
  }

  mutating func hold(_ phrase:DocumentPhrase, devices:Set<String>, saveFailed:Bool) {
    guard phrase.revision >= (pending[phrase.id]?.revision ?? 0) else { return }
    date = min(date,Date(timeIntervalSince1970:Double(phrase.order)/1000))
    pending[phrase.id] = Pending(revision:phrase.revision,devices:devices,saveFailed:saveFailed)
  }

  mutating func applied(_ phrase:DocumentPhrase) {
    if let needed = pending[phrase.id], phrase.revision >= needed.revision {
      pending[phrase.id] = nil
    }
  }
}

// Only the decoder below constructs these, after checking the audience,
// opening the authenticated envelope and validating the revision.
struct VerifiedRevision {
  let phrase:DocumentPhrase
  let line:PilotLine?
  fileprivate init(_ phrase:DocumentPhrase,_ line:PilotLine?) {
    self.phrase = phrase
    self.line = line
  }
}

extension PilotVault {
  private func documentMember(_ id: String, in roster: PilotRoster, originalDevice: Bool = false) throws -> PilotMember {
    // A reader can leave before another Mac syncs their last edit. Opening
    // an existing projection or sealing a redaction may use the original
    // verified device. Publishing new text still requires current membership.
    if originalDevice, id != roster.me, let key = store.pins[id] {
      return PilotMember(id:id,name:"",key:key)
    }
    guard let member = roster.member(id),
          id == roster.me ? member.key == publicKey : verified(member) else { throw PilotError.unverified }
    return member
  }

  private func validate(_ phrase: DocumentPhrase, roster: PilotRoster) throws {
    guard roster.documents == 1, store.me == roster.me, roster.member(roster.me)?.key == publicKey,
          documentID(phrase.room), documentID(phrase.id),
          phrase.readers.count >= 2, phrase.readers.allSatisfy(documentID),
          phrase.readers == Set(phrase.readers).sorted(), phrase.readers.contains(roster.me),
          phrase.readers.contains(phrase.recorder), phrase.readers.contains(phrase.editor),
          phrase.revision > 0, phrase.revision > 1 || phrase.editor == phrase.recorder,
          phrase.order > 0, phrase.order < 253_402_300_800_000 else { throw PilotError.invalid }
    if let room = roster.rooms.first(where: { $0.id == phrase.room }) {
      guard room.recorder == phrase.recorder, room.readers == phrase.readers else { throw PilotError.invalid }
    }
  }

  // Wait for the relay's committed revision, including our own encrypted copy,
  // before replacing anything on disk. Conflicts leave local text untouched.
  func documentCommand(_ line: PilotLine, roster: PilotRoster, edit: String? = nil,
                       redact: Bool = false) throws -> [String:Any] {
    let base = line.revision ?? 0
    let order: UInt64
    guard !isRedacted(room: line.room, id: line.id), documentID(line.nonce),
          !(redact && edit != nil) else { throw PilotError.invalid }
    if base == 0 {
      let ms = line.date.timeIntervalSince1970 * 1000
      guard edit == nil, !redact, line.sender == roster.me,
            roster.joined?.id == line.room || roster.interrupted == line.room,
            store.lines[line.id] == nil, ms > 0, ms < 253_402_300_800_000 else { throw PilotError.invalid }
      order = UInt64(ms.rounded())
    } else {
      guard base < UInt64.max, redact || edit != nil,
            let saved = store.lines[line.id], saved.revision == base, let recorded = saved.order,
            saved.readers == line.readers, saved.title == line.title,
            saved.room == line.room, saved.sender == line.sender else { throw PilotError.invalid }
      order = recorded
    }
    let phrase = DocumentPhrase(room: line.room, id: line.id, order: order, revision: base + 1,
      recorder: line.sender, editor: roster.me, readers: line.readers, sealed: "", expires: 0,
      deleted: redact ? true : nil)
    try validate(phrase, roster: roster)
    var boxes = [String:String]()
    let text = edit ?? line.text
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PilotError.invalid }
    let body = redact ? DocumentBody(nonce:line.nonce,text:"",title:nil)
                      : DocumentBody(nonce:line.nonce,text:text,title:line.title)
    let plain = try JSONEncoder().encode(body)
    for id in line.readers {
      let context = phrase.context(for: id)
      let key = try documentKey(documentMember(id, in: roster, originalDevice: redact), context)
      let box = try ChaChaPoly.seal(plain, using: key, authenticating: Data(context.utf8))
      let encoded = box.combined.base64EncodedString()
      guard encoded.utf8.count <= 4096 else { throw PilotError.invalid }
      boxes[id] = encoded
    }
    var command: [String:Any] = ["action":"phrase", "room":line.room, "id":line.id,
                                  "order":order, "base":base, "boxes":boxes]
    if redact { command["deleted"] = true }
    guard try JSONSerialization.data(withJSONObject: command).count <= 24576 else { throw PilotError.invalid }
    return command
  }

  // An offline reader can receive the latest revision without seeing its
  // predecessors. Once known, identity, audience and ordering are immutable.
  @discardableResult
  mutating func apply(_ phrase: DocumentPhrase, roster: PilotRoster,
                      now: UInt64 = UInt64(Date().timeIntervalSince1970)) throws -> Bool {
    guard let revision = try check(phrase,roster:roster,now:now) else { return false }
    try persistDocuments([revision])
    return true
  }

  func check(_ phrase:DocumentPhrase, roster:PilotRoster,
             now:UInt64 = UInt64(Date().timeIntervalSince1970)) throws -> VerifiedRevision? {
    try validate(phrase, roster: roster)
    guard !isRedacted(room: phrase.room, id: phrase.id) else { return nil }
    let previous = store.lines[phrase.id]
    if let previous {
      guard let version = previous.revision, previous.room == phrase.room,
            previous.sender == phrase.recorder, previous.order == phrase.order,
            previous.readers == phrase.readers, previous.expires == phrase.expires else { throw PilotError.invalid }
      guard phrase.revision > version else { return nil }
    }
    let deleted = phrase.deleted == true
    _ = try documentMember(phrase.recorder, in: roster, originalDevice:true)
    let editor = try documentMember(phrase.editor, in: roster, originalDevice:true)
    guard phrase.expires > now else { throw PilotError.expired }
    let sealed = phrase.sealed
    guard sealed.utf8.count <= 4096, let bytes = Data(base64Encoded: sealed) else { throw PilotError.invalid }
    let context = phrase.context(for: roster.me)
    let plain = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: bytes),
      using: documentKey(editor, context), authenticating: Data(context.utf8))
    let body = try JSONDecoder().decode(DocumentBody.self, from: plain)
    let line = PilotLine(nonce: body.nonce, room: phrase.room, sender: phrase.recorder, text: body.text,
      date: Date(timeIntervalSince1970: Double(phrase.order) / 1000), readers: phrase.readers,
      title: body.title, revision: phrase.revision,
      order: phrase.order, editor: phrase.editor, expires: phrase.expires)
    guard documentID(body.nonce), line.id == phrase.id else { throw PilotError.invalid }
    if deleted {
      guard phrase.revision > 1, body.text.isEmpty, body.title == nil else { throw PilotError.invalid }
      return VerifiedRevision(phrase,nil)
    }
    guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          previous == nil || line.title == previous?.title
    else { throw PilotError.invalid }
    return VerifiedRevision(phrase,line)
  }
}


// Keep one deadline per in-flight request. Either silence or a correlated
// backpressure hint can trigger one retry. A later reply cancels both.
// A stale timer must never resend a different edit or a new recording.
@MainActor final class WorkspaceReply {
  private var timer:Task<Void,Never>?
  private var expedite:(()->Void)?

  func cancel() {
    timer?.cancel()
    timer = nil
    expedite = nil
  }

  func start(_ delay:Duration, canRetry:Bool, retry:@escaping ()->Void, lost:@escaping ()->Void) {
    cancel()
    let retryOnce = { [weak self] in
      guard let self else { return }
      self.cancel()
      self.schedule(delay,lost)
      retry()
    }
    if canRetry {
      expedite = { [weak self] in self?.schedule(.milliseconds(900),retryOnce) }
      schedule(delay,retryOnce)
    } else { schedule(delay,lost) }
  }

  func backOff() {
    let deferred = expedite
    expedite = nil
    deferred?()
  }

  private func schedule(_ delay:Duration,_ fire:@escaping ()->Void) {
    timer?.cancel()
    timer = Task {
      try? await Task.sleep(for:delay)
      if !Task.isCancelled { fire() }
    }
  }
}

// Do not pad every word with a fixed sleep. Space consecutive sends using
// the previous request's start, so network and processing time count too.
struct WorkspacePacing {
  private var last:ContinuousClock.Instant?
  private var nextRead:ContinuousClock.Instant?
  private var nextWrite:ContinuousClock.Instant?
  private var lastRead:ContinuousClock.Instant?
  private var lastWrite:ContinuousClock.Instant?

  func deadline(for action:String) -> ContinuousClock.Instant? {
    guard let last else { return nil }
    let minimum = last.advanced(by:.milliseconds(200))
    if action == "documents" { return max(minimum,nextRead ?? last) }
    if action == "phrase" { return max(minimum,nextWrite ?? last) }
    return nil
  }

  mutating func sent(_ action:String, at time:ContinuousClock.Instant = .now) {
    if action == "documents" { lastRead = time }
    else if action == "phrase" { lastWrite = time }
    else { return }
    last = time
  }

  mutating func observe(ms:Int, page:Bool) {
    let wait = Duration.milliseconds(min(4000,max(200,ms)))
    if page { nextRead = lastRead?.advanced(by:wait) }
    else { nextWrite = lastWrite?.advanced(by:wait) }
  }
}
