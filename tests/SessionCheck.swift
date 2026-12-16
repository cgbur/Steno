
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

  static func transcript(in parent: NSView?) -> TranscriptTextView? {
    if let text = parent as? TranscriptTextView { return text }
    for child in parent?.subviews ?? [] {
      if let found = transcript(in: child) { return found }
    }
    return nil
  }

  static func shortcut() -> NSEvent {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
      context: nil, characters: "R", charactersIgnoringModifiers: "R", isARepeat: false, keyCode: 15)!
    return event
  }

  static func checkCopy(_ view: TranscriptTextView) -> String {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(view.writeSelection(to: board, types: view.writablePasteboardTypes))
    return board.string(forType: .string)!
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
      precondition(primaryAction == .startMic && actions.contains(.startMic))
      precondition(Action.startMic.matches("start session") && Action.invite.matches("start"))
      panel = .commands
      await SessionCheck.render("commands")
      perform(.startMic)
      precondition(panel == nil && mic.active)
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
      await SessionCheck.render("group-transcript", dark: true)
      precondition(primaryAction == .invite && actions.contains(.invite))
      precondition(handleCaptureKey(SessionCheck.shortcut()))
      precondition(panel == .invite && mic.active && !handleCaptureKey(SessionCheck.shortcut()))
      joinDemo(preview: true)
      precondition(messages.count == 7)
      await SessionCheck.render("practice")
      precondition(practicing && !readingPractice.contains(room))
      readingPractice.insert(room)
      await SessionCheck.render("practice-open")
      endDemo()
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
      precondition(!book.expanded.contains(id))
      await SessionCheck.render("notebook")
      precondition(SessionCheck.transcript(in: SessionCheck.window.contentView) == nil)
      await SessionCheck.render("notebook-dark", dark: true, compact: true)
      book.toggle(book.items.first { $0.id == id }!)
      await SessionCheck.render("notes")
      precondition(primaryAction == .pauseMic)
      let view = SessionCheck.transcript(in: SessionCheck.window.contentView)!
      precondition(view.string.hasSuffix("\u{00a0}…") && !view.string.contains("Trail marker"))
      let end = (view.string as NSString).range(of: "climb to the ridge.").location
      view.setSelectedRange(NSRange(location: 5, length: end - 5))
      let copied = SessionCheck.checkCopy(view)
      precondition(copied.contains("\n") && copied.contains("past the old mill"))
      await SessionCheck.render("selection")
      mic.commit("Last sentence.", start + 58000)
      try! await Task.sleep(nanoseconds: 220_000_000)
      precondition(view.string.hasSuffix("Last sentence.") && SessionCheck.checkCopy(view) == copied)
      view.setSelectedRange(NSRange(location: 0, length: 0))
      await SessionCheck.render("compact", compact: true)
      precondition(handleCaptureKey(SessionCheck.shortcut()))
      precondition(!mic.active && book.active == id && primaryAction == .resumeMic)
      precondition(handleCaptureKey(SessionCheck.shortcut()))
      precondition(mic.active && book.active == id)
      let whole = TranscriptCopy.text(try! HistoryDB.transcript(id))
      precondition(whole.contains("Trail marker") && whole.contains("Last sentence.") && !whole.contains("Window seat"))
      print("Native multi-paragraph selection, selection during append, full copy and capture commands passed")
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
      let sanitized = TranscriptCopy.text(try! HistoryDB.transcript(id))
      precondition(!sanitized.contains("Trail marker") && !sanitized.contains("Edited waypoint"))
      precondition(handleCaptureKey(SessionCheck.shortcut()))
      let long = book.active!
      for (n, row) in Moment.fixtures().enumerated() {
        book.append("Line " + String(n + 1) + ". " + row.entry.text, ms: st_ms() + row.entry.ms)
      }
      book.toggle(book.items.first { $0.id == long }!)
      await SessionCheck.render("live-bottom")
      let first = book.children[long]!.reversed().dropFirst(20).first!
      book.reveal(first)
      await SessionCheck.render("live-scroll")
      precondition(SessionCheck.transcript(in: SessionCheck.window.contentView) != nil)
      stopTranscript()
      try! FileManager.default.removeItem(at: file)
      print("Mounted UI passed: pending speech → DM → group → return → stop → reopen → search → edit → redact")
      exit(0)
    }
  }
}
