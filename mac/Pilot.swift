import SwiftUI

@MainActor final class Pilot: ObservableObject {
  @Published private(set) var roster: PilotRoster?
  @Published private(set) var vault: PilotVault?
  @Published var issue = ""
  @Published var connecting = false
  @Published var awaiting = Set<String>()
  let mic = Microphone()
  // A relay subscription to one local recorder. Workspace traffic can never
  // arm a microphone. Each audience gets a fresh, immutable delivery room.
  private var pendingHost: (room:PilotRoom,title:String,local:UInt64)?
  private var hostTimer: Task<Void,Never>?
  private var hostedTitle: String?
  private var cutoff: UInt64 = 0
  @Published private(set) var broadcasting: UInt64?

  private func clearHost() {
    hostTimer?.cancel()
    hostTimer = nil
    pendingHost = nil
    hostedTitle = nil
    broadcasting = nil
    cutoff = 0
  }

  func beginHosted(_ tags:Set<String>, title:String, local:UInt64) {
    guard let roster, roster.joined == nil, entering == nil, !tags.isEmpty,
          !mic.active, !mic.finishing, broadcasting == nil, !leaving, !tags.contains(roster.me),
          tags.allSatisfy({ id in roster.member(id).map { vault?.verified($0) == true } == true }) else {
      issue = "Check the selected readers and try again."
      return
    }
    let audience = tags.union([roster.me])
    guard !roster.rooms.contains(where:{ Set($0.readers) == audience }) else {
      issue = "A Steno for these readers is already live. Open it to read along."
      return
    }
    issue = ""
    let room = PilotRoom(room:freshCode(),readers:audience.sorted(),joined:[])
    pendingHost = (room,String(title.prefix(96)),local)
    entering = room
    wantsMic = false
    hostTimer = Task { [weak self] in
      try? await Task.sleep(for:.seconds(12))
      guard !Task.isCancelled, let self, self.pendingHost?.room.id == room.id else { return }
      self.stop()
      self.issue = "No response from the workspace. Sign in and try again."
    }
    send(["action":"start","room":room.id,"readers":room.readers])
  }

  private func confirmHost(_ next:PilotRoster) {
    guard let request = pendingHost, let actual = next.joined else { return }
    hostTimer?.cancel()
    pendingHost = nil
    entering = nil
    guard actual.id == request.room.id, actual.readers == request.room.readers,
          actual.joined == [next.me], !leaving,
          actual.readers.allSatisfy({ id in id == next.me || next.member(id).map { vault?.verified($0) == true } == true }) else {
      issue = "Readers changed. Sharing did not start."
      leave(actual)
      return
    }
    hostedTitle = request.title
    approvedRoom = actual
    // The detector retains 256 ms of leading context. Discard the whole
    // boundary phrase rather than transmit audio context from before approval.
    cutoff = st_ms() + 512
    broadcasting = request.local
  }

  func publishLocal(_ id:UInt64, text:String, onset:UInt64, source:String) {
    guard broadcasting == id, !leaving, onset > cutoff, !text.isEmpty else { return }
    publish(text,onset:onset,source:source)
  }

  func endBroadcast(_ id:UInt64) {
    if pendingHost?.local == id {
      // A late roster must not start sharing after Stop.
      stop()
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
    resetLeave()
    if !awaiting.isEmpty {
      issue = "Some phrases were saved locally without delivery confirmation."
      awaiting.removeAll()
    }
    send(["action":"leave","room":room.id])
  }

  func stop() {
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
    if !awaiting.isEmpty { issue = "Some phrases were saved locally without delivery confirmation." }
    awaiting.removeAll()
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
      guard let self, self.generation == attempt else { return }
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
        if !awaiting.isEmpty { issue = "Some phrases were saved locally without delivery confirmation." }
        awaiting.removeAll()
      }
      if vault?.api == bootstrap?.api { bootstrap = nil }
      if !pendingSenders.isEmpty { pendingSenders.formIntersection(next.members.map(\.id)) }
      roster = next
      connecting = false
      confirmHost(next)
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
      if broadcasting != nil || pendingHost != nil {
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
    wantsMic = withMic
    entering = room
    send(["action":"join","room":room.id])
  }

  func takeMicRequest(for room: PilotRoom) -> Bool {
    defer { entering = nil; wantsMic = false }
    return wantsMic && entering?.id == room.id && entering?.readers == room.readers
      && roster?.joined?.id == room.id && roster?.joined?.readers == room.readers
  }

  // Approval is scoped to this join. Mute stops capture without changing readers.
  func canUnmute(_ room: PilotRoom) -> Bool {
    guard !leaving, let approvedRoom, let current = roster?.joined else { return false }
    return approvedRoom.id == room.id && current.id == room.id
      && approvedRoom.readers == room.readers && current.readers == room.readers
  }

  func contribute(_ room: PilotRoom) {
    guard broadcasting == nil, !leaving, let roster, room.id == roster.joined?.id, room.readers == roster.joined?.readers else { return }
    guard room.readers.count >= 2, room.readers.allSatisfy({ id in
      id == roster.me || roster.member(id).map { vault?.verified($0) == true } == true
    }) else { issue = "Verify every reader before sharing your speech."; return }
    issue = ""
    approvedRoom = room
    mic.finalized = { [weak self] text, onset in
      guard self?.approvedRoom?.id == room.id else { return }
      self?.publish(text,onset:onset,source:nil)
    }
    mic.refreshInputs()
    mic.start()
  }
  private func publish(_ text:String,onset:UInt64,source:String?) {
    guard let room = approvedRoom, let roster else { return }
    let now = st_ms()
    let spokenAt = Date().addingTimeInterval(-Double(now - min(now,onset))/1000)
    let line = PilotLine(nonce:freshCode(),room:room.id,sender:roster.me,text:text,date:spokenAt,
                         readers:room.readers,source:source,title:hostedTitle)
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
