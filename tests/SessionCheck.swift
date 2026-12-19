
@MainActor
enum SessionCheck {
  static let audioSuite = "steno.audio.test." + UUID().uuidString
  static let audioDefaults = UserDefaults(suiteName:audioSuite)!
  static var searchQuery = ""
  static var person: String?
  static var foundTitles: [String] = []
  static var visibleHits: [Hit.Key] = []
  static var contentScope: ContentScope?
  static let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
    styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
  struct Root: View {
    @ViewState var panel: Panel?
    var body: some View { SessionView(panel: $panel).background(Color(nsColor: .windowBackgroundColor)) }
  }
  // Exercise real macOS assertions with simulated capture, without opening a device.
  static func heldAssertions() -> Int {
    let task = Process()
    task.executableURL = URL(fileURLWithPath:"/usr/bin/pmset")
    task.arguments = ["-g","assertions"]
    let output = Pipe()
    task.standardOutput = output
    try! task.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    precondition(task.terminationStatus == 0)
    let ours = "pid \(ProcessInfo.processInfo.processIdentifier)("
    return String(decoding:data,as:UTF8.self).split(separator:"\n").filter {
      $0.contains(ours) && $0.contains("PreventUserIdleSystemSleep") && $0.contains("Steno is transcribing audio")
    }.count
  }

  static func checkPower() {
    let first = Microphone()
    let second = Microphone()
    precondition(heldAssertions() == 0)
    first.start()
    first.start()
    precondition(heldAssertions() == 1)
    second.start()
    precondition(heldAssertions() == 2)
    first.stop("Simulated input loss")
    precondition(heldAssertions() == 1)
    second.stop()
    second.stop()
    precondition(heldAssertions() == 0)
    print("macOS idle sleep assertions passed start, overlapping inputs, failure and stop")
  }

  static func run() {
    #if STENO_AMI
    if ProcessInfo.processInfo.environment["STENO_AMI"] == "1" {
      NSApplication.shared.appearance = NSAppearance(named:.aqua)
      window.titlebarAppearsTransparent = true
      Task { @MainActor in
        do { try await MeetingCheck.run(); exit(0) }
        catch { print(error); exit(1) }
      }
      NSApplication.shared.run()
      exit(1)
    }
    #endif
    if CommandLine.arguments.contains("--rehearse") {
      try! PilotCheck().rehearse()
      exit(0)
    }
    if CommandLine.arguments.contains("--sync-bench") {
      try! DocumentCheck.measureSync()
      exit(0)
    }
    if CommandLine.arguments.contains("--wire-check") {
      Task { @MainActor in
        do { try await WireCheck().run(); exit(0) }
        catch { print("Wire check failed: \(error)"); exit(1) }
      }
      NSApplication.shared.run()
      exit(1)
    }
    if CommandLine.arguments.contains("--delivery-check") {
      try! PilotCheck().oneRecorder()
      exit(0)
    }
    checkPower()
    try! WorkspaceDirectory.check()
    try! PilotVault.check()
    try! DocumentCheck.run()
    try! RetentionCheck.run()
    try! PilotCheck().run()
    try! PilotCheck().oneRecorder()
    precondition(StenoHeadline.split("Brief @ma").query == "ma")
    precondition(StenoHeadline.split("Brief @ma").title == "Brief")
    precondition(StenoHeadline.split("a@b.example").query == nil)
    st_reset()
    let app = NSApplication.shared
    app.appearance = NSAppearance(named: .aqua)
    window.titlebarAppearsTransparent = true
    #if STENO_STUDIES
    if CommandLine.arguments.contains("--studies") {
      Task { @MainActor in
        await StudyCheck.run()
        exit(0)
      }
      app.run()
      exit(1)
    }
    #endif
    if CommandLine.arguments.contains("--outlines") {
      let rows = OutlineStudy.sample
      window.contentView = NSHostingView(rootView:OutlineStudy(rows:rows))
      window.orderBack(nil)
      Task { @MainActor in
        await render("outlines",compact:true)
        await render("outlines-dark",dark:true,compact:true)
        let sample = Array(rows.prefix(26))
        let line = sample[23]
        let strip = PassageStrip(rows:sample,preview:.constant(line.id),read:{ _ in },
                                 vertical:true,excerptWidth:280,columnWidth:216)
        window.contentView = NSHostingView(rootView:strip.frame(maxWidth:.infinity,maxHeight:.infinity)
          .padding(.vertical,80).background(Color(nsColor:.windowBackgroundColor)))
        await render("outline-detail")
        await render("outline-detail-dark",dark:true)
        exit(0)
      }
      app.run()
      exit(1)
    }
    window.contentView = NSHostingView(rootView: Root())
    window.center()
    window.orderBack(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 120) { fatalError("UI test timeout") }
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

  static func footprint() -> Int {
    var stats = task_vm_info_data_t()
    let count = MemoryLayout.size(ofValue:stats) / MemoryLayout<integer_t>.size
    var size = mach_msg_type_number_t(count)
    let result = withUnsafeMutablePointer(to:&stats) { p in
      p.withMemoryRebound(to:integer_t.self,capacity:count) {
        task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&size)
      }
    }
    precondition(result == KERN_SUCCESS)
    return Int(stats.phys_footprint)
  }

  static func checkActions() {
    var hit = 0
    weak var released: ActionMenu?
    autoreleasepool {
      let menu = ActionMenu()
      released = menu
      menu.autoenablesItems = false
      menu.info("Phrase")
      menu.option("First",checked:true) { hit = 1 }
      menu.addItem(.separator())
      menu.option("Second",destructive:true) { hit = 2 }
      menu.option("Unavailable",enabled:false) { hit = 3 }
      precondition(!menu.items[0].isEnabled && menu.items[1].state == .on && !menu.items[4].isEnabled)
      menu.performActionForItem(at:1)
      precondition(hit == 1)
      menu.performActionForItem(at:3)
      precondition(hit == 2)
    }
    precondition(released == nil)
  }

