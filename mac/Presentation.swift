import SwiftUI

enum Appearance: String, CaseIterable {
  case auto = "Auto", dark = "Dark", light = "Light"
  var scheme: ColorScheme? {
    switch self {
    case .auto: nil
    case .dark: .dark
    case .light: .light
    }
  }
  var native: NSAppearance? {
    switch self {
    case .auto: nil
    case .dark: NSAppearance(named: .darkAqua)
    case .light: NSAppearance(named: .aqua)
    }
  }
}

struct Preferences: View {
  @ObservedObject var mic: Microphone
  let demo: Bool
  let workspace: Bool
  let connected: Bool
  let switchLibrary: () -> Void
  @AppStorage("appearance") var appearance = Appearance.auto
  let dismiss: () -> Void
  @ViewState private var copied = false
  private var helper: String {
    AgentAccess.helperPath
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Label("Settings", systemImage: "gearshape").font(.title2.bold())
      Divider()
      InputPicker(mic: mic)
      Text("Personal transcripts are encrypted on this Mac. Steno saves no audio.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Label(workspace ? "Workspace" : demo ? "Demo directory" : "Private library", systemImage: demo || workspace ? "person.2" : "lock")
            .fontWeight(.medium)
          Spacer()
          Button(workspace || demo || connected ? "My transcripts" : "Try demo directory", action: switchLibrary)
        }
        Text(connected ? "Workspace connected. Private transcripts stay on this Mac." :
             demo ? "Fictional people and temporary transcripts." :
             PilotConfig.current != nil ? "Choose Workspace to sign in with Google." : "Personal transcription works without signing in.")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Divider()
      if FileManager.default.isExecutableFile(atPath: helper) {
        HStack {
          Text("Agent connection").fontWeight(.medium)
          Spacer()
          Button(copied ? "Path copied" : "Copy MCP helper path") {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(helper, forType: .string)
          }.help(helper)
        }
        Text("Use this command in a local MCP client. Select Copy thread link while transcribing or from a finished transcript’s menu.")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Divider()
      }
      Picker("Appearance", selection: $appearance) {
        ForEach(Appearance.allCases, id: \.self) { choice in
          Text(choice.rawValue).tag(choice)
        }
      }.pickerStyle(.segmented)
      HStack {
        Text("Auto follows macOS.").foregroundStyle(.secondary)
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width: 460)
  }
}

struct Message: Identifiable {
  let entry: Entry
  let author: String
  enum Fixture { case join, removed, timetable }
  var fixture: Fixture? = nil
  var displayName: String? = nil
  var sourceID: String? = nil
  var id: UInt64 { entry.id }
  var canRedact: Bool {
    author == "You" && !entry.pending && fixture != .join && fixture != .removed
  }
  var date: Date { Date(timeIntervalSince1970: Double(entry.unixMS) / 1000) }

  static func examples(_ destination: Destination = .night, now: Date = Date()) -> [Message] {
    let start = Calendar.current.startOfDay(for: now).addingTimeInterval(-35)
    func item(_ second: UInt64, _ name: String, _ speech: Bool, _ text: String, _ fixture: Fixture? = nil) -> Message {
      Message(entry: Entry(id: second, ms: second * 1000,
        unixMS: UInt64(start.timeIntervalSince1970 + Double(second)) * 1000,
        pending: false, text: text, speech: speech), author: name, fixture: fixture)
    }
    if destination == .solo { return [] }
    if destination == .group {
      return [
        item(1, "Nora", false, "Which trail should we take on Saturday?"),
        item(13, "Maya", true, "The lake loop is open again."),
        item(29, "Leo", false, "I’ll pack a picnic."),
        item(45, "Nora", true, "Great, let’s start at nine.")
      ]
    }
    return [
      item(2, "Maya", true, "Let’s take the first train and meet by the ticket office."),
      item(6, "Leo", false, "Here’s the timetable. https://example.com/trains", .timetable),
      item(18, "You", false, "I’ll bring the tickets."),
      item(37, "Nora", false, "Joined the transcript", .join),
      item(41, "Nora", true, "What time should I be there?"),
      item(47, "Leo", false, "Message redacted", .removed),
      item(53, "Maya", true, "Seven fifteen. I’ll see you both there!")
    ]
  }
}

struct MessageRow: View {
  @Environment(\.readingSize) private var readingSize
  let message: Message
  let wide: Bool
  let highlighted: Bool
  var edit: (() -> Void)? = nil
  var delete: (() -> Void)? = nil
  let redact: (() -> Void)?
  private var row: Entry { message.entry }
  private var notice: Bool { message.fixture == .join || message.fixture == .removed }
  private var color: Color {
    switch message.author {
    case "Leo": .indigo
    case "Nora": .orange
    case "Maya": .blue
    default: .accentColor
    }
  }

  var card: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack(spacing: 6) {
        Image(systemName: notice ? "info.circle" : row.speech ? "waveform" : "keyboard")
          .foregroundStyle(color)
        Text(message.display).fontWeight(.semibold)
        Spacer(minLength: 2)
        Text(message.date, format: .dateTime.month().day().hour().minute())
          .help(message.date.formatted(date: .long, time: .standard))
          .foregroundStyle(.secondary)
        if message.canRedact, let edit, let remove = delete ?? redact {
          MessageOptions(edit: edit, remove: remove, standalone: delete != nil)
        }
      }.font(.callout)
      if row.pending {
        Text("…").foregroundStyle(.secondary)
      } else if notice {
        Text(row.text).italic().foregroundStyle(.secondary)
      } else if message.fixture == .timetable {
        Text("Here’s the timetable. [example.com/trains](https://example.com/trains)").font(.body)
      } else {
        Text(verbatim: row.text).font(.system(size: readingSize)).lineSpacing(2)
          .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      }
    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
      .background(row.speech || notice ? Color.clear : Color.secondary.opacity(0.08),
                  in: RoundedRectangle(cornerRadius: 12))
      .overlay {
        RoundedRectangle(cornerRadius: 12)
          .stroke(highlighted ? Color.accentColor : Color.secondary.opacity(row.speech ? 0.22 : 0),
                  lineWidth: highlighted ? 2 : 1)
      }
  }

  private var elapsed: some View {
    Text(clock(row.ms)).monospacedDigit().font(.caption).foregroundStyle(.secondary)
      .frame(width: 72).padding(.top, 14)
  }

  var body: some View {
    if wide && notice {
      VStack(spacing: 5) {
        HStack(spacing: 8) {
          Label(message.display, systemImage: "info.circle")
            .frame(maxWidth: .infinity, alignment: .trailing)
          Text(clock(row.ms)).monospacedDigit().frame(width: 72)
          Text(message.date, format: .dateTime.month().day().hour().minute())
            .frame(maxWidth: .infinity, alignment: .leading)
        }.font(.caption)
        Text(row.text).italic()
      }.foregroundStyle(.secondary).padding(.vertical, 8)
    } else {
      HStack(alignment: .top, spacing: 8) {
        if wide {
          if row.speech { card } else { Color.clear.frame(height: 1).frame(maxWidth: .infinity) }
        }
        elapsed
        if !wide || !row.speech { card } else { Color.clear.frame(height: 1).frame(maxWidth: .infinity) }
      }
    }
  }
}
