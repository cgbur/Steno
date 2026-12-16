
@MainActor
enum SessionCheck {
  static let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
    styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
  struct Root: View {
    @ViewState var panel: Panel?
    var body: some View { SessionView(panel: $panel).background(Color(nsColor: .windowBackgroundColor)) }
  }
  static func run() {
    let app = NSApplication.shared
    app.appearance = NSAppearance(named: .aqua)
    window.titlebarAppearsTransparent = true
    window.contentView = NSHostingView(rootView: Root())
    window.center()
    window.orderBack(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { fatalError("UI test timeout") }
    app.run()
    exit(1)
  }

  static func render(_ name: String, dark: Bool = false, compact: Bool = false) async {
    NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.setContentSize(NSSize(width: compact ? 825 : 1180, height: 780))
    try! await Task.sleep(nanoseconds: 320_000_000)
    let host = window.contentView!
    host.layoutSubtreeIfNeeded()
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try! rep.representation(using: .png, properties: [:])!.write(to:
      URL(fileURLWithPath: "target/ui/" + name + ".png"))
  }
}

extension SessionView {
  func runFixtures() {
    Task { @MainActor in
      let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let key = Data(repeating: 82, count: 32)
      try! HistoryDB.open(file.path, key, true)
      book.activate()
      precondition(book.saveNote("Standalone route map"))
      mic.simulateInput()
      let id = book.active!
      let start = st_ms()
      mic.update(.speech, start)
      mic.update(.processing, start)
      draftBinding.wrappedValue = "Trail marker"
      send()
      draftBinding.wrappedValue = "Unsent solo"
      let dm = Room.list(.maya)[0]
      select(dm)
      precondition(draft.isEmpty && mic.active && book.active == id)
      draftBinding.wrappedValue = "Window seat only"
      send()
      let sent = messages.last!
      save(Correction(room: room, message: sent, parent: nil), "Window seat confirmed")
      precondition(messages.last!.entry.text == "Window seat confirmed")
      draftBinding.wrappedValue = "Unsent DM"
      mic.commit("Take the riverside trail.", start)
      await SessionCheck.render("dm")
      await SessionCheck.render("dm-dark", dark: true, compact: true)
      select(Room.list(.night)[0])
      precondition(draft.isEmpty && mic.active)
      draftBinding.wrappedValue = "Group only"
      send()
      precondition(messages.last!.entry.text == "Group only")
      await SessionCheck.render("group", dark: true)
      await SessionCheck.render("group-light", compact: true)
      panel = .search
      await SessionCheck.render("search")
      panel = nil
      select(.night)
      focusedRooms.insert(room)
      await SessionCheck.render("group-focus", dark: true)
      showTranscript()
      select(dm)
      precondition(draft == "Unsent DM" && !messages.contains { $0.entry.text == "Group only" })
      select(.solo)
      precondition(draft == "Unsent solo" && mic.active && book.active == id)
      for row in Moment.fixtures().prefix(13) where row.entry.speech {
        let onset = start + 3000 + row.entry.ms
        mic.update(.speech, onset)
        mic.commit(row.entry.text, onset)
      }
      mic.update(.speech, start + 58000)
      await SessionCheck.render("notes")
      focusedRooms.insert(room)
      await SessionCheck.render("focus", compact: true)
      showTranscript()
      mic.commit("Last sentence.", start + 58000)
      stopTranscript()
      precondition(!mic.active && book.active == nil && !book.expanded.contains(id))
      try! HistoryDB.open(file.path, key, false)
      book.activate()
      let rows = try! HistoryDB.call("search", text: "Trail").rows!
      let library: [Room: [Message]] = [.solo: rows.map(\.message)]
      for word in ["Window seat confirmed", "Group only", "Unsent DM"] {
        precondition(!rows.contains { $0.text == word })
      }
      let hit = Hit.find("marker", rooms: [.solo], library: library).first!
      let record = rows.first { $0.id == hit.message.id }!
      precondition(record.parent == id && record.kind == "note" && book.items.count == 2)
      book.reveal(record)
      await SessionCheck.render("reopened", dark: true, compact: true)
      let change = Correction(room: .solo, message: record.message, parent: id)
      save(change, "Edited waypoint")
      let edited = try! HistoryDB.call("search", text: "waypoint").rows!
      precondition(edited.contains { $0.text == "Edited waypoint" && $0.id == record.id })
      precondition(!edited.contains { $0.text == "Trail marker" })
      book.redact(record.id, parent: id)
      save(change, "No restoration")
      try! HistoryDB.open(file.path, key, false)
      let final = try! HistoryDB.call("page", id: id).rows!
      precondition(final.first { $0.id == record.id }!.removed)
      try! FileManager.default.removeItem(at: file)
      print("Mounted UI passed: pending speech → DM → group → return → stop → reopen → search → edit → redact")
      exit(0)
    }
  }
}
