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

  var speaker: String { isPerson ? rawValue : self == .night ? "Maya" : "Leo" }
}

struct Avatar: View {
  let name: String
  var size: CGFloat = 32
  var body: some View {
    let person = Destination(rawValue: name)
    let palette: [Color] = [.blue, .purple, .orange, .indigo, .pink, .teal]
    let index = name.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
    let color: Color = name == "You" ? .accentColor : name.hasPrefix("Leo") ? .purple :
      name.hasPrefix("Nora") ? .orange : name.hasPrefix("Maya") ? .indigo : palette[index]
    let initials = (person?.display ?? name).split(separator: " ").compactMap(\.first)
    Text(String(initials.prefix(2))).font(.system(size: size * 0.35, weight: .semibold))
      .foregroundStyle(color).frame(width: size, height: size)
      .background(LinearGradient(colors: [color.opacity(0.22), color.opacity(0.09)], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle()).accessibilityHidden(true)
  }
}

extension Room {
  static func practice(_ start: Date) -> [Message] {
    let script: [(UInt64, String, Bool, String)] = [
      (2, "Maya", true, "Can we pick one meeting spot? Last time we waited at opposite ends of the station."),
      (10, "You", true, "How about the clock inside the north entrance? We can see the departure board from there."),
      (23, "Maya", true, "Meet under the clock at 7:15."),
      (39, "Leo", true, "I’ll grab the tickets on the way in. Has anyone checked which carriage we’re in?"),
      (56, "You", true, "Carriage C · Seats 12–15"),
      (75, "Maya", true, "Perfect. I’ll bring breakfast for the train."),
      (92, "Leo", true, "I’ve got coffee covered.")
    ]
    return script.map { seconds, author, speech, text in
      Message(entry: Entry(id: seconds, ms: seconds * 1000,
        unixMS: UInt64(start.timeIntervalSince1970 * 1000) + seconds * 1000,
        pending: false, text: text, speech: speech), author: author)
    }
  }

  func simulation(joinedAt: Date? = nil) -> [Message] {
    guard let date = simulatedAt else { return [] }
    let speaker = destination.speaker
    let offset = UInt64(max(0, (joinedAt ?? date).timeIntervalSince(date)) * 1000)
    let wall = UInt64(date.timeIntervalSince1970 * 1000) + offset
    return [
      Message(entry: Entry(id: 1, ms: offset, unixMS: wall,
        pending: false, text: "Joined the transcript", speech: false), author: speaker, fixture: .join),
      Message(entry: Entry(id: 2, ms: offset, unixMS: wall,
        pending: false, text: destination == .group ? "Let’s meet by the bakery at eight and drive together." : "Let’s meet by the station clock at seven fifteen.", speech: true), author: speaker)
    ]
  }
}

extension Message {
  var display: String { displayName ?? Destination(rawValue: author)?.display ?? author }
  var erased: Message {
    Message(entry: Entry(id: id, ms: entry.ms, unixMS: entry.unixMS, pending: false,
                         text: "Message redacted", speech: false), author: author, fixture: .removed)
  }
}

struct Invite: View {
  let join: () -> Void
  let cancel: () -> Void
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label("Shared transcript · Demo", systemImage: "person.2").font(.title2.bold())
      Text("Try a transcript with Maya and Leo?").font(.headline)
      Text("Open Readers to see what a late reader can read. This demo uses scripted speech. It sends no invites and leaves your microphone unchanged.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Cancel", action: cancel)
        Button("Start demo", action: join).keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width: 440)
  }
}

struct ExampleShelf: View {
  let archives: [Room]
  let library: [Room: [Message]]
  let audiences: [Room:DemoAudience]
  let open: (Room) -> Void
  @ViewState private var selected = Set<String>()

  private func speakers(_ target: Room) -> [String] {
    let names = (audiences[target]?.recipients ?? []).map(\.first) +
      Hit.authors([target], library).filter { $0 != "You" }
    return names.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
  }
  private var people: [String] {
    let counts = Dictionary(grouping: archives.flatMap(speakers), by: { $0 }).mapValues(\.count)
    return counts.keys.sorted { a, b in
      counts[a] == counts[b] ? a < b : counts[a]! > counts[b]!
    }
  }
  var body: some View {
    let results = archives.filter { selected.isSubset(of: speakers($0)) }
    let summary = people.filter(selected.contains).joined(separator: " + ")
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        ForEach(people, id: \.self) { name in
          Button { if !selected.insert(name).inserted { selected.remove(name) } } label: {
            HStack(spacing: 7) {
              Avatar(name: name, size: 30)
              Text(name).fontWeight(.medium)
            }.padding(.leading, 4).padding(.trailing, 12).padding(.vertical, 4)
              .background(selected.contains(name) ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.055), in: Capsule())
              .overlay(Capsule().stroke(selected.contains(name) ? Color.accentColor : .clear))
          }.buttonStyle(.plain).help("Filter by " + name)
            .accessibilityAddTraits(selected.contains(name) ? .isSelected : [])
        }
        if !selected.isEmpty {
          Button { selected = [] } label: { Image(systemName: "xmark.circle.fill") }
            .buttonStyle(.plain).foregroundStyle(.secondary).help("Clear filter")
        }
      }
      HStack {
        Text(summary.isEmpty ? "Past transcripts" : "With " + summary)
          .font(.system(size: 18, weight: .semibold))
        Spacer()
        Text(results.count.formatted()).foregroundStyle(.secondary)
      }.padding(.top, 12)
      if results.isEmpty {
        Text("No past transcripts with everyone selected.").foregroundStyle(.secondary)
      }
      ForEach(results, id: \.self) { target in
        Button { open(target) } label: {
          HStack(spacing: 15) {
            HStack(spacing: -8) {
              ForEach(speakers(target).prefix(3), id: \.self) { name in
                Avatar(name: name, size: 34)
                  .background(Color(nsColor: .windowBackgroundColor), in: Circle())
                  .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
              }
            }.frame(width: 88, alignment: .leading)
            VStack(alignment: .leading, spacing: 5) {
              Text(target.title).font(.system(size: 15, weight: .medium))
              Text(speakers(target).joined(separator: ", ")).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(target.label).font(.callout).foregroundStyle(.secondary)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
          }.padding(.vertical, 9).padding(.horizontal, 4).contentShape(Rectangle())
        }.buttonStyle(.plain)
        Divider()
      }
    }.padding(.top, 14)
  }
}
