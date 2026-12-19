import SwiftUI

@MainActor final class Pilot: ObservableObject {
  @Published private(set) var roster: PilotRoster? { didSet { incomingCache = nil; sharedCache = nil } }
  // Rebuild only on relay changes, never for microphone level or hover updates.
  private var incomingCache:[IncomingSteno]?
  private var sharedCache:[IncomingSteno]?
  var sharedLibrary:[IncomingSteno] {
    guard !restoringReader else { return [] }
    if let sharedCache { return sharedCache }
    guard let roster, let vault else { return [] }
    let rows = IncomingSteno.list(roster,vault.store.lines.values,includeOwned:true,held:waitingByRoom)
    sharedCache = rows
    return rows
  }
  var incoming:[IncomingSteno] {
    guard !restoringReader else { return [] }
    if let incomingCache { return incomingCache }
    guard let roster, let vault else { return [] }
    let rows = IncomingSteno.list(roster,vault.store.lines.values,held:waitingByRoom)
    incomingCache = rows
    return rows
  }
  @Published private(set) var vault: PilotVault? {
    didSet { incomingCache = nil; sharedCache = nil; speechCache = nil }
  }
  private var speechCache:(room:String,me:String,value:SharedSpeech)?
  func speech(in room:String, roster:PilotRoster) -> SharedSpeech {
    if let cached = speechCache, cached.room == room, cached.me == roster.me { return cached.value }
    let speech = SharedSpeech(lines:Array(vault?.store.lines.values ?? [:].values),room:room,roster:roster)
    speechCache = (room,roster.me,speech)
    return speech
  }
  @Published var issue = ""
  @Published var connecting = false
  @Published var awaiting = Set<String>()
  let mic = Microphone()
  // A relay subscription to one local recorder. Workspace traffic can never
  // arm a microphone. Each audience gets a fresh, immutable delivery room.
  private var pendingHost: (room:PilotRoom,title:String,local:UInt64)?
  private var rosterTimeout: Task<Void,Never>?
  private var hostedTitle: String?
  @Published private(set) var broadcasting: UInt64?

  @Published private(set) var documentRevision: UInt64 = 0
  var didReviseLocal: ((UInt64,String?) -> Bool)?
  var didChangeDocument: ((String) -> Void)?
  var canShareLocal: ((UInt64,String) -> Bool)?
  private var subscribed = false
  private var reconciled = false
  private var closingRoom:String?
  // Only one page at a time. A second request during a pass (e.g. Stop
  // while the reader is connecting) must revisit rows already paged past.
  private struct Pull {
    let room:String?
    let after:String?
    let ticket:String?
    var command:[String:Any] {
      var result:[String:Any] = ["action":"documents"]
      if let room { result["room"] = room }
      if let after { result["after"] = after }
      if let ticket { result["request"] = ticket }
      return result
    }
  }
  private var pull:Pull?
  private var queuedPulls:[String?] = []
  private let pageTimeout = WorkspaceReply()
  @Published private(set) var syncing = false
  private var responseTime: Duration {
    #if STENO_UI_CHECK
    if socket != nil { return .milliseconds(1250) }
    #endif
    return .seconds(12)
  }

  // Reopening an older shared document should pick up missed corrections.
  // Only request a room the connected user can already see.
  func refreshShared(_ room:String) {
    guard subscribed, reconciled,
          let roster, waitingByRoom[room] != nil ||
          roster.rooms.contains(where:{ $0.id == room && $0.recorder != nil }) ||
          vault?.store.lines.values.contains(where:{ $0.room == room && $0.revision != nil }) == true else { return }
    // The current pass can already be past a phrase that changed while
    // we were away. requestDocuments coalesces repeats into one follow-up.
    if roster.rooms.contains(where:{ $0.id == room }) { refreshPresence() }
    requestDocuments(room)
  }

  private func requestDocuments(_ room:String? = nil) {
    guard subscribed else { return }
    let scope = roster?.scopedSync == 1 ? room : nil
    if pull != nil {
      if scope == nil { queuedPulls = [nil] }
      else if !queuedPulls.contains(nil) && !queuedPulls.contains(scope) { queuedPulls.append(scope) }
      return
    }
    syncing = true
    requestPage(scope, after:nil)
  }

  private func requestPage(_ room:String?, after:String?) {
    let page = Pull(room:room,after:after,ticket:roster?.scopedSync == 1 ? freshCode() : nil)
    pull = page
    pageTimeout.start(responseTime,canRetry:page.ticket != nil,
      retry:{ [weak self] in self?.send(page.command) },
      lost:{ [weak self] in self?.connectionLost() })
    send(page.command)
  }

  private func finishPage(_ next:String?) throws {
    guard let page = pull else { return }
    if let next, !next.isEmpty {
      guard page.after.map({ next > $0 }) ?? true,
            page.room.map({ next.hasPrefix($0 + "#") }) ?? true else { throw PilotError.invalid }
      requestPage(page.room,after:next)
      return
    }
    pageTimeout.cancel()
    pull = nil
    // Live rooms are omitted before subscription. If we lost the roster
    // callback, fetch it before deciding which durable work may be replayed.
    if !reconciled, roster?.subscribed == false {
      expectRoster()
      send(["action":"sync"])
    } else { reconcile() }
    if queuedPulls.isEmpty { syncing = false }
    else { requestPage(queuedPulls.removeFirst(),after:nil) }
  }

  private func reconcile() {
    guard subscribed, !reconciled, pull == nil, roster?.subscribed != false else { return }
    reconciled = true
    restoreDeliveries()
  }

  var deliverySource: (UInt64) throws -> String? = { id in
    try HistoryDB.call("deliverySource",id:id).rows?.first?.text
  }
  var pendingCount:Int { vault?.store.deliveries?.count ?? 0 }
  // A completed upload may still be draining. It owns no capture device.
  var permitsLocalStart:Bool {
    if entering != nil { return pendingHost != nil && closingHost }
    if let room = roster?.joined { return leaving && room.recorder == roster?.me }
    return true
  }
  var canShare:Bool {
    roster?.documents == 1 && !restoringReader && removing == nil && roster?.joined == nil && entering == nil && !leaving &&
      pendingCount == 0 && awaiting.isEmpty && closingRoom == nil && !connecting
  }
  // Mic permission can take long enough for a sign-out or device change.
  // Bind that approval to the exact people and keys chosen on this Mac.
  struct Audience:Equatable {
    let workspace:String
    let recorder:String
    let devices:[String:String]
  }
  func audience(_ ids:Set<String>) -> Audience? {
    guard !ids.isEmpty, canShare, let vault, let roster, !ids.contains(roster.me) else { return nil }
    var devices = [roster.me:vault.publicKey]
    for id in ids {
      guard let member = roster.member(id), vault.verified(member) else { return nil }
      devices[id] = member.key
    }
    return Audience(workspace:vault.api,recorder:roster.me,devices:devices)
  }

