import SwiftUI

extension Destination {
  var isPerson: Bool { self == .maya || self == .leo || self == .nora }
  var display: String {
    switch self {
    case .maya: "Maya Chen"
    case .leo: "Leo Rivera"
    case .nora: "Nora Patel"
    default: rawValue
    }
  }

  var handle: String {
    switch self {
    case .maya: "@maya.c"
    case .leo: "@leor"
    case .nora: "@nora.p"
    default: ""
    }
  }

  var speaker: String { isPerson ? rawValue : self == .night ? "Maya" : "Leo" }
}

struct Avatar: View {
  let name: String
  var body: some View {
    let person = Destination(rawValue: name)
    let color: Color = name == "You" ? .accentColor : name == "Leo" ? .purple : name == "Nora" ? .orange : .indigo
    let initials = (person?.display ?? name).split(separator: " ").compactMap(\.first)
    Text(String(initials.prefix(2))).font(.system(size: 11, weight: .bold))
      .foregroundStyle(color).frame(width: 32, height: 32)
      .background(color.opacity(0.13), in: Circle()).accessibilityHidden(true)
  }
}

extension Room {
  var isThread: Bool { self != .solo && day == nil && simulatedAt == nil }
  var isDM: Bool { destination.isPerson && day == nil && simulatedAt == nil }
  var home: Room { Room.list(destination)[0] }

  static func direct(_ target: Destination, now: Date = Date()) -> [Message] {
    let lines: [(Int, Bool, String)]
    switch target {
    case .maya:
      lines = [
        (4600, false, "I finally found that notebook from our last trip.\nThere’s a whole page of tiny maps in the back."),
        (4580, true, "The one with the sketch of the lighthouse?"),
        (4577, false, "Yes! I’ll bring it on the train."),
        (195, true, "Did we ever pick a meeting place?\nI can get to either entrance from the bus."),
        (180, false, "Meet by the station clock. I saved a window seat for you."),
        (18, true, "Thanks! I’ll bring breakfast."),
        (10, false, "I’ll bring coffee. Still oat milk?")]
    case .leo:
      lines = [
        (3020, true, "Do you still have the photos from the ferry?"),
        (3000, false, "Found them on my old laptop.\nI’ll bring the prints this weekend."),
        (95, false, "The platform changed to four. There’s a lift on the north side."),
        (82, true, "Got it. I’ll tell the others.")]
    case .nora:
      lines = [
        (5900, false, "Is there room for a bike on the train?"),
        (5892, true, "Yes, in the last carriage.\nWe can lock them up together."),
        (1450, false, "I found both locks. Remind me to give yours back."),
        (34, true, "I’ve got the keys in my bag.")]
    case .group, .night:
      let hiking = target == .group
      let thread: [(Int, String, String)] = hiking ? [
        (2010, "Nora", "Saturday still works for me. Is the trailhead parking lot open?"),
        (1990, "Maya", "Yes, but it fills up before nine. Let’s ride together."),
        (220, "You", "I can drive. There’s room for two more and the day packs."),
        (202, "Leo", "Count me in. I’ll bring the paper map."),
        (48, "Nora", "I’ll take the other seat. Shall we meet at the bakery?")] : [
        (1820, "Maya", "I just booked the sleeper. We’re all in the same carriage."),
        (1780, "You", "Perfect. I’ll bring a deck of cards."),
        (164, "Nora", "Which entrance are we using tonight?"),
        (150, "Leo", "North entrance by the ticket office. The timetable is in the station meetup transcript."),
        (38, "Maya", "I’ll be there a few minutes early with coffee.")]
      return thread.enumerated().map { i, line in
        Message(entry: Entry(id: UInt64(i + 1), ms: 0,
          unixMS: UInt64(now.addingTimeInterval(-Double(line.0) * 60).timeIntervalSince1970 * 1000),
          pending: false, text: line.2, speech: false), author: line.1)
      }
    default: return []
    }
    return lines.enumerated().map { index, line in
      let date = now.addingTimeInterval(-Double(line.0) * 60)
      return Message(entry: Entry(id: UInt64(index + 1), ms: 0,
        unixMS: UInt64(date.timeIntervalSince1970 * 1000), pending: false,
        text: line.2, speech: false), author: line.1 ? "You" : target.rawValue)
    }
  }

