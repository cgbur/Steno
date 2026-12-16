import SwiftUI
import AVFoundation

struct Entry: Decodable, Identifiable {
  let id, ms, unixMS: UInt64
  let pending: Bool
  let text: String
  let speech: Bool

  static func read(_ query: String = "") -> [Entry] {
    let ptr = st_rows(query)
    defer { st_free(ptr) }
    return (try? JSONDecoder().decode([Entry].self, from: Data(bytes: ptr, count: strlen(ptr))))
      ?? []
  }
}

func clock(_ ms: UInt64) -> String {
  let seconds = Int(ms / 1000)
  return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
}

@main struct Steno: App {
  @AppStorage("appearance") var appearance = Appearance.auto
  @ViewState private var panel: Panel?
  init() {
    st_reset()
    #if STENO_UI_CHECK
    SessionCheck.run()
    #endif
    if CommandLine.arguments.contains("--test-audio") {
      do { try checkAudio(Array(CommandLine.arguments.dropFirst(2))); exit(0) }
      catch { print(error.localizedDescription); exit(1) }
    }
    if CommandLine.arguments.contains("--check-keychain") {
      do { try HistoryDB.checkKeychain(); exit(0) }
      catch { print("Disposable Keychain check failed: \(error)"); exit(1) }
    }
    if CommandLine.arguments.contains("--check") {
      st_add("Typed ✓", false, 0)
      st_add("Speech fixture", true, 0)
      precondition(Entry.read().count == 2)
      let result = Entry.read("SPEECH")
      precondition(result.count == 1 && result[0].speech)
      st_redact(result[0].id)
      precondition(Entry.read().map(\.text) == ["Typed ✓"])
      st_end()
      st_reset()
      precondition(Entry.read().isEmpty)
      do { try HistoryDB.check(); try Notebook.check() }
      catch { print("History check failed: \(error)"); exit(1) }
      Moment.check()
      InputList.check()
      Hit.check()
      let examples = Message.examples()
      precondition(!Calendar.current.isDate(examples.first!.date, inSameDayAs: examples.last!.date))
      print("Search, date boundary and Swift / Rust passed. Relay ready =", st_probe())
      exit(0)
    }
  }
  var body: some Scene {
    Window("Steno", id: "solo") {
      SessionView(panel: $panel).preferredColorScheme(appearance.scheme)
        .onChange(of: appearance, initial: true) { _, choice in NSApp.appearance = choice.native }
    }
      .defaultSize(width: 1180, height: 780)
      .windowStyle(.hiddenTitleBar)
      .commands {
        CommandGroup(replacing: .appSettings) {
          Button("Settings…") { panel = .settings }.keyboardShortcut(",")
          Button("Command Palette…") { panel = .commands }.keyboardShortcut("p", modifiers: [.command, .shift])
          Button("Content…") { panel = .search }.keyboardShortcut("f")
          Button("Conversations…") { panel = .switcher }.keyboardShortcut("k")
        }
      }
  }
}

// Select the property wrapper on Command Line Tools without SwiftUIMacros.
typealias ViewState<Value> = SwiftUI.State<Value>

struct SessionView: View {
  @ViewState private var room: Room = CommandLine.arguments.contains("--demo") ? .night : .solo
  @ViewState private var conversations = Dictionary(uniqueKeysWithValues:
    Room.all.map { ($0, Library.seed($0)) })
  @ViewState private var readingPractice = Set<Room>()
  @ViewState private var simulations = Set<Room>()
  private var practicing: Bool { simulations.contains(room) }
  @ViewState private var correction: Correction?
  @ViewState private var drafts: [Room: String] = [:]
  @ViewState private var literal = false
  @ViewState private var slashIndex = 0
  @StateObject private var book = Notebook()
  private var draft: String { drafts[room] ?? "" }
  private var draftBinding: Binding<String> {
    let owner = room
    return Binding(get: { drafts[owner] ?? "" }, set: { drafts[owner] = $0; slashIndex = 0; literal = false })
  }
  private var suggestions: [ChatCommand] {
    guard !literal && panel == nil && typing else { return [] }
    return ChatCommand.matches(draft, demo: demo && !practicing)
  }
  private var history: [Room] {
    let simulated = conversations.keys.filter { $0.destination == destination && $0.simulatedAt != nil }
      .sorted { $0.simulatedAt! > $1.simulatedAt! }
    return simulated + Room.list(destination).filter { !$0.isThread }
  }
  @ViewState private var highlight: UInt64?
  @ViewState private var jumpToken = UUID()
  private var demo: Bool { room != .solo }
  private var destination: Destination { room.destination }
  private var messages: [Message] { conversations[room] ?? [] }
  @ViewState private var keyMonitor: Any?
  @AppStorage("largeTranscript") private var large = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ViewState private var ending = false
  @StateObject var mic = Microphone()
  @FocusState private var typing: Bool
  @Binding var panel: Panel?
  @AppStorage("appearance") var appearance = Appearance.auto
  private let accent = Color.accentColor
  private var primaryAction: Action? {
    if demo { return practicing ? nil : .invite }
    guard book.ready, !ending, !mic.finishing else { return nil }
    if mic.active { return .pauseMic }
    return book.active == nil ? .startMic : .resumeMic
  }

