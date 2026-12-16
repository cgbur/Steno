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
      SessionView().preferredColorScheme(appearance.scheme)
        .onAppear { NSApp.appearance = appearance.native }
    }
      .defaultSize(width: 850, height: 700)
      .windowStyle(.hiddenTitleBar)
    Settings { Preferences() }
  }
}

// Select the property wrapper on Command Line Tools without SwiftUIMacros.
private typealias ViewState<Value> = SwiftUI.State<Value>

struct SessionView: View {
  @ViewState private var demo = CommandLine.arguments.contains("--demo")
  @ViewState private var examples = Message.examples()
  @ViewState private var demoSearch = ""
  @ViewState private var ending = false
  @StateObject var mic = Microphone()
  @ViewState private var draft = ""
  @ViewState private var query = ""
  @ViewState private var rows: [Entry] = []
  @ViewState private var ended = false
  @ViewState private var online = false
  @ViewState private var reset = false
  @FocusState private var typing: Bool
  @Environment(\.colorScheme) private var scheme
  private var accent: Color { scheme == .dark ? .mint : Color(red: 0.04, green: 0.44, blue: 0.39) }
  private var filter: Binding<String> { demo ? $demoSearch : $query }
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
        Text(demo ? "Demo · Night train" : ended ? "Session ended" : "Solo session").foregroundStyle(.secondary)
      }
      Spacer()
      Button(demo ? "Back to solo" : "Try demo") {
        demo.toggle()
        if demo { examples = Message.examples(); demoSearch = "" }
      }.disabled(mic.active || mic.finishing || ending)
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
    }.controlSize(.large)
  }

  var timeline: some View {
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 20) {
          ForEach(messages) { message in
            MessageRow(message: message) {
              if demo {
                examples.removeAll { $0.id == message.id }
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
        if messages.isEmpty {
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
        TextField("Search session", text: filter).textFieldStyle(.plain).frame(width: 145)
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
          .frame(maxWidth: .infinity).background(accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
      } else if !ended { composer.disabled(ending) }
      else if !mic.problem.isEmpty { Text(mic.problem).foregroundStyle(.orange) }
      HStack {
        Label("Memory only · Cleared when you quit", systemImage: "lock")
        Spacer()
        Circle().fill(online ? accent : Color.secondary).frame(width: 7, height: 7)
        Text(online ? "Local relay ready" : "On-device transcription")
      }.font(.caption).foregroundStyle(.secondary).padding(.vertical, 14)
    }.padding(.horizontal, 30).frame(minWidth: 690, minHeight: 460).tint(accent)
      .background(accent.opacity(0.03))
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
