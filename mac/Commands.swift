import SwiftUI

enum Panel { case newSteno, directory, settings, commands, switcher, search, invite, agent, people, threadLink, offline, pair }

enum Destination: String, CaseIterable {
  case solo = "My transcripts", night = "Night train", maya = "Maya", leo = "Leo"
  case nora = "Nora", group = "Weekend hikers"

}

enum Action: Hashable {
  case copyTranscript, saveText
  case newShared, switcher, invite, showLive, hideLive, startMic, pauseMic, resumeMic
  case settings, find, demo, offline, pair, threadLink, solo, stopMic, theme(Appearance)

  var label: String {
    switch self {
    case .newShared: "New Steno"
    case .switcher: "Find a transcript"
    case .settings: "Open Settings"
    case .find: "Find in timeline"
    case .demo: "Browse shared examples"
    case .offline: "Try Offline Delivery"
    case .pair: "Open Pairing Demo"
    case .copyTranscript: "Copy Transcript"
    case .saveText: "Save Transcript as Text…"
    case .threadLink: "Copy thread link…"
    case .solo: "Open My transcripts"
    case .invite: "Start with People…"
    case .showLive: "View Live Transcript"
    case .hideLive: "Hide Live Transcript"
    case .startMic: "New Steno"
    case .pauseMic: "Pause Steno"
    case .resumeMic: "Resume Steno"
    case .stopMic: "Stop Transcript"
    case .theme(let value): "Appearance · \(value.rawValue)"
    }
  }
  var icon: String {
    switch self {
    case .newShared: "square.and.pencil"
    case .switcher: "arrow.left.arrow.right"
    case .settings: "gearshape"
    case .find: "magnifyingglass"
    case .demo: "person.3"
    case .offline: "tray.and.arrow.down"
    case .pair: "lock.laptopcomputer"
    case .copyTranscript: "doc.on.doc"
    case .saveText: "square.and.arrow.down"
    case .threadLink: "link"
    case .solo: "person"
    case .invite: "person.2"
    case .showLive, .hideLive: "text.document"
    case .startMic, .resumeMic: "mic"
    case .pauseMic: "mic.slash"
    case .stopMic: "stop.circle"
    case .theme(.auto): "circle.lefthalf.filled"
    case .theme(.light): "sun.max"
    case .theme(.dark): "moon"
    }
  }

  func matches(_ query: String) -> Bool {
    let keywords: String
    switch self {
    case .newShared: keywords = "start group record people compose"
    case .invite, .showLive, .hideLive: keywords = "start session invite demo meeting transcript"
    case .startMic, .resumeMic: keywords = "start session record microphone dictation"
    case .pauseMic, .stopMic: keywords = "session record microphone dictation"
    case .theme: keywords = "theme color mode"
    case .find: keywords = "search passages"
    case .copyTranscript: keywords = "current clipboard text"
    case .saveText: keywords = "current export download txt file"
    case .threadLink: keywords = "agent meeting live mcp share"
    case .offline: keywords = "mailbox demo group reader offline sync"
    case .settings: keywords = "preferences"
    default: keywords = ""
    }
    return query.split(whereSeparator: { $0.isWhitespace }).allSatisfy {
      (label + " " + keywords).localizedCaseInsensitiveContains(String($0))
    }
  }
}

struct CommandPalette: View {
  let actions: [Action]
  let perform: (Action) -> Void
  @AppStorage("appearance") var appearance = Appearance.auto
  @ViewState private var query = ""
  @ViewState private var index = 0
  @FocusState private var focused: Bool
  private var results: [Action] {
    actions.filter { $0.matches(query) }
  }

  func move(_ delta: Int) -> KeyPress.Result {
    let count = results.count
    if count > 0 { index = (index + delta + count) % count }
    return .handled
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Image(systemName: "command").foregroundStyle(.secondary)
        TextField("Search commands…", text: $query).textFieldStyle(.plain)
          .focused($focused)
          .onChange(of: query) { _, _ in index = 0 }
          .onKeyPress(.downArrow) { move(1) }
          .onKeyPress(.upArrow) { move(-1) }
          .onSubmit { if results.indices.contains(index) { perform(results[index]) } }
      }.font(.title3).padding(18)
      Divider()
      VStack(spacing: 2) {
        if results.isEmpty {
          Text("No matching commands").foregroundStyle(.secondary).padding(20)
        }
        ForEach(Array(results.enumerated()), id: \.element) { i, action in
          Button { perform(action) } label: {
            HStack(spacing: 12) {
              Image(systemName: action.icon).frame(width: 18)
              Text(action.label)
              Spacer()
              if [.invite, .showLive, .hideLive, .startMic, .pauseMic, .resumeMic].contains(action) {
                Text("⇧⌘R").foregroundStyle(.secondary)
              }
              if action == .copyTranscript { Text("⇧⌘C").foregroundStyle(.secondary) }
              if action == .saveText { Text("⇧⌘S").foregroundStyle(.secondary) }
              if action == .switcher { Text("⌘K").foregroundStyle(.secondary) }
              if action == .settings { Text("⌘,").foregroundStyle(.secondary) }
              if action == .theme(appearance) { Image(systemName: "checkmark") }
            }.padding(.horizontal, 12).frame(height: 34)
              .background(i == index ? Color.primary.opacity(0.075) : .clear,
                          in: RoundedRectangle(cornerRadius: 7))
              .contentShape(Rectangle())
          }.buttonStyle(.plain).focusable(false)
            .accessibilityAddTraits(i == index ? .isSelected : [])
        }
      }.padding(8)
      Divider()
      HStack {
        Text("↑ ↓  Navigate")
        Spacer()
        Text("↩  Run     esc  Close")
      }.font(.caption).foregroundStyle(.secondary).padding(12)
    }.frame(width: 520).onAppear { DispatchQueue.main.async { focused = true } }
  }
}
