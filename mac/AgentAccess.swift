import SwiftUI

// The UI tracks expiry for display. The app-side Rust reader independently
// checks the lifetime and authorization for each request.
@MainActor final class AgentAccess: ObservableObject {
  @Published private(set) var transcript: UInt64?
  @Published private(set) var sharedRoom: String?
  func updateConnection(_ roster:PilotRoster?) {
    if let sharedRoom, roster == nil || (live && roster?.joined?.id != sharedRoom) { revoke() }
  }
  @Published private(set) var expires = Date.distantPast
  @Published private(set) var live = false
  @Published private(set) var justCopied = false
  private var expiry: Task<Void, Never>?
  private var change: Int?
  private let clipboard: NSPasteboard

  static var helperPath: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/steno-mcp").path }

  init() {
    #if STENO_UI_CHECK
    clipboard = NSPasteboard.withUniqueName()
    #else
    clipboard = .general
    #endif
  }

  func copyLink(_ source: ThreadSource) throws {
    let reply: HistoryReply
    switch source {
    case .finished(let record):
      reply = try HistoryDB.call("grant", id: record.id, text: "speech")
    case .personal(let id):
      reply = try HistoryDB.call("grant", id: id, text: "snapshot")
    case .shared(let snapshot): reply = try snapshot.grant()
    case .offline:
      guard let data = OfflineModel.read("grant") else { throw HistoryError.unavailable }
      reply = try JSONDecoder().decode(HistoryReply.self, from: data)
    }
    try publish(reply, id: source.id, live: source.live)
    if case .shared(let snapshot) = source { sharedRoom = snapshot.room } else { sharedRoom = nil }
  }

  #if STENO_UI_CHECK
  var testClipboard: String? { clipboard.string(forType: .string) }
  #endif

  private func publish(_ reply: HistoryReply, id: UInt64, live: Bool) throws {
    guard let reference = reply.reference, let seconds = reply.lifetime else {
      revoke()
      throw HistoryError.unavailable
    }
    expiry?.cancel()
    let item = NSPasteboardItem()
    item.setString(reference, forType: .string)
    item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    clipboard.prepareForNewContents(with: .currentHostOnly)
    guard clipboard.writeObjects([item]) else {
      revoke()
      throw HistoryError.unavailable
    }
    change = clipboard.changeCount
    transcript = id
    self.live = live
    justCopied = true
    expires = Date().addingTimeInterval(Double(seconds))
    expiry = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 3_000_000_000)
      guard !Task.isCancelled else { return }
      self?.justCopied = false
      try? await Task.sleep(nanoseconds: (max(3, seconds) - 3) * 1_000_000_000)
      if !Task.isCancelled { self?.revoke() }
    }
  }

  func revoke() {
    expiry?.cancel()
    expiry = nil
    st_revoke_agent()
    if change == clipboard.changeCount { clipboard.clearContents() }
    change = nil
    transcript = nil
    sharedRoom = nil
    live = false
    justCopied = false
  }
}

struct AccessIndicator: View {
  @ObservedObject var access: AgentAccess
  @ViewState private var open = false
  var body: some View {
    if access.transcript != nil {
      Button { open.toggle() } label: {
        Label(access.justCopied ? "Link copied" : "Agent access", systemImage: access.justCopied ? "checkmark" : "link").font(.callout.weight(.medium))
          .foregroundStyle(StageInk.accent).padding(.horizontal, 11).padding(.vertical, 6)
          .background(StageInk.accent.opacity(0.1), in: Capsule())
      }.buttonStyle(.plain).popover(isPresented: $open) {
        VStack(alignment: .leading, spacing: 12) {
          Text(access.live ? "Speech up to approval" : "All speech in one transcript").font(.headline)
          if access.sharedRoom != nil { Text(access.live ? "Leaving or disconnecting ends access." : "Disconnecting ends access.") }
          else if access.live { Text("Stopping ends access early.") }
          HStack { Text("Read access ends at"); Text(access.expires, style: .time) }
          Button("Revoke access", role: .destructive) { open = false; access.revoke() }
        }.padding(18)
      }
    }
  }
}

enum ThreadSource {
  case shared(SharedSnapshot)
  case finished(Record)
  case personal(UInt64)
  case offline

  var live: Bool {
    if case .shared(let snapshot) = self { return snapshot.live }
    if case .finished = self { return false }
    if case .offline = self { return false }
    return true
  }

  var id: UInt64 {
    switch self {
    case .finished(let record): record.id
    case .personal(let id): id
    case .shared: UInt64.max - 1
    case .offline: UInt64.max
    }
  }
}


// Only finalized lines already decrypted by this device enter the snapshot.
// Authorization is checked again on confirmation, even if the user navigated
// or disconnected while the consent sheet was open.
@MainActor
struct SharedSnapshot {
  let pilot: Pilot
  let room: String
  let live: Bool
  let account: String
  let api: String

  init(_ pilot:Pilot, room:String, live:Bool) throws {
    guard let roster = pilot.roster, let vault = pilot.vault,
          vault.store.me == roster.me else { throw HistoryError.unavailable }
    self.pilot = pilot
    self.room = room
    self.live = live
    account = roster.me
    api = vault.api
  }