  var shareWait:String? {
    guard !canShare else { return nil }
    if reconnecting { return "Reconnecting to the workspace…" }
    if connecting || restoringReader { return "Connecting to the workspace…" }
    if roster == nil { return "Reconnect to share this Steno." }
    if leaving || closingRoom != nil {
      return pendingCount > 1 ? "Finishing the last share · \(pendingCount) phrases left" : "Finishing the last share…"
    }
    return deliveryStatus ?? "Sharing is unavailable."
  }
  @Published private(set) var lastShareAttempt:UInt64?
  func isOpening(_ id:UInt64) -> Bool { pendingHost?.local == id }
  var deliveryStatus:String? {
    if reconnecting { return "Reconnecting…" }
    if removing != nil { return "Updating members…" }
    if entering != nil { return "Starting share…" }
    if pendingCount > 1 { return "Sharing · \(pendingCount) phrases left" }
    if pendingCount == 1 || !awaiting.isEmpty { return "Saving changes…" }
    if leaving { return "Finishing…" }
    if syncing { return "Syncing…" }
    return nil
  }
  // Keep navigation while the socket is being re-established. Do not
  // keep the old roster or make it possible to act on it during the gap.
  var restoringReader: Bool {
    reconnecting || roster?.subscribed == false || (socket != nil && subscribed && !reconciled)
  }
  func keepReaderOpen(_ room:String) -> Bool {
    restoringReader || syncing || sharedLibrary.contains { $0.id == room }
  }

  private var waitingByRoom:[String:HeldDocument] = [:]
  func contentHeld(_ room:String) -> Bool {
    restoringReader || waitingByRoom[room] != nil || needsVerification(room) != nil
  }
  func searchableLines(in room:String? = nil) -> [PilotLine] {
    guard let roster, let lines = vault?.store.lines.values, !restoringReader else { return [] }
    let held = Set(waitingByRoom.keys).union(roster.rooms.compactMap {
      needsVerification($0.id) == nil ? nil : $0.id
    })
    return lines.filter { (room == nil || $0.room == room) && !held.contains($0.room) }
  }
  func missingContributor(_ room:String) -> Bool {
    guard let roster, let held = waitingByRoom[room] else { return false }
    return held.devices.contains { roster.member($0) == nil && vault?.store.pins[$0] == nil }
  }
  func needsVerification(_ room:String) -> PilotMember? {
    guard let roster else { return nil }
    let recorder = roster.rooms.first { $0.id == room }?.recorder
    return roster.members.first {
      $0.id != roster.me && vault?.verified($0) != true &&
        ($0.id == recorder || waitingByRoom[room]?.devices.contains($0.id) == true)
    }
  }
  private var nextActiveRefresh: ContinuousClock.Instant?
  private var pendingActiveRefresh: Task<Void,Never>?

  // A burst of app switches should refresh the last transcript the user
  // comes back to. Keep a fixed deadline so another activation can't defer
  // a lost redaction indefinitely. Never carry this task across a sign-out.
  func becameActive(viewing room:String?) {
    guard socket != nil, roster != nil, !connecting else { return }
    pendingActiveRefresh?.cancel()
    if let deadline = nextActiveRefresh, deadline > .now {
      let attempt = generation
      pendingActiveRefresh = Task { [weak self] in
        try? await Task.sleep(until:deadline,clock:.continuous)
        guard !Task.isCancelled, let self, generation == attempt else { return }
        refreshActive(room)
      }
    } else { refreshActive(room) }
  }

  private func refreshActive(_ room:String?) {
    pendingActiveRefresh = nil
    nextActiveRefresh = ContinuousClock.now.advanced(by:.seconds(2))
    refreshPresence()
    if let room { refreshShared(room) }
  }

  private func refreshPresence() {
    guard socket != nil, !connecting, !leaving, entering == nil,
          rosterTimeout?.isCancelled != false else { return }
    expectRoster()
    send(["action":"sync"])
  }

  private var pendingHistory: [(PilotLine,UInt64?)] = []
  private var closingHost = false

  // One in-flight mutation means Stop can wait for the last committed
  // projection, even when the relay processes different requests concurrently.
  private struct Mutation {
    let line: PilotLine
    let recordID: UInt64?
    let edit: String?
    let redact: Bool
    var ref: String { line.room + "." + line.id }
  }
  private var mutations: ArraySlice<Mutation> = []
  private let receiptTimeout = WorkspaceReply()
  private var sending: Mutation? { mutations.first }

  private func clearDocuments() {
    receiptTimeout.cancel()
    for op in mutations { awaiting.remove(op.ref) }
    mutations = []
  }

  private func stage(_ batch:[Mutation]) -> Bool {
    guard vault != nil else { return false }
    do {
      try vault?.stage(batch.map { PendingDelivery($0.line,recordID:$0.recordID,edit:$0.edit,redact:$0.redact) })
      return true
    } catch {
      issue = "Couldn’t save this change for delivery. Check the workspace and try again."
      return false
    }
  }

  private func retire(_ refs:Set<String>) {
    do { try vault?.retire(refs) }
    catch { issue = "Couldn’t update delivery status. Reconnect to check." }
  }

  private func append(_ ops:[Mutation]) {
    let idle = sending == nil
    for op in ops where awaiting.insert(op.ref).inserted { mutations.append(op) }
    if idle { sendNext() }
  }

  private func enqueue(_ line:PilotLine, recordID:UInt64? = nil, edit:String? = nil, redact:Bool = false) {
    let op = Mutation(line:line,recordID:recordID,edit:edit,redact:redact)
    guard !awaiting.contains(op.ref) else { issue = "Waiting for the current change."; return }
    if stage([op]) { append([op]) }
  }

  // First consume every page of committed revisions. A missing receipt can
  // mean success, and a newer correction or tombstone must always win.
  func restoreDeliveries() {
    guard reconciled, let roster, let store = vault?.store, store.me == roster.me,
          pendingHost == nil, broadcasting == nil, sending == nil else { return }
    var batch:[Mutation] = []
    var skip = Set<String>()
    for item in store.deliveries ?? [] {
      let line = item.line
      if store.tombstones?[item.ref] != nil { skip.insert(item.ref); continue }
      if let base = line.revision {
        guard let saved = store.lines[line.id], saved.room == line.room, saved.revision == base,
              saved.readers == line.readers, (saved.expires ?? 0) > UInt64(Date().timeIntervalSince1970) else {
          skip.insert(item.ref)
          issue = "A shared phrase changed or expired. Review it before editing again."
          continue
        }
        batch.append(Mutation(line:saved,recordID:nil,edit:item.edit,redact:item.redact))
        continue
      }
      if store.lines[line.id] != nil { skip.insert(item.ref); continue }
      guard roster.interrupted == line.room || roster.joined?.id == line.room else {
        guard roster.recovery == 1 else {
          issue = "Update the relay and reconnect to resume sharing. Pending phrases are saved on this Mac."
          return
        }
        skip.insert(item.ref)
        issue = "Sharing ended before delivery. Unsent speech remains on this Mac."
        continue
      }
      do {
        guard let id = item.recordID, let text = try deliverySource(id),
              fingerprint(text) == item.digest, canShareLocal?(id,text) == true else {
          skip.insert(item.ref)
          issue = "Skipped a phrase that changed or was removed before sharing."
          continue
        }
        let original = PilotLine(nonce:line.nonce,room:line.room,sender:line.sender,text:text,
                                 date:line.date,readers:line.readers,title:line.title)
        batch.append(Mutation(line:original,recordID:id,edit:nil,redact:false))
      } catch {
        issue = "Open the local library to resume delivery."
        return
      }
    }
    // A new socket can supersede the old one before its disconnect callback.
    // Close that orphaned recorder only after its durable backlog drains.
    if let room = roster.joined, room.recorder == roster.me { leaving = true }
    if !skip.isEmpty { retire(skip) }
    append(batch)
  }

