import SwiftUI

struct Room: Hashable {
  let destination: Destination
  let day: Int?
  var simulatedAt: Date? = nil
  static let solo = Room(destination: .solo, day: nil)
  static let night = Room(destination: .night, day: 0)

  static func list(_ target: Destination) -> [Room] {
    if target == .solo { return [.solo] }
    let sessions = [0, 4].map { Room(destination: target, day: $0) }
    return [Room(destination: target, day: nil)] + sessions
  }

  static let all = Destination.allCases.flatMap(list)
  var name: String { destination.display }
  var label: String {
    if let simulatedAt { return simulatedAt.formatted(date: .abbreviated, time: .standard) }
    guard let day else { return self == .solo ? "Local history" : isDM ? "Private DM" : "Group chat" }
    let date = Calendar.current.date(byAdding: .day, value: -day, to: Library.today)!
    let end = date.formatted(.dateTime.month().day())
    if day == 0 && !destination.isPerson {
      let start = date.addingTimeInterval(-35).formatted(.dateTime.month().day())
      return start + " – " + end
    }
    return end
  }

  var title: String {
    if simulatedAt != nil { return "Practice session" }
    if day == nil { return label }
    switch destination {
    case .night: return day == 0 ? "Station meetup" : "Route planning"
    case .group: return day == 0 ? "Saturday hike" : "Packing list"
    case .maya: return day == 0 ? "Early departure" : "Seat reservations"
    case .leo: return day == 0 ? "Platform change" : "Bike carriage"
    case .nora: return day == 0 ? "Breakfast plans" : "Weekend forecast"
    default: return label
    }
  }
}

enum Library {
  static let today = Calendar.current.startOfDay(for: Date())

  static func seed(_ room: Room) -> [Message] {
    guard let day = room.day else { return Room.direct(room.destination) }
    let date = Calendar.current.date(byAdding: .day, value: -day, to: today)!
    if room.destination == .night && day == 0 { return Message.examples(now: date) }
    let lines: [(String, Bool, String)]
    switch room.destination {
    case .night:
      lines = [("Leo", true, "We can change trains in Portland or stay on until Seattle."),
        ("Maya", false, "Portland gives us forty minutes to change."),
        ("Nora", true, "Let’s take that one. I can pick up the rental car at noon.")]
    case .group:
      if day == 0 { return Message.examples(.group) }
      lines = [("Maya", true, "Can someone bring the camping stove?"),
        ("Leo", false, "I packed fuel and a lighter."),
        ("Nora", true, "I’ll take care of water and the first aid kit."),
        ("You", false, "Map downloaded for offline use.")]
    case .maya:
      lines = day == 0 ? [
        ("Maya", true, "I’m taking the early bus to the station."),
        ("You", false, "I can meet you at the north entrance."),
        ("Maya", true, "Perfect. There’s a coffee cart by the doors.")] : [
        ("You", true, "Could you reserve two seats near the luggage rack?"),
        ("Maya", false, "Done. Carriage C, seats 12 and 13.")]
    case .leo:
      lines = day == 0 ? [
        ("Leo", true, "They moved our train to the other side of the station."),
        ("You", false, "Use the footbridge by the elevators."),
        ("Leo", true, "I can see the departure board from here.")] : [
        ("Leo", false, "Two bicycle spaces left."),
        ("You", true, "Book both. Nora is bringing her bike too.")]
    case .nora:
      lines = day == 0 ? [
        ("Nora", true, "The bakery opens at half past six."),
        ("You", false, "Two croissants and a black coffee, please."),
        ("Nora", true, "I’ll pick them up before the bus arrives.")] : [
        ("You", true, "The forecast says rain after lunch."),
        ("Nora", false, "Bring a waterproof jacket for the ridge.")]
    case .solo: return []
    }
    return lines.enumerated().map { index, line in
      let ms = UInt64(3 + index * 14) * 1000
      return Message(entry: Entry(id: ms, ms: ms, unixMS: UInt64(date.timeIntervalSince1970 + 32400) * 1000 + ms,
        pending: false, text: line.2, speech: line.1), author: line.0)
    }
  }
}

struct Sidebar: View {
  let room: Room
  @ObservedObject var mic: Microphone
  let hasTranscript: Bool
  let stop: () -> Void
  let storageFailed: Bool
  let select: (Room) -> Void
  @Binding var panel: Panel?

  func shortcut(_ title: String, _ key: String, _ icon: String, _ target: Panel) -> some View {
    Button { panel = target } label: {
      HStack {
        Image(systemName: icon).frame(width: 20)
        Text(title)
        Spacer()
        Text(key).foregroundStyle(.secondary).font(.callout)
      }.padding(.horizontal, 9).frame(height: 31).contentShape(Rectangle())
    }.buttonStyle(.plain)
  }

  func heading(_ text: String) -> some View {
    Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
      .padding(.leading, 10).padding(.top, 10).padding(.bottom, 2)
  }

  func item(_ target: Room) -> some View {
    let selected = room.destination == target.destination
    return Button { select(target) } label: {
      HStack(spacing: 10) {
        if target.destination.isPerson { Avatar(name: target.destination.rawValue) }
        else {
          Image(systemName: target.destination.symbol).frame(width: 32, height: 32)
            .foregroundStyle(selected ? Color.accentColor : .secondary)
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(target.name).fontWeight(selected ? .semibold : .medium)
          if target == .solo && (hasTranscript || mic.active || mic.finishing || !mic.problem.isEmpty || storageFailed) {
            let error = !mic.problem.isEmpty || storageFailed
            let status = error ? "Check capture" : mic.finishing ? "Finishing" : mic.active ? (hasTranscript ? "Mic on" : "Starting") : "Paused"
            Label(status, systemImage: error ? "exclamationmark.triangle" : mic.active ? "mic.fill" : "mic.slash")
              .font(.caption.weight(.medium)).foregroundStyle(error ? Color.orange : mic.active ? Color.red : Color.secondary)
              .help(error ? "Open My Notes for details" : mic.status)
          }
          if target.destination.isPerson {
            Text(target.destination.handle).font(.caption).foregroundStyle(.secondary)
          }
        }
        Spacer()
      }.padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
        .background(selected ? Color.accentColor.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 9))
    }.buttonStyle(.plain)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack {
        Image(systemName: "waveform").font(.title2.bold()).foregroundStyle(Color.accentColor)
        Text("Steno").font(.title2.bold())
        Spacer()
        Button { panel = .settings } label: { Image(systemName: "gearshape") }
          .buttonStyle(.plain).help("Settings (⌘,)").accessibilityLabel("Settings")
      }.padding(10)
      shortcut("Content", "⌘F", "magnifyingglass", .search)
      shortcut("Conversations", "⌘K", "arrow.left.arrow.right", .switcher)
      shortcut("Commands", "⇧⌘P", "command", .commands)
      Divider().padding(.vertical, 8)
      HStack(spacing: 4) {
        item(.solo)
        if room != .solo && (mic.active || hasTranscript) {
          Button(action: stop) { Image(systemName: "stop.circle").font(.title3) }
            .buttonStyle(.plain).disabled(mic.finishing).help("Stop My Notes transcript")
            .accessibilityLabel("Stop My Notes transcript")
        }
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 2) {
          heading("People · Demo")
          ForEach([Destination.maya, .leo, .nora], id: \.self) { item(Room.list($0)[0]) }
          heading("Groups · Demo")
          item(Room.list(.night)[0])
          item(Room.list(.group)[0])
        }
      }
    }.padding(.horizontal, 12).padding(.top, 9).frame(width: 216).background(Color(nsColor: .windowBackgroundColor))
  }
}