  func payload() throws -> Data {
    guard let roster = pilot.roster, let vault = pilot.vault,
          vault.api == api, vault.store.me == account, roster.me == account else {
      throw HistoryError.unavailable
    }
    if live {
      guard roster.joined?.id == room else { throw HistoryError.unavailable }
    } else if roster.rooms.contains(where:{ $0.id == room }) { throw HistoryError.unavailable }
    let lines = vault.store.lines.values.filter { $0.room == room && $0.readers.contains(account) }
      .sorted { ($0.date,$0.id) < ($1.date,$1.id) }
    guard let origin = lines.first?.date else { throw HistoryError.unavailable }
    let rows: [[String:Any]] = try lines.map { line in
      let wall = line.date.timeIntervalSince1970 * 1000
      let offset = line.date.timeIntervalSince(origin) * 1000
      guard wall.isFinite, wall >= 0, wall < Double(Int64.max), offset.isFinite, offset >= 0,
            offset < Double(Int64.max), line.readers.contains(line.sender) else { throw HistoryError.invalid }
      return ["text":line.text, "speaker":roster.displayName(line.sender) ?? "Former member",
              "unixMS":UInt64(wall), "ms":UInt64(offset)]
    }
    return try JSONSerialization.data(withJSONObject:["live":live,"rows":rows])
  }

  func grant() throws -> HistoryReply {
    let body = String(decoding:try payload(),as:UTF8.self)
    guard let ptr = st_grant_shared(body) else { throw HistoryError.unavailable }
    defer { st_free(ptr) }
    return try JSONDecoder().decode(HistoryReply.self,from:Data(bytes:ptr,count:strlen(ptr)))
  }
}

struct SharedLinkButton: View {
  @ObservedObject var pilot: Pilot
  let roster: PilotRoster
  let room: String
  let live: Bool
  @EnvironmentObject private var access: AgentAccess
  @ViewState private var request: SharedSnapshot?
  var body: some View {
    Button {
      request = try? SharedSnapshot(pilot,room:room,live:live)
    } label: {
      Image(systemName:"link").frame(width:26,height:26).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel("Copy thread link")
      .help("Share this transcript with your agent")
      .disabled(pilot.vault?.store.lines.values.contains(where:{ $0.room == room && $0.readers.contains(roster.me) }) != true)
      .sheet(isPresented:Binding(get:{request != nil},set:{if !$0 {request = nil}})) {
        if let request {
          ThreadLinkConsent(source:.shared(request),access:access) { self.request = nil }
        }
      }
  }
}

struct ThreadLinkButton: View {
  let open: () -> Void
  var body: some View {
    Button(action: open) {
      Label("Copy thread link", systemImage: "link").fixedSize()
    }.buttonStyle(.plain).help("Share this thread with your agent")
  }
}

struct ThreadLinkConsent: View {
  let source: ThreadSource
  @ObservedObject var access: AgentAccess
  let dismiss: () -> Void
  @ViewState private var failed = false
  @ViewState private var setup = false
  @ViewState private var copied = false

  private var scope: String {
    switch source {
    case .personal: "Finalized speech so far"
    case .shared: "Saved speech from all speakers on this Mac"
    case .offline: "Nora’s received sample transcript"
    case .finished: "All speech in this thread"
    }
  }

  private var duration: String {
    switch source {
    case .personal: "15 minutes or until you stop"
    case .shared(let snapshot): snapshot.live ? "15 minutes or until you leave or disconnect" : "15 minutes or until you disconnect"
    case .offline: "15 minutes or until you close the demo"
    case .finished: "15 minutes while Steno is open"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 15) {
      Label("Copy thread link", systemImage: "link").font(.title2.weight(.semibold))
      Text("Paste the link into your connected agent with any question.")
        .fixedSize(horizontal: false, vertical: true)
      if case .finished(let record) = source {
        Text(record.text.isEmpty ? record.preview ?? record.title : record.title).font(.headline).lineLimit(2)
      }
      VStack(alignment: .leading, spacing: 9) {
        Label(scope, systemImage: "text.quote")
        if source.live { Label("Later speech stays private", systemImage: "lock") }
        Label(duration, systemImage: "clock")
      }.font(.callout.weight(.medium)).frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 12))
      Text("Anyone with this link on your Mac can read this selection. Your agent may send it to the cloud. Revoking access can’t recall copies.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if access.transcript != nil { Text("Copying replaces your previous link.").font(.callout) }
      if failed {
        Text("Couldn’t copy a link. Check for a finished phrase and try again.").foregroundStyle(.orange)
      }
      DisclosureGroup("Connect an agent", isExpanded: $setup) {
        VStack(alignment: .leading, spacing: 8) {
          Text("Add this executable to your client as a local MCP server using stdio, with no arguments.").font(.callout)
          Button(copied ? "Path copied" : "Copy MCP helper path") {
            let board = NSPasteboard.general
            board.clearContents()
            copied = board.setString(AgentAccess.helperPath, forType: .string)
          }.help(AgentAccess.helperPath)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
      }
      HStack {
        Spacer()
        Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
        Button("Allow and copy link") {
          do { try access.copyLink(source); dismiss() }
          catch { failed = true }
        }.buttonStyle(InkAction())
      }
    }.padding(24).frame(width: 425)
  }
}
