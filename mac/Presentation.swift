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
  @AppStorage("appearance") var appearance = Appearance.auto
  @AppStorage(TranscriptCopy.timestampsKey) private var timestamps = false
  var manageHistory: (() -> Void)? = nil
  var workspaceName:String? = nil
  var manageWorkspace:(() -> Void)? = nil
  let dismiss: () -> Void
  @ViewState private var copied = false
  private var helper: String {
    AgentAccess.helperPath
  }

  var body: some View {
    VStack(alignment:.leading,spacing:14) {
      Text("Settings").font(.system(size:24,weight:.semibold,design:.serif))
      HStack {
        Text("Appearance")
        Spacer()
        Picker("Appearance",selection:$appearance) {
          ForEach(Appearance.allCases,id:\.self) { choice in
            Text(choice.rawValue).tag(choice)
          }
        }.labelsHidden().pickerStyle(.segmented).frame(width:258)
      }
      Divider()
      VStack(alignment:.leading,spacing:10) {
        InputPicker(mic:mic)
        AudioPreferencePicker()
      }
      Divider()
      VStack(alignment:.leading,spacing:9) {
        Text("Copy and save").font(.headline)
        Toggle("Include timestamps",isOn:$timestamps)
          .toggleStyle(.checkbox)
          .help("Add the elapsed time at the start of each paragraph.")
      }
      if let manageWorkspace {
        HStack {
          Text("Workspace")
          Spacer()
          Text(workspaceName ?? "Local only").lineLimit(1).foregroundStyle(.secondary)
          Button(workspaceName == nil ? "Connect…" : "Manage…",action:manageWorkspace)
        }
      }
      if let manageHistory {
        Divider()
        HStack {
          Text("Keep on this Mac")
          Spacer()
          Text(PersonalRetention.current().label).foregroundStyle(.secondary)
          Button("Manage…",action:manageHistory)
        }
      }
      if FileManager.default.isExecutableFile(atPath:helper) {
        HStack {
          Text("Agent connection")
          Spacer()
          Button(copied ? "Path copied" : "Copy MCP helper path") {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(helper,forType:.string)
          }.help(helper)
        }
      }
      Divider()
      HStack {
        Label("Encrypted on this Mac · No audio saved",systemImage:"lock")
          .font(.callout).foregroundStyle(.secondary)
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width:470)
  }
}

struct Message: Identifiable {
  let entry: Entry
  let author: String
  enum Fixture { case join, removed }
  var fixture: Fixture? = nil
  var displayName: String? = nil
  var sourceID: String? = nil
  var id: UInt64 { entry.id }
  var canRedact: Bool {
    (author == "You" || sourceID == "recorded" || sourceID == "shared-phrase") && !entry.pending && fixture != .join && fixture != .removed
  }
  var date: Date { Date(timeIntervalSince1970: Double(entry.unixMS) / 1000) }

  static func examples(_ destination: Destination = .night, now: Date = Date()) -> [Message] {
    let start = Calendar.current.startOfDay(for: now).addingTimeInterval(-35)
    func item(_ second: UInt64, _ name: String, _ text: String, _ fixture: Fixture? = nil) -> Message {
      Message(entry: Entry(id: second, ms: second * 1000,
        unixMS: UInt64(start.timeIntervalSince1970 + Double(second)) * 1000,
        pending: false, text: text, speech: fixture == nil), author: name, fixture: fixture)
    }
    if destination == .solo { return [] }
    if destination == .group {
      return [
        item(1, "Nora", "Which trail should we take on Saturday?"),
        item(13, "Maya", "The lake loop is open again."),
        item(29, "Leo", "I’ll pack a picnic."),
        item(45, "Nora", "Great, let’s start at nine.")
      ]
    }
    return [
      item(2, "Maya", "Let’s take the first train and meet by the ticket office."),
      item(6, "Leo", "I just checked the timetable. The first one leaves at seven thirty."),
      item(18, "You", "I’ll bring the tickets."),
      item(37, "Nora", "Joined the transcript", .join),
      item(41, "Nora", "What time should I be there?"),
      item(47, "Leo", "Message redacted", .removed),
      item(53, "Maya", "Seven fifteen. I’ll see you both there!")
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
    default: StageInk.accent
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
      } else {
        Text(verbatim: row.text).font(.system(size: readingSize)).lineSpacing(2)
          .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      }
    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
      .background(row.speech || notice ? Color.clear : Color.secondary.opacity(0.08),
                  in: RoundedRectangle(cornerRadius: 12))
      .overlay {
        RoundedRectangle(cornerRadius: 12)
          .stroke(highlighted ? StageInk.accent : Color.secondary.opacity(row.speech ? 0.22 : 0),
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
