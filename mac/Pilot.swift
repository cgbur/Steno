import SwiftUI

@MainActor final class Pilot: ObservableObject {
  @Published private(set) var roster: PilotRoster? { didSet { incomingCache = nil; sharedCache = nil } }
  // Rebuild only on relay changes, never for microphone level or hover updates.
  private var incomingCache:[IncomingSteno]?
  private var sharedCache:[IncomingSteno]?
  var sharedLibrary:[IncomingSteno] {
    if let sharedCache { return sharedCache }
    guard let roster, let vault else { return [] }
    let rows = IncomingSteno.list(roster,vault.store.lines.values,includeOwned:true)
    sharedCache = rows
    return rows
  }
  var incoming:[IncomingSteno] {
    if let incomingCache { return incomingCache }
    guard let roster, let vault else { return [] }
    let rows = IncomingSteno.list(roster,vault.store.lines.values)
    incomingCache = rows
    return rows
  }
  @Published private(set) var vault: PilotVault? { didSet { incomingCache = nil; sharedCache = nil } }
  @Published var issue = ""
  @Published var connecting = false
  @Published var awaiting = Set<String>()
  let mic = Microphone()
  // A relay subscription to one local recorder. Workspace traffic can never
  // arm a microphone. Each audience gets a fresh, immutable delivery room.
  private var pendingHost: (room:PilotRoom,title:String,local:UInt64)?
  private var hostTimer: Task<Void,Never>?
  private var hostedTitle: String?
  @Published private(set) var broadcasting: UInt64?

  @Published private(set) var documentRevision: UInt64 = 0
  var didReviseLocal: ((UInt64,String?) -> Bool)?
  var didChangeDocument: ((String) -> Void)?
  var canShareLocal: ((UInt64,String) -> Bool)?
  private var subscribed = false
  private var reconciled = false
  private var closingRecovery:String?
  var deliverySource: (UInt64) throws -> String? = { id in
    try HistoryDB.call("deliverySource",id:id).rows?.first?.text
  }
  var pendingCount:Int { vault?.store.deliveries?.count ?? 0 }
  var recovering:Bool { pendingCount > 0 && broadcasting == nil && pendingHost == nil }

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
  private var receiptTimeout: Task<Void,Never>?
  private var sending: Mutation? { mutations.first }

  private func clearDocuments() {
    receiptTimeout?.cancel()
    receiptTimeout = nil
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
        receiptTimeout = Task { [weak self] in
          try? await Task.sleep(for:.seconds(15))
          guard !Task.isCancelled, let self, self.sending?.ref == op.ref else { return }
          self.stop()
          self.issue = "Delivery wasn’t confirmed. Reconnect to check the shared transcript."
        }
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
    if reconciled, pendingCount == 0, let id = roster?.interrupted, closingRecovery != id {
      closingRecovery = id
      send(["action":"leave","room":id])
    }
  }

  private func completeMutation() {
    guard let op = sending else { return }
    receiptTimeout?.cancel()
    receiptTimeout = nil
    retire([op.ref])
    awaiting.remove(op.ref)
    mutations.removeFirst()
    sendNext()
  }

  func restoreLocalEdits() {
    guard let didReviseLocal, let pending = vault?.store.pendingLocal else { return }
    for ref in pending {
      guard let record = vault?.store.localRecordIDs?[ref],
            let id = ref.split(separator:".").last else { continue }
      let text = vault?.store.lines[String(id)]?.text
      guard text != nil || vault?.store.tombstones?[ref] != nil else { continue }
      do {
        guard didReviseLocal(record,text) else { throw PilotError.invalid }
        try vault?.finishLocal(ref)
      } catch { issue = "The local copy needs to sync. Reconnect to retry." }
    }
  }

  private func receiveDocument(_ phrase: DocumentPhrase) {
    guard let roster else { return }
    do {
      if try vault?.apply(phrase,roster:roster) == true {
        documentRevision &+= 1
        if phrase.revision > 1 { didChangeDocument?(phrase.room) }
        restoreLocalEdits()
      }
      if let op = sending, op.line.room == phrase.room, op.line.id == phrase.id,
         phrase.editor == roster.me, phrase.revision == (op.line.revision ?? 0) + 1 {
        completeMutation()
      }
    } catch PilotError.unverified {
      for id in [phrase.recorder,phrase.editor] where id != roster.me {
        if let member = roster.member(id), vault?.verified(member) != true { pendingSenders.insert(id) }
      }
    } catch { issue = "A shared phrase couldn’t be verified or saved." }
  }

