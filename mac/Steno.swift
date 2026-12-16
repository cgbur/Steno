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
    if CommandLine.arguments.contains("--test-audio") {
      do { try checkAudio(Array(CommandLine.arguments.dropFirst(2))); exit(0) }
      catch { print(error.localizedDescription); exit(1) }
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
  @ViewState private var practice: Room?
  @ViewState private var drafts: [Room: String] = [:]
  @ViewState private var literal = false
  @ViewState private var slashIndex = 0
  @ViewState private var markers: [Message] = []
  private var draft: String { drafts[room] ?? "" }
  private var draftBinding: Binding<String> {
    Binding(get: { draft }, set: { drafts[room] = $0; slashIndex = 0; literal = false })
  }
  private var suggestions: [ChatCommand] {
    guard !literal && panel == nil && typing else { return [] }
    return ChatCommand.matches(draft, demo: demo && practice == nil)
  }
  private var history: [Room] {
    let simulated = conversations.keys.filter { $0.destination == destination && $0.simulatedAt != nil }
      .sorted { $0.simulatedAt! > $1.simulatedAt! }
    return simulated + Room.list(destination).filter { !$0.isDM }
  }
  @ViewState private var highlight: UInt64?
  @ViewState private var jumpToken = UUID()
  private var demo: Bool { room != .solo }
  private var destination: Destination { room.destination }
  private var library: [Room: [Message]] {
    var copy = conversations
    copy[.solo] = (rows.map { Message(entry: $0, author: "You") } + markers)
      .sorted { ($0.entry.ms, $0.id) < ($1.entry.ms, $1.id) }
    return copy
  }
  private var messages: [Message] { library[room] ?? [] }
  @ViewState private var keyMonitor: Any?
  @ViewState private var ending = false
  @StateObject var mic = Microphone()
  @ViewState private var rows: [Entry] = []
  @ViewState private var ended = false
  @ViewState private var online = false
  @ViewState private var reset = false
  @FocusState private var typing: Bool
  @Binding var panel: Panel?
  @AppStorage("appearance") var appearance = Appearance.auto
  private let accent = Color.accentColor
  private var canSwitch: Bool { !mic.active && !mic.finishing && !ending && practice == nil }
  private var actions: [Action] {
    var available: [Action] = [.settings, .find]
    if canSwitch { available += [.switcher, demo ? .solo : .demo] }
    if !demo && !ending { available.append(ended ? .newSession : .compose) }
    if mic.active { available.append(.stopMic) }
    return available + Appearance.allCases.map(Action.theme)
  }

  func select(_ target: Room) {
    guard canSwitch || target == room else { return }
    room = target
    highlight = nil
    literal = false
    slashIndex = 0
    DispatchQueue.main.async { typing = !demo && !ended }
  }

  func perform(_ action: Action) {
    panel = nil
    switch action {
    case .switcher: panel = .switcher
    case .settings: panel = .settings
    case .find: panel = .search
    case .compose: DispatchQueue.main.async { typing = true }
    case .newSession: reset = true
    case .demo: select(.night)
    case .solo: select(.solo)
    case .theme(let choice): appearance = choice
    case .stopMic: mic.stop()
    }
  }

  func refresh() { rows = Entry.read() }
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
      guard room.isDM || practice == room else { return }
      let now = Date()
      let ms = room.simulatedAt.map { UInt64(max(1, now.timeIntervalSince($0)) * 1000) } ?? 0
      let entry = Entry(id: (messages.last?.id ?? 0) + 1, ms: ms,
        unixMS: UInt64(now.timeIntervalSince1970 * 1000), pending: false, text: text, speech: false)
      conversations[room, default: []].append(Message(entry: entry, author: "You"))
    } else {
      guard !ended && !ending else { return }
      st_add(text, false, 0)
      refresh()
    }
    draftBinding.wrappedValue = ""
    typing = true
  }

  func redact(_ message: Message) {
    guard message.canRedact else { return }
    if demo {
      guard let index = conversations[room]?.firstIndex(where: { $0.id == message.id }) else { return }
      conversations[room]?[index] = message.erased
    } else {
      st_redact(message.id)
      markers.append(message.erased)
      refresh()
    }
    highlight = nil
  }

  func joinDemo() {
    guard demo && canSwitch else { return }
    let target = Room(destination: destination, day: nil, simulatedAt: Date())
    conversations[target] = target.simulation()
    panel = nil
    select(target)
    practice = target
  }

  func endDemo() {
    let target = room.home
    practice = nil
    select(target)
  }

  var header: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        if destination.isPerson { Avatar(name: destination.rawValue) }
        VStack(alignment: .leading, spacing: 3) {
          Text(room.name).font(.title.bold()).lineLimit(1)
          if room.isDM {
            Text(destination.handle + " · Private DM · Demo").foregroundStyle(.secondary)
          } else if demo {
            Text(practice != nil ? "Simulated session · No audio" : room.title + " · " + room.label)
              .foregroundStyle(.secondary)
          } else {
            Text(ended ? "Session ended" : "On this Mac").foregroundStyle(.secondary)
          }
        }
        Spacer()
        if demo {
          if practice != nil {
            Button("End simulation", action: endDemo).buttonStyle(.borderedProminent)
          } else {
            Button("Start Session") { panel = .invite }.buttonStyle(.borderedProminent)
          }
        } else {
          TimelineView(.periodic(from: .now, by: 1)) { _ in
            Text(clock(st_ms())).monospacedDigit().foregroundStyle(.secondary)
          }
          if ended {
            Button("New session") { reset = true }.buttonStyle(.borderedProminent)
          } else {
            Button("End session") {
              ending = true
              mic.stop { st_end(); ended = true; ending = false }
            }.disabled(ending)
          }
        }
      }
      if demo && practice == nil {
        HStack {
          if destination.isPerson && !room.isDM {
            Button("Back to DM") { select(room.home) }
          }
          Button { panel = .history } label: {
            Label("Session History", systemImage: "clock.arrow.circlepath")
          }
          if !destination.isPerson {
            Text("Explore past group conversations").font(.callout).foregroundStyle(.secondary)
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
          ForEach(Array(items.enumerated()), id: \.element.id) { index, message in
            VStack(spacing: 12) {
              if room.isDM {
                if index == 0 || !Calendar.current.isDate(message.date, inSameDayAs: items[index - 1].date) {
                  HStack {
                    Divider().frame(height: 1)
                    Text(message.date, style: .date).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Divider().frame(height: 1)
                  }.padding(.vertical, 5)
                }
                DirectRow(message: message, highlighted: highlight == message.id) { redact(message) }
              } else {
                MessageRow(message: message, wide: wide, highlighted: highlight == message.id) { redact(message) }
              }
            }.id(message.id)
          }
          Color.clear.frame(height: 1).id("bottom")
        }.padding(.bottom, 16)
      }
      .onAppear { if room.isDM { reader.scrollTo("bottom") } }
      .onChange(of: messages.count) { _, _ in
        if panel == nil && highlight == nil && (!demo || room.isDM || practice != nil) {
          reader.scrollTo("bottom")
        }
      }
      .onChange(of: room) { _, _ in
        if highlight == nil {
          if demo && !room.isDM { reader.scrollTo("top", anchor: .top) }
          else { reader.scrollTo("bottom") }
        }
      }
      .onChange(of: jumpToken) { _, _ in
        if let highlight { reader.scrollTo(highlight, anchor: .center) }
      }
      .overlay {
        if messages.isEmpty {
          VStack(spacing: 10) {
            Image(systemName: "text.bubble").font(.largeTitle).foregroundStyle(accent)
            Text(demo || ended ? "No entries" : "Start your timeline").font(.title2.bold())
            if !demo && !ended {
              Text("Type a message or start the mic to transcribe locally.").foregroundStyle(.secondary)
              Button("Explore the demo") { select(.night) }.disabled(!canSwitch)
            }
          }
        }
      }
    }
  }

  var chatField: some View {
    TextField(demo ? "Write a local demo note…" : "Type a message…", text: draftBinding)
      .textFieldStyle(.plain).font(.system(size: 15)).focused($typing).onSubmit(send)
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

  var composer: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Button { panel = .settings } label: {
          Label(mic.deviceLabel, systemImage: "mic").lineLimit(1)
          Image(systemName: "chevron.down").font(.caption)
        }.buttonStyle(.plain).help("Choose microphone in Settings")
        Spacer()
        if mic.active || mic.finishing {
          Label(mic.status, systemImage: "waveform").foregroundStyle(accent).fontWeight(.medium)
        } else {
          Text(mic.problem.isEmpty ? "Mic off" : "Stopped").foregroundStyle(.secondary)
        }
      }.font(.callout)
      if !mic.problem.isEmpty { Label(mic.problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
      if mic.denied {
        Link("Open Microphone settings", destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
      }
      slashMenu
      HStack(spacing: 12) {
        Button {
          if mic.active { mic.stop() } else { mic.start() }
        } label: {
          Label(
            mic.active ? "Stop mic" : mic.problem.isEmpty ? "Start mic" : "Retry mic", systemImage: mic.active ? "stop.fill" : "mic")
        }.controlSize(.large).buttonStyle(.borderedProminent).tint(mic.active ? .red : accent).disabled(mic.finishing)
        Divider().frame(height: 22)
        chatField
        Button(action: send) {
          Image(systemName: "arrow.up.circle.fill").font(.system(size: 28)).foregroundStyle(accent)
        }
        .buttonStyle(.plain).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .help("Send (Return)")
      }
    }.padding(14).background(.background, in: RoundedRectangle(cornerRadius: 18)).overlay(
      RoundedRectangle(cornerRadius: 18).stroke(.quaternary))
  }

  func detail(wide: Bool) -> some View {
    VStack(spacing: 0) {
      header
      Divider()
      if wide {
        HStack {
          Label("Speech", systemImage: "waveform").frame(maxWidth: .infinity, alignment: .trailing)
          Text("Elapsed").frame(width: 72)
          Label("Messages", systemImage: "text.bubble").frame(maxWidth: .infinity, alignment: .leading)
        }.font(.callout.weight(.medium)).foregroundStyle(.secondary).padding(.top, 12)
      }
      timeline(wide: wide)
      if demo {
        if room.isDM || practice != nil { demoComposer } else { Divider() }
        Text("Local demo · No messages sent or audio captured")
          .font(.callout).foregroundStyle(.secondary).padding(.vertical, 14)
      } else {
        if !ended { composer.disabled(ending) }
        else if !mic.problem.isEmpty { Text(mic.problem).foregroundStyle(.orange) }
        HStack {
          Label("Memory only · Cleared when you quit", systemImage: "lock")
          Spacer()
          Text(online ? "Local relay ready" : "On-device transcription")
        }.font(.caption).foregroundStyle(.secondary).padding(.vertical, 14)
      }
    }.padding(.horizontal, 22)
  }

  @ViewBuilder var overlay: some View {
    if let panel, panel != .settings {
      ZStack {
        Color.clear.contentShape(Rectangle()).onTapGesture { self.panel = nil }
        Group {
          if panel == .search || panel == .switcher {
            SearchPane(panel: $panel, room: room, select: select, library: library, canSwitch: canSwitch) { hit in
              select(hit.room)
              highlight = hit.message.id
              jumpToken = UUID()
              self.panel = nil
            } close: { self.panel = nil }
          } else if panel == .invite {
            Invite(destination: destination, join: joinDemo) { self.panel = nil }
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
      Sidebar(room: room, enabled: canSwitch, select: select, panel: $panel)
      Divider()
      GeometryReader { geometry in
        detail(wide: geometry.size.width >= 790 && !room.isDM)
          .frame(maxWidth: 1160).frame(maxWidth: .infinity)
      }
    }.frame(minWidth: 740, minHeight: 540)
      .disabled(panel != nil)
      .overlay { overlay }
      .sheet(isPresented: Binding(get: { panel == .settings }, set: { if !$0 { panel = nil } })) {
        Preferences(mic: mic).onExitCommand { panel = nil }
      }
      .onAppear {
        // Window shortcuts also work when no SwiftUI control has focus.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
          guard event.window == NSApp.keyWindow, event.window?.sheetParent == nil,
            event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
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
        mic.refreshInputs()
        mic.changed = { refresh() }
        refresh()
        typing = !demo
      }
      .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
        .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification),
               NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
        .receive(on: DispatchQueue.main)) { _ in mic.refreshInputs() }
      .onDisappear {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        mic.stop()
        mic.changed = {}
      }
      .task {
        while !Task.isCancelled {
          online = await Task.detached { st_probe() }.value
          try? await Task.sleep(for: .seconds(5))
        }
      }
      .alert("Clear this session?", isPresented: $reset) {
        Button("Cancel", role: .cancel) {}
        Button("Clear and start", role: .destructive) {
          mic.clearError()
          st_reset()
          drafts[.solo] = ""
          markers = []
          refresh()
          ended = false
          typing = true
        }
      } message: {
        Text("All entries and drafts will be lost.")
      }
  }
}
