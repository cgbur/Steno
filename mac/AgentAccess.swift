import SwiftUI

// The UI tracks expiry for display. The app-side Rust reader independently
// checks the lifetime and authorization for each request.
@MainActor final class AgentAccess: ObservableObject {
  @Published private(set) var transcript: UInt64?
  @Published private(set) var expires = Date.distantPast
  @Published private(set) var bookmarksOnly = true
  private var expiry: Task<Void, Never>?
  private var change: Int?
  private let clipboard: NSPasteboard

  init() {
    #if STENO_UI_CHECK
    clipboard = NSPasteboard.withUniqueName()
    #else
    clipboard = .general
    #endif
  }

  func share(_ record: Record, bookmarks: Bool) throws {
    let reply = try HistoryDB.call("grant", id: record.id, text: bookmarks ? "bookmarks" : "speech")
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
    transcript = record.id
    bookmarksOnly = bookmarks
    expires = Date().addingTimeInterval(Double(seconds))
    expiry = Task { [weak self] in
      try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
      if !Task.isCancelled { self?.revoke() }
    }
  }

  func revoke() {
    expiry?.cancel()
    expiry = nil
    _ = try? HistoryDB.call("revoke")
    if change == clipboard.changeCount { clipboard.clearContents() }
    change = nil
    transcript = nil
  }
}

struct AgentConsent: View {
  let record: Record
  @ObservedObject var access: AgentAccess
  let dismiss: () -> Void
  @ViewState private var bookmarks = true
  @ViewState private var failed = false

  var body: some View {
    let count = record.markCount ?? 0
    let limited = count > 0 && bookmarks
    VStack(alignment: .leading, spacing: 16) {
      Label("Copy agent reference", systemImage: "link").font(.title2.weight(.semibold))
      Text(record.text.isEmpty ? record.preview ?? record.title : record.title)
        .font(.headline).lineLimit(2)
      if count > 0 {
        Picker("Allow reading", selection: $bookmarks) {
          Text("Marked phrases (\(count))").tag(true)
          Text("All speech").tag(false)
        }.pickerStyle(.segmented).labelsHidden()
      }
      Text(limited ? "Only these bookmarked phrases can be read." : "All spoken phrases in this transcript can be read.")
        .fontWeight(.medium)
      Text("Anyone with the reference on this Mac can read and search this selection for 15 minutes while Steno is open. Your agent may send text to a cloud service. Revoking access can’t recall copies.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if access.transcript != nil {
        Text("Copying replaces the current reference.").foregroundStyle(.secondary)
      }
      if failed {
        Text("Couldn’t share. Check that the transcript has finished and contains speech.").foregroundStyle(.orange)
      }
      HStack {
        Spacer()
        Button("Cancel", action: dismiss)
        Button("Allow and copy") {
          do { try access.share(record, bookmarks: limited); dismiss() }
          catch { failed = true }
        }.buttonStyle(.borderedProminent)
      }
    }.padding(24).frame(width: 435)
  }
}

struct AccessIndicator: View {
  @ObservedObject var access: AgentAccess
  @ViewState private var open = false
  var body: some View {
    if access.transcript != nil {
      Button { open.toggle() } label: {
        Label("Agent access", systemImage: "link").font(.callout.weight(.medium))
          .foregroundStyle(Color.accentColor).padding(.horizontal, 11).padding(.vertical, 6)
          .background(Color.accentColor.opacity(0.1), in: Capsule())
      }.buttonStyle(.plain).popover(isPresented: $open) {
        VStack(alignment: .leading, spacing: 12) {
          Text(access.bookmarksOnly ? "Marked phrases only" : "All speech in one transcript").font(.headline)
          HStack { Text("Read access ends at"); Text(access.expires, style: .time) }
          Button("Revoke access", role: .destructive) { open = false; access.revoke() }
        }.padding(18)
      }
    }
  }
}
