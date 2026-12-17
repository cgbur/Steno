import SwiftUI

@MainActor final class Pilot: ObservableObject {
  @Published private(set) var roster: PilotRoster?
  @Published private(set) var vault: PilotVault?
  @Published var issue = ""
  @Published var connecting = false
  @Published var awaiting = Set<String>()
  let mic = Microphone()
  private var login: DesktopLogin?
  private var socket: URLSessionWebSocketTask?
  private var client: URLSession?
  private var generation = UUID()
  private var receiveTask: Task<Void,Never>?
  private var queue: Task<Void,Never>?
  private var pendingInvite: String?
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
  func stop() {
    generation = UUID()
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
    pendingInvite = nil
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
        issue = connecting ? "Couldn’t sign in. Check the workspace invitation and try again." : "Disconnected. Sign in again to collect saved phrases."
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
    guard roster?.owner == true else { return }
    pendingInvite = freshCode()
    send(["action":"invite","digest":fingerprint(pendingInvite!)])
  }
  func verify(_ member: PilotMember) {
    do {
      guard roster?.member(member.id)?.key == member.key else { throw PilotError.invalid }
      try vault?.trust(member)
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
        mic.stop()
        issue = "Readers changed. Microphone stopped."
      }
      if let entering, !next.rooms.contains(where:{ $0.id == entering.id && $0.readers == entering.readers }) {
        self.entering = nil
        wantsMic = false
      }
      if vault?.api == bootstrap?.api { bootstrap = nil }
      roster = next
      connecting = false
    case "invited":
      if let code = pendingInvite, let api = vault?.api, raw["digest"] as? String == fingerprint(code) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(WorkspaceInvite(api:api,code:code).link,forType:.string)
        let count = board.changeCount
        DispatchQueue.main.asyncAfter(deadline:.now()+900){ if board.changeCount == count { board.clearContents() } }
        pendingInvite = nil
        issue = "One-time invite copied. Share it privately within 15 minutes."
      }
    case "sent":
      if let id = raw["id"] as? String {awaiting.remove(id)}
    case "packet","mail":
      let items = raw["packets"] as? [Any] ?? raw["packet"].map { [$0] } ?? []

      for item in items {
        let packet = try decoder.decode(PilotPacket.self, from:JSONSerialization.data(withJSONObject:item))
        guard let peer = roster?.member(packet.sender), vault?.verified(peer) == true else {
          issue = "Verify the sender to receive pending phrases."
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

  func contribute(_ room: PilotRoom) {
    guard let roster, room.id == roster.joined?.id, room.readers == roster.joined?.readers else { return }
    guard room.readers.count >= 2, room.readers.allSatisfy({ id in
      id == roster.me || roster.member(id).map { vault?.verified($0) == true } == true
    }) else { issue = "Verify every reader before sharing your speech."; return }
    issue = ""
    approvedRoom = room
    mic.finalized = { [weak self] text,_ in self?.publish(text) }
    mic.refreshInputs()
    mic.start()
  }
  private func publish(_ text: String) {
    guard let room = approvedRoom, let roster else { return }
    let line = PilotLine(nonce:freshCode(),room:room.id,sender:roster.me,text:text,date:Date(),readers:room.readers)
    do {
      guard let boxes = try vault?.send(line,to:roster) else {throw PilotError.invalid}
      awaiting.insert(line.id)
      send(["action":"send","room":room.id,"id":line.nonce,"boxes":boxes])
    } catch { issue = "Couldn’t save and encrypt a phrase."; mic.stop() }
  }
}
