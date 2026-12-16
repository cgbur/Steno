import SwiftUI

enum Panel { case settings, commands, switcher, search, invite, history }

enum Destination: String, CaseIterable {
  case solo = "My Notes", night = "Night train", maya = "Maya", leo = "Leo"
  case nora = "Nora", group = "Weekend hikers"

  var kind: String {
    switch self {
    case .solo: "Private notes"
    case .night: "Demo chat"
    case .group: "Demo group"
    default: "Demo person"
    }
  }

  var symbol: String {
    switch self {
    case .solo, .night: "bubble.left.and.bubble.right"
    case .group: "person.3"
    default: "person.crop.circle"
    }
  }

  // Rank exact and prefix hits above ordered character matches.
  func score(_ query: String) -> Int? {
    let needle = query.lowercased().filter { !$0.isWhitespace }
    if needle.isEmpty { return 0 }
    let name = (display + " " + handle).lowercased()
    if name == needle { return 0 }
    if name.hasPrefix(needle) { return 1 }
    var remaining = (name + " " + kind.lowercased() + " " + name)[...]
    var gaps = 0
    for character in needle {
      guard let hit = remaining.firstIndex(of: character) else { return nil }
      gaps += remaining.distance(from: remaining.startIndex, to: hit)
      remaining = remaining[remaining.index(after: hit)...]
    }
    return 2 + gaps
  }
}

enum Action: Hashable {
  case switcher, invite, startMic, pauseMic, resumeMic
  case settings, find, compose, demo, solo, stopMic, theme(Appearance)

  var label: String {
    switch self {
    case .switcher: "Switch chats, people or groups"
    case .settings: "Open Settings"
    case .find: "Find in timeline"
    case .compose: "Type a message"
    case .demo: "Try Night train demo"
    case .solo: "Open My Notes"
    case .invite: "Start Session…"
    case .startMic: "Start Transcript"
    case .pauseMic: "Pause Transcript"
    case .resumeMic: "Resume Transcript"
    case .stopMic: "Stop Transcript"
    case .theme(let value): "Appearance · \(value.rawValue)"
    }
  }
  var icon: String {
    switch self {
    case .switcher: "arrow.left.arrow.right"
    case .settings: "gearshape"
    case .find: "magnifyingglass"
    case .compose: "square.and.pencil"
    case .demo: "person.3"
    case .solo: "person"
    case .invite: "person.2"
    case .startMic, .resumeMic: "mic"
    case .pauseMic: "pause.circle"
    case .stopMic: "stop.circle"
    case .theme(.auto): "circle.lefthalf.filled"
    case .theme(.light): "sun.max"
    case .theme(.dark): "moon"
    }
  }

  func matches(_ query: String) -> Bool {
    let keywords: String
    switch self {
    case .invite: keywords = "invite demo meeting transcript"
    case .startMic, .resumeMic: keywords = "start session record microphone dictation"
    case .pauseMic, .stopMic: keywords = "session record microphone dictation"
    case .theme: keywords = "theme color mode"
    case .find: keywords = "search messages"
    case .compose: keywords = "compose write"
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
              if [.invite, .startMic, .pauseMic, .resumeMic].contains(action) {
                Text("⇧⌘R").foregroundStyle(.secondary)
              }
              if action == .switcher { Text("⌘K").foregroundStyle(.secondary) }
              if action == .settings { Text("⌘,").foregroundStyle(.secondary) }
              if action == .theme(appearance) { Image(systemName: "checkmark") }
            }.padding(.horizontal, 12).frame(height: 34)
              .background(i == index ? Color.accentColor.opacity(0.18) : .clear,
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
