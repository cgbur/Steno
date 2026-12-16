import SwiftUI

// The UI tracks expiry for display. The app-side Rust reader independently
// checks the lifetime and authorization for each request.
@MainActor final class AgentAccess: ObservableObject {
  @Published private(set) var transcript: UInt64?
  @Published private(set) var expires = Date.distantPast
  @Published private(set) var bookmarksOnly = true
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

  func copyLink(_ source: ThreadSource, bookmarks: Bool = false) throws {
    let reply: HistoryReply
    switch source {
    case .finished(let record):
      reply = try HistoryDB.call("grant", id: record.id, text: bookmarks ? "bookmarks" : "speech")
    case .personal(let id):
      reply = try HistoryDB.call("grant", id: id, text: "snapshot")
    case .offline:
      guard let data = OfflineModel.read("grant") else { throw HistoryError.unavailable }
      reply = try JSONDecoder().decode(HistoryReply.self, from: data)
    case .nearby:
      let output = NearbyBridge.run(#"{"op":"snapshot"}"#)
      reply = try JSONDecoder().decode(HistoryReply.self, from: Data(output.utf8))
      guard reply.reference != nil else { throw HistoryError.unavailable }
    }
    try publish(reply, id: source.id, bookmarks: bookmarks, live: source.live)
  }

  #if STENO_UI_CHECK
  var testClipboard: String? { clipboard.string(forType: .string) }
  #endif

  private func publish(_ reply: HistoryReply, id: UInt64, bookmarks: Bool, live: Bool) throws {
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
    bookmarksOnly = bookmarks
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
          .foregroundStyle(Color.accentColor).padding(.horizontal, 11).padding(.vertical, 6)
          .background(Color.accentColor.opacity(0.1), in: Capsule())
      }.buttonStyle(.plain).popover(isPresented: $open) {
        VStack(alignment: .leading, spacing: 12) {
          Text(access.live ? "Speech up to approval" : access.bookmarksOnly ? "Marked phrases only" : "All speech in one transcript").font(.headline)
          if access.live { Text(access.transcript == 0 ? "Leaving ends access early." : "Stopping ends access early.") }
          HStack { Text("Read access ends at"); Text(access.expires, style: .time) }
          Button("Revoke access", role: .destructive) { open = false; access.revoke() }
        }.padding(18)
      }
    }
  }
}

enum ThreadSource {
  case finished(Record)
  case personal(UInt64)
  case nearby
  case offline

  var live: Bool {
    if case .finished = self { return false }
    if case .offline = self { return false }
    return true
  }

  var id: UInt64 {
    switch self {
    case .finished(let record): record.id
    case .personal(let id): id
    case .offline: UInt64.max
    case .nearby: 0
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
  @ViewState private var bookmarks = true
  @ViewState private var failed = false
  @ViewState private var setup = false
  @ViewState private var copied = false

  private var count: Int {
    if case .finished(let record) = source { return record.markCount ?? 0 }
    return 0
  }

  private var scope: String {
    switch source {
    case .personal: "Finalized speech so far"
    case .offline: "Nora’s received sample transcript"
    case .nearby: "Finalized speech from both sides so far"
    case .finished: bookmarks && count > 0 ? "Marked phrases only" : "All speech in this thread"
    }
  }

  private var duration: String {
    switch source {
    case .personal: "15 minutes or until you stop"
    case .offline: "15 minutes or until you close the demo"
    case .nearby: "15 minutes or until either person leaves"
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
      if count > 0 {
        Picker("Allow reading", selection: $bookmarks) {
          Text("Marked phrases (\(count))").tag(true)
          Text("All speech").tag(false)
        }.pickerStyle(.segmented).labelsHidden()
      }
      VStack(alignment: .leading, spacing: 9) {
        Label(scope, systemImage: "text.quote")
        if source.live { Label("Later speech stays private", systemImage: "lock") }
        Label(duration, systemImage: "clock")
      }.font(.callout.weight(.medium)).frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(Color.accentColor.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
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
          do { try access.copyLink(source, bookmarks: bookmarks && count > 0); dismiss() }
          catch { failed = true }
        }.buttonStyle(.borderedProminent)
      }
    }.padding(24).frame(width: 425)
  }
}
