import SwiftUI

struct Entry: Decodable, Identifiable {
  let id, ms: UInt64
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
  init() {
    st_reset()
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
      print("Swift / Rust passed. Relay ready =", st_probe())
      exit(0)
    }
  }
  var body: some Scene {
    Window("Steno", id: "solo") { SessionView() }
      .defaultSize(width: 800, height: 620)
      .windowStyle(.hiddenTitleBar)
  }
}

// Select the property wrapper on Command Line Tools without SwiftUIMacros.
private typealias ViewState<Value> = SwiftUI.State<Value>

struct SessionView: View {
  @StateObject var mic = Microphone()
  @ViewState private var draft = ""
  @ViewState private var query = ""
  @ViewState private var rows: [Entry] = []
  @ViewState private var ended = false
  @ViewState private var online = false
  @ViewState private var reset = false
  @FocusState private var typing: Bool
  private let accent = Color(red: 0.09, green: 0.53, blue: 0.45)

  func refresh() { rows = Entry.read(query) }
  func send() {
    guard !ended, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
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
        Text(ended ? "Session ended" : "Solo session").foregroundStyle(.secondary)
      }
      Spacer()
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        Text(clock(st_ms())).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
      }
      if ended {
        Button("New session") { reset = true }.buttonStyle(.borderedProminent)
      } else {
        Button("End session") {
          mic.stop()
          st_end()
          ended = true
        }
      }
    }.controlSize(.large)
  }

  var timeline: some View {
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 20) {
          ForEach(rows) { row in
            HStack(alignment: .firstTextBaseline, spacing: 14) {
              Text(clock(row.ms)).font(.system(.caption, design: .monospaced)).foregroundStyle(
                .secondary)
              VStack(alignment: .leading, spacing: 5) {
                Label(
                  row.speech ? "You · Speech" : "You · Typed",
                  systemImage: row.speech ? "waveform" : "keyboard"
                ).font(.callout.weight(.semibold)).foregroundStyle(
                  row.speech ? accent : Color.secondary)
                Text(verbatim: row.text).font(.system(size: 16)).lineSpacing(3).textSelection(
                  .enabled
                ).fixedSize(horizontal: false, vertical: true)
              }
              Spacer()
              Button {
                st_redact(row.id)
                refresh()
              } label: {
                Image(systemName: "eraser")
              }
              .buttonStyle(.plain).foregroundStyle(.secondary).help("Redact permanently")
            }.id(row.id)
          }
          Color.clear.frame(height: 1).id("bottom")
        }.padding(.vertical, 22)
      }
      .onChange(of: rows.count) { _, _ in if query.isEmpty { reader.scrollTo("bottom") } }
      .overlay {
        if rows.isEmpty {
          VStack(spacing: 10) {
            Image(systemName: query.isEmpty ? "text.bubble" : "magnifyingglass").font(
              .system(size: 30)
            ).foregroundStyle(accent).padding(16).background(accent.opacity(0.09), in: Circle())
            Text(!query.isEmpty ? "No matches" : ended ? "No entries" : "Start your timeline").font(
              .title2.weight(.semibold))
            Text(
              !query.isEmpty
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
      if mic.active {
        Label(
          mic.partial.isEmpty ? (mic.live ? "Listening…" : "Starting…") : mic.partial,
          systemImage: "waveform"
        ).foregroundStyle(accent).lineLimit(4)
      }
      HStack(spacing: 12) {
        Button {
          if mic.active { mic.stop() } else { mic.start() }
        } label: {
          Label(
            mic.active ? "Stop mic" : "Start mic", systemImage: mic.active ? "stop.fill" : "mic")
        }.controlSize(.large).tint(mic.active ? .red : accent)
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
        TextField("Search session", text: $query).textFieldStyle(.plain).frame(width: 145)
        if !query.isEmpty {
          Button {
            query = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
          }.buttonStyle(.plain)
        }
      }.foregroundStyle(.secondary).padding(.bottom, 12)
      Divider()
      timeline
      if !ended { composer }
      HStack {
        Label("Memory only · Cleared when you quit", systemImage: "lock")
        Spacer()
        Circle().fill(online ? accent : Color.secondary).frame(width: 7, height: 7)
        Text(online ? "Local relay ready" : "Offline")
      }.font(.caption).foregroundStyle(.secondary).padding(.vertical, 14)
    }.padding(.horizontal, 30).frame(minWidth: 610, minHeight: 460).tint(accent)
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
