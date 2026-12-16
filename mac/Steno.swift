import SwiftUI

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
      let examples = Message.examples()
      precondition(!Calendar.current.isDate(examples.first!.date, inSameDayAs: examples.last!.date))
      print("Swift / Rust passed. Relay ready =", st_probe())
      exit(0)
    }
  }
  var body: some Scene {
    Window("Steno", id: "solo") {
      SessionView(panel: $panel).preferredColorScheme(appearance.scheme)
        .onChange(of: appearance, initial: true) { _, choice in NSApp.appearance = choice.native }
    }
      .defaultSize(width: 850, height: 700)
      .windowStyle(.hiddenTitleBar)
      .commands {
        CommandGroup(replacing: .appSettings) {
          Button("Settings…") { panel = .settings }.keyboardShortcut(",")
          Button("Command Palette…") { panel = .commands }.keyboardShortcut("p", modifiers: [.command, .shift])
          Button("Quick Switcher…") { panel = .switcher }.keyboardShortcut("k")
        }
      }
  }
}

// Select the property wrapper on Command Line Tools without SwiftUIMacros.
typealias ViewState<Value> = SwiftUI.State<Value>

struct SessionView: View {
  @ViewState private var destination: Destination = CommandLine.arguments.contains("--demo") ? .night : .solo
  @ViewState private var conversations = Dictionary(uniqueKeysWithValues:
    Destination.allCases.map { ($0, Message.examples($0)) })
  @ViewState private var searches: [Destination: String] = [:]
  private var demo: Bool { destination != .solo }
  private var examples: [Message] { conversations[destination] ?? [] }
  private var demoSearch: String { searches[destination] ?? "" }
  @ViewState private var ending = false
  @StateObject var mic = Microphone()
  @ViewState private var draft = ""
  @ViewState private var query = ""
  @ViewState private var rows: [Entry] = []
  @ViewState private var ended = false
  @ViewState private var online = false
  @ViewState private var reset = false
  @FocusState private var typing: Bool
  @Binding var panel: Panel?
  @AppStorage("appearance") var appearance = Appearance.auto
  @FocusState private var finding: Bool
  @ViewState private var afterClose: Action?
  private let accent = Color.accentColor
  private var canSwitch: Bool { !mic.active && !mic.finishing && !ending }
  private var actions: [Action] {
    var available: [Action] = [.settings, .find]
    if canSwitch { available += [.switcher, demo ? .solo : .demo] }
    if !demo && !ending { available.append(ended ? .newSession : .compose) }
    if mic.active { available.append(.stopMic) }
    return available + Appearance.allCases.map(Action.theme)
  }

  func switchSession(to target: Destination) {
    guard canSwitch else { return }
    destination = target
    typing = !demo && !ended
  }

  func perform(_ action: Action) {
    if case .open(let target) = action {
      switchSession(to: target)
      panel = nil
      return
    }
    guard actions.contains(action) else { return }
    switch action {
    case .open: return
    case .switcher: panel = .switcher; return
    case .settings: panel = .settings; return
    case .find, .compose, .newSession: afterClose = action
    case .demo, .solo: switchSession(to: demo ? .solo : .night)
    case .theme(let choice): appearance = choice
    case .stopMic: mic.stop()
    }
    panel = nil
  }

  func restoreFocus() {
    switch afterClose {
    case .find: finding = true
    case .compose: typing = true
    case .newSession: reset = true
    default: break
    }
    afterClose = nil
  }

  private var filter: Binding<String> { demo ? Binding(get: { demoSearch }, set: { searches[destination] = $0 }) : $query }
  private var messages: [Message] {
    if demo {
      return examples.filter { demoSearch.isEmpty || $0.entry.text.localizedCaseInsensitiveContains(demoSearch)
        || $0.author.localizedCaseInsensitiveContains(demoSearch) }
    }
    return rows.map { Message(entry: $0, author: "You") }
  }

  func refresh() { rows = Entry.read(query) }
  func send() {
    guard !ended, !ending, !demo, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    st_add(draft, false, 0)
    draft = ""
    query = ""
    refresh()
    typing = true
  }

