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
          Button("Search…") { panel = .search }.keyboardShortcut("f")
          Button("Quick Switcher…") { panel = .switcher }.keyboardShortcut("k")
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
  @ViewState private var recent: [Room] = [.night, Room.list(.maya)[1]]
  @ViewState private var highlight: UInt64?
  @ViewState private var jumpToken = UUID()
  private var demo: Bool { room != .solo }
  private var destination: Destination { room.destination }
  private var library: [Room: [Message]] {
    var copy = conversations
    copy[.solo] = rows.map { Message(entry: $0, author: "You") }
    return copy
  }
  private var messages: [Message] { library[room] ?? [] }
  @ViewState private var keyMonitor: Any?
  @ViewState private var ending = false
  @StateObject var mic = Microphone()
  @ViewState private var draft = ""
  @ViewState private var rows: [Entry] = []
  @ViewState private var ended = false
  @ViewState private var online = false
  @ViewState private var reset = false
  @FocusState private var typing: Bool
  @Binding var panel: Panel?
  @AppStorage("appearance") var appearance = Appearance.auto
  private let accent = Color.accentColor
  private var canSwitch: Bool { !mic.active && !mic.finishing && !ending }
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
    if target != .solo {
      recent = [target] + recent.filter { $0 != target }.prefix(1)
    }
    DispatchQueue.main.async { typing = !demo && !ended }
  }

  func perform(_ action: Action) {
    panel = nil
    switch action {
    case .open(let target): select(Room.list(target)[0])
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
  func send() {
    guard !ended, !ending, !demo, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    st_add(draft, false, 0)
    draft = ""
    refresh()
    typing = true
  }

  var header: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 3) {
          Text(room.name).font(.title.bold()).lineLimit(1)
          Text(demo ? "Fictional demo · " + room.title : ended ? "Session ended" : "On this Mac")
            .foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer()
        if demo {
          Button("Back to solo") { select(.solo) }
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
      if demo {
        HStack {
          ForEach(Room.list(destination), id: \.self) { target in
            Button { select(target) } label: {
              Label(target.label, systemImage: target.day == nil ? "lock" : "calendar")
                .font(.callout.weight(.medium)).padding(.horizontal, 11).padding(.vertical, 6)
                .background(target == room ? Color.accentColor.opacity(0.15) : .clear,
                            in: RoundedRectangle(cornerRadius: 7))
            }.buttonStyle(.plain).help(target.title)
          }
        }
      }
    }.padding(.vertical, 18)
  }

  func timeline(wide: Bool) -> some View {
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 12) {
          Color.clear.frame(height: 0).id("top")
          ForEach(messages) { message in
            MessageRow(message: message, wide: wide, highlighted: highlight == message.id) {
              guard message.canRedact else { return }
              if demo {
                conversations[room, default: []].removeAll { $0.id == message.id }
              } else {
                st_redact(message.id)
                refresh()
              }
            }.id(message.id)
          }
          Color.clear.frame(height: 1).id("bottom")
        }.padding(.bottom, 16)
      }
      .onChange(of: rows.count) { _, _ in
        if !demo && panel == nil { reader.scrollTo("bottom") }
      }
      .onChange(of: room) { _, _ in
        if highlight == nil {
          if demo { reader.scrollTo("top", anchor: .top) }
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
      HStack(spacing: 12) {
        Button {
          if mic.active { mic.stop() } else { mic.start() }
        } label: {
          Label(
            mic.active ? "Stop mic" : mic.problem.isEmpty ? "Start mic" : "Retry mic", systemImage: mic.active ? "stop.fill" : "mic")
        }.controlSize(.large).buttonStyle(.borderedProminent).tint(mic.active ? .red : accent).disabled(mic.finishing)
        Divider().frame(height: 22)
        TextField("Type a message…", text: $draft).textFieldStyle(.plain).font(.system(size: 15))
          .focused($typing).onSubmit(send)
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
        Divider()
        Text("Fictional demo · Only your own messages can be redacted.")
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
      ZStack(alignment: panel == .search ? .trailing : .center) {
        Color.black.opacity(0.18).onTapGesture { self.panel = nil }
        if panel == .search {
          SearchPane(room: room, library: library, canSwitch: canSwitch) { hit in
            select(hit.room)
            highlight = hit.message.id
            jumpToken = UUID()
            self.panel = nil
          } close: { self.panel = nil }
        } else if panel == .switcher && !canSwitch {
          Text("Stop the microphone before switching.").padding(32).background(.regularMaterial)
        } else {
          CommandPalette(current: panel == .switcher ? destination : nil,
                         actions: actions, perform: perform).id(panel)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.2), radius: 25, y: 8)
        }
      }
    }
  }

  var body: some View {
    HStack(spacing: 0) {
      Sidebar(room: room, recent: recent, enabled: canSwitch, select: select, panel: $panel)
      Divider()
      GeometryReader { geometry in
        detail(wide: geometry.size.width >= 790 && (room.day != nil || !demo))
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
          if event.keyCode == 53 {
            if panel != nil { panel = nil }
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
          draft = ""
          refresh()
          ended = false
          typing = true
        }
      } message: {
        Text("All entries and drafts will be lost.")
      }
  }
}
