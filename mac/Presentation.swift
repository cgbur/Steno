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
  @AppStorage("appearance") var appearance = Appearance.auto
  var body: some View {
    Picker("Appearance", selection: $appearance) {
      ForEach(Appearance.allCases, id: \.self) { choice in
        Text(choice.rawValue).tag(choice)
      }
    }.pickerStyle(.segmented).padding(26).frame(width: 360)
      .onChange(of: appearance) { _, choice in NSApp.appearance = choice.native }
  }
}

struct Message: Identifiable {
  let entry: Entry
  let author: String
  enum Fixture { case join, removed, timetable }
  var fixture: Fixture? = nil
  var id: UInt64 { entry.id }
  var date: Date { Date(timeIntervalSince1970: Double(entry.unixMS) / 1000) }

  static func examples(now: Date = Date()) -> [Message] {
    let start = Calendar.current.startOfDay(for: now).addingTimeInterval(-35)
    func item(_ second: UInt64, _ name: String, _ speech: Bool, _ text: String, _ fixture: Fixture? = nil) -> Message {
      Message(entry: Entry(id: second, ms: second * 1000,
        unixMS: UInt64(start.timeIntervalSince1970 + Double(second)) * 1000,
        pending: false, text: text, speech: speech), author: name, fixture: fixture)
    }
    return [
      item(2, "Maya", true, "Let’s take the first train and meet by the ticket office."),
      item(6, "Leo", false, "Here’s the timetable. https://example.com/trains", .timetable),
      item(18, "Maya", false, "I’ll bring the tickets."),
      item(37, "Nora", false, "Joined the session · Earlier messages are hidden from Nora", .join),
      item(41, "Nora", true, "What time should I be there?"),
      item(47, "Leo", false, "Message redacted", .removed),
      item(53, "Maya", true, "Seven fifteen. I’ll see you both there!")
    ]
  }
}

struct MessageRow: View {
  let message: Message
  let redact: () -> Void
  @Environment(\.colorScheme) private var scheme
  private var row: Entry { message.entry }
  private var notice: Bool { message.fixture == .join || message.fixture == .removed }
  private var color: Color {
    switch message.author {
    case "Leo": .indigo
    case "Nora": .orange
    default: scheme == .dark ? .mint : Color(red: 0.04, green: 0.43, blue: 0.39)
    }
  }

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Text(clock(row.ms)).monospacedDigit().font(.caption).foregroundStyle(.secondary)
        .padding(.top, 4)
      Image(systemName: notice ? "info.circle" : row.speech ? "waveform" : "keyboard")
        .foregroundStyle(color).frame(width: 32, height: 32)
        .background(color.opacity(0.12), in: Circle())
      VStack(alignment: .leading, spacing: 5) {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
          Text(message.author).fontWeight(.semibold)
          Text(notice ? "Session" : row.speech ? "Speech" : "Typed").foregroundStyle(.secondary)
          Spacer()
          Text(message.date, style: .date).foregroundStyle(.secondary)
          Text(message.date, style: .time).foregroundStyle(.secondary)
        }.font(.callout)
        if row.pending {
          Text("Speech in progress…").italic().foregroundStyle(.secondary)
        } else if notice {
          Text(row.text).italic().foregroundStyle(.secondary)
        } else if message.fixture == .timetable {
          Text("Here’s the timetable. [example.com/trains](https://example.com/trains)").font(.system(size: 16))
        } else {
          Text(verbatim: row.text).font(.system(size: 16)).lineSpacing(3)
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
      }
      if !row.pending && !notice {
        Button(action: redact) { Image(systemName: "eraser") }
          .buttonStyle(.plain).foregroundStyle(.secondary).help("Redact message")
      } else { Color.clear.frame(width: 15, height: 1) }
    }
  }
}