  func correct(_ line:PilotLine, text:String) {
    let words = text.trimmingCharacters(in:.whitespacesAndNewlines)
    guard line.revision != nil, !words.isEmpty, words != line.text else { return }
    enqueue(line,edit:words)
  }

  func redact(_ line:PilotLine) {
    guard line.revision != nil else { return }
    enqueue(line,redact:true)
  }

  // Backfill can take minutes. Re-check the original row both when it
  // reaches the queue head and after any socket pacing delay. A stale snapshot
  // is never authority to publish an edited, purged or redacted phrase.
  private func staleSource(_ op: Mutation) -> Bool {
    guard let id = op.recordID else { return false }
    if let store = vault?.store,
       store.pendingLocal?.contains(where:{ store.localRecordIDs?[$0] == id }) == true {
      return true
    }
    return canShareLocal?(id,op.line.text) != true
  }

  private func sendNext() {
    while let op = sending {
      if staleSource(op) {
        issue = "Skipped a phrase that changed or was removed before sharing."
        awaiting.remove(op.ref)
        retire([op.ref])
        mutations.removeFirst()
        continue
      }
      do {
        guard let roster, let command = try vault?.documentCommand(op.line,roster:roster,
          edit:op.edit,redact:op.redact) else { throw PilotError.invalid }
        // Reuse the original sealed boxes, so a missed receipt cannot
        // cause a new edit. send() rechecks the local source at send time.
        receiptTimeout.start(responseTime,canRetry:roster.scopedSync == 1,
          retry:{ [weak self] in self?.send(command) },
          lost:{ [weak self] in self?.connectionLost() })
        send(command)
        return
      } catch {
        issue = op.line.revision == nil ? "A phrase couldn’t be shared. It remains on this Mac."
                                      : "The phrase changed or couldn’t be updated. Review it and try again."
        retire([op.ref])
        awaiting.remove(op.ref)
        mutations.removeFirst()
      }
    }
    mutations = []
    if leaving && awaiting.isEmpty, let room = roster?.joined { finishLeave(room) }
    if reconciled, pendingCount == 0, let id = roster?.interrupted { closeRoom(id) }
  }

  private func completeMutation() {
    guard let op = sending else { return }
    receiptTimeout.cancel()
    retire([op.ref])
    awaiting.remove(op.ref)
    mutations.removeFirst()
    sendNext()
  }

  func restoreLocalEdits() {
    guard let didReviseLocal, let pending = vault?.store.pendingLocal, !pending.isEmpty else { return }
    var completed = Set<String>()
    for ref in pending {
      guard let record = vault?.store.localRecordIDs?[ref],
            let id = ref.split(separator:".").last else { continue }
      let text = vault?.store.lines[String(id)]?.text
      guard text != nil || vault?.store.tombstones?[ref] != nil else { continue }
      if didReviseLocal(record,text) { completed.insert(ref) }
      else { issue = "The local copy needs to sync. Reconnect to retry." }
    }
    guard !completed.isEmpty else { return }
    do { try vault?.finishLocal(completed) }
    catch { issue = "The local copy needs to sync. Reconnect to retry." }
  }

  private static let storageIssue = "Couldn’t save shared changes. Check storage on this Mac and try again."
  func needsStorageRetry(_ room:String) -> Bool { waitingByRoom[room]?.saveFailed == true }

  // A shared preview is only as current as its latest committed revision.
  // Hold just the affected document while another device needs verification
  // or a local write fails. A reader can still open unrelated transcripts.
  private func hold(_ phrase:DocumentPhrase, devices:Set<String> = [], saveFailed:Bool = false) {
    let first = waitingByRoom[phrase.room] == nil
    waitingByRoom[phrase.room,default:HeldDocument(phrase)].hold(phrase,devices:devices,saveFailed:saveFailed)
    if first {
      incomingCache = nil
      sharedCache = nil
      didChangeDocument?(phrase.room)
      objectWillChange.send()
    }
    for id in devices where roster?.member(id) != nil && !pendingSenders.contains(id) {
      pendingSenders.insert(id)
    }
  }

  private func receiveDocuments(_ phrases:[DocumentPhrase]) {
    guard let roster else { return }
    var updates = [VerifiedRevision]()
    var seen = Set<String>()
    for phrase in phrases {
      do {
        guard seen.insert(phrase.id).inserted else { throw PilotError.invalid }
        if let update = try vault?.check(phrase,roster:roster) { updates.append(update) }
      } catch PilotError.unverified {
        // An offline reader may know revision 1 but have missed an edit
        // from someone who has since left. Never resurrect the old text.
        let devices = Set([phrase.recorder,phrase.editor].filter { $0 != roster.me && vault?.store.pins[$0] == nil })
        hold(phrase,devices:devices)
      } catch {
        // Invalid metadata must never create a new library item. With an
        // existing phrase, hide a possibly stale copy until a fresh read.
        if let prior = vault?.store.lines[phrase.id], prior.room == phrase.room,
           prior.order == phrase.order, prior.sender == phrase.recorder, prior.readers == phrase.readers,
           phrase.revision > (prior.revision ?? 0) {
          hold(phrase)
        }
        issue = "A shared phrase couldn’t be verified."
      }
    }
    guard !updates.isEmpty else { return }
    do { try vault?.persistDocuments(updates) }
    catch {
      for change in updates { hold(change.phrase,saveFailed:true) }
      issue = Self.storageIssue
      return
    }
    // Verifying a key is not a receipt. Hold the old revision until the
    // new encrypted page has been authenticated and saved successfully.
    for change in updates where waitingByRoom[change.phrase.room] != nil {
      let room = change.phrase.room
      waitingByRoom[room]?.applied(change.phrase)
      if waitingByRoom[room]?.isEmpty == true { waitingByRoom[room] = nil }
    }
    if issue == Self.storageIssue && !waitingByRoom.values.contains(where:{ $0.saveFailed }) { issue = "" }
    documentRevision &+= UInt64(updates.count)
    for room in Set(updates.filter { $0.phrase.revision > 1 }.map { $0.phrase.room }) {
      didChangeDocument?(room)
    }
    restoreLocalEdits()
    if let op = sending, let match = updates.first(where: {
      $0.phrase.room == op.line.room && $0.phrase.id == op.line.id
    }), match.phrase.revision > (op.line.revision ?? 0) {
      // Another reader can win the same base before our reply arrives.
      // The committed projection is enough to settle the pending operation.
      if match.phrase.editor != roster.me || match.phrase.revision != (op.line.revision ?? 0) + 1 {
        issue = "This phrase changed. Review the latest version before editing again."
      }
      completeMutation()
    }
  }