  private func clearHost() {
    pendingHistory = []
    closingHost = false
    hostTimer?.cancel()
    hostTimer = nil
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
    guard pendingCount == 0, closingRecovery == nil else {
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
    hostTimer = Task { [weak self] in
      try? await Task.sleep(for:.seconds(12))
      guard !Task.isCancelled, let self, self.pendingHost?.room.id == room.id else { return }
      self.stop()
      self.issue = "No response from the workspace. Sign in and try again."
    }
    send(["action":"record","room":room.id,"readers":room.readers])
  }

  private func confirmHost(_ next:PilotRoster) {
    guard let request = pendingHost, let actual = next.joined else { return }
    hostTimer?.cancel()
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

  private var login: DesktopLogin?
  private var socket: URLSessionWebSocketTask?
  private var client: URLSession?
  private var generation = UUID()
  private var receiveTask: Task<Void,Never>?
  private var queue: Task<Void,Never>?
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
    !connecting && entering == nil && roster?.joined == nil && !mic.active && !mic.finishing && awaiting.isEmpty && pendingInvite == nil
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
    resetLeave()
    if !awaiting.isEmpty {
      issue = "Some phrases were saved locally without delivery confirmation."
      awaiting.removeAll()
    }
    send(["action":"leave","room":room.id])
  }

  func stop() {
    let interrupted = pendingCount > 0 || pendingHost != nil || broadcasting != nil
    generation = UUID()
    clearHost()
    resetLeave()
    entering = nil
    wantsMic = false
    approvedRoom = nil
    mic.stop()
    login?.cancel()
    login = nil
    receiveTask?.cancel()
    heartbeat?.cancel()
    queue?.cancel()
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
    reviewInvite = nil
    if interrupted || !awaiting.isEmpty { issue = "Sharing interrupted. Reconnect to check delivery. New speech stays private." }
    awaiting.removeAll()
    clearDocuments()
    subscribed = false
    reconciled = false
    closingRecovery = nil
  }
  func connect(_ config: PilotConfig, invite: String) {
    stop()
    issue = ""
    connecting = true
    let attempt = generation
    let auth = DesktopLogin()
    login = auth
    receiveTask = Task { [weak self] in
      guard let self else { return }
      do {
        let token = try await auth.signIn(config)
        guard generation == attempt else { return }
        let store = try PilotVault.open(config.api)
        vault = store
        var request = URLRequest(url:config.endpoint)
        request.setValue("Bearer " + token, forHTTPHeaderField:"Authorization")
        request.setValue(store.publicKey,forHTTPHeaderField:"X-Steno-Key")
        if !invite.isEmpty { request.setValue(invite,forHTTPHeaderField:"X-Steno-Invite") }
        let client = URLSession(configuration:.ephemeral,delegate:NoRedirect(),delegateQueue:nil)
        self.client = client
        let socket = client.webSocketTask(with: request)
        self.socket = socket
        socket.maximumMessageSize = 32768
        socket.resume()
        send(["action":"sync"])
        heartbeat = Task {
          while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 240_000_000_000)
            guard self.generation == attempt, !Task.isCancelled else { return }
            socket.sendPing { _ in }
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
      } catch {
        guard generation == attempt else { return }
        if !connecting { issue = "Disconnected. Sign in again to collect saved phrases." }
        else if error is HistoryError { issue = "Unlock your login keychain, then try again." }
        else if socket == nil { issue = "Google sign-in didn’t finish. Try again." }
        else if invite.isEmpty { issue = "Check your connection and sign in with the account you used on this Mac." }
        else { issue = "Couldn’t join. Check your connection or ask for a new invite." }
        stop()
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
      if let action = command["action"] as? String, action == "phrase" || action == "documents" {
        try? await Task.sleep(nanoseconds:200_000_000)
      }
      guard let self, self.generation == attempt else { return }
      if command["action"] as? String == "phrase" {
        guard let op = self.sending, op.line.room == command["room"] as? String,
              op.line.id == command["id"] as? String else { return }
        if self.staleSource(op) {
          self.issue = "Skipped a phrase that changed or was removed before sharing."
          self.completeMutation()
          return
        }
      }
      do { try await socket.send(.string(String(decoding:data,as:UTF8.self))) }
      catch { if self.generation == attempt { self.issue = "Connection lost."; self.stop() } }
    }
  }
  func invite() {
    guard roster != nil, vault != nil, !inviting else { return }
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
  func verify(_ member: PilotMember) {
    do {
      guard roster?.member(member.id)?.key == member.key, vault != nil else { throw PilotError.invalid }
      if vault?.verified(member) != true { try vault?.trust(member) }
      pendingSenders.remove(member.id)
      issue = ""
      send(["action":"sync"])
      if subscribed { send(["action":"documents"]) }
    } catch { issue = "This device could not be verified." }
  }
  private func accept(_ data: Data) throws {
    guard let raw = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {throw PilotError.invalid}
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
      roster = next
      if next.interrupted == nil { closingRecovery = nil }
      connecting = false
      if next.documents == 1 && !subscribed {
        subscribed = true
        restoreLocalEdits()
        send(["action":"documents"])
      }
      confirmHost(next)
    case "documents","phrase":
      guard subscribed else { throw PilotError.invalid }
      let items = raw["phrases"] as? [Any] ?? raw["phrase"].map { [$0] } ?? []
      for item in items {
        guard JSONSerialization.isValidJSONObject(item),
              let phrase = try? decoder.decode(DocumentPhrase.self,from:JSONSerialization.data(withJSONObject:item))
        else { issue = "A shared phrase was unreadable."; continue }
        receiveDocument(phrase)
      }
      if let next = raw["next"] as? String, !next.isEmpty { send(["action":"documents","after":next]) }
      else if raw["type"] as? String == "documents" && !reconciled {
        reconciled = true
        restoreDeliveries()
      }
    case "conflict":
      if let op = sending, raw["id"] as? String == op.line.id, raw["room"] as? String == op.line.room {
        issue = "This phrase changed or expired. Check the latest version and try again."
        completeMutation()
        send(["action":"documents"])
      }
    case "invited":
      if let code = pendingInvite, let api = vault?.api, raw["digest"] as? String == fingerprint(code) {
        inviteFeedback?.cancel()
        pendingInvite = nil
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