  var header: some View {
    HStack(spacing: 12) {
      Image(systemName: "waveform").font(.title2.bold()).foregroundStyle(.white).frame(
        width: 38, height: 38
      ).background(accent.gradient, in: RoundedRectangle(cornerRadius: 11))
      VStack(alignment: .leading, spacing: 3) {
        Text("Steno").font(.title2.bold())
        Text(demo ? "Demo · " + destination.rawValue : ended ? "Session ended" : "Solo session").foregroundStyle(.secondary)
      }
      Spacer()
      Button("Switch  ⌘K") { panel = .switcher }.disabled(!canSwitch).help("Quick switcher (⌘K)")
      Button("Commands  ⇧⌘P") { panel = .commands }.help("Command palette (⇧⌘P)")
      Button { panel = .settings } label: {
        Image(systemName: "gearshape").accessibilityLabel("Settings")
      }.help("Settings (⌘,)")
      Button(demo ? "Back to solo" : "Try demo") { switchSession(to: demo ? .solo : .night) }.disabled(!canSwitch)
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        Text(clock(demo ? 53000 : st_ms())).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
      }
      if demo {
        Text("Fictional").foregroundStyle(accent)
      } else if ended {
        Button("New session") { reset = true }.buttonStyle(.borderedProminent)
      } else {
        Button("End session") {
          ending = true
          mic.stop { st_end(); ended = true; ending = false }
        }.disabled(ending)
      }
    }.controlSize(.regular)
  }

  var timeline: some View {
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 20) {
          ForEach(messages) { message in
            MessageRow(message: message) {
              if demo {
                conversations[destination, default: []].removeAll { $0.id == message.id }
              } else {
                st_redact(message.id)
                refresh()
              }
            }.id(message.id)
          }
          Color.clear.frame(height: 1).id("bottom")
        }.padding(.vertical, 22)
      }
      .onChange(of: rows.count) { _, _ in if query.isEmpty { reader.scrollTo("bottom") } }
      .overlay {
        if messages.isEmpty && demo && demoSearch.isEmpty {
          Text("All demo messages redacted").foregroundStyle(.secondary)
        } else if messages.isEmpty {
          VStack(spacing: 10) {
            Image(systemName: filter.wrappedValue.isEmpty ? "text.bubble" : "magnifyingglass").font(
              .system(size: 30)
            ).foregroundStyle(accent).padding(16).background(accent.opacity(0.09), in: Circle())
            Text(!filter.wrappedValue.isEmpty ? "No matches" : ended ? "No entries" : "Start your timeline").font(
              .title2.weight(.semibold))
            Text(
              !filter.wrappedValue.isEmpty
                ? "Try another phrase."
                : ended
                  ? "Start a new session when you’re ready."
                  : "Type a message or turn on the mic for on-device transcription."
            ).foregroundStyle(.secondary)
          }
        }
      }
    }
  }

  var composer: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !mic.problem.isEmpty { Text(mic.problem).foregroundStyle(.orange) }
      if mic.denied {
        Link("Open Microphone settings", destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
      }
      if mic.active || mic.finishing {
        Label(
          mic.status,
          systemImage: "waveform"
        ).foregroundStyle(accent).lineLimit(4)
      }
      HStack(spacing: 12) {
        Button {
          if mic.active { mic.stop() } else { mic.start() }
        } label: {
          Label(
            mic.active ? "Stop mic" : "Start mic", systemImage: mic.active ? "stop.fill" : "mic")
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

  var body: some View {
    VStack(spacing: 0) {
      header.padding(.vertical, 22)
      HStack {
        Text("Timeline").font(.headline)
        Spacer()
        Image(systemName: "magnifyingglass")
        TextField("Search session", text: filter).focused($finding).textFieldStyle(.plain).frame(width: 145)
        if !filter.wrappedValue.isEmpty {
          Button {
            filter.wrappedValue = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
          }.buttonStyle(.plain)
        }
      }.foregroundStyle(.secondary).padding(.bottom, 12)
      Divider()
      timeline
      if demo {
        Label("Scripted demo · Try search or redact a message. Your solo timeline is preserved.",
          systemImage: "person.3").foregroundStyle(accent).padding(14)
          .frame(maxWidth: .infinity).background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
      } else if !ended { composer.disabled(ending) }
      else if !mic.problem.isEmpty { Text(mic.problem).foregroundStyle(.orange) }
      HStack {
        Label("Memory only · Cleared when you quit", systemImage: "lock")
        Spacer()
        Circle().fill(online ? accent : Color.secondary).frame(width: 7, height: 7)
        Text(online ? "Local relay ready" : "On-device transcription")
      }.font(.caption).foregroundStyle(.secondary).padding(.vertical, 14)
    }.padding(.horizontal, 30).frame(minWidth: 825, minHeight: 460).tint(accent)
      .sheet(isPresented: Binding(get: { panel != nil }, set: { if !$0 { panel = nil } }),
             onDismiss: restoreFocus) {
        Group {
          if panel == .settings { Preferences() }
          else if panel == .switcher && !canSwitch {
            Text("Stop the microphone before switching.").padding(32)
          } else {
            CommandPalette(current: panel == .switcher ? destination : nil,
                           actions: actions, perform: perform).id(panel)
          }
        }.onExitCommand { panel = nil }
      }
      .onAppear {
        mic.changed = { refresh() }
        refresh()
        typing = true
      }
      .onDisappear {
        mic.stop()
        mic.changed = {}
      }
      .onChange(of: query) { _, _ in refresh() }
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
          query = ""
          refresh()
          ended = false
          typing = true
        }
      } message: {
        Text("All entries and drafts will be lost.")
      }
  }
}