  private func clearHost() {
    pendingHistory = []
    closingHost = false
    pendingHost = nil
    hostedTitle = nil
    broadcasting = nil
  }

  // Send a finished transcript through the same verified, ordered path as
  // late sharing. Close immediately after the relay drains the saved phrases.
  func shareFinished(_ readers:Set<String>, item:Record, history:[Record]) {
    guard item.kind == "session", !history.isEmpty, history.allSatisfy({
      $0.parent == item.id && $0.kind == "phrase" && !$0.removed &&
        canShareLocal?($0.id,$0.text) == true
    }) else {
      issue = "The transcript changed or contains unavailable speech. Reopen it before sharing."
      return
    }
    beginHosted(readers,title:item.text,local:item.id,history:history)
    if pendingHost?.local == item.id { endBroadcast(item.id) }
  }

  func beginHosted(_ tags:Set<String>, title:String, local:UInt64, history:[Record] = []) {
    lastShareAttempt = local
    guard removing == nil, pendingCount == 0, awaiting.isEmpty, closingRoom == nil else {
      issue = "Wait for pending changes to sync before sharing another Steno."
      return
    }
    guard let roster, roster.joined == nil, entering == nil, !tags.isEmpty,
          !mic.active, !mic.finishing, broadcasting == nil, !leaving, !tags.contains(roster.me),
          tags.allSatisfy({ id in roster.member(id).map { vault?.verified($0) == true } == true }) else {
      issue = "Check the selected readers and try again."
      return
    }
    let audience = tags.union([roster.me])
    guard roster.documents == 1 else {
      issue = "Update the workspace to share a recording."
      return
    }
    issue = ""
    let room = PilotRoom(room:freshCode(),readers:audience.sorted(),joined:[],recorder:roster.me)
    let heading = String(title.prefix(96))
    pendingHost = (room,heading,local)
    pendingHistory = history.filter { $0.parent == local && $0.kind == "phrase" && !$0.removed }
      .sorted { ($0.unixMS,$0.id) < ($1.unixMS,$1.id) }.map { record in
        (PilotLine(nonce:freshCode(),room:room.id,sender:roster.me,text:record.text,date:record.date,
                   readers:room.readers,title:heading),record.id)
      }
    guard stage(pendingHistory.map { Mutation(line:$0.0,recordID:$0.1,edit:nil,redact:false) }) else {
      clearHost()
      return
    }
    entering = room
    wantsMic = false
    expectRoster()
    send(["action":"record","room":room.id,"readers":room.readers])
  }

  private func confirmHost(_ next:PilotRoster) {
    guard let request = pendingHost, let actual = next.joined else { return }
    rosterTimeout?.cancel()
    pendingHost = nil
    entering = nil
    guard actual.id == request.room.id, actual.readers == request.room.readers,
          actual.recorder == request.room.recorder, actual.joined == [next.me], !leaving,
          actual.readers.allSatisfy({ id in id == next.me || next.member(id).map { vault?.verified($0) == true } == true }) else {
      issue = "Readers changed. Sharing did not start."
      leave(actual)
      return
    }
    hostedTitle = request.title
    approvedRoom = actual
    broadcasting = request.local
    append(pendingHistory.map { Mutation(line:$0.0,recordID:$0.1,edit:nil,redact:false) })
    pendingHistory = []
    if closingHost { leave(actual) }
  }

  func publishLocal(_ id:UInt64, text:String, onset:UInt64, recordID:UInt64? = nil) {
    guard !leaving, !closingHost, !text.isEmpty else { return }
    guard let roster, roster.documents == 1 else { return }
    let room: PilotRoom
    let title: String?
    if let request = pendingHost, request.local == id {
      room = request.room
      title = request.title
    } else if broadcasting == id, let current = approvedRoom {
      room = current
      title = hostedTitle
    } else { return }
    guard room.recorder == roster.me else { return }
    let now = st_ms()
    let date = Date().addingTimeInterval(-Double(now - min(now,onset))/1000)
    let line = PilotLine(nonce:freshCode(),room:room.id,sender:roster.me,text:text,date:date,
                         readers:room.readers,title:title)
    if pendingHost != nil {
      if stage([Mutation(line:line,recordID:recordID,edit:nil,redact:false)]) {
        pendingHistory.append((line,recordID))
      }
    }
    else { enqueue(line,recordID:recordID) }
  }

  func endBroadcast(_ id:UInt64) {
    if pendingHost?.local == id {
      // Explicitly requested backfill must finish even on immediate Stop.
      closingHost = true
    } else if broadcasting == id, let room = roster?.joined {
      leave(room)
    }
  }

  @Published private var login: DesktopLogin?
  var signInStatus:String { login == nil ? "Connecting to workspace…" : "Continue in your browser" }
  // Hold this only for the lifetime of an authenticated connection. Never
  // persist a token, replay a one-use invite, or open a browser on retry.
  private struct Session { let endpoint:URL; let token:String }
  private var session:Session?
  private var retryDates:[ContinuousClock.Instant] = []
  @Published private(set) var reconnecting = false
  private var sessionTimer:Task<Void,Never>?
  private var expiry:UInt64?
  private var pingTimeout:Task<Void,Never>?
  private var socket: URLSessionWebSocketTask?
  private var client: URLSession?
  private var generation = UUID()
  private var receiveTask: Task<Void,Never>?
  private var queue: Task<Void,Never>?
  private var pacing = WorkspacePacing()
  // The confirmation belongs to one sign-in and one exact directory
  // revision. A lost acknowledgment may retry a read, never a removal.
  struct Removal {
    fileprivate let attempt:UUID
    fileprivate let version:UInt64
    let id:String
    let name:String
  }
  @Published private(set) var removing:Removal?
  private var removalTimeout:Task<Void,Never>?
  var canManageMembers:Bool {
    roster?.owner == true && roster?.guardedRemoval == true
  }
  func reviewRemoval(_ member:PilotMember) -> Removal? {
    guard canManageMembers, let roster, member.id != roster.me,
          roster.member(member.id)?.key == member.key, roster.member(member.id)?.name == member.name,
          removing == nil, !restoringReader, !inviting, entering == nil, !leaving else { return nil }
    return Removal(attempt:generation,version:roster.version,id:member.id,name:roster.display(member))
  }
  func removeMember(_ item:Removal) {
    guard item.attempt == generation, removing == nil else { return }
    guard let roster, let current = roster.member(item.id), reviewRemoval(current) != nil,
          roster.version == item.version else {
      issue = "The workspace changed. Check the member list and try again."
      return
    }
    removing = item
    issue = ""
    let delay = responseTime
    removalTimeout = Task { [weak self] in
      try? await Task.sleep(for:delay)
      guard !Task.isCancelled else { return }
      self?.send(["action":"sync"])
      try? await Task.sleep(for:delay)
      guard !Task.isCancelled, let self else { return }
      self.removing = nil
      self.issue = "Couldn’t confirm removal. Reconnect to check the member list."
    }
    send(["action":"revoke","id":item.id,"version":item.version])
  }
  private func finishRemoval(_ current:PilotRoster? = nil) {
    guard let removing else { return }
    if let current {
      guard current.version > removing.version else { return }
      if current.member(removing.id) != nil {
        issue = "The workspace changed. Check the member list and try again."
      }
    }
    removalTimeout?.cancel()
    removalTimeout = nil
    self.removing = nil
  }