  static func practice(_ start: Date) -> [Message] {
    let script: [(UInt64, String, Bool, String)] = [
      (2, "Maya", true, "Can we pick one meeting spot? Last time we waited at opposite ends of the station."),
      (10, "You", true, "How about the clock inside the north entrance? We can see the departure board from there."),
      (23, "Maya", false, "Meet under the clock at 7:15."),
      (39, "Leo", true, "I’ll grab the tickets on the way in. Has anyone checked which carriage we’re in?"),
      (56, "You", false, "Carriage C · Seats 12–15"),
      (75, "Maya", true, "Perfect. I’ll bring breakfast for the train."),
      (92, "Leo", false, "I’ve got coffee covered.")
    ]
    return script.map { seconds, author, speech, text in
      Message(entry: Entry(id: seconds, ms: seconds * 1000,
        unixMS: UInt64(start.timeIntervalSince1970 * 1000) + seconds * 1000,
        pending: false, text: text, speech: speech), author: author)
    }
  }

  func simulation() -> [Message] {
    guard let date = simulatedAt else { return [] }
    let speaker = destination.speaker
    return [
      Message(entry: Entry(id: 1, ms: 0, unixMS: UInt64(date.timeIntervalSince1970 * 1000),
        pending: false, text: "Joined the simulated session", speech: false), author: speaker, fixture: .join),
      Message(entry: Entry(id: 2, ms: 1000, unixMS: UInt64(date.timeIntervalSince1970 * 1000) + 1000,
        pending: false, text: "Let’s put the plan here so we can find it later.", speech: true), author: speaker)
    ]
  }
}

extension Message {
  var display: String { Destination(rawValue: author)?.display ?? author }
  var erased: Message {
    Message(entry: Entry(id: id, ms: entry.ms, unixMS: entry.unixMS, pending: false,
                         text: "Message redacted", speech: false), author: author, fixture: .removed)
  }
}

struct DirectRow: View {
  let message: Message
  let highlighted: Bool
  let edit: () -> Void
  let redact: () -> Void
  var body: some View {
    let mine = message.author == "You"
    HStack(alignment: .top, spacing: 10) {
      if mine { Spacer(minLength: 40) } else { Avatar(name: message.author) }
      VStack(alignment: mine ? .trailing : .leading, spacing: 6) {
        HStack(spacing: 8) {
          Text(message.display).fontWeight(.semibold)
          Text(message.date, style: .time).foregroundStyle(.secondary)
            .help(message.date.formatted(date: .long, time: .standard))
          if message.canRedact {
            MessageOptions(edit: edit, remove: redact)
          }
        }.font(.callout)
        if message.fixture == .removed {
          Text("Message redacted").italic().foregroundStyle(.secondary)
        } else {
          Text(verbatim: message.entry.text).font(.system(size: 15)).lineSpacing(3)
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(mine ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).stroke(highlighted ? Color.accentColor : .clear, lineWidth: 2) }
        }
      }.frame(maxWidth: 510, alignment: mine ? .trailing : .leading)
      if !mine { Spacer(minLength: 40) }
    }
  }
}

enum ChatCommand: String, CaseIterable {
  case start = "/start", history = "/history", search = "/search"
  var hint: String {
    switch self {
    case .start: "Preview a simulated invite"
    case .history: "Browse session history"
    case .search: "Search content"
    }
  }
  static func matches(_ text: String, demo: Bool) -> [ChatCommand] {
    guard text.hasPrefix("/") else { return [] }
    return allCases.filter { (demo || $0 == .search) && $0.rawValue.hasPrefix(text.lowercased()) }
  }
}

struct Invite: View {
  let destination: Destination
  let join: () -> Void
  let cancel: () -> Void
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label("Simulated invite", systemImage: "person.2").font(.title2.bold())
      Text("Start a demo session with " + destination.display + "?").font(.headline)
      Text("This is a local walkthrough. Nobody will receive an invitation. The microphone stays off and private messages stay in their own thread.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Cancel", action: cancel)
        Button("Simulate join", action: join).keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width: 440)
  }
}

struct SessionHistory: View {
  let rooms: [Room]
  let current: Room
  let select: (Room?) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Session History").font(.title2.bold())
        Spacer()
        Button { select(nil) } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
      }
      Text(current.name + " · Simulated timelines").foregroundStyle(.secondary)
      ScrollView {
        VStack(spacing: 6) {
          ForEach(rooms, id: \.self) { room in
            Button { select(room) } label: {
              HStack {
                Image(systemName: "waveform")
                Text(room.title).fontWeight(.medium)
                Spacer()
                Text(room.label).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
              }.padding(12).contentShape(Rectangle())
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            }.buttonStyle(.plain)
          }
        }
      }.frame(height: min(310, CGFloat(rooms.count) * 54))
    }.padding(22).frame(width: 490)
  }
}
