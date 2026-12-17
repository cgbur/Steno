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
  @Environment(\.colorScheme) private var scheme
  var size: CGFloat = 32
  var body: some View {
    let person = Destination(rawValue: name)
    let index = name.utf8.reduce(0) { ($0 * 31 + Int($1)) % 8 }
    let tone = name == "You" ? 0 : name.hasPrefix("Leo") ? 2 : name.hasPrefix("Maya") ? 1 : index
    let color = StageInk.color(tone, dark:scheme == .dark)
    let initials = (person?.display ?? name).split(separator: " ").compactMap(\.first)
    Text(String(initials.prefix(2))).font(.system(size: size * 0.35, weight: .semibold))
      .foregroundStyle(color).frame(width: size, height: size)
      .background(LinearGradient(colors: [color.opacity(0.22), color.opacity(0.09)], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle()).accessibilityHidden(true)
  }
}

extension Room {
  // Original practice conversation. Each entry is one recognition result,
  // including interruptions and consecutive phrases by the same person.
  static let opening: [(UInt64, String, String)] = [
    (2, "Maya", "I took the ferry out on Saturday to try the new map. It worked beautifully until we got about halfway across."),
    (11, "Maya", "Then I put my phone in my pocket for a minute, opened it again, and the whole island was gone."),
    (19, "You", "When you say gone, could you still see the route?"),
    (23, "Maya", "Yeah, the little blue line was there. I could see where I was, too. Just no streets or anything underneath it."),
    (32, "Leo", "Oh, I think I know what happened."),
    (35, "Leo", "We save the route when you tap the star, but the map underneath it only sticks around for as long as the app is open."),
    (45, "You", "Right."),
    (46, "Leo", "So if the phone needs that memory for something else, we lose the map. You’d never notice in town because it comes straight back."),
    (56, "Maya", "That’s the thing. I’d already saved the walk. I even checked before we left because I know there’s no signal out there."),
    (66, "Maya", "I don’t think I’d ever go looking for a second download button."),
    (71, "You", "What if saving the walk just saved the map with it?"),
    (75, "You", "I guess the question is how much we’d have to download. Say I’ve got thirty walks saved around the same lake."),
    (84, "Leo", "Well, those would share most of the same tiles."),
    (88, "Leo", "The expensive part is how far you let people zoom in.")
  ]

  static let continuation: [(String, String, TimeInterval?)] = [
    ("Leo", "One more zoom level roughly quadruples the download.", 93),
    ("Maya", "How close do I need to get to see a trail junction?", 98),
    ("Leo", "Here, let me pull up the one you walked. Is this the fork by the water tower?", 103),
    ("Maya", "A little farther north.", 109),
    ("Leo", "There?", 111),
    ("Maya", "Yeah. That’s plenty. I can see which path runs along the shore and which one cuts back through the trees.", 112),
    ("You", "Okay, so let’s try that level. Save a strip on either side of the walk, wide enough that if you miss a turn you can still find your way back.", 121),
    ("You", "What happens if I’m on the boat already and the download hasn’t finished?", 134),
    ("Maya", "Tell me before I leave. Put a little check beside the walk once it’s actually on the phone.", 140),
    ("Leo", "I can get a build together by Thursday. I’ll test it in airplane mode, kill the app, then open it again.", 148),
    ("Leo", "That’s the bit our test missed.", 157),
    ("Maya", "Send it my way, too. I’m going back out on Saturday and I’d love to try the same walk again.", 162),
    ("You", "Perfect. Let’s hold off on the download button until we’ve tried that.", 172)
  ]

  static func practice(_ start: Date) -> [Message] {
    opening.map { seconds, author, text in
      Message(entry: Entry(id: seconds, ms: seconds * 1000,
        unixMS: UInt64(start.timeIntervalSince1970 * 1000) + seconds * 1000,
        pending: false, text: text, speech: true), author: author)
    }
  }

  func simulation(joinedAt: Date? = nil) -> [Message] {
    guard let date = simulatedAt else { return [] }
    let speaker = destination.speaker
    let offset = UInt64(max(0, (joinedAt ?? date).timeIntervalSince(date)) * 1000)
    let wall = UInt64(date.timeIntervalSince1970 * 1000) + offset
    var history: [Message] = []
    if destination == .group, offset > 60000 {
      let earlier: [(UInt64,String,String)] = [
        (0,"Maya","We’ll need two cars if we’re all going up to the trailhead. Where should we leave the second one?"),
        (1,"Leo","There’s a little lot behind the bakery. I can pick you up there on the way out."),
        (2,"Maya","That works. I’d love to get on the trail while the light is still coming through the trees.")
      ]
      history = earlier.map { index, name, text in
        let ago = (3-index)*20000
        return Message(entry:Entry(id:10+index,ms:offset-ago,unixMS:wall-ago,pending:false,text:text,speech:true),author:name)
      }
    }
    return history + [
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
      Text("Nora can read along later. This example uses scripted speech and leaves your microphone off.")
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
  var group = Set<String>()
  let open: (Room) -> Void
  let review: (([String]) -> Void)?
  var person: String? = nil
  @ViewState private var selected = Set<String>()

  private func speakers(_ target: Room) -> [String] {
    let names = (audiences[target]?.readers ?? []).map(\.first) +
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
    let results = archives.filter { (group.isEmpty || Set(speakers($0)) == group) && selected.isSubset(of: speakers($0)) && (person == nil || speakers($0).contains(person!)) }
    let summary = people.filter(selected.contains).joined(separator: " + ")
    VStack(alignment: .leading, spacing: 12) {
      if group.isEmpty, person == nil, let review { StartAgain(groups: StartAgain.ranked(archives.map(speakers)), review: review) }
      HStack {
        Text(person == nil ? "Past transcripts" : "Together").font(.title3.weight(.semibold))
        Spacer()
        if group.isEmpty && person == nil { Menu {
          ForEach(people, id: \.self) { name in
            Button { if !selected.insert(name).inserted { selected.remove(name) } } label: {
              if selected.contains(name) { Label(name, systemImage: "checkmark") }
              else { Text(name) }
            }
          }
          Divider()
          Button("Clear filter") { selected = [] }.disabled(selected.isEmpty)
        } label: {
          Label(summary.isEmpty ? "Filter" : summary, systemImage: "line.3.horizontal.decrease")
        }.menuStyle(.borderlessButton).fixedSize() }
        Text(results.count.formatted()).foregroundStyle(.secondary)
      }.padding(.top, 12)
      if results.isEmpty {
        Text(person.map { "No transcripts with \($0) yet." } ?? "No past transcripts with everyone selected.").foregroundStyle(.secondary)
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
