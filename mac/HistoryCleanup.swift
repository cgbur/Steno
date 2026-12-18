import SwiftUI

// The policy belongs to this Mac's local library. The shared vault and
// relay have their own lifetimes and never receive or apply this setting.
enum PersonalRetention: Int, CaseIterable {
  case forever = 0, month = 30, quarter = 90, year = 365
  static let key = "personalStenoRetentionDays"
  var label: String { self == .forever ? "Forever" : "\(rawValue) days" }

  static func current(in defaults: UserDefaults = .standard) -> Self {
    guard let value = defaults.object(forKey:key) as? Int else { return .forever }
    return Self(rawValue:value) ?? .forever
  }

  func boundary(now: Date, calendar: Calendar) -> Date? {
    guard self != .forever,
          let day = calendar.date(byAdding:.day, value:-rawValue, to:now) else { return nil }
    return calendar.startOfDay(for:day)
  }

  func preview(in book: Notebook, now: Date, calendar: Calendar) throws -> CleanupPreview? {
    guard self != .forever else { return nil }
    guard let date = boundary(now:now,calendar:calendar) else { throw HistoryError.invalid }
    return try CleanupPreview(book:book, before:date)
  }

  func enable(_ preview: CleanupPreview?, in book: Notebook, now: Date, calendar: Calendar,
              defaults: UserDefaults = .standard) throws {
    if self == .forever {
      defaults.removeObject(forKey:Self.key)
      return
    }
    guard let preview, let boundary = boundary(now:now,calendar:calendar),
          preview.before == boundary else { throw HistoryError.invalid }
    try preview.apply(to:book)
    defaults.set(rawValue,forKey:Self.key)
  }

  static func run(in book: Notebook, now: Date, calendar: Calendar,
                  defaults: UserDefaults = .standard) throws {
    let policy = current(in:defaults)
    try policy.preview(in:book,now:now,calendar:calendar)?.apply(to:book)
  }
}

// The database checks the exact list of IDs again in the deletion transaction.
// Never reinterpret an old preview against a different date or selection.
struct CleanupPreview {
  let before: Date?
  let ids: [UInt64]
  private let cutoff: UInt64

  init(book: Notebook, before: Date?) throws {
    self.before = before
    cutoff = before.map { UInt64(max(1,$0.timeIntervalSince1970 * 1000)) } ?? UInt64(Int64.max)
    guard book.ready, book.active == nil,
          let found = try HistoryDB.call("previewCleanup",before:cutoff).threads else { throw HistoryError.invalid }
    ids = found
  }

  func apply(to book: Notebook) throws {
    guard book.ready, book.active == nil else { throw HistoryError.invalid }
    if ids.isEmpty {
      guard try CleanupPreview(book:book,before:before).ids.isEmpty else { throw HistoryError.invalid }
    } else {
      try book.removePreview(ids,before:cutoff)
    }
  }
}

struct HistoryRetention: ViewModifier {
  @ObservedObject var book: Notebook
  let blocked: Bool
  @ViewState private var lastCheck: Date?
  @ViewState private var failed = false

  private var available: Bool { book.ready && book.active == nil && !blocked }

  private func check() {
    #if !STENO_UI_CHECK
    guard available, !failed else { return }
    let calendar = Calendar.autoupdatingCurrent
    let now = Date()
    let today = calendar.startOfDay(for:now)
    guard today != lastCheck else { return }
    do {
      try PersonalRetention.run(in:book,now:now,calendar:calendar)
      lastCheck = today
    } catch { failed = true }
    #endif
  }

  func body(content: Content) -> some View {
    content
      .onChange(of:available,initial:true) { check() }
      .onReceive(NotificationCenter.default.publisher(for:.NSCalendarDayChanged)) { _ in check() }
      .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in check() }
      .alert("Couldn’t complete automatic cleanup",isPresented:$failed) {
        Button("OK") {}
      } message: {
        Text("Review your local Stenos in Settings. Cleanup will retry when the library is available.")
      }
  }
}