  private var actions: [Action] {
    var available: [Action] = [.settings, .find]
    available += [.switcher, demo ? .solo : .demo]
    if let primaryAction { available.append(primaryAction) }
    if !demo && book.ready { available.append(.compose) }
    if (mic.active || book.active != nil) && !ending { available.append(.stopMic) }
    return available + Appearance.allCases.map(Action.theme)
  }

  func select(_ target: Room) {
    room = target
    highlight = nil
    literal = false
    slashIndex = 0
    if !demo { book.open() }
    DispatchQueue.main.async { typing = !demo || room.isThread || practicing }
  }

  func perform(_ action: Action) {
    panel = nil
    switch action {
    case .switcher: panel = .switcher
    case .settings: panel = .settings
    case .find: panel = .search
    case .compose: DispatchQueue.main.async { typing = true }
    case .demo: select(.night)
    case .solo: select(.solo)
    case .theme(let choice): appearance = choice
    case .invite, .startMic, .resumeMic, .pauseMic:
      guard action == primaryAction, correction == nil else { return }
      if action == .invite { panel = .invite }
      else if action == .pauseMic { mic.stop() }
      else { mic.start() }
    case .stopMic: stopTranscript()
    }
  }

  func stopTranscript() {
    ending = true
    mic.stop { book.finish(); ending = false }
  }
  func run(_ command: ChatCommand) {
    guard suggestions.contains(command) else { return }
    draftBinding.wrappedValue = ""
    panel = command == .start ? .invite : command == .history ? .history : .search
  }

  func send() {
    if suggestions.indices.contains(slashIndex) { run(suggestions[slashIndex]); return }
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    if demo {
      guard room.isThread || practicing else { return }
      let now = Date()
      let ms = room.simulatedAt.map { UInt64(max(1, now.timeIntervalSince($0)) * 1000) } ?? 0
      let entry = Entry(id: (messages.last?.id ?? 0) + 1, ms: ms,
        unixMS: UInt64(now.timeIntervalSince1970 * 1000), pending: false, text: text, speech: false)
      conversations[room, default: []].append(Message(entry: entry, author: "You"))
    } else {
      guard !ending, (!mic.active || book.active != nil), book.saveNote(text) else { return }
    }
    draftBinding.wrappedValue = ""
    typing = true
  }

  func edit(_ message: Message, parent: UInt64? = nil) {
    guard message.canRedact else { return }
    correction = Correction(room: room, message: message, parent: parent)
  }

  func save(_ change: Correction, _ text: String) {
    let owner = change.room
    let id = change.id
    if owner == .solo { book.edit(id, parent: change.parent, text: text); return }
    guard let index = conversations[owner]?.firstIndex(where: { $0.id == id }),
          let replacement = conversations[owner]?[index].corrected(text) else { return }
    conversations[owner]?[index] = replacement
  }

  func redact(_ message: Message) {
    guard message.canRedact else { return }
    if demo {
      guard let index = conversations[room]?.firstIndex(where: { $0.id == message.id }) else { return }
      conversations[room]?[index] = message.erased
    }
    highlight = nil
  }

  func joinDemo(preview: Bool = false) {
    guard demo && !practicing else { return }
    let start = Date().addingTimeInterval(preview ? -120 : 0)
    let target = Room(destination: destination, day: nil, simulatedAt: start)
    conversations[target] = preview ? Room.practice(start) : target.simulation()
    panel = nil
    select(target)
    simulations.insert(target)
  }