  @Published private var pendingInvite: String?
  @Published private(set) var inviteCopied = false
  @Published private(set) var pendingSenders = Set<String>()
  var inviting: Bool { pendingInvite != nil }
  private var inviteFeedback: Task<Void,Never>?
  var reviewInvite: WorkspaceInvite?
  // Read the local setup pipe once, even if SwiftUI recreates the login page.
  private var bootstrap: (api:String,code:String)? = {
    guard CommandLine.arguments.contains("--setup-workspace"), let api = PilotConfig.current?.api,
          let value = readLine(), value.range(of:"^[0-9a-f]{64}$",options:.regularExpression) != nil else { return nil }
    return (api,value)
  }()
  func ownerCode(for api:String) -> String? { bootstrap?.api == api ? bootstrap?.code : nil }
  var canSwitch: Bool {
    !connecting && removing == nil && entering == nil && roster?.joined == nil && !leaving && !mic.active && !mic.finishing && awaiting.isEmpty && pendingInvite == nil
  }
  func disconnectForSwitch() -> Bool {
    guard canSwitch else { return false }
    stop()
    issue = ""
    return true
  }
  @Published private(set) var entering: PilotRoom?
  private var wantsMic = false
  private var approvedRoom: PilotRoom?
  #if STENO_UI_CHECK
  var transport: (([String:Any]) -> Void)?
  func useFixture(_ storage:PilotVault) {vault = storage}
  func interruptFixture() {
    precondition(socket == nil && transport != nil)
    let saved = vault
    stop()
    vault = saved
    connecting = true
    reconnecting = true
  }
  var fixtureReady:Bool { reconciled && !connecting && roster != nil }
  var fixtureInvite:((String)->Void)?
  func connectFixture(_ url:URL, _ store:PilotVault, _ token:String, _ code:String) {
    precondition(url.scheme == "ws" && url.host == "127.0.0.1")
    stop()
    issue = ""
    connecting = true
    vault = store
    openSocket(Session(endpoint:url,token:token), invite:code)
  }
  func receiveFixture(_ frame: Data) throws {try accept(frame)}
  #endif
  private var heartbeat: Task<Void,Never>?
  @Published private(set) var leaving = false
  @Published var leaveWarning = false
  private var leaveTimeout: Task<Void,Never>?

  private func resetLeave() {
    leaveTimeout?.cancel()
    leaveTimeout = nil
    leaving = false
    leaveWarning = false
  }
  func leave(_ room:PilotRoom) {
    guard !leaving, roster?.joined?.id == room.id else { return }
    leaving = true
    let attempt = generation
    mic.stop { [weak self] in
      guard let self, self.generation == attempt, self.roster?.joined?.id == room.id else { return }
      self.completeCapture(room, attempt:attempt)
    }
  }
  private func completeCapture(_ room:PilotRoom, attempt: UUID) {
      let localRecorder = broadcasting != nil
      self.approvedRoom = nil
      clearHost()
      // Gateway may dispatch independent Lambda calls in any order. Wait for
      // the server to persist the final envelopes before closing the room.
      if self.awaiting.isEmpty { self.finishLeave(room); return }
      // Document writes have their own per-request deadline. A long backfill
      // legitimately takes more than ten seconds.
      if sending != nil { return }
      self.leaveTimeout = Task { [weak self] in
        try? await Task.sleep(for:.seconds(10))
        guard !Task.isCancelled, let self, self.generation == attempt else { return }
        if localRecorder { self.finishLeave(room); return }
        self.leaving = false
        self.leaveWarning = true
      }
  }
  func finishLeave(_ room:PilotRoom) {
    guard roster?.joined?.id == room.id, !mic.active, !mic.finishing else { return }
    guard sending == nil else { return }
    if !awaiting.isEmpty {
      issue = "Some phrases were saved locally without delivery confirmation."
      awaiting.removeAll()
    }
    closeRoom(room.id)
  }

  private func closeRoom(_ id:String) {
    guard closingRoom == nil else { return }
    closingRoom = id
    leaving = true
    expectRoster()
    send(["action":"leave","room":id])
  }

  // A successful write and a delivered reply are different events. Ask for
  // the latest state before treating a missing Start or Stop as a lost link.
  private func expectRoster() {
    rosterTimeout?.cancel()
    let delay = responseTime
    rosterTimeout = Task { [weak self] in
      for retry in 0...1 {
        try? await Task.sleep(for:delay)
        guard !Task.isCancelled, let self else { return }
        if retry == 0 { self.send(["action":"sync"]) }
        else { self.connectionLost(); return }
      }
    }
  }