  static func shortcut(_ symbol: String = "R") -> NSEvent {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: symbol == "n" ? [.command] : [.command, .shift],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
      context: nil, characters: symbol, charactersIgnoringModifiers: symbol, isARepeat: false, keyCode: 15)!
    return event
  }

  static func checkCopy(_ view: TranscriptTextView) -> String {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(view.writeSelection(to: board, types: view.writablePasteboardTypes))
    return board.string(forType: .string)!
  }

  static func render(_ name: String, dark: Bool = false, compact: Bool = false, short: Bool = false) async {
    NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.setContentSize(NSSize(width: short ? 740 : compact ? 825 : 1180, height: short ? 573 : 780))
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
  @MainActor func checkAudioShortcuts() async {
    let defaults = SessionCheck.audioDefaults
    defer {
      defaults.removePersistentDomain(forName:SessionCheck.audioSuite)
      sources = []
    }
    func fixture(_ id:pid_t, _ name:String, _ bundle:String, path:String? = nil) -> MeetingSource {
      MeetingSource(id:id,name:name,bundle:URL(fileURLWithPath:path ?? "/Applications/\(name).app"),
                    launched:Date(timeIntervalSince1970:Double(-id)),bundleID:bundle)
    }
    let call = fixture(-1,"Zoom","us.zoom.xos")
    let other = fixture(-2,"Browser","test.browser")
    let similar = fixture(-3,"Zoom","other.zoom")
    let moved = fixture(-4,"Zoom","us.zoom.xos",path:"/tmp/Zoom.app")
    let restarted = fixture(-5,"Zoom","us.zoom.xos")
    let second = fixture(-6,"FaceTime","com.apple.FaceTime")
    precondition(AudioPreference.current(in:defaults) == .remember)
    AudioPreference.save(call,in:defaults)
    precondition(AudioPreference.remember.match([similar,moved],in:defaults) == nil)
    precondition(AudioPreference.remember.match([call,restarted],in:defaults) == nil)
    precondition(AudioPreference.remember.match([restarted,other],in:defaults) == restarted)
    precondition(AudioPreference.microphone.match([call],in:defaults) == nil)
    precondition(AudioPreference.smart.match([call,second],in:defaults) == nil)
    precondition(AudioPreference.smart.match([other],in:defaults) == nil)

    sources = [other,call]
    defaults.set(AudioPreference.smart.rawValue,forKey:AudioPreference.key)
    newSteno()
    precondition(draft.suggestion == call && draft.source == nil)
    precondition(draftKey(125,modifiers:.option) && draft.audioIndex == 2)
    precondition(draftKey(126) && draft.audioIndex == 1)
    precondition(draftKey(53) && panel == .newSteno && draft.source == nil)
    precondition(draftKey(125,modifiers:.option) && draftKey(36))
    precondition(draft.audioIndex == nil && draft.source == call && !mic.active)
    precondition(draftKey(36,repeated:true) && !mic.active)
    sources = [other,restarted]
    startDraft()
    precondition(!mic.active && !draft.audioProblem.isEmpty && draft.audioIndex == 0)
    goBack()
    precondition(panel == .newSteno && draft.audioIndex == nil)
    goBack()
    precondition(panel == nil && !mic.active)
    defaults.removeObject(forKey:AudioPreference.key)
    newSteno()
    precondition(draft.source == restarted && draftKey(36,modifiers:.command))
    let micOnly = book.active!
    precondition(mic.active && !localTrack.active)
    stopTranscript()
    book.remove(micOnly)
    newSteno()
    precondition(draft.source == restarted && draftKey(125,modifiers:.option))
    await SessionCheck.render("new-audio",compact:true)
    precondition(draftKey(126) && draftKey(36) && draft.source == other && !mic.active)
    draft.text = "Input retry"
    mic.testStart = .missing
    startDraft()
    precondition(panel == .newSteno && !mic.active && !localTrack.active && draft.source == other)
    mic.select("")
    precondition(mic.problem.isEmpty && !mic.active && draft.title == "Input retry")
    mic.testStart = nil
    startDraft()
    let id = book.active!
    precondition(panel == nil && book.items.first?.text == "Input retry")
    precondition(localTrack.source == other && mic.active)
    precondition(AudioPreference.remember.match(sources,in:defaults) == other)
    changeAudio(restarted)
    for _ in 0..<100 where changingAudio { try? await Task.sleep(for:.milliseconds(5)) }
    precondition(localTrack.source == restarted && mic.active && book.active == id)
    precondition(AudioPreference.remember.match(sources,in:defaults) == restarted)
    changeAudio(nil)
    for _ in 0..<100 where changingAudio { try? await Task.sleep(for:.milliseconds(5)) }
    precondition(!localTrack.active && mic.active && AudioPreference.remember.match(sources,in:defaults) == nil)
    stopTranscript()
    book.remove(id)
    print("Audio choices passed remembered identity, optional suggestions, keyboard, stale source and live switch")
  }

  @MainActor func checkDirectory() async {
    openPeople([.maya])
    precondition(panel == nil && selectedReaders.isEmpty)
    startShared()
    precondition(room == .solo && !mic.active && live[.night] == nil)
    await SessionCheck.render("local-people", compact: true)
    panel = nil
    SessionCheck.searchQuery = "zzzzzzz123"
    panel = .switcher
    await SessionCheck.render("empty-search", compact: true)
    precondition(SessionCheck.foundTitles.isEmpty)
    SessionCheck.searchQuery = ""
    panel = nil
    select(.library)
    await SessionCheck.render("active-channel",compact:true)
    browse(.maya)
    precondition(person == .maya && panel == nil && room == .library)
    await SessionCheck.render("person-home",compact:true)
    select(.library)
    let invitation = live[.group]!
    joinDemo(invitation,withMic:true)
    precondition(!mic.active && demoMic.contains(invitation) && messages.last?.author == "You")
    select(.library)
    joinDemo(preview:true)
    precondition(switchAction != nil && simulations == [invitation])
    switchAction = nil
    select(invitation)
    endDemo()
    precondition(!mic.active && demoMic.isEmpty && live[.group] == invitation)
    conversations[invitation] = nil
    reviewGroup(["Maya","Leo"])
    precondition(group == [.maya,.leo] && panel == nil)
    await SessionCheck.render("group-home",compact:true)
    openPeople(Set(DemoAudience.Reader.suggestions("mc lr")))
    startShared()
    precondition(room == invitation && simulations == [invitation] && demoMic.isEmpty)
    endDemo()
    openPeople([.maya,.kit])
    await SessionCheck.render("directory", compact: true)
    startShared()
    let target = room
    precondition(practicing && !mic.active && messages.count == 1)
    precondition(readers(for:target) == [.maya,.kit])
    select(.library)
    openPeople([.kit,.maya])
    startShared()
    precondition(room == target && messages.count == 1 && panel == nil)
    select(.library)
    openPeople([.leo])
    startShared()
    precondition(switchAction != nil && simulations == [target])
    switchAction = nil
    panel = nil
    select(target)
    advanceExample()
    precondition(readers(for:target) == [.maya,.kit] && !subtitle.contains("Leo"))
    await SessionCheck.render("custom-readers", dark:true, short:true)
    readingPractice.insert(target)
    await SessionCheck.render("custom-transcript", compact: true)
    endDemo()
    precondition(archives.contains(target) && live[.night] == nil && !mic.active && book.items.isEmpty)
    select(.solo)
    conversations[invitation] = nil
    print("Directory passed local isolation, exact group reuse, switch cancellation and archive")
  }

  @MainActor func checkOfflineDelivery() async {
    func settle(_ stage: OfflineCopy.Stage) async {
      for _ in 0..<300 {
        try! await Task.sleep(nanoseconds: 20_000_000)
        if !offline.busy && offline.copy != nil { break }
      }
      precondition(!offline.busy && !offline.failed && offline.copy?.stage == stage)
    }
    select(.library)
    perform(.offline)
    await settle(.writing)
    precondition(offline.copy?.rows.count == 4 && !mic.active)
    await SessionCheck.render("mail-writing", compact: true)
    offline.send("correct")
    await settle(.writing)
    offline.send("redact")
    await settle(.writing)
    precondition(offline.copy!.rows[0].edited && offline.copy!.rows[2].text == nil)
    offline.send("close")
    await settle(.waiting)
    precondition(offline.copy!.rows.isEmpty)
    await SessionCheck.render("mail-waiting", dark: true, compact: true)
    offline.send("receive")
    await settle(.received)
    precondition(offline.copy!.rows[0].text!.contains("nine thirty") && offline.copy!.rows[2].text == nil)
    await SessionCheck.render("mail-received", compact: true)
    try! access.copyLink(.offline)
    precondition(access.testClipboard?.hasPrefix("steno://thread/") == true)
    panel = nil
    try! await Task.sleep(nanoseconds: 150_000_000)
    precondition(offline.copy == nil && access.transcript == nil && access.testClipboard == nil)
    precondition(book.items.isEmpty && !mic.active)
    select(.solo)
    print("Offline sample passed edits, removal, sender shutdown, pickup and link cleanup")
  }

  @MainActor func checkPairPreview() async {
    func settle() async {
      for _ in 0..<300 {
        try! await Task.sleep(nanoseconds: 20_000_000)
        if !pairDemo.busy && pairDemo.state != nil { break }
      }
      precondition(pairDemo.state != nil && pairDemo.failure == nil && !pairDemo.busy)
    }
    select(.library)
    precondition(actions.contains(.pair))
    perform(.pair)
    await settle()
    await SessionCheck.render("pair-verify")
    pairDemo.send("approve", side: 0)
    await settle()
    precondition(pairDemo.state!.copies[0].approved && !pairDemo.state!.paired)
    await SessionCheck.render("pair-half", dark: true, compact: true)
    pairDemo.send("approve", side: 1)
    await settle()
    precondition(pairDemo.state!.online)
    for side in [0, 1, 0, 1] {
      pairDemo.send("advance", side: side)
      await settle()
    }
    let pair = pairDemo.state!
    precondition(pair.messages(for: 0).map(\.display) == pair.messages(for: 1).map(\.display))
    precondition(pair.messages(for: 0).map(\.entry.ms) == [2000, 9000, 15000, 22000])
    await SessionCheck.render("pair-shared")
    precondition(pairDemo.state!.copies.allSatisfy { $0.rows.count == 4 && !$0.pending })
    pairDemo.send("disconnect")
    await settle()
    pairDemo.send("edit", side: 0, phrase: 2, text: "Let’s take the morning ferry.")
    await settle()
    pairDemo.send("redact", side: 0, phrase: 4)
    await settle()
    precondition(pairDemo.state!.copies[0].pending && !pairDemo.state!.copies[1].pending)
    precondition(pairDemo.state!.copies[1].rows[2].text != nil)
    await SessionCheck.render("pair-offline", dark: true, compact: true)
    pairDemo.send("reconnect")
    await settle()
    precondition(pairDemo.state!.copies.allSatisfy { !$0.pending && $0.rows[2].text == nil && $0.rows[0].revision == 2 })
    await SessionCheck.render("pair-restored", compact: true)
    panel = nil
    try! await Task.sleep(nanoseconds: 120_000_000)
    precondition(pairDemo.state == nil && !mic.active && book.items.isEmpty)
    select(.solo)
    print("Paired preview passed isolated approvals, offline divergence, reconnect and cleanup")
  }

  // Exercise the stop-to-library transition on the fake capture path, before
  // any search or background refresh has warmed the saved transcript.
  @MainActor private func checkImmediateReopen() async throws {
    for id in book.expanded { book.collapse(id) }
    precondition(handleCaptureKey(SessionCheck.shortcut("n")))
    draft.text = "Print review"
    startDraft()
    let id = book.active!
    let t = st_ms()
    for i in 0...120 {
      let start = t + UInt64(i * 4000)
      let text = "Proof \(i) looks good on uncoated paper. Can we check the fold and the trim?"
      // A later echo has the same words but slightly different punctuation.
      precondition(book.meetingPhrase(text, start, source:"Meeting audio") != nil)
      precondition(book.meetingPhrase(text + ".", start + 80, source:"Microphone") == nil)
    }
    await SessionCheck.render("eight-live",dark:true,short:true)
    guard let live = outputSource else { throw HistoryError.invalid }
    precondition(live.filename == "Print review.txt" && transcriptAction != nil)
    precondition(actions.contains(.copyTranscript) && actions.contains(.saveText))
    precondition(Action.copyTranscript.matches("copy current") && Action.saveText.matches("download txt"))
    let snapshot = try await live.text(timestamps:false)
    precondition(snapshot.hasPrefix("Proof 0 ") && snapshot.contains("Proof 120 ") && !snapshot.contains("[00:"))
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try await TranscriptOutput.write(snapshot,to:.clipboard(pasteboard))
    precondition(pasteboard.string(forType:.string) == snapshot && book.active == id)
    do {
      try await TranscriptOutput.write("",to:.clipboard(pasteboard))
      preconditionFailure("Empty output must not clear the clipboard")
    } catch TranscriptOutput.Failure.empty {}
    precondition(pasteboard.string(forType:.string) == snapshot)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
    defer { try? FileManager.default.removeItem(at:file) }
    try await TranscriptOutput.write(snapshot,to:.file(file))
    let data = try String(contentsOf:file,encoding:.utf8)
    precondition(data == snapshot && book.active == id)
    stopTranscript()
    precondition(book.active == nil && book.children[id] == nil)
    let finished = book.items.first { $0.id == id }!
    precondition(finished.ms >= 480_000)
    book.toggle(finished)
    await SessionCheck.render("eight-reopen",dark:true,short:true)
    precondition(book.children[id]?.count == 50 && book.more.contains(id))
    let view = SessionCheck.transcript(in:SessionCheck.window.contentView)!
    precondition(view.string.contains("Proof 120"))
    let cpuStart = clock()
    let t0 = ProcessInfo.processInfo.systemUptime
    try await Task.sleep(for:.seconds(2))
    let cpu = Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC)
    let wall = ProcessInfo.processInfo.systemUptime - t0
    print("Open transcript idle CPU, percent of one core:", 100 * cpu / wall)
    precondition(cpu < wall * 0.6)
    let rows = try HistoryDB.transcript(id)
    let plain = TranscriptCopy.text(rows,timestamps:true)
    guard let saved = outputSource else { throw HistoryError.invalid }
    let complete = try await saved.text(timestamps:false)
    let stamped = try await saved.text(timestamps:true)
    precondition(complete == snapshot && stamped == plain && plain.hasPrefix("[00:"))
    try await TranscriptOutput.write(stamped,to:.file(file))
    let replacement = try String(contentsOf:file,encoding:.utf8)
    precondition(replacement == stamped && book.children[id]?.count == 50)
    try await TranscriptOutput.write(complete,to:.clipboard(pasteboard))
    precondition(pasteboard.string(forType:.string) == snapshot)
    print("Live and saved copy, empty clipboard protection, timestamp preference and full .txt snapshot passed")
    precondition(rows.count == 121 && rows.allSatisfy { $0.display.isEmpty && $0.canRedact })
    precondition(!plain.contains("Microphone") && !plain.contains("Meeting audio") && plain.contains("Proof 120"))
    book.collapse(id)
    SessionCheck.checkActions()
    let host = SessionCheck.window.contentView!
    var baseline = 0, peak = 0
    for i in 0..<24 {
      SessionCheck.window.setContentSize(NSSize(width:i.isMultiple(of:2) ? 825 : 1100,height:735))
      book.toggle(finished)
      try await Task.sleep(for:.milliseconds(50))
      host.layoutSubtreeIfNeeded()
      precondition(book.children[id]?.count == 50)
      guard let current = SessionCheck.transcript(in:host) else { fatalError("Missing transcript") }
      precondition(current.string.contains("Proof 120"))
      precondition(!current.positions.isEmpty)
      book.collapse(id)
      precondition(book.children[id] == nil && book.marks[id] == nil && !book.more.contains(id))
      try await Task.sleep(for:.milliseconds(50))
      host.layoutSubtreeIfNeeded()
      if i == 3 { baseline = SessionCheck.footprint() }
      if i >= 3 { peak = max(peak, SessionCheck.footprint()) }
    }
    let mib = 1024 * 1024
    print("Repeated open/resize/close, 20 cycles after warm-up: baseline \(baseline/mib) MiB, highest sampled \(peak/mib) MiB")
    precondition(peak < baseline + 96 * mib)
    overview = id
    savedMode = .reading(nil)
    await SessionCheck.render("saved-editor")
    precondition(SessionCheck.transcript(in:host)?.string.contains("Proof 0 ") == true)
    let all = try HistoryDB.transcript(id)
    guard let saved = SessionCheck.transcript(in:host), let document = saved.cutDocument else { throw HistoryError.invalid }
    let textFrame = saved.frame
    guard let track = SavedReader.preview(in:host,fraction:0.42) else { throw HistoryError.invalid }
    try await Task.sleep(for:.milliseconds(330))
    await SessionCheck.render("reader-hover")
    let afterPreview = SavedReader.preview(in:host,fraction:nil)
    precondition(track == afterPreview && saved.frame == textFrame && track.width == 66)
    let contents = saved.string as NSString
    let word = contents.range(of:"uncoated")
    saved.setSelectedRange(word)
    await SessionCheck.render("inline-cut")
    precondition(saved.subviews.contains { $0 is NSButton && !$0.isHidden && $0.toolTip == "Redact selection…" })
    precondition(document.cut(word)?.excerpt == "uncoated" && document.cut(word)?.lines.count == 1)
    precondition(document.cut(NSRange(location:0,length:0)) == nil)
    let left = NSMaxRange(contents.range(of:"Proof 1 "))
    let right = NSMaxRange(contents.range(of:"Proof 2 "))
    guard let across = document.cut(NSRange(location:left,length:right-left)) else { throw HistoryError.invalid }
    precondition(across.lines.count == 2)
    saved.setSelectedRange(NSRange(location:0,length:0))
    try await Task.sleep(for:.milliseconds(60))
    precondition(!saved.subviews.contains { $0 is NSButton && !$0.isHidden && $0.toolTip == "Redact selection…" })
    save(changeFor(all[0],parent:id),"Updated first sentence.")
    let changed = try HistoryDB.transcript(id)
    precondition(changed[0].entry.text == "Updated first sentence.")
    savedMode = .trim(all[116].id)
    await SessionCheck.render("range-editor",dark:true,short:true)
    precondition(outputSource == nil && transcriptAction == nil)
    precondition(handleZoomKey(SessionCheck.shortcut("=")) && railZoom == 2)
    precondition(handleZoomKey(SessionCheck.shortcut("0")) && railZoom == 1)
    goBack()
    precondition(overview == id && savedMode == .reading(all[116].id))
    var cuts = RangeReview(rows:changed)
    let projected = cuts.preview(from:2,to:12)
    precondition(projected == Set(2...12) && cuts.selected.isEmpty && !cuts.canUndo)
    precondition(cuts.preview(from:2,to:4) == [2,3,4])
    cuts.stroke(from:12,to:2,within:[2,6,12])
    precondition(cuts.selected == [2,6,12] && cuts.preview(from:6,to:12) == [2])
    cuts.undo()
    precondition(!cuts.canUndo && cuts.selected.isEmpty)
    cuts.toggle(5)
    cuts.toggle(2,extending:true)
    cuts.toggle(3)
    cuts.addMatches(cuts.matching("Proof 8 "))
    precondition(cuts.selected == Set([2,4,5,8]))
    cuts.stroke(from:2,to:5)
    precondition(cuts.selected == [8])
    cuts.undo()
    precondition(cuts.selected == [2,4,5,8])
    cuts.stroke(from:8,to:8)
    precondition(cuts.selected == [2,4,5])
    cuts.stroke(from:30,to:20)
    precondition(Set(20...30).isSubset(of:cuts.selected))
    cuts.clear()
    cuts.stroke(from:110,to:120)
    precondition(cuts.selected == Set(110...120))
    cuts.undo()
    precondition(cuts.selected.isEmpty)
    cuts.undo()
    precondition(cuts.selected.contains(20))
    var huge:[Message] = []
    for i in 0..<900 {
      let offset = UInt64(i) * 8000
      let words = i % 7 == 0 ? String(repeating:"a",count:450) : "line"
      let entry = Entry(id:UInt64(i+1),ms:offset,unixMS:offset,pending:false,text:words,speech:true)
      huge.append(Message(entry:entry,author:""))
    }
    let short = ReadingWindow(top:0,height:500,length:1000)
    precondition(!short.isLong)
    for length in [2400.0, 30000.0, 260000.0] {
      let window = ReadingWindow(top:0,height:500,length:length)
      precondition(window.isLong)
      let offsets = (-10...510).map { window.target(CGFloat($0),track:500) }
      precondition(offsets.first == 0 && offsets.last == window.travel)
      precondition(zip(offsets,offsets.dropFirst()).allSatisfy { $0 <= $1 })
      precondition(abs(offsets[260] - window.travel/2) < 0.01)
    }
    let parsed = OutlineSection.make(huge)
    let targets = parsed.flatMap { section in
      PassageMap(section.rows,width:(section.height-22)/1.85,fromStart:true,fullDetail:true).blocks.flatMap(\.targets)
    }
    precondition(targets.map(\.id) == huge.map(\.id))
    precondition(parsed.count > 1 && parsed.last?.rows.last?.id == huge.last?.id)
    let thank = RangeReview(rows:["Thank you.","Thank you for your time.","THANK YOU!"].enumerated().map { index,text in
      Message(entry:Entry(id:UInt64(index+1),ms:0,unixMS:0,pending:false,text:text,speech:true),author:"")
    })
    precondition(thank.matching("thank you") == [0,1,2])
    precondition(thank.matching("thank you",whole:true) == [0,2])
    cuts.clear()
    precondition(cuts.selected.isEmpty && cuts.anchor == nil)
    cuts = RangeReview(rows:changed,from:changed[91].id)
    precondition(cuts.selected == Set(91...120))
    cuts.toggle(7)
    cuts.toggle(9,extending:true)
    try book.changeSaved(id,phrases:cuts.phrases)
    let clean = try HistoryDB.transcript(id)
    precondition(clean.filter { $0.fixture == .removed }.count == cuts.selected.count)
    let after = TranscriptCopy.text(clean,timestamps:false)
    precondition(after.contains("Proof 6 ") && !after.contains("Proof 7 ") && !after.contains("Proof 120 "))
    try book.redactSelection(id,cut:across)
    let result = try HistoryDB.transcript(id)
    precondition(result[1].entry.text == "Proof 1" && result[2].entry.text.hasPrefix("looks good"))
    do {
      try book.redactSelection(id,cut:across)
      preconditionFailure("Stale cut must not be applied twice")
    } catch {}
    goBack()
    savedMode = .outline
    book.remove(id)
    print("Eight-minute dual-input stop, immediate reopen, echo filtering and unlabelled copy passed")
  }

  @MainActor private func checkLongSearch() async throws {
    for id in book.expanded { book.collapse(id) }
    let start = UInt64(Date().timeIntervalSince1970 * 1000) - 600_000
    let id = try HistoryDB.call("session",text:"Paper proofs",wall:start).id!
    let other = try HistoryDB.call("session",text:"Other draft",wall:start).id!
    let keyword = "Lithograph"
    let decoy = try HistoryDB.call("phrase",id:other,text:keyword,wall:start).id!
    _ = try HistoryDB.call("stop",id:other,ms:2000)
    var first: UInt64 = 0
    for index in 0..<145 {
      let offset = UInt64(index * 4_000)
      let text = index == 0 ? "\(keyword) in the first proof." :
        "Page \(index). The proof shows the trail in the right place, but the print could be a little darker."
      let phrase = try HistoryDB.call("phrase",id:id,text:text,ms:offset,wall:start+offset,
                                      captured:true).id!
      if index == 0 { first = phrase }
    }
    _ = try HistoryDB.call("stop",id:id,ms:580_000)
    book.reload()
    let session = book.items.first { $0.id == id }!
    SessionCheck.searchQuery = keyword
    panel = .search
    await SessionCheck.render("find-library")
    let ids = Set(SessionCheck.visibleHits.map(\.id))
    precondition(SessionCheck.contentScope == .all && ids.contains(first) && ids.contains(decoy))
    panel = nil
    book.toggle(session)
    await SessionCheck.render("long-open")
    precondition(book.more.contains(id) && book.children[id]?.count == 50)
    panel = .search
    await SessionCheck.render("find-current")
    precondition(SessionCheck.contentScope == .transcript(id))
    precondition(SessionCheck.visibleHits == [Hit.Key(room:.solo,id:first)])
    let match = try HistoryDB.call("search",id:id,text:keyword).rows!.first { $0.id == first }!
    let revision = book.revision
    reveal(match)
    await SessionCheck.render("find-jump")
    precondition(book.revision == revision+1 && book.children[id]?.count == 145 && !book.more.contains(id))
    let text = SessionCheck.transcript(in:SessionCheck.window.contentView)!
    precondition(!text.string.contains("Microphone") && !text.string.contains("Meeting audio"))
    precondition(text.string.contains(keyword) && text.string.contains("Page 144."))
    let position = (text.string as NSString).range(of:keyword).location
    precondition(text.textStorage?.attribute(.backgroundColor,at:position,effectiveRange:nil) != nil)
    book.reveal(book.children[id]!.first!)
    await SessionCheck.render("find-end")
    book.collapse(id)
    try await Task.sleep(for:.milliseconds(90))
    book.toggle(session)
    await SessionCheck.render("long-reopen")
    precondition(book.children[id]?.count == 50 && book.more.contains(id) && book.expanded.contains(id))
    guard let reopened = SessionCheck.transcript(in:SessionCheck.window.contentView) else { fatalError("Blank after reopening a long transcript") }
    precondition(!reopened.visibleRect.isEmpty && reopened.string.contains("Page 144."))
    book.collapse(id)
    let stress = try HistoryDB.call("import",text:"Harbor planning",ms:7_200_000,lines:(0..<900).map { index -> [String:Any] in
      ["ms":index*8000,"text":index == 0 ? "When do we move the lighthouse?" : "On the island, the next ferry will arrive at the temporary landing in about forty minutes."]
    }).id!
    let scoped = ContentScope.transcript(stress)
    let timer = ContinuousClock()
    let startSearch = timer.now
    let exact = try LocalQuery(scope:scoped,query:"ferry",person:nil,revision:1).run(reusing:nil)
    let repeatSearch = timer.now
    let typo = try LocalQuery(scope:scoped,query:"lighthose",person:nil,revision:1).run(reusing:exact)
    let elapsed = repeatSearch.duration(to:timer.now)
    var prose = Fuzzy.Matcher("lighthose",passage:true)
    precondition(prose.score("the dotted line here is the edge of the canopy. everything to the left gets wet if the wind is coming off the water.") == nil)
    var compact = Fuzzy.Matcher("tmtbl",passage:true)
    precondition(compact.score("update the timetable") != nil)
    let original = "Find the lighthouse trail"
    precondition(ReaderFind.ranges("lighthose",in:original).map { String(original[$0]) } == ["lighthouse"])
    precondition(exact.hits.count == 899 && typo.hits.count == 1 && typo.hits.contains { $0.message.entry.ms == 0 && $0.score == 1 })
    print("900 phrases, load + match \(startSearch.duration(to:repeatSearch)), cached typo match \(elapsed)")
    book.remove(stress)
    let sample = try HistoryDB.records(id)
    let hits = Hit.find("proof",rooms:[.solo],library:[.solo:sample.map(\.message)])
    let mid = sample[74]
    guard let find = ReaderFind(query:"proof",selected:mid,hits:hits,records:sample) else { throw HistoryError.invalid }
    precondition(find.ids.count == 145 && find.step(from:sample.last!.id,by:1) == sample.first!.id)
    precondition(find.step(from:sample.first!.id,by:-1) == sample.last!.id)
    precondition(ReaderFind.ranges("CAFÉ",in:"cafe, café").count == 2)
    openMatch(mid,find:find)
    await SessionCheck.render("saved-find")
    precondition(overview == id && visibleTranscript == id)
    savedMode.step(1)
    savedMode.step(1)
    savedMode.step(-1)
    precondition(savedMode == .reading(sample[75].id,find:find))
    savedMode.step(-1)
    let found = SessionCheck.transcript(in:SessionCheck.window.contentView)!
    let matched = (found.string as NSString).range(of:"Page 74. The proof")
    precondition(matched.location != NSNotFound)
    precondition(found.textStorage?.attribute(.backgroundColor,at:matched.location,effectiveRange:nil) == nil)
    precondition(found.textStorage?.attribute(.backgroundColor,at:NSMaxRange(matched)-1,effectiveRange:nil) != nil)
    goBack()
    precondition(overview == id && savedMode == .reading(nil))
    goBack()
    precondition(overview == nil)
    book.remove(id)
    book.remove(other)
    SessionCheck.searchQuery = ""
    print("Scoped find passed across 145 phrases, no labels, older page, highlight, close and reopen")
  }

  @MainActor private func checkLibrary() async {
    // Previous scenarios use wall-clock times that can interleave the
    // fixed morning and afternoon rows in this temporary test database.
    for existing in book.items { book.remove(existing.id) }
    precondition(book.items.isEmpty)
    let samples: [(Int,Int,Int,String,String)] = [
      (3,10,1397,"Field recordings","We can get the quietest ten minutes just before the ferry comes in."),
      (2,14,3760,"Design critique","I keep coming back to that opening spread with the photograph on the left."),
      (1,9,457,"","Could we try a smaller print run first?"),
      (1,15,2571,"Studio visit","We’ll meet downstairs and take a look at the proofs together."),
      (0,9,1074,"Saturday route","Take the riverside trail past the old mill, then follow the bend."),
      (0,13,93,"","I had an idea for the introduction on my walk home."),
      (0,16,1526,"Atlas review","Let’s keep the paths visible even when the map is offline.")
    ]
    let today = Calendar.current.startOfDay(for:Date())
    for (days,hour,seconds,title,phrase) in samples {
      let date = Calendar.current.date(byAdding:.day,value:-days,to:today)!
      let wall = UInt64((date.timeIntervalSince1970 + Double(hour*3600+seconds%3600))*1000)
      let session = try! HistoryDB.call("session",text:title,wall:wall).id!
      _ = try! HistoryDB.call("phrase",id:session,text:phrase,wall:wall)
      _ = try! HistoryDB.call("stop",id:session,ms:UInt64(seconds)*1000)
    }
    book.reload()
    precondition(canStartInHeader && book.items.first?.title == "Atlas review")
    await SessionCheck.render("my-transcripts")
    await SessionCheck.render("my-transcripts-small",dark:true,short:true)
    let review = book.items.first!
    book.toggle(review)
    await SessionCheck.render("my-transcripts-open")
    await SessionCheck.render("library-reading-dark",dark:true,short:true)
    let narrow = SessionCheck.transcript(in:SessionCheck.window.contentView)!
    let narrowRect = narrow.convert(narrow.bounds,to:nil)
    print("Reading width after resize",narrowRect,narrow.textContainer!.containerSize.width)
    precondition(narrowRect.maxX < 714 && narrow.textContainer!.containerSize.width <= narrow.bounds.width+1,"Column \(narrowRect) container \(narrow.textContainer!.containerSize.width)")
    precondition(book.children[review.id]?.first?.text == samples.last?.4)
    goBack()
    precondition(!book.expanded.contains(review.id))
    let phrase = "📍 Let’s meet outside. Can we leave at 9:30 am?"
    let marks = PassageHighlight.spans(phrase)
    precondition(marks.map(\.kind) == [.plan,.question])
    precondition(marks.map { (phrase as NSString).substring(with:$0.range) } == ["Let’s meet","Can we leave at 9:30 am?"])
    precondition(PassageHighlight.spans("How about 10？").map(\.kind) == [.question])
    let split = ["A statement. Will Dr. Lee", "meet us at 9:30 a.m.? I’ll ask.", "Why? هل نبدأ؟ ¿Listos?"]
    let ranges = PassageHighlight.spans(in:split)
    let parts = zip(split,ranges).map { text,spans in spans.map { (text as NSString).substring(with:$0.range) } }
    precondition(parts == [["Will Dr. Lee"],["meet us at 9:30 a.m.?","I’ll ask"],["Why?","هل نبدأ؟","¿Listos?"]])
    let many = "1 2 3 4. Is 2.5 enough?"
    precondition(PassageHighlight.spans(many).last?.kind == .question)
    precondition(PassageHighlight.spans("Tomorrow.").isEmpty)
    precondition(PassageHighlight.spans("That’s 25 minutes").first?.range.length == 10)
    precondition(PassageHighlight.spans("1 2 3 4 5 6 7").count == 3)
    let batch = Array(book.selectable.prefix(3))
    precondition(batch.map(\.text) == samples.suffix(3).reversed().map { $0.3 })
    selection.toggle(batch[0].id,among:book.selectable,extending:false)
    selection.toggle(batch[2].id,among:book.selectable,extending:true)
    precondition(selection.ids == Set(batch.map(\.id)))
    selection.toggle(batch[1].id,among:book.selectable,extending:false)
    precondition(selection.ids == [batch[0].id,batch[2].id])
    await SessionCheck.render("library-selection",compact:true)
    await SessionCheck.render("library-selection-dark",dark:true,short:true)
    let copiedBatch = try! TranscriptSelection.text([batch[0],batch[2]],timestamps:false)
    precondition(copiedBatch.hasPrefix("Atlas review") && copiedBatch.contains(samples[4].4)
                 && !copiedBatch.contains(samples[5].4) && !copiedBatch.contains("00:00:00"))
    goBack()
    precondition(!selection.enabled && selection.ids.isEmpty)
    selection.toggleAll(book.selectable)
    precondition(selection.ids.count == book.selectable.count)
    selection.toggleAll(book.selectable)
    precondition(selection.ids.isEmpty)
    goBack()
    book.toggle(review)
    try! book.removeSelected([review.id,batch[2].id])
    precondition(book.children[review.id] == nil && !book.expanded.contains(review.id))
    precondition(!book.selectable.contains { $0.id == review.id || $0.id == batch[2].id })
    precondition(book.selectable.contains { $0.id == batch[1].id })
    print("Library range selection, copy, Escape, batch deletion and outline cues passed")
  }

  @MainActor private func checkImports(_ paths:[String]) async throws {
    var rejecting = false
    select(.solo)
    let queue = imports
    precondition(!importFiles([]))
    precondition(!importFiles([URL(string:"https://example.invalid/file.mp4")!]))
    let meter = ImportProgress(title:"Example",position:1,total:2)
    meter.advance(0.01,phrase:"First phrase",now:1)
    meter.advance(0.05,phrase:"Second phrase",now:2)
    precondition(meter.estimate == nil && meter.excerpt == "First phrase")
    meter.advance(0.25,phrase:"Third phrase",now:11)
    precondition(meter.estimate == 30 && meter.excerpt == "Third phrase")
    meter.advance(0.10,phrase:"Out of order",now:12)
    precondition(meter.fraction == 0.25)
    meter.cancelling()
    meter.advance(0.8,phrase:"After cancel",now:20)
    precondition(meter.stage == .cancelling && meter.excerpt == "Third phrase")
    for path in paths {
      if path == "--long" { break }
      if path == "--reject" { rejecting = true; continue }
      let url = URL(fileURLWithPath:path)
      let prior = book.items.count
      precondition(importFiles([url]))
      precondition(!importFiles([url]) && primaryAction == nil)
      if prior == 0 { await SessionCheck.render("importing") }
      while queue.running { try await Task.sleep(for:.milliseconds(50)) }
      print("Import", url.lastPathComponent, queue.issue)
      if rejecting {
        precondition(!queue.issue.isEmpty && book.items.count == prior)
        queue.issue = ""
        continue
      }
      guard queue.issue.isEmpty, let row = book.items.first else { throw AudioFailure(queue.issue) }
      precondition(book.items.count == prior+1 && row.text == url.deletingPathExtension().lastPathComponent)
      let results = try HistoryDB.call("search",text:"fox").rows!
      precondition(row.ms > 1500 && results.contains { $0.parent == row.id && $0.ms < row.ms })
      let body = try HistoryDB.records(row.id)
      precondition(body.count == 1 && body[0].text.lowercased().contains("fox"))
      let match = try HistoryDB.call("matchesPhrase",id:body[0].id,text:body[0].text)
      precondition(match.id == body[0].id)
      if prior == 0 {
        book.rename(row.id,"Riverside planning")
        precondition(book.items.first?.text == "Riverside planning")
        overview = row.id
        await SessionCheck.render("import-overview",dark:true,short:true)
        precondition(visibleTranscript == row.id && outputSource?.filename == "Riverside planning.txt")
        let savedText = try await outputSource!.text(timestamps:false)
        precondition(savedText == body[0].text)
        reveal(body[0])
        await SessionCheck.render("import-result")
        precondition(overview == row.id && savedMode == .reading(body[0].id))
        goBack()
      }
    }
    let beforeBatch = book.items.count
    let pair = paths.prefix(2).map { URL(fileURLWithPath:$0) }
    precondition(importFiles(pair))
    while queue.running { try await Task.sleep(for:.milliseconds(50)) }
    precondition(queue.issue.isEmpty && book.items.count == beforeBatch+pair.count)
    let prior = book.items.count
    queue.start([URL(fileURLWithPath:paths[0])],book:book)
    queue.cancel()
    while queue.running { try await Task.sleep(for:.milliseconds(50)) }
    precondition(prior == book.items.count && book.active == nil && !mic.active)
    if let marker = paths.firstIndex(of:"--long") {
      let long = URL(fileURLWithPath:paths[marker+1])
      precondition(importFiles([long,pair[0]]))
      var cancelled = false
      while queue.running {
        if let item = queue.current, !item.excerpt.isEmpty, !cancelled {
          queue.cancel()
          cancelled = true
        }
        try await Task.sleep(for:.milliseconds(30))
      }
      precondition(cancelled && queue.current == nil && book.items.count == prior && queue.issue.isEmpty)
      precondition(importFiles([long,pair[0]]))
      var rendered = false, previous = 0.0
      while queue.running {
        if let item = queue.current, item.position == 1 {
          precondition(item.total == 2 && item.fraction >= previous && item.fraction < 1)
          previous = item.fraction
          if !rendered && previous >= 0.33 && !item.excerpt.isEmpty {
            rendered = true
            await SessionCheck.render("import-long",dark:true,short:true)
            await SessionCheck.render("import-long-light",compact:true)
          }
        }
        try await Task.sleep(for:.milliseconds(30))
      }
      precondition(rendered && queue.current == nil && queue.issue.isEmpty && book.items.count == prior+2)
      print("Long recording, preview, estimate, mid-file cancel, progress and batch completion passed")
    }
    print("Media import, index, eligibility, failed input and cancellation passed")
  }

  func runFixtures() {
    Task { @MainActor in
      let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let key = Data(repeating: 82, count: 32)
      try! HistoryDB.open(file.path, key, true)
      book.activate()
      if let i = CommandLine.arguments.firstIndex(of:"--import") {
        do { try await checkImports(Array(CommandLine.arguments.dropFirst(i+1))) }
        catch { print("Import failed",error); exit(1) }
        try! FileManager.default.removeItem(at:file)
        exit(0)
      }
      if CommandLine.arguments.contains("--library") {
        select(.solo)
        await checkLibrary()
        try! FileManager.default.removeItem(at:file)
        exit(0)
      }
      #if STENO_RENDER_SAMPLE
      if ProcessInfo.processInfo.environment["STENO_RENDER_SAMPLE"] == "1" {
        try! await stageMovie()
        try! FileManager.default.removeItem(at:file)
        exit(0)
      }
      #endif
      PeopleIndex.check()
      Moment.check()
      let phrases = Room.practice(Date())
      let paragraphs = Moment.group(phrases)
      precondition(paragraphs.flatMap(\.speech).map(\.id) == phrases.map(\.id))
      let reply = phrases.first { $0.entry.text == "Right." }!
      let anchor = Moment.anchor(for:reply.id,in:paragraphs)
      let exchange = paragraphs.first { $0.id == anchor }!
      precondition(exchange.first.author == "Leo" && exchange.speech.last?.author == "You")
      precondition(exchange.speech.filter(\.canRedact).map(\.id) == [reply.id])
      let doc = TranscriptDocument(rows:Passage.rows([exchange],wide:false),highlight:reply.id,size:20,
                                   solo:false,liveNames:["You","Maya","Leo"])
      precondition(doc.margin && doc.text.string.contains("Leo Rivera") && doc.text.string.contains("You"))
      let range = (doc.text.string as NSString).range(of:reply.entry.text)
      precondition(range.location != NSNotFound && doc.text.attribute(.backgroundColor,at:range.location,effectiveRange:nil) != nil)
      precondition(doc.text.attribute(.backgroundColor,at:0,effectiveRange:nil) == nil)
      DemoAudience.check()
      await SessionCheck.render("empty")
      speechSetup.phase = .fetching(ModelStore.detectorShare * 0.5)
      await SessionCheck.render("model-detector",short:true)
      speechSetup.phase = .fetching(0.42)
      await SessionCheck.render("model-loading",short:true)
      precondition(primaryAction == nil && !actions.contains(.startMic))
      precondition(handleCaptureKey(SessionCheck.shortcut("n")))
      precondition(book.active == nil && !mic.active)
      speechSetup.phase = .fetching(ModelStore.detectorShare + ModelStore.checkingFile * (1-ModelStore.detectorShare))
      await SessionCheck.render("model-verify",dark:true,short:true)
      speechSetup.phase = .failed("Check your internet connection and try again.")
      await SessionCheck.render("model-offline",dark:true,short:true)
      speechSetup.phase = .ready
      precondition(!mic.active && book.active == nil)
      print("Model setup: pending and offline states, no mic auto-start on readiness")
      await checkPairPreview()
      await checkOfflineDelivery()
      precondition(StartAgain.ranked([["Leo"], ["Maya", "Leo"], ["Leo", "Maya"], []]) == [["Leo","Maya"], ["Leo"]])
      await checkDirectory()
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try! FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
      try! PilotCheck.stage(pilot,folder:folder)
      workspace = true
      await SessionCheck.render("workspace-live")
      let currentRoom = pilot.roster!.joined!.id
      let snapshot = try! SharedSnapshot(pilot,room:currentRoom,live:true)
      try! access.copyLink(.shared(snapshot))
      precondition(access.sharedRoom == currentRoom && access.testClipboard?.hasPrefix("steno://thread/") == true)
      access.updateConnection(pilot.roster)
      precondition(access.sharedRoom == currentRoom)
      access.updateConnection(nil)
      precondition(access.sharedRoom == nil && access.transcript == nil)
      await SessionCheck.render("workspace-small",dark:true,short:true)
      precondition(!pilot.mic.active && primaryAction == nil)
      let joinedRoom = pilot.roster!.joined!
      pilot.contribute(joinedRoom)
      precondition(pilot.mic.active)
      let onset = st_ms()
      pilot.mic.update(.speech,onset)
      await SessionCheck.render("workspace-mic",dark:true,short:true)
      pilot.mic.commit("",onset)
      pilot.mic.stop()
      precondition(pilot.canUnmute(joinedRoom))
      await SessionCheck.render("workspace-muted",short:true)
      await SessionCheck.render("workspace-browse",compact:true)
      precondition(!pilot.canSwitch && !pilot.disconnectForSwitch())
      SessionCheck.searchQuery = "mc lr"
      panel = .switcher
      await SessionCheck.render("workspace-search",compact:true)
      precondition(panel == .switcher && SessionCheck.foundTitles.contains { $0.contains("Maya") && $0.contains("Leo") })
      panel = nil
      SessionCheck.searchQuery = ""
      await SessionCheck.render("workspace-group",short:true)
      panel = .switcher
      goBack()
      precondition(panel == nil && workspace)
      goBack()
      try! await Task.sleep(nanoseconds: 160_000_000)
      precondition(!workspace && pilot.roster?.joined?.id == currentRoom)
      select(.solo)
      precondition(primaryAction == nil && pilot.roster?.joined != nil)
      workspace = true
      await SessionCheck.render("workspace-return",dark:true)
      precondition(!pilot.mic.active)
      pilot.stop()
      precondition((try? snapshot.payload()) == nil)
      // Capture the workspace as it appears in the shipping pilot.
      BuildFeatures.examples = false
      await SessionCheck.render("workspace-signin",compact:true)
      // Cancel synchronously before the login task can start a listener.
      pilot.connect(PilotConfig.current!,invite:"")
      precondition(pilot.connecting && pilot.signInStatus == "Continue in your browser")
      pilot.stop()
      await Task.yield()
      precondition(!pilot.connecting && pilot.issue.isEmpty && pilot.roster == nil)
      pilot.connecting = true
      precondition(pilot.signInStatus == "Connecting to workspace…")
      await SessionCheck.render("workspace-connecting",short:true)
      pilot.stop()
      pilot.issue = "Couldn’t join. Check your connection or ask for a new invite."
      await SessionCheck.render("workspace-declined",dark:true,short:true)
      workspace = false
      await SessionCheck.render("workspace-retry",compact:true)
      pilot.issue = ""
      select(.solo)
      newSteno()
      draft.text = "Field notes"
      startDraft()
      let beforeSignIn = book.active!
      liveTitle = "Field notes @maya"
      try? await Task.sleep(for:.milliseconds(100))
      precondition(mic.active && canOpenWorkspace && returnToCapture && pilot.roster == nil)
      await SessionCheck.render("live-sign-in",short:true)
      showShared()
      await SessionCheck.render("workspace-during-capture",dark:true,short:true)
      precondition(workspace && actions.contains(.stopMic) && !actions.contains(.newShared))
      precondition(book.active == beforeSignIn && mic.active && !pilot.mic.active)
      goBack()
      precondition(!workspace && returnToCapture && liveTitle == "Field notes @maya" && book.active == beforeSignIn)
      precondition(pilot.broadcasting == nil && pilot.entering == nil)
      stopTranscript()
      precondition(book.active == nil && !mic.active)
      book.remove(beforeSignIn)
      print("Workspace available mid-recording, Escape preserved the private recorder and mention draft")
      let incomingDocs = try! ReadingFixture(pilot,folder:folder)
      select(.solo)
      let pendingReader = pilot.needsVerification(incomingDocs.room.id)!
      openFromLibrary(incomingDocs.room.id)
      await SessionCheck.render("shared-verify",short:true)
      precondition(pilot.vault!.store.lines.isEmpty && pilot.pendingSenders == [pendingReader.id])
      precondition(outputSource == nil && !pilot.mic.active && !mic.active)
      precondition((try? SharedSnapshot(pilot,room:incomingDocs.room.id,live:true).payload()) == nil)
      await SessionCheck.render("shared-verify-dark",dark:true,compact:true)
      goBack()
      var lockedRoster = try! JSONSerialization.jsonObject(with:JSONEncoder().encode(incomingDocs.open)) as! [String:Any]
      lockedRoster["version"] = 2
      lockedRoster["rooms"] = []
      lockedRoster["type"] = "workspace"
      try! pilot.receiveFixture(JSONSerialization.data(withJSONObject:lockedRoster))
      libraryScope = .shared
      await SessionCheck.render("shared-locked-library",compact:true)
      precondition(pilot.incoming.count == 1 && pilot.incoming[0].locked && !pilot.incoming[0].live)
      precondition(searchableSharedLines.isEmpty && pilot.incoming[0].title == "Shared transcript")
      openFromLibrary(incomingDocs.room.id)
      await SessionCheck.render("shared-locked",dark:true,compact:true)
      precondition(outputSource == nil && pilot.needsVerification(incomingDocs.room.id) != nil)
      goBack()
      pilot.interruptFixture()
      try! incomingDocs.connect()
      libraryScope = .all
      showShared()
      await SessionCheck.render("workspace-waiting",short:true)
      precondition(pilot.reviewRemoval(pendingReader) == nil)
      goBack()
      newSteno()
      draft.text = "Field check @may"
      await SessionCheck.render("new-reader-unverified",short:true)
      var approval = draft
      precondition(approval.matches(pilot.readerOptions).first?.id == pendingReader.id)
      approval.choose(pendingReader,in:pilot)
      precondition(approval.tags.isEmpty && approval.verifying?.id == pendingReader.id)
      precondition(approval.text == "Field check @may" && !mic.active && book.active == nil)
      cancelDraft()
      showShared()
      var managed = try! JSONSerialization.jsonObject(with:JSONEncoder().encode(incomingDocs.open)) as! [String:Any]
      managed["owner"] = true
      managed["type"] = "workspace"
      try! pilot.receiveFixture(JSONSerialization.data(withJSONObject:managed))
      precondition(!pilot.canManageMembers)
      managed["guardedRemoval"] = true
      try! pilot.receiveFixture(JSONSerialization.data(withJSONObject:managed))
      precondition(pilot.reviewRemoval(pendingReader) != nil)
      await SessionCheck.render("workspace-owner",dark:true,short:true)
      try! incomingDocs.connect()
      precondition(!pilot.canManageMembers)
      precondition(pilot.verify(pendingReader))
      approval.verifying = nil
      approval.choose(pendingReader,in:pilot)
      precondition(approval.tags == [pendingReader.id] && approval.title == "Field check" &&
                   !mic.active && book.active == nil && pilot.broadcasting == nil)
      precondition(pilot.pendingSenders.isEmpty && pilot.vault?.store.lines.count == 4)
      precondition(pilot.needsVerification(incomingDocs.room.id) == nil && !pilot.syncing)
      var changedMembers = managed["members"] as! [[String:Any]]
      let changedIndex = changedMembers.firstIndex { $0["id"] as? String == pendingReader.id }!
      changedMembers[changedIndex]["key"] = Data(repeating:71,count:32).base64EncodedString()
      managed["members"] = changedMembers
      managed["rooms"] = []
      try! pilot.receiveFixture(JSONSerialization.data(withJSONObject:managed))
      let replacement = pilot.roster!.member(pendingReader.id)!
      precondition(pilot.verificationBlock(replacement) != nil && !pilot.verify(replacement))
      precondition(!pilot.verify(pendingReader) && pilot.issue.contains("entry changed"))
      precondition(pilot.audience([pendingReader.id]) == nil && pilot.vault!.verified(pendingReader))
      pilot.issue = ""
      await SessionCheck.render("workspace-changed-device",short:true)
      try! incomingDocs.connect()
      precondition(pilot.verificationBlock(pendingReader) == nil && pilot.isTrustedReader(pendingReader))
      goBack()
      print("Unverified reader held content and exports until verification, then loaded all four phrases")
      precondition(pilot.incoming.count == 2 && pilot.incoming.allSatisfy(\.live))
      precondition(pilot.incoming.first { $0.id == incomingDocs.room.id }?.title == "The riverside trail")
      precondition(pilot.incoming.contains { $0.date == nil })
      precondition(IncomingSteno.list(incomingDocs.recording,incomingDocs.writer.store.lines.values).isEmpty)
      select(.solo)
      newSteno()
      draft.text = "Studio planning"
      startDraft()
      let mine = book.active!
      try? await Task.sleep(for:.milliseconds(100))
      selectLibrary(.solo)
      precondition(browsingPrivate && mic.active)
      showShared()
      precondition(workspace && !returnToCapture && book.active == mine && mic.active && pilot.broadcasting == nil)
      closeWorkspace()
      precondition(!workspace && browsingPrivate && pilot.roster != nil && book.active == mine)
      await SessionCheck.render("unified-live",dark:true,short:true)
      openFromLibrary(incomingDocs.room.id)
      await SessionCheck.render("unified-reader",compact:true)
      precondition(visibleSharedDocument == incomingDocs.room.id && mic.active && book.active == mine && !pilot.mic.active)
      let beforeReconnect = try! SharedSnapshot(pilot,room:incomingDocs.room.id,live:true)
      pilot.interruptFixture()
      await SessionCheck.render("reader-reconnecting",compact:true)
      precondition(visibleSharedDocument == incomingDocs.room.id && outputSource == nil && searchableSharedLines.isEmpty)
      precondition((try? beforeReconnect.payload()) == nil && mic.active && book.active == mine)
      try! incomingDocs.connect()
      await SessionCheck.render("reader-resumed",compact:true)
      precondition(visibleSharedDocument == incomingDocs.room.id && !pilot.mic.active && !pilot.reconnecting)
      let currentShared = try! await outputSource!.text(timestamps:false)
      precondition(currentShared.contains("wayfinding") && book.active == mine && mic.active)
      SessionCheck.searchQuery = "wayfinding"
      panel = .search
      await SessionCheck.render("unified-find",compact:true)
      precondition(SessionCheck.contentScope == .document(incomingDocs.room.id) && SessionCheck.visibleHits.count == 1)
      panel = nil
      SessionCheck.searchQuery = ""
      goBack()
      precondition(libraryDocument == nil && browsingPrivate && mic.active)
      browsingPrivate = false
      stopTranscript()
      precondition(book.active == nil && !mic.active)
      book.remove(mine)
      print("My transcripts showed the local recorder and two live readers, including before speech")
      showShared()
      await SessionCheck.render("workspace-settings")
      goBack()
      precondition(!workspace && libraryScope == .all)
      showShared(ReaderGroup([],excluding:""))
      precondition(!workspace && libraryScope == .shared && pilot.sharedLibrary.count == 2)
      await SessionCheck.render("reader-overview")
      libraryScope = .mine
      await SessionCheck.render("library-mine")
      libraryScope = .all
      showShared(document:incomingDocs.room.id)
      await SessionCheck.render("reader-page",dark:true)
      precondition(pilot.roster?.joined == nil && !mic.active && !pilot.mic.active)
      let passiveText = SessionCheck.transcript(in:SessionCheck.window.contentView)!
      precondition(passiveText.frame.width > 480 && passiveText.string.contains("wayfinding"))
      let selectedPhrase = incomingDocs.sample!
      let originalSnapshot = try! SharedSnapshot(pilot,room:incomingDocs.room.id,live:true)
      try! access.copyLink(.shared(originalSnapshot))
      SessionCheck.searchQuery = "wayfinding"
      panel = .switcher
      await SessionCheck.render("reader-search")
      precondition(SessionCheck.foundTitles.contains("The riverside trail"))
      panel = .search
      await SessionCheck.render("reader-find")
      let target = UInt64(selectedPhrase.id.prefix(16),radix:16)!
      precondition(SessionCheck.contentScope == .document(incomingDocs.room.id))
      precondition(SessionCheck.visibleHits == [Hit.Key(room:.solo,id:target,document:incomingDocs.room.id)])
      openSearchDocument(incomingDocs.room.id,phrase:target)
      panel = nil
      await SessionCheck.render("reader-found")
      let foundRange = (passiveText.string as NSString).range(of:"wayfinding")
      precondition(foundRange.location != NSNotFound && passiveText.textStorage?.attribute(.backgroundColor,at:foundRange.location,effectiveRange:nil) != nil)
      panel = .switcher
      try! incomingDocs.deliver(selectedPhrase,edit:"The ranger suggested a marker at the first bend.")
      await SessionCheck.render("reader-search-revised")
      precondition(access.sharedRoom == nil && !SessionCheck.foundTitles.contains("The riverside trail"))
      try! incomingDocs.deliver(incomingDocs.writer.store.lines[selectedPhrase.id]!,remove:true)
      precondition(pilot.vault!.isRedacted(room:incomingDocs.room.id,id:selectedPhrase.id))
      let currentPayload = String(decoding:try! originalSnapshot.payload(),as:UTF8.self)
      precondition(!currentPayload.contains("marker at") && !currentPayload.contains("wayfinding"))
      panel = nil
      SessionCheck.searchQuery = ""
      var closedRoster = try! JSONSerialization.jsonObject(with:JSONEncoder().encode(incomingDocs.open)) as! [String:Any]
      closedRoster["version"] = 2
      closedRoster["rooms"] = []
      closedRoster["type"] = "workspace"
      try! pilot.receiveFixture(JSONSerialization.data(withJSONObject:closedRoster))
      selectLibrary(.solo)
      precondition(pilot.incoming.count == 1 && !pilot.incoming[0].live)
      await SessionCheck.render("unified-saved",compact:true)
      pilot.stop()
      precondition(pilot.incoming.isEmpty)
      select(.solo)
      print("Passive reader saw two live Stenos, searched text locally and revoked the agent link on revision")
      BuildFeatures.examples = true
      let staging = folder.appendingPathComponent("mentions")
      try! FileManager.default.createDirectory(at:staging,withIntermediateDirectories:true)
      try! PilotCheck.stage(pilot,folder:staging)
      let readyRoster = pilot.roster!
      var idle = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(readyRoster)) as! [String:Any]
      idle["type"] = "workspace"
      idle["documents"] = 1
      pilot.transport = { command in precondition(command["action"] as? String == "documents") }
      idle["version"] = 2
      idle["rooms"] = []
      try! pilot.receiveFixture(JSONSerialization.data(withJSONObject:idle))
      newSteno(["1"])
      precondition(panel == .newSteno && !mic.active)
      draft.text = "Station reading @le"
      await SessionCheck.render("new-mentions",short:true)
      precondition(draftKey(48) && draft.tags == ["1","2"] && draft.title == "Station reading" && !mic.active)
      await SessionCheck.render("new-tagged",dark:true)
      let computer = MicInput(id:"internal",name:"Built-in microphone")
      let disconnected = InputList(devices:[computer],defaultID:computer.id)
      let countBeforeFailure = book.items.count
      mic.testStart = .waiting
      startDraft()
      precondition(mic.active && panel == .newSteno)
      pilot.interruptFixture()
      mic.simulateInput()
      precondition(!mic.active && book.active == nil && !draft.sharingProblem.isEmpty)
      precondition(draft.tags == ["1","2"] && draft.title == "Station reading")
      try! pilot.receiveFixture(JSONSerialization.data(withJSONObject:idle))
      precondition(pilot.canShare && !pilot.reconnecting)
      print("Workspace loss during mic permission kept the draft and started neither capture nor publication")
      mic.simulateDevices(disconnected,selection:"headset")
      mic.testStart = .missing
      startDraft()
      precondition(!mic.active && !mic.problem.isEmpty && book.active == nil && canStartInHeader)
      precondition(panel == .newSteno && draft.title == "Station reading" && draft.tags == ["1","2"])
      precondition(pilot.broadcasting == nil && pilot.entering == nil && book.items.count == countBeforeFailure)
      await SessionCheck.render("input-disconnected",dark:true,short:true)
      mic.simulateDevices(InputList(devices:[computer,MicInput(id:"headset",name:"Headset")],defaultID:computer.id),selection:"headset")
      precondition(mic.problem.isEmpty && !mic.active && mic.selected?.id == "headset")
      mic.testStart = .denied
      startDraft()
      precondition(mic.denied && !mic.active && panel == .newSteno)
      await SessionCheck.render("input-denied",compact:true)
      goBack()
      precondition(panel == nil && !mic.active && !mic.denied && mic.problem.isEmpty && canStartInHeader)
      newSteno()
      mic.testStart = .waiting
      startDraft()
      precondition(mic.active && panel == .newSteno && book.active == nil)
      let delayedBegin = mic.didBegin
      goBack()
      precondition(!mic.active && panel == nil && book.active == nil)
      delayedBegin()
      precondition(book.active == nil && book.items.count == countBeforeFailure)
      mic.testStart = nil
      print("Mic disconnect, draft, reconnect, permission denial and pending cancel passed")
      newSteno()
      precondition(draft.tags.isEmpty)
      startDraft()
      precondition(book.active != nil && panel == nil && pilot.entering == nil && !pilot.mic.active)
      liveTitle = "Station reading @le"
      let platform = st_ms()
      mic.update(.speech,platform)
      mic.commit("Let’s use the room that looks out over the platform.",platform)
      await SessionCheck.render("meeting-mentions",short:true)
      precondition(pilot.broadcasting == nil)
      stopTranscript()
      precondition(book.items.first?.text == "Station reading")
      book.remove(book.items.first!.id)
      pilot.stop()
      let hosted = try! RecordingFixture(pilot,folder:folder)
      newSteno()
      draft.text = "A walk along the river @map"
      precondition(draftKey(48) && draft.tags == [hosted.reader.id])
      startDraft()
      let recordingID = book.active!
      let instant = st_ms()
      mic.update(.speech,instant)
      mic.commit("Meet at the stone bridge.",instant)
      try! hosted.acknowledge()
      let sent = try! hosted.submitFromRecorder()
      precondition(sent.text == "Meet at the stone bridge." && sent.title == "A walk along the river")
      let recorded = book.children[recordingID]!.first!
      let sharedChange = changeFor(recorded.message,parent:recordingID)
      precondition(sharedChange.sharedLine?.id == sent.id && pilot.broadcasting == recordingID)
      save(sharedChange,"Meet at the wooden bridge.")
      let updated = try! hosted.submitFromRecorder()
      precondition(updated.revision == 2 && book.children[recordingID]?.first?.text == updated.text)
      await SessionCheck.render("recorder-view")
      try! hosted.remove(updated)
      precondition(book.children[recordingID]?.first?.removed == true)
      let cleaned = try! HistoryDB.records(recordingID)
      precondition(cleaned.count == 1 && cleaned[0].removed && cleaned[0].text.isEmpty)
      for (index, phrase) in ["We’ll meet again tomorrow.", "I’ll bring the map."].enumerated() {
        let next = instant + UInt64(index + 1) * 1000
        mic.update(.speech,next)
        mic.commit(phrase,next)
      }
      stopTranscript()
      precondition(pilot.permitsLocalStart && !pilot.canShare && pilot.pendingCount == 2)
      newSteno()
      draft.text = "Second meeting"
      draft.add(hosted.reader)
      startDraft()
      precondition(panel == .newSteno && book.active == nil && !mic.active && pilot.shareWait != nil)
      await SessionCheck.render("new-finishing-share",short:true)
      draft.tags.removeAll()
      startDraft()
      let privateID = book.active!
      precondition(mic.active && privateID != recordingID && pilot.pendingCount == 2)
      _ = try! hosted.submitFromRecorder()
      _ = try! hosted.submitFromRecorder()
      try! hosted.acknowledgeLeave()
      precondition(mic.active && pilot.canShare && pilot.shareWait == nil && pilot.broadcasting == nil)
      print("Private Steno remained available while the previous share drained, second tagged start held")
      stopTranscript()
      pilot.stop()
      book.remove(privateID)
      book.remove(recordingID)
      newSteno()
      draft.text = "The riverside trail"
      startDraft()
      let studyID = book.active!
      let base = st_ms()
      for line in OutlineStudy.sample {
        mic.update(.speech,base+line.entry.ms)
        mic.commit(line.entry.text,base+line.entry.ms)
      }
      try? await Task.sleep(for:.seconds(2))
      await SessionCheck.render("pages")
      await SessionCheck.render("pages-dark",dark:true,compact:true)
      stopTranscript()
      overview = studyID
      await SessionCheck.render("saved-overview")
      await SessionCheck.render("saved-overview-dark",dark:true,short:true)
      precondition(visibleTranscript == studyID && book.active == nil && !mic.active)
      goBack()
      precondition(overview == nil)
      book.remove(studyID)
      await checkAudioShortcuts()
      print("Host quick start, live correction and remote redaction into encrypted local history passed")
      try! FileManager.default.removeItem(at:folder)
      precondition(book.saveNote("Standalone route map"))
      precondition(primaryAction == .startMic && actions.contains(.startMic))
      precondition(Action.startMic.matches("start session") && Action.invite.matches("start"))
      panel = .settings
      await SessionCheck.render("settings")
      panel = .commands
      await SessionCheck.render("commands")
      perform(.startMic)
      precondition(panel == .newSteno && !mic.active)
      await SessionCheck.render("new-private",compact:true)
      startDraft()
      precondition(!handleCaptureKey(SessionCheck.shortcut("n")))
      precondition(panel == nil && mic.active && !actions.contains(.pair))
      let id = book.active!
      precondition(!book.canMark)
      let start = st_ms()
      await SessionCheck.render("listening",compact:true)
      mic.update(.speech, start)
      mic.update(.processing, start)
      precondition(book.saveNote("Trail marker"))
      select(.library)
      precondition(mic.active && book.active == id)
      mic.commit("Take the riverside trail.", start)
      await SessionCheck.render("library")
      await SessionCheck.render("library-dark", dark: true, compact: true)
      let incoming = live[.group]!
      precondition(conversations[incoming] == nil)
      joinDemo(incoming)
      precondition(practicing && messages.first!.entry.ms < 179000 && messages.last!.entry.ms >= 179000)
      precondition(demoMic.isEmpty && mic.active && book.active == id)
      await SessionCheck.render("joined-ink")
      await SessionCheck.render("joined-ink-dark", dark: true, compact: true)
      for _ in 0..<3 { advanceExample() }
      try? await Task.sleep(nanoseconds:2_000_000_000)
      await SessionCheck.render("flow")
      precondition(!messages.contains { $0.author == "You" })
      toggleDemoMic()
      precondition(demoMic.contains(incoming) && messages.last?.author == "You")
      try? await Task.sleep(for:.seconds(2))
      await SessionCheck.render("demo-mic",dark:true)
      toggleDemoMic()
      advanceExample()
      precondition(messages.last?.author != "You" && demoMic.isEmpty && mic.active && book.active == id)
      readingPractice.insert(incoming)
      await SessionCheck.render("reading-ink")
      readingPractice.remove(incoming)
      let visible = messages.count
      select(.library)
      precondition(simulations.contains(incoming))
      joinDemo(incoming)
      precondition(messages.count == visible)
      endDemo()
      precondition(live[.group] == incoming && !simulations.contains(incoming))
      precondition(conversations[incoming]?.count == visible)
      joinDemo(incoming,withMic:true)
      precondition(demoMic.contains(incoming) && mic.active && book.active == id)
      endDemo()
      precondition(demoMic.isEmpty)
      finishDemo(incoming)
      precondition(live[.group] == nil && archives.contains(incoming))
      joinDemo(incoming)
      precondition(room == .library)
      panel = .search
      await SessionCheck.render("search")
      panel = .switcher
      await SessionCheck.render("switcher")
      panel = nil
      try! await Task.sleep(nanoseconds: 100_000_000)
      SessionCheck.searchQuery = "mc lr"
      panel = .switcher
      await SessionCheck.render("group-lookup", compact: true)
      precondition(SessionCheck.foundTitles.first == "Start with Maya and Leo…")
      precondition(SessionCheck.foundTitles.contains("Station meetup"))
      precondition(!SessionCheck.foundTitles.contains("Early departure"))
      precondition(!SessionCheck.foundTitles.contains("Platform change"))
      panel = nil
      SessionCheck.searchQuery = ""
      select(.night)
      await SessionCheck.render("group-transcript", dark: true)
      select(.library)
      precondition(primaryAction == .invite && actions.contains(.invite))
      precondition(handleCaptureKey(SessionCheck.shortcut()))
      precondition(panel == .directory && mic.active && !handleCaptureKey(SessionCheck.shortcut()))
      joinDemo(preview: true)
      let shared = room
      let initial = Room.opening.count
      let total = initial + Room.continuation.count
      precondition(messages.count == initial && practicing && !readingPractice.contains(room))
      precondition(readers(for:shared) == [.maya,.leo,.nora])
      await SessionCheck.render("practice-compact",dark:true,short:true)
      advanceExample()
      precondition(messages.count == initial + 1 && messages.last?.author == "Leo")
      advanceExample()
      for _ in Room.continuation.dropFirst(2) { advanceExample() }
      precondition(nextExample == nil && messages.count == total)
      for (a, b) in zip(messages, messages.dropFirst()) {
        precondition(a.entry.ms < b.entry.ms && a.entry.unixMS < b.entry.unixMS)
      }
      precondition(messages.last?.entry.ms == 172000)
      advanceExample()
      precondition(messages.count == total)
      await SessionCheck.render("audience-end", compact: true)
      panel = nil
      await SessionCheck.render("practice")
      perform(.showLive)
      precondition(readingPractice.contains(shared))
      await SessionCheck.render("practice-open")
      perform(.hideLive)
      precondition(!readingPractice.contains(room))
      select(.library)
      precondition(primaryAction == .showLive && !archives.contains(shared))
      perform(.showLive)
      precondition(room == shared && practicing)
      endDemo()
      precondition(current == nil && archives.contains(shared))
      select(shared)
      precondition(!practicing && readers(for:shared) == [.maya,.leo,.nora] && messages.count == total)
      select(.solo)
      precondition(mic.active && book.active == id)
      for row in Moment.fixtures().prefix(13) where row.entry.speech {
        let onset = start + 3000 + row.entry.ms
        mic.update(.speech, onset)
        mic.commit(row.entry.text, onset)
      }
      book.markCurrent()
      precondition(book.currentMarked && book.marks[id]?.count == 1)
      mic.update(.speech, start + 58000)
      book.markCurrent()
      precondition(book.currentMarked && book.waitingMarks.contains(start + 58000))
      precondition(!book.expanded.contains(id))
      try! book.setPeople(["Maya Chen", "Leo Rivera"], for: id)
      precondition(book.items.first?.people == ["Maya Chen", "Leo Rivera"])
      // Legacy private labels remain searchable but no longer have a capture control.
      precondition(!actions.contains(where:{ $0.label.contains("People") }))
      precondition(book.active == id && mic.active)
      await SessionCheck.render("notebook")
      precondition(SessionCheck.transcript(in: SessionCheck.window.contentView) == nil)
      await SessionCheck.render("notebook-dark", dark: true, compact: true)
      precondition(actions.contains(.threadLink) && Action.threadLink.matches("agent link"))
      perform(.threadLink)
      precondition(panel == .threadLink)
      await SessionCheck.render("thread-link", compact: true)
      await SessionCheck.render("thread-link-dark", dark: true)
      try! access.copyLink(.personal(id))
      panel = nil
      let link = access.testClipboard!
      precondition(link.hasPrefix("steno://thread/") && link.count == 103 && !link.contains(" "))
      precondition(access.live && access.transcript == id)
      await SessionCheck.render("thread-link-copied", compact: true)
      book.toggle(book.items.first { $0.id == id }!)
      goBack()
      precondition(!book.expanded.contains(id) && !browsingPrivate && mic.active && book.active == id)
      goBack()
      precondition(browsingPrivate && mic.active && book.active == id)
      browsingPrivate = false
      book.toggle(book.items.first { $0.id == id }!)
      await SessionCheck.render("notes")
      precondition(primaryAction == .pauseMic)
      let view = SessionCheck.transcript(in: SessionCheck.window.contentView)!
      precondition(view.string.hasSuffix("\u{00a0}…") && !view.string.contains("Trail marker"))
      let end = (view.string as NSString).range(of: "climb to the ridge.", options:.backwards).location
      view.setSelectedRange(NSRange(location: 5, length: end - 5))
      let copied = SessionCheck.checkCopy(view)
      precondition(copied.contains("\n") && copied.contains("past the old mill"))
      await SessionCheck.render("selection")
      mic.commit("Last sentence.", start + 58000)
      precondition(book.waitingMarks.isEmpty && book.marks[id]?.last?.text == "Last sentence.")
      mic.update(.speech, start + 62000)
      book.markCurrent()
      mic.commit("", start + 62000)
      precondition(book.waitingMarks.isEmpty && book.marks[id]?.count == 2)
      try! await Task.sleep(nanoseconds: 220_000_000)
      precondition(view.string.hasSuffix("Last sentence.") && SessionCheck.checkCopy(view) == copied)
      view.setSelectedRange(NSRange(location: 0, length: 0))
      precondition(handleZoomKey(SessionCheck.shortcut("+")) && zoom == 1)
      precondition(handleZoomKey(SessionCheck.shortcut("-")) && zoom == 0)
      for _ in 0..<4 { _ = handleZoomKey(SessionCheck.shortcut("+")) }
      await SessionCheck.render("compact", compact: true)
      precondition(handleZoomKey(SessionCheck.shortcut("0")) && zoom == 0)
      precondition(handleCaptureKey(SessionCheck.shortcut()))
      precondition(!mic.active && book.active == id && primaryAction == .resumeMic)
      precondition(SessionCheck.heldAssertions() == 0)
      precondition(handleCaptureKey(SessionCheck.shortcut()))
      precondition(mic.active && book.active == id)
      precondition(SessionCheck.heldAssertions() == 1)
      let whole = TranscriptCopy.text(try! HistoryDB.transcript(id))
      precondition(whole.contains("Trail marker") && whole.contains("Last sentence.") && !whole.contains("Window seat"))
      print("Native multi-paragraph selection, selection during append, full copy and capture commands passed")
      stopTranscript()
      precondition(!mic.active && book.active == nil && !book.expanded.contains(id))
      precondition(SessionCheck.heldAssertions() == 0)
      precondition(book.items.first { $0.id == id }?.markCount == 2)
      await SessionCheck.render("finished")
      precondition(!actions.contains(.threadLink) && access.transcript == nil && access.testClipboard == nil)
      let finished = book.items.first { $0.id == id }!
      sharing = finished
      panel = .agent
      await SessionCheck.render("agent-consent")
      try! access.copyLink(.finished(finished))
      panel = nil
      precondition(access.transcript == id && !access.live)
      await SessionCheck.render("agent-access", dark: true, compact: true)
      access.revoke()
      precondition(access.transcript == nil)
      try! HistoryDB.open(file.path, key, false)
      book.activate()
      let directory = try! PeopleIndex.load()
      precondition(directory.ranked("lr mc") == [id])
      openPeople([])
      precondition(panel == nil)
      let restored = try! HistoryDB.call("marks", id: id).rows!
      precondition(restored.count == 2 && restored.last?.text == "Last sentence.")
      book.reveal(restored.last!)
      await SessionCheck.render("marked")
      let marked = restored.last!
      book.edit(marked.id, parent: id, text: "Final correction.")
      precondition(book.marks[id]?.last?.text == "Final correction.")
      book.redact(marked.id, parent: id)
      precondition(book.marks[id]?.count == 1 && book.items.first { $0.id == id }?.markCount == 1)
      book.rename(id, "Saturday route")
      SessionCheck.searchQuery = "my lo"
      panel = .switcher
      await SessionCheck.render("people-lookup", compact: true)
      precondition(SessionCheck.foundTitles == ["Saturday route"])
      let commandReturn = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: SessionCheck.window.windowNumber,
        context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
      let handled = SessionCheck.window.performKeyEquivalent(with: commandReturn)
      await SessionCheck.render("people-link", compact: true)
      precondition(handled && panel == .agent && sharing?.id == id && access.transcript == nil, "Thread link shortcut")
      panel = nil
      try! await Task.sleep(nanoseconds: 100_000_000)
      SessionCheck.searchQuery = "trail"
      panel = .search
      await SessionCheck.render("personal-search", compact: true)
      precondition(SessionCheck.visibleHits.count >= 2 && SessionCheck.visibleHits.allSatisfy { $0.room == .solo })
      panel = nil
      SessionCheck.searchQuery = ""
      try! await Task.sleep(nanoseconds: 100_000_000)
      SessionCheck.person = "Maya Chen"
      panel = .search
      await SessionCheck.render("personal-by-person", dark: true, compact: true)
      precondition(SessionCheck.visibleHits.contains(Hit.Key(room: .solo, id: restored.first!.id)))
      panel = nil
      SessionCheck.person = nil
      try! book.setPeople([], for: id)
      let cleared = try! PeopleIndex.load()
      precondition(cleared.threads.isEmpty && book.items.first?.people == [])
      let rows = try! HistoryDB.call("search", text: "Trail").rows!
      let library: [Room: [Message]] = [.solo: rows.map(\.message)]
      for word in ["Off limits", "Carriage C", "bakery"] {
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
      precondition(stalePhrase)
      stalePhrase = false
      try! HistoryDB.open(file.path, key, false)
      let final = try! HistoryDB.call("page", id: id).rows!
      precondition(final.first { $0.id == record.id }!.removed)
      let sanitized = TranscriptCopy.text(try! HistoryDB.transcript(id))
      precondition(!sanitized.contains("Trail marker") && !sanitized.contains("Edited waypoint"))
      // Exercise an actual AppKit field editor, including rapid reopen after
      // Escape. Wait on the responder, not on an assumed rendering delay.
      var slowest = Duration.zero
      for attempt in 1...12 {
        let began = ContinuousClock.now
        precondition(handleCaptureKey(SessionCheck.shortcut("n")))
        precondition(panel == .newSteno && !mic.active)
        var titleEditor:NSTextView?
        while began.duration(to:.now) < .milliseconds(700) {
          if let editor = SessionCheck.window.firstResponder as? NSTextView, editor.isFieldEditor,
             editor.string.isEmpty {
            titleEditor = editor
            break
          }
          try? await Task.sleep(for:.milliseconds(5))
        }
        guard let titleEditor else { fatalError("Command-N lost focus on attempt \(attempt)") }
        slowest = max(slowest,began.duration(to:.now))
        titleEditor.insertText("Field review",replacementRange:titleEditor.selectedRange())
        try? await Task.sleep(for:.milliseconds(35))
        precondition(draft.text == "Field review" && !mic.active)
        if attempt < 12 {
          goBack()
          precondition(panel == nil && !mic.active)
          try? await Task.sleep(for:.milliseconds(45))
        }
      }
      print("Command-N accepted typing on 12 consecutive opens. Longest wait for title field \(slowest)")
      startDraft()
      precondition(panel == nil && mic.active && book.items.first?.text == "Field review")
      let long = book.active!
      for (n, row) in Moment.fixtures().enumerated() {
        book.append("Line " + String(n + 1) + ". " + row.entry.text, ms: st_ms() + row.entry.ms)
      }
      SessionCheck.searchQuery = "Line 25"
      panel = .search
      await SessionCheck.render("live-find")
      precondition(SessionCheck.contentScope == .transcript(long) && !SessionCheck.visibleHits.isEmpty)
      panel = nil
      SessionCheck.searchQuery = ""
      book.toggle(book.items.first { $0.id == long }!)
      await SessionCheck.render("live-bottom")
      let first = book.children[long]!.reversed().dropFirst(20).first!
      book.reveal(first)
      await SessionCheck.render("live-scroll")
      precondition(SessionCheck.transcript(in: SessionCheck.window.contentView) != nil)
      stopTranscript()
      precondition(book.items.first { $0.id == long }?.text == "Field review")
      try! await checkImmediateReopen()
      try! await checkLongSearch()
      select(.library)
      joinDemo(preview:true)
      precondition(practicing && !mic.active && !mic.finishing)
      let passages = Moment.fixtures().filter { $0.entry.speech }
      let map = PassageMap(passages,width:680)
      precondition(map.blocks.map(\.first.id) == Moment.group(passages).map(\.id))
      precondition(PassageMap([],width:100).nearest(40) == nil && map.nearest(0) == nil)
      for block in map.blocks { precondition(map.nearest(block.center)?.id == block.first.id) }
      let condensed = PassageMap(OutlineStudy.sample,width:260,fromStart:true).blocks.flatMap(\.targets)
      precondition(condensed.first?.id == OutlineStudy.sample.first?.id && condensed.last?.id == OutlineStudy.sample.last?.id)
      precondition(zip(condensed,condensed.dropFirst()).allSatisfy { $0.entry.ms < $1.entry.ms })
      let dense = PassageMap(passages,width:44)
      precondition(dense.blocks.count == 4 && dense.blocks.first?.first.id == passages.first?.id)
      let weights = SpeakerWash(messages,names:["You","Maya","Leo"]).weights
      precondition(abs(weights.reduce(0,+)-1) < 0.001 && weights[2] > weights[0])
      await SessionCheck.render("stage-idle")
      advanceExample()
      try? await Task.sleep(nanoseconds:2_100_000_000)
      await SessionCheck.render("stage-demo")
      await SessionCheck.render("stage-short",short:true)
      advanceExample()
      try? await Task.sleep(nanoseconds:2_400_000_000)
      await SessionCheck.render("stage-night",dark:true)
      await SessionCheck.render("stage-day")
      readingPractice.insert(room)
      await SessionCheck.render("stage-reading")
      await SessionCheck.render("stage-reading-dark",dark:true)
      let full = SessionCheck.transcript(in:SessionCheck.window.contentView)!
      precondition(full.string.contains("see a trail junction") && full.string.contains("Maya Chen"))
      full.selectAll(nil)
      precondition(SessionCheck.checkCopy(full).contains("One more zoom level"))
      perform(.hideLive)
      precondition(!readingPractice.contains(room) && !mic.active)
      for _ in Room.continuation.dropFirst(2) { advanceExample() }
      perform(.showLive)
      await SessionCheck.render("review-end")
      await SessionCheck.render("review-compact",dark:true,short:true)
      perform(.hideLive)
      let longText = String(repeating:"We can meet in front of the station, by the little bookshop. ",count:6)
      let excerpt = ReadingExcerpt.ending(longText,width:560,size:44,lines:2)
      precondition(excerpt.hasPrefix("… ") && longText.contains(excerpt.dropFirst(2)) && excerpt.hasSuffix("bookshop."))
      conversations[room, default:[]].append(Message(entry:Entry(id:999,ms:186000,unixMS:messages.last!.entry.unixMS+14000,
        pending:false,text:longText,speech:true),author:"Leo"))
      zoom = 7
      try? await Task.sleep(nanoseconds:2_800_000_000)
      await SessionCheck.render("stage-zoom",short:true)
      zoom = 0
      endDemo()
      select(.solo)
      await checkLibrary()
      print("Escape preserved shared membership and active recording, closed overlays and collapsed history")
      try! FileManager.default.removeItem(at: file)
      print("Mounted UI passed: pending speech → join → leave → return → stop → reopen → search → edit → redact")
      exit(0)
    }
  }
}