  func endDemo() {
    let target = room.home
    simulations.remove(room)
    readingPractice.remove(room)
    select(target)
  }

  func handleCaptureKey(_ event: NSEvent) -> Bool {
    guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift],
      event.charactersIgnoringModifiers?.lowercased() == "r", panel == nil, correction == nil,
      let action = primaryAction else { return false }
    if !event.isARepeat { perform(action) }
    return true
  }

  var header: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        if demo { Avatar(name: destination.rawValue) }
        VStack(alignment: .leading, spacing: 3) {
          Text(room.name).font(.title.bold()).lineLimit(1)
          if room.isThread {
            Text(room.isDM ? destination.handle + " · Private DM · Demo" : "Group chat · Demo").foregroundStyle(.secondary)
          } else if demo {
            Text(practicing ? "Simulated session · No audio" : "Demo · " + room.title + " · " + room.label)
              .foregroundStyle(.secondary)
          }
        }
        Spacer()
        if practicing && readingPractice.contains(room) {
          Button("Hide transcript") { readingPractice.remove(room) }
        }
        if demo ? !room.isThread && (!practicing || readingPractice.contains(room)) : book.ready && !book.expanded.isEmpty {
          if demo {
            Button { TranscriptCopy.copy(messages) } label: {
              Image(systemName: "doc.on.doc")
            }.help("Copy Transcript")
          }
          Button { large.toggle() } label: {
            Image(systemName: "textformat.size").foregroundStyle(large ? Color.accentColor : Color.primary)
          }.help(large ? "Use regular transcript text" : "Enlarge transcript text")
        }
        if demo {
          if practicing {
            Button("End simulation", action: endDemo).buttonStyle(.borderedProminent)
          } else {
            Button("Start Session") { if panel == nil { perform(.invite) } }
              .buttonStyle(.borderedProminent).help("Preview a demo invitation (⇧⌘R)")
          }
        }
      }
      if demo && !practicing {
        HStack {
          if !room.isThread {
            Button(destination.isPerson ? "Back to DM" : "Back to group") { select(room.home) }
          }
          Button { panel = .history } label: {
            Label("Session History", systemImage: "clock.arrow.circlepath")
          }
        }
      }
    }.padding(.vertical, 16)
  }

  func timeline(wide: Bool) -> some View {
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 12) {
          Color.clear.frame(height: 0).id("top")
          let items = messages
          if room.isThread {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, message in
              VStack(spacing: 12) {
                if index == 0 || !Calendar.current.isDate(message.date, inSameDayAs: items[index - 1].date) {
                  HStack {
                    Rectangle().fill(.quaternary).frame(height: 1)
                    Text(message.date, style: .date).font(.caption.weight(.medium)).foregroundStyle(.secondary).fixedSize()
                    Rectangle().fill(.quaternary).frame(height: 1)
                  }.padding(.vertical, 5)
                }
                DirectRow(message: message, highlighted: highlight == message.id, edit: { edit(message) }) { redact(message) }
              }.id(message.id)
            }
          } else if practicing, !readingPractice.contains(room), let start = room.simulatedAt {
            VoiceEntry(title: "Practice session", date: start) { readingPractice.insert(room) }
            ForEach(items.filter { !$0.entry.speech && $0.fixture == nil }) { note in
              WrittenNote(message: note, personal: false, edit: { edit(note) }, remove: { redact(note) }).id(note.id)
            }
          } else {
            TranscriptPage(blocks: Moment.group(items), wide: wide,
              highlight: highlight, edit: { edit($0) }, redact: redact)
          }
          Color.clear.frame(height: 1).id("bottom")
        }.padding(.bottom, 16).padding(.trailing, 16)
      }
      .onAppear { if room.isThread { reader.scrollTo("bottom") } }
      .onChange(of: messages.count) { _, _ in
        if panel == nil && highlight == nil && (!demo || room.isThread || practicing) {
          reader.scrollTo("bottom")
        }
      }
      .onChange(of: room) { _, _ in
        if highlight == nil {
          if demo && !room.isThread { reader.scrollTo("top", anchor: .top) }
          else { reader.scrollTo("bottom") }
        }
      }
      .onChange(of: jumpToken) { _, _ in
        if let highlight {
          let id = room.isThread ? highlight : Moment.anchor(for: highlight, in: Moment.group(messages))
          DispatchQueue.main.async { reader.scrollTo(id, anchor: .center) }
        }
      }
    }
  }

  var chatField: some View {
    TextField(demo ? "Write to " + room.name + " · Demo" : book.active == nil ? "Write a standalone note…" : "Add to this transcript…", text: draftBinding)
      .textFieldStyle(.plain).font(.system(size: 15)).focused($typing).onSubmit(send).id(room)
      .onKeyPress(.downArrow) {
        guard !suggestions.isEmpty else { return .ignored }
        slashIndex = (slashIndex + 1) % suggestions.count
        return .handled
      }
      .onKeyPress(.upArrow) {
        guard !suggestions.isEmpty else { return .ignored }
        slashIndex = (slashIndex + suggestions.count - 1) % suggestions.count
        return .handled
      }
  }

  @ViewBuilder var slashMenu: some View {
    if !suggestions.isEmpty {
      VStack(spacing: 4) {
        ForEach(Array(suggestions.enumerated()), id: \.element) { i, command in
          Button { run(command) } label: {
            HStack {
              Text(command.rawValue).monospaced().bold()
              Text(command.hint).foregroundStyle(.secondary)
              Spacer()
              if slashIndex == i { Text("↩") }
            }.padding(7).contentShape(Rectangle())
              .background(i == slashIndex ? Color.accentColor.opacity(0.14) : .clear,
                          in: RoundedRectangle(cornerRadius: 7))
          }.buttonStyle(.plain)
        }
        Text("Escape keeps the literal text").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  var demoComposer: some View {
    VStack(spacing: 8) {
      slashMenu
      HStack {
        chatField
        Button("Add locally", action: send)
          .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }.padding(12).background(.background, in: RoundedRectangle(cornerRadius: 14))
      .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary))
  }

  private var micButton: some View {
    let label = mic.active ? "Pause" : !mic.problem.isEmpty ? "Retry" : book.active == nil ? "Start" : "Resume"
    return Button {
      if panel == nil, let primaryAction { perform(primaryAction) }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: mic.active ? "pause.fill" : "mic.fill")
        Text(label)
      }.fontWeight(.medium).padding(.horizontal, 10).frame(height: 30)
        .foregroundStyle(mic.active ? Color.primary : Color.white)
        .background(mic.active ? Color.secondary.opacity(0.1) : Color.accentColor, in: Capsule())
    }.buttonStyle(.plain).fixedSize().disabled(mic.finishing)
      .help(label + " transcript (⇧⌘R)")
  }

  private var micInput: some View {
    let speaking = mic.active && mic.status == Activity.speech.rawValue
    return Button { panel = .settings } label: {
      HStack(spacing: 3) {
        if mic.active || mic.finishing {
          Image(systemName: speaking ? "waveform" : "mic.fill")
            .foregroundStyle(mic.active ? Color.red : Color.secondary)
            .frame(width: 26, height: 26)
            .background(Color.red.opacity(speaking ? 0.12 : 0), in: Circle())
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: speaking)
        }
        Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
      }.frame(minWidth: 18, minHeight: 28).contentShape(Rectangle())
    }.buttonStyle(.plain).help(mic.deviceLabel + (mic.active ? " · " + mic.status : " · Choose microphone"))
      .accessibilityLabel("Microphone · " + mic.deviceLabel + " " + mic.status)
  }

  var composer: some View {
    VStack(alignment: .leading, spacing: 9) {
      if mic.finishing || (mic.active && book.active == nil) {
        Text(mic.status).foregroundStyle(.secondary)
      }
      if !mic.problem.isEmpty {
        Label(mic.problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
      }
      if mic.denied {
        Link("Open Microphone settings", destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
      }
      slashMenu
      HStack(spacing: 8) {
        micButton
        if book.active != nil {
          Button(action: stopTranscript) {
            Image(systemName: "stop.fill").foregroundStyle(.red).frame(width: 28, height: 28)
              .background(Color.red.opacity(0.09), in: Circle())
          }.buttonStyle(.plain).disabled(ending || mic.finishing).help("Stop transcript").accessibilityLabel("Stop transcript")
        }
        micInput
        Divider().frame(height: 21).padding(.horizontal, 4)
        chatField.disabled(mic.active && book.active == nil)
        Button(action: send) {
          Image(systemName: "arrow.up.circle.fill").font(.system(size: 26))
            .foregroundStyle(draft.isEmpty ? Color.secondary : accent)
        }.buttonStyle(.plain).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          .disabled(mic.active && book.active == nil).help("Save note (Return)")
      }.padding(11)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.quaternary))
    }.padding(.top, 12).padding(.bottom, 20)
  }

  func detail(wide: Bool) -> some View {
    VStack(spacing: 0) {
      header
      Divider()
      if demo {
        timeline(wide: wide)
        if room.isThread || practicing { demoComposer.padding(.bottom, 18) }
      } else if book.ready {
        NotesView(book: book, captureTitle: mic.finishing ? "Finishing…" : mic.active ? "Transcribing" : "Paused",
                  wide: wide, edit: edit)
        composer.disabled(ending)
      } else if book.problem.isEmpty {
        ProgressView("Opening encrypted notes…").frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        VStack(spacing: 14) {
          Image(systemName: "lock.trianglebadge.exclamationmark").font(.largeTitle)
          Text(book.problem).multilineTextAlignment(.center)
          Button("Retry") { book.open() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.padding(.horizontal, 22)
  }

  @ViewBuilder var overlay: some View {
    if let panel, panel != .settings {
      ZStack {
        Color.clear.contentShape(Rectangle()).onTapGesture { self.panel = nil }
        Group {
          if panel == .search || panel == .switcher {
            SearchPane(panel: $panel, room: room, select: select,
                       library: conversations.filter { $0.key != .solo },
                       notes: book, reveal: { record in book.reveal(record); self.panel = nil }) { hit in
              select(hit.room)
              if simulations.contains(hit.room) { readingPractice.insert(hit.room) }
              highlight = hit.message.id
              jumpToken = UUID()
              self.panel = nil
            } close: { self.panel = nil }
          } else if panel == .invite {
            Invite(destination: destination, join: { joinDemo() }) { self.panel = nil }
          } else if panel == .history {
            SessionHistory(rooms: history, current: room) { target in
              self.panel = nil
              if let target { select(target) }
            }
          } else {
            CommandPalette(actions: actions, perform: perform)
          }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.quaternary))
        .shadow(color: .black.opacity(0.18), radius: 22, y: 8)
      }
    }
  }

  var body: some View {
    HStack(spacing: 0) {
      Sidebar(room: room, mic: mic, hasTranscript: book.active != nil,
              stop: stopTranscript, storageFailed: !book.problem.isEmpty, select: select, panel: $panel)
      Divider()
      GeometryReader { geometry in
        detail(wide: geometry.size.width >= 790 && !room.isThread)
          .frame(maxWidth: 1160).frame(maxWidth: .infinity)
      }
    }.frame(minWidth: 740, minHeight: 540)
      .allowsHitTesting(panel == nil).accessibilityHidden(panel != nil)
      .overlay { overlay }
      .sheet(item: $correction) { change in
        CorrectionSheet(correction: change) { save(change, $0) }
      }
      .sheet(isPresented: Binding(get: { panel == .settings }, set: { if !$0 { panel = nil } })) {
        Preferences(mic: mic).onExitCommand { panel = nil }
      }
      .onAppear {
        // Window shortcuts also work when no SwiftUI control has focus.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
          guard event.window == NSApp.keyWindow, event.window?.sheetParent == nil,
            event.window?.attachedSheet == nil else { return event }
          if handleCaptureKey(event) { return nil }
          guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
          else { return event }
          if event.keyCode == 48 && (panel == .search || panel == .switcher) {
            panel = panel == .search ? .switcher : .search
            return nil
          }
          if event.keyCode == 53 {
            if panel != nil { panel = nil }
            else if !suggestions.isEmpty { literal = true }
            else { typing = false; highlight = nil }
            return nil
          }
          if event.characters == "/", panel == nil,
            !(event.window?.firstResponder is NSTextView) {
            panel = .search
            return nil
          }
          return event
        }
        book.connect(mic)
        #if STENO_UI_CHECK
        runFixtures()
        #else
        mic.refreshInputs()
        if !demo { book.open() }
        if demo && CommandLine.arguments.contains("--practice") { joinDemo(preview: true) }
        typing = !demo
        #endif
      }
      .onChange(of: book.ready) { _, ready in if ready && !demo { typing = true } }
      .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
        .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification),
               NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
        .receive(on: DispatchQueue.main)) { _ in mic.refreshInputs() }
      .onDisappear {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if book.active != nil || mic.active { stopTranscript() }
      }
  }
}