struct HistoryCleanup: View {
  private enum Mode { case before, all, automatic }
  @ObservedObject var book: Notebook
  @Environment(\.dismiss) private var dismiss
  @Environment(\.calendar) private var calendar
  @ViewState private var date = Date()
  @ViewState private var mode = Mode.automatic
  @ViewState private var keep = PersonalRetention.current()
  @ViewState private var preview: CleanupPreview?
  @ViewState private var error = ""
  @ViewState private var confirm = false

  private var automatic: Bool { mode == .automatic }
  private var turningOff: Bool { automatic && keep == .forever }
  private var count: Int { preview?.ids.count ?? 0 }
  private var affected: String { "\(count) \(count == 1 ? "Steno" : "Stenos")" }
  private var action: String {
    if !automatic { return "Delete…" }
    if turningOff { return "Turn Off" }
    return "Save…"
  }
  private var canApply: Bool {
    guard book.ready, book.active == nil else { return false }
    if automatic { return keep != PersonalRetention.current() && (turningOff || preview != nil) }
    return count > 0
  }

  private func refresh() {
    error = ""
    do {
      switch mode {
      case .before: preview = try CleanupPreview(book:book,before:calendar.startOfDay(for:date))
      case .all: preview = try CleanupPreview(book:book,before:nil)
      case .automatic: preview = try keep.preview(in:book,now:Date(),calendar:calendar)
      }
    } catch { preview = nil; self.error = "Couldn’t load the preview." }
  }

  private func apply() {
    do {
      if automatic {
        try keep.enable(preview,in:book,now:Date(),calendar:calendar)
      } else {
        guard let preview else { throw HistoryError.invalid }
        try preview.apply(to:book)
      }
      dismiss()
    } catch {
      refresh()
      self.error = "Couldn’t apply that preview. Check the selection and try again."
    }
  }

  var body: some View {
    VStack(alignment:.leading,spacing:18) {
      Text("Manage history").font(.system(size:26,weight:.medium,design:.serif))
      Picker("Cleanup",selection:$mode) {
        Text("Automatic").tag(Mode.automatic)
        Text("Before date").tag(Mode.before)
        Text("All completed").tag(Mode.all)
      }.pickerStyle(.segmented).labelsHidden()
      if automatic {
        Picker("Keep on this Mac",selection:$keep) {
          ForEach(PersonalRetention.allCases,id:\.self) { option in
            Text(option.label).tag(option)
          }
        }
      } else if mode == .before {
        DatePicker("Started before",selection:$date,in:...Date(),displayedComponents:.date)
      }
      VStack(alignment:.leading,spacing:6) {
        if !error.isEmpty { Text(error).foregroundStyle(.red) }
        if turningOff {
          Text(PersonalRetention.current() == .forever ? "Automatic deletion is off." : "Keep all future Stenos on this Mac.")
        } else if let preview {
          Text("\(affected) to delete now").font(.headline)
          if automatic, let before = preview.before {
            Text("Started before \(before.formatted(date:.long,time:.omitted)). Checked daily while Steno is open.")
          }
        }
        Text("Only completed Stenos on this Mac are deleted. Active recordings and shared copies are kept.")
          .foregroundStyle(.secondary)
      }.fixedSize(horizontal:false,vertical:true)
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        if !automatic || keep != PersonalRetention.current() {
          Button(action,role:automatic ? nil : .destructive) {
            if turningOff { apply() } else { confirm = true }
          }.disabled(!canApply)
        }
      }
    }.padding(24).frame(width:440)
      .onChange(of:mode,initial:true) { refresh() }
      .onChange(of:date) { refresh() }
      .onChange(of:keep) { refresh() }
      .alert(automatic ? "Enable automatic deletion?" : "Permanently delete \(affected)?",isPresented:$confirm) {
        Button("Cancel",role:.cancel) {}
        Button(automatic ? "Enable" : "Delete",role:.destructive) { apply() }
      } message: {
        Text(automatic ?
          "Delete \(affected) now. Steno will automatically delete completed local Stenos more than \(keep.label) after their start date. You can’t undo deletion." :
          "This removes the selected local copies permanently. You can’t undo deletion.")
      }
  }
}