  func stop() {
    let interrupted = pendingCount > 0 || pendingHost != nil || broadcasting != nil
    generation = UUID()
    rosterTimeout?.cancel()
    sessionTimer?.cancel()
    finishRemoval()
    pingTimeout?.cancel()
    expiry = nil
    session = nil
    retryDates = []
    reconnecting = false
    clearHost()
    resetLeave()
    entering = nil
    wantsMic = false
    approvedRoom = nil
    mic.stop()
    login?.cancel()
    login = nil
    receiveTask?.cancel()
    receiveTask = nil
    heartbeat?.cancel()
    heartbeat = nil
    queue?.cancel()
    queue = nil
    pacing = WorkspacePacing()
    socket?.cancel(with:.goingAway,reason:nil)
    client?.invalidateAndCancel()
    socket = nil
    client = nil
    connecting = false
    roster = nil
    vault = nil
    inviteFeedback?.cancel()
    inviteFeedback = nil
    pendingInvite = nil
    inviteCopied = false
    pendingSenders.removeAll()
    waitingByRoom = [:]
    pendingActiveRefresh?.cancel()
    pendingActiveRefresh = nil
    nextActiveRefresh = nil
    reviewInvite = nil
    if interrupted || !awaiting.isEmpty { issue = "Sharing interrupted. Reconnect to check delivery. New speech stays private." }
    awaiting.removeAll()
    clearDocuments()
    subscribed = false
    reconciled = false
    pageTimeout.cancel()
    queuedPulls = []
    pull = nil
    syncing = false
    closingRoom = nil
  }
  func connect(_ config: PilotConfig, invite: String) {
    stop()
    issue = ""
    connecting = true
    let attempt = generation
    let auth = DesktopLogin()
    login = auth
    receiveTask = Task { [weak self] in
      guard let self, generation == attempt, !Task.isCancelled else { return }
      do {
        let token = try await auth.signIn(config) {
          // The browser now tells the user to return to Steno. The token
          // exchange and relay connection can still take a few seconds.
          if self.generation == attempt { self.login = nil }
        }
        guard generation == attempt else { return }
        vault = try PilotVault.open(config.api)
        openSocket(Session(endpoint:config.endpoint,token:token),invite:invite)
      } catch {
        guard generation == attempt else { return }
        stop()
        switch error {
        case is HistoryError: issue = "Unlock your login keychain, then try again."
        case PilotError.cancelled: issue = "Sign-in canceled."
        case PilotError.expired: issue = "Sign-in timed out. Try again."
        default: issue = "Google sign-in didn’t finish. Try again."
        }
      }
    }
  }

  private func openSocket(_ session:Session, invite:String = "", delay:Duration = .zero) {
    self.session = session
    let attempt = generation
    receiveTask = Task { [weak self] in
      if delay > .zero { try? await Task.sleep(for:delay) }
      guard let self, self.generation == attempt, !Task.isCancelled else { return }
      do {
        try await runSocket(session,invite:invite,attempt:attempt)
      } catch {
        guard generation == attempt else { return }
        if error is PilotError || error is DecodingError {
          stop()
          issue = "Couldn’t verify the workspace response. Reconnect to check access."
        } else if roster != nil || reconnecting {
          connectionLost()
        } else {
          stop()
          issue = invite.isEmpty ? "Check your connection and sign in with the account you used on this Mac." :
            "Couldn’t join. Check your connection or ask for a new invite."
        }
      }
    }
  }

  // Stop accepting speech immediately. Only durable, explicitly queued work
  // may resume, and only after we receive the latest committed revisions.
  private func connectionLost() {
    let now = ContinuousClock.now
    var attempts = retryDates.filter { $0.duration(to:now) < .seconds(90) }
    guard let session, let saved = vault, roster != nil || reconnecting,
          attempts.count < 3, expiry.map({ Double($0) > Date().timeIntervalSince1970 + 3 }) ?? true else {
      stop()
      issue = "Workspace disconnected. Sign in to finish syncing. New speech stays private."
      return
    }
    let wasSharing = broadcasting != nil || pendingHost != nil || (reconnecting && !issue.isEmpty)
    let until = expiry
    stop()
    attempts.append(now)
    retryDates = attempts
    vault = saved
    reconnecting = true
    connecting = true
    issue = wasSharing ? "Sharing stopped. New speech stays private." : ""
    setExpiry(until)
    #if STENO_UI_CHECK
    let delay = Duration.milliseconds(300)
    #else
    let delay = Duration.seconds(1 << (attempts.count - 1))
    #endif
    openSocket(session,delay:delay)
  }

  private func setExpiry(_ until:UInt64?) {
    guard expiry != until else { return }
    sessionTimer?.cancel()
    expiry = until
    guard let until else { return }
    let delay = max(0,Double(until) - Date().timeIntervalSince1970)
    guard delay < 60 * 60 * 24 * 7 else { return }
    sessionTimer = Task { [weak self] in
      try? await Task.sleep(for:.seconds(delay))
      guard let self, !Task.isCancelled else { return }
      self.stop()
      self.issue = "Workspace sign-in expired. Sign in to resume syncing. New speech stays private."
    }
  }

  private func runSocket(_ session:Session, invite:String, attempt:UUID) async throws {
    guard let key = vault?.publicKey else { throw PilotError.invalid }
    var request = URLRequest(url:session.endpoint)
    request.setValue("Bearer " + session.token, forHTTPHeaderField:"Authorization")
    request.setValue(key,forHTTPHeaderField:"X-Steno-Key")
    if !invite.isEmpty { request.setValue(invite,forHTTPHeaderField:"X-Steno-Invite") }
    let client = URLSession(configuration:.ephemeral,delegate:NoRedirect(),delegateQueue:nil)
    self.client = client
    let socket = client.webSocketTask(with: request)
    self.socket = socket
    socket.maximumMessageSize = 32768
    socket.resume()
    expectRoster()
    send(["action":"sync"])
    heartbeat = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 240_000_000_000)
        guard let self, self.generation == attempt, !Task.isCancelled else { return }
        if self.roster?.rooms.isEmpty == false && self.entering == nil && !self.leaving {
          // A quiet live room might have closed without its final push.
          self.refreshPresence()
          continue
        }
        self.pingTimeout = Task { [weak self] in
          try? await Task.sleep(for:.seconds(15))
          guard !Task.isCancelled, let self, self.generation == attempt else { return }
          self.connectionLost()
        }
        socket.sendPing { [weak self] error in
          Task { @MainActor in
            guard let self, self.generation == attempt else { return }
            self.pingTimeout?.cancel()
            if error != nil { self.connectionLost() }
          }
        }
      }
    }
    while !Task.isCancelled {
      let frame = try await socket.receive()
      guard generation == attempt else { return }
      switch frame {
      case .string(let s): try accept(Data(s.utf8))
      case .data(let data): try accept(data)
      @unknown default: throw PilotError.invalid
      }
    }
  }
  func send(_ command: [String:Any]) {
    #if STENO_UI_CHECK
    if let transport {transport(command);return}
    #endif
    guard let socket, let data = try? JSONSerialization.data(withJSONObject:command) else { return }
    let prior = queue
    let attempt = generation
    queue = Task { [weak self] in
      await prior?.value
      guard let self, self.generation == attempt, let action = command["action"] as? String else { return }
      if let deadline = self.pacing.deadline(for:action), deadline > .now {
        try? await Task.sleep(until:deadline,clock:.continuous)
      }
      guard !Task.isCancelled, self.generation == attempt else { return }
      if action == "documents", let ticket = command["request"] as? String, ticket != self.pull?.ticket { return }
      if action == "phrase" {
        guard let op = self.sending, op.line.room == command["room"] as? String,
              op.line.id == command["id"] as? String,
              (op.line.revision ?? 0) == command["base"] as? UInt64 else { return }
        if self.staleSource(op) {
          self.issue = "Skipped a phrase that changed or was removed before sharing."
          self.completeMutation()
          return
        }
      }
      self.pacing.sent(action)
      do { try await socket.send(.string(String(decoding:data,as:UTF8.self))) }
      catch { if self.generation == attempt { self.connectionLost() } }
    }
  }
  func invite() {
    guard roster != nil, vault != nil, !inviting, removing == nil else { return }
    inviteFeedback?.cancel()
    inviteCopied = false
    let code = freshCode()
    pendingInvite = code
    send(["action":"invite","digest":fingerprint(code)])
    inviteFeedback = Task { [weak self] in
      try? await Task.sleep(for:.seconds(15))
      guard !Task.isCancelled, self?.pendingInvite == code else { return }
      self?.pendingInvite = nil
      self?.issue = "No response from the workspace. Try copying a new invite."
    }
  }
  // Verification is part of picking a reader. Only verified devices can
  // become chips, and chips still require an explicit sharing action.
  var readerOptions:[PilotMember] {
    guard let roster, roster.documents == 1 else { return [] }
    return roster.members.filter { $0.id != roster.me }
  }
  var verifiedReaders:[PilotMember] { readerOptions.filter { isTrustedReader($0) } }
  func isTrustedReader(_ member:PilotMember) -> Bool {
    roster?.member(member.id)?.key == member.key && member.id != roster?.me && vault?.verified(member) == true
  }
  // Recheck the exact identity displayed by an open alert. A fresh
  // enrollment cannot silently take over an earlier device's verification.
  func verificationBlock(_ member:PilotMember) -> String? {
    guard let current = roster?.member(member.id), current.id != roster?.me, let vault,
          current.key == member.key, current.name == member.name, current.alias == member.alias else {
      return "This workspace entry changed. Choose the person again."
    }
    if let prior = vault.store.pins[member.id], prior != member.key {
      return "This person has a different device. Steno Pilot can only share with the Mac you verified first."
    }
    return nil
  }
  @discardableResult func verify(_ member: PilotMember) -> Bool {
    if let reason = verificationBlock(member) { issue = reason; return false }
    do {
      if vault?.verified(member) != true { try vault?.trust(member) }
      pendingSenders.remove(member.id)
      issue = ""
      send(["action":"sync"])
      let affected = Set(waitingByRoom.filter { $0.value.devices.contains(member.id) }.keys)
        .union(roster?.rooms.filter { $0.recorder == member.id }.map(\.id) ?? [])
      if roster?.scopedSync == 1 && affected.count <= 3 {
        for room in affected { requestDocuments(room) }
      } else { requestDocuments() }
      return true
    } catch {
      issue = "This device could not be verified."
      return false
    }
  }
  private func accept(_ data: Data) throws {
    guard let raw = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {throw PilotError.invalid}
    // The gateway can decline a request before invoking the relay. Its
    // untyped errors carry no Steno receipt. Never advance the queue or end
    // a recording on that basis. For an explicit throttle and a single
    // idempotent operation, use its one bounded retry. Otherwise its own
    // deadline handles recovery, including Start and Stop via a state read.
    if raw["type"] == nil, raw["message"] is String,
       raw["requestId"] is String || raw["statusCode"] as? Int == 429 {
      if raw["statusCode"] as? Int == 429 {
        if sending != nil && pull == nil { receiptTimeout.backOff() }
        if pull != nil && sending == nil { pageTimeout.backOff() }
      }
      return
    }
    let decoder = JSONDecoder()
    switch raw["type"] as? String {
    case "workspace":
      let next = try decoder.decode(PilotRoster.self,from:data)
      if let old = roster, next.version < old.version {return}
      try vault?.identify(next)
      if let room = approvedRoom, room.readers != next.joined?.readers || room.id != next.joined?.id ||
        room.recorder != next.joined?.recorder ||
        !room.readers.allSatisfy({ $0 == next.me || next.member($0).map { vault?.verified($0) == true } == true }) {
        approvedRoom = nil
        clearHost()
        mic.stop()
        issue = "Readers changed. Sharing stopped."
      }
      if pendingHost == nil, let entering, !next.rooms.contains(where:{ $0.id == entering.id && $0.readers == entering.readers }) {
        self.entering = nil
        wantsMic = false
      }
      if roster?.joined?.id != next.joined?.id {
        resetLeave()
        let legacy = awaiting.filter { !$0.contains(".") }
        if !legacy.isEmpty { issue = "Some phrases were saved locally without delivery confirmation." }
        awaiting.subtract(legacy)
      }
      if vault?.api == bootstrap?.api { bootstrap = nil }
      if !pendingSenders.isEmpty { pendingSenders.formIntersection(next.members.map(\.id)) }
      let missed = subscribed && next.missedRecording(since:roster)
      let ended = roster?.rooms.filter { old in
        old.recorder != nil && old.recorder != next.me &&
          old.readers.contains(next.me) && !next.rooms.contains(where:{ $0.id == old.id })
      } ?? []
      roster = next
      finishRemoval(next)
      if let closingRoom, next.joined?.id != closingRoom, next.interrupted != closingRoom {
        self.closingRoom = nil
        resetLeave()
      }
      if pendingHost == nil && closingRoom == nil && next.subscribed != false { rosterTimeout?.cancel() }
      setExpiry(next.sessionUntil)
      reconnecting = false
      connecting = false
      if next.documents == 1 && !subscribed {
        subscribed = true
        restoreLocalEdits()
        requestDocuments()
      }
      if next.subscribed == true { reconcile() }
      confirmHost(next)
      // Fan-out is best effort. The final room snapshot is authoritative
      // even if a push was lost while the socket appeared healthy.
      if missed { requestDocuments() }
      else { for room in ended { requestDocuments(room.id) } }
    case "documents","phrase":
      guard subscribed else { throw PilotError.invalid }
      let isPage = raw["type"] as? String == "documents"
      if isPage {
        guard let pull, pull.ticket == raw["request"] as? String else { return }
        guard raw["phrases"] is [Any] else { throw PilotError.invalid }
      }
      let items = raw["phrases"] as? [Any] ?? raw["phrase"].map { [$0] } ?? []
      var phrases = [DocumentPhrase]()
      for item in items {
        guard JSONSerialization.isValidJSONObject(item),
              let phrase = try? decoder.decode(DocumentPhrase.self,from:JSONSerialization.data(withJSONObject:item)),
              !isPage || pull?.room == nil || phrase.room == pull?.room
        else { issue = "A shared phrase was unreadable."; continue }
        phrases.append(phrase)
      }
      if let interval = raw["paceMs"] as? Int { pacing.observe(ms:interval,page:isPage) }
      if !isPage, let phrase = phrases.first, phrase.revision == 1,
         let roster, phrase.recorder != roster.me,
         !roster.rooms.contains(where:{ $0.id == phrase.room }),
         waitingByRoom[phrase.room] == nil, vault?.store.lines[phrase.id] == nil {
        // The first push can arrive ahead of (or instead of) Start.
        // Check presence before presenting it as a completed recording.
        refreshPresence()
      }
      receiveDocuments(phrases)
      if isPage { try finishPage(raw["next"] as? String) }
    case "retry":
      guard roster?.scopedSync == 1 else { return }
      if let ticket = raw["request"] as? String, ticket == pull?.ticket {
        pageTimeout.backOff()
      } else if let op = sending, raw["room"] as? String == op.line.room,
                raw["id"] as? String == op.line.id, raw["base"] as? UInt64 == (op.line.revision ?? 0) {
        receiptTimeout.backOff()
      }
    case "conflict":
      if let op = sending, raw["id"] as? String == op.line.id, raw["room"] as? String == op.line.room,
         raw["base"] == nil || raw["base"] as? UInt64 == (op.line.revision ?? 0) {
        issue = "This phrase changed or expired. Check the latest version and try again."
        completeMutation()
        requestDocuments(op.line.room)
      }
    case "accessEnded":
      let removed = raw["reason"] as? String == "removed"
      stop()
      issue = removed ? "Your access to this workspace ended. New speech stays private." :
        "This workspace session ended. Sign in to reconnect."
    case "invited":
      if let code = pendingInvite, let api = vault?.api, raw["digest"] as? String == fingerprint(code) {
        inviteFeedback?.cancel()
        pendingInvite = nil
        #if STENO_UI_CHECK
        if let fixtureInvite {
          fixtureInvite(WorkspaceInvite(api:api,code:code).link)
          return
        }
        #endif
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(WorkspaceInvite(api:api,code:code).link,forType:.string) else {
          issue = "Couldn’t copy the link. Try again."
          return
        }
        let count = board.changeCount
        DispatchQueue.main.asyncAfter(deadline:.now()+900){ if board.changeCount == count { board.clearContents() } }
        inviteCopied = true
        inviteFeedback = Task { [weak self] in
          try? await Task.sleep(for:.seconds(5))
          if !Task.isCancelled { self?.inviteCopied = false }
        }
      }
    case "sent":
      if let id = raw["id"] as? String {
        awaiting.remove(id)
        if leaveTimeout != nil && awaiting.isEmpty && leaving, let room = roster?.joined { finishLeave(room) }
      }
    case "packet","mail":
      let items = raw["packets"] as? [Any] ?? raw["packet"].map { [$0] } ?? []

      for item in items {
        let packet = try decoder.decode(PilotPacket.self, from:JSONSerialization.data(withJSONObject:item))
        guard let peer = roster?.member(packet.sender) else { continue }
        guard vault?.verified(peer) == true else {
          pendingSenders.insert(peer.id)
          continue
        }
        do {
          try vault?.receive(packet,from:peer)
          send(["action":"ack","id":packet.id])
        } catch { issue = "A phrase couldn’t be verified or saved." }
      }
      if let next = raw["next"] as? String, !next.isEmpty {
        // Read past unverified mail. A later verification starts a fresh sync.
        // Pace batches to stay below the pilot API's small per-second allowance.
        #if STENO_UI_CHECK
        send(["action":"sync","after":next])
        #else
        let attempt = generation
        Task { [weak self] in
          try? await Task.sleep(nanoseconds: 1_100_000_000)
          guard let self, self.generation == attempt else { return }
          self.send(["action":"sync","after":next])
        }
        #endif
      }
    default:
      if broadcasting != nil || pendingHost != nil || sending != nil {
        stop()
        issue = "Sharing stopped. Reconnect to the workspace."
        return
      }
      clearHost()
      entering = nil
      wantsMic = false
      mic.stop()
      pendingInvite = nil
      issue = "The relay declined a request. Reconnect to check access."
    }
  }
  func begin(with readers:Set<String>, withMic:Bool = false) {
    guard let roster, roster.joined == nil, entering == nil, !readers.isEmpty,
          !readers.contains(roster.me), readers.allSatisfy({ id in
            roster.member(id).map { vault?.verified($0) == true } == true
          }) else { return }
    let audience = readers.union([roster.me])
    if let existing = roster.rooms.first(where:{ Set($0.readers) == audience }) {
      enter(existing,withMic:withMic)
      return
    }
    let room = PilotRoom(room:freshCode(), readers:audience.sorted(), joined:[])
    entering = room
    wantsMic = withMic
    send(["action":"start","room":room.id,"readers":room.readers])
  }

  // Joining only announces presence. A matching acknowledgement can present a
  // local consent dialog once, never enable capture on the relay's authority.
  func enter(_ room: PilotRoom, withMic: Bool) {
    guard entering == nil, let roster, roster.joined == nil,
          roster.rooms.contains(where:{ $0.id == room.id && $0.readers == room.readers }) else { return }
    wantsMic = withMic && room.recorder == nil
    entering = room
    send(["action":"join","room":room.id])
  }

  func takeMicRequest(for room: PilotRoom) -> Bool {
    defer { entering = nil; wantsMic = false }
    return room.recorder == nil && roster?.joined?.recorder == nil && wantsMic && entering?.id == room.id && entering?.readers == room.readers
      && roster?.joined?.id == room.id && roster?.joined?.readers == room.readers
  }

  // Approval is scoped to this join. Mute stops capture without changing readers.
  func canUnmute(_ room: PilotRoom) -> Bool {
    guard !leaving, let approvedRoom, let current = roster?.joined, current.recorder == nil else { return false }
    return approvedRoom.id == room.id && current.id == room.id
      && approvedRoom.readers == room.readers && current.readers == room.readers
  }

  func contribute(_ room: PilotRoom) {
    guard broadcasting == nil, !leaving, let roster, roster.joined?.recorder == nil, room.id == roster.joined?.id, room.readers == roster.joined?.readers else { return }
    guard room.readers.count >= 2, room.readers.allSatisfy({ id in
      id == roster.me || roster.member(id).map { vault?.verified($0) == true } == true
    }) else { issue = "Verify every reader before sharing your speech."; return }
    issue = ""
    approvedRoom = room
    mic.finalized = { [weak self] text, onset in
      guard self?.approvedRoom?.id == room.id else { return }
      self?.publish(text,onset:onset)
    }
    mic.refreshInputs()
    mic.start()
  }
  private func publish(_ text:String,onset:UInt64) {
    guard let room = approvedRoom, let roster else { return }
    let now = st_ms()
    let spokenAt = Date().addingTimeInterval(-Double(now - min(now,onset))/1000)
    let line = PilotLine(nonce:freshCode(),room:room.id,sender:roster.me,text:text,date:spokenAt,
                         readers:room.readers,title:hostedTitle)
    do {
      guard let boxes = try vault?.send(line,to:roster) else {throw PilotError.invalid}
      awaiting.insert(line.id)
      send(["action":"send","room":room.id,"id":line.nonce,"boxes":boxes])
    } catch {
      issue = "Couldn’t save and encrypt a phrase. Sharing stopped."
      if let id = broadcasting { endBroadcast(id) } else { mic.stop() }
    }
  }
}
