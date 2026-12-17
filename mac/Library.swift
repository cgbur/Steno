import SwiftUI

struct StenoWordmark: View {
  @Environment(\.colorScheme) private var scheme
  var initial = false

  var body: some View {
    let size: CGFloat = initial ? 92 : 34
    HStack(alignment:.lastTextBaseline,spacing:initial ? 1 : 2) {
      Text(verbatim:initial ? "S" : "Steno")
        .font(Font(Lettermark.font(size:size))).tracking(-size * 0.055)
      Circle().fill(StageInk.color(0,dark:scheme == .dark))
        .frame(width:size * 0.18,height:size * 0.18)
    }.fixedSize().accessibilityElement(children:.ignore).accessibilityLabel("Steno")
  }
}

struct Room: Hashable {
  let destination: Destination
  let day: Int?
  var simulatedAt: Date? = nil
  var directoryDemo = false
  static let solo = Room(destination: .solo, day: nil)
  static let library = Room(destination: .night, day: nil)
  static let night = Room(destination: .night, day: 0)

  static func list(_ target: Destination) -> [Room] {
    if target == .solo { return [] }
    let sessions = [0, 4].map { Room(destination: target, day: $0) }
    return sessions
  }

  static let all = Destination.allCases.flatMap(list)
  var name: String {
    if directoryDemo { return "Shared transcript" }
    return self == .library ? "Shared transcripts" : destination.display
  }
  var label: String {
    if let simulatedAt { return simulatedAt.formatted(date: .abbreviated, time: .standard) }
    guard let day else { return self == .solo ? "Local history" : "Examples" }
    let date = Calendar.current.date(byAdding: .day, value: -day, to: Library.today)!
    let end = date.formatted(.dateTime.month().day())
    if day == 0 && !destination.isPerson {
      let start = date.addingTimeInterval(-35).formatted(.dateTime.month().day())
      return start + " – " + end
    }
    return end
  }

  var title: String {
    if directoryDemo { return "Riverside walk" }
    if simulatedAt != nil { return destination == .group ? "Trailhead plans" : "Offline maps review" }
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
    guard let day = room.day else { return [] }
    let date = Calendar.current.date(byAdding: .day, value: -day, to: today)!
    if room.destination == .night && day == 0 { return Message.examples(now: date) }
    let lines: [(String, String)]
    switch room.destination {
    case .night:
      lines = [("Leo", "We can change trains in Portland or stay on until Seattle."),
        ("Maya", "Portland gives us forty minutes to change."),
        ("Nora", "Let’s take that one. I can pick up the rental car at noon.")]
    case .group:
      if day == 0 { return Message.examples(.group) }
      lines = [("Maya", "Can someone bring the camping stove?"),
        ("Leo", "I packed fuel and a lighter."),
        ("Nora", "I’ll take care of water and the first aid kit."),
        ("You", "Map downloaded for offline use.")]
    case .maya:
      lines = day == 0 ? [
        ("Maya", "I’m taking the early bus to the station."),
        ("You", "I can meet you at the north entrance."),
        ("Maya", "Perfect. There’s a coffee cart by the doors.")] : [
        ("You", "Could you reserve two seats near the luggage rack?"),
        ("Maya", "Done. Carriage C, seats 12 and 13.")]
    case .leo:
      lines = day == 0 ? [
        ("Leo", "They moved our train to the other side of the station."),
        ("You", "Use the footbridge by the elevators."),
        ("Leo", "I can see the departure board from here.")] : [
        ("Leo", "Two bicycle spaces left."),
        ("You", "Book both. Nora is bringing her bike too.")]
    case .nora:
      lines = day == 0 ? [
        ("Nora", "The bakery opens at half past six."),
        ("You", "Two croissants and a black coffee, please."),
        ("Nora", "I’ll pick them up before the bus arrives.")] : [
        ("You", "The forecast says rain after lunch."),
        ("Nora", "Bring a waterproof jacket for the ridge.")]
    case .solo: return []
    }
    return lines.enumerated().map { index, line in
      let ms = UInt64(3 + index * 14) * 1000
      return Message(entry: Entry(id: ms, ms: ms, unixMS: UInt64(date.timeIntervalSince1970 + 32400) * 1000 + ms,
        pending: false, text: line.1, speech: true), author: line.0)
    }
  }
}

struct Sidebar: View {
  let room: Room
  @ObservedObject var mic: Microphone
  @ObservedObject var pilot: Pilot
  @ObservedObject var sharedMic: Microphone
  let workspace: Bool
  let workspaceSelection: ReaderGroup?
  let browsingWorkspace: Bool
  let workspaceName: String?
  @EnvironmentObject private var access: AgentAccess
  let switchWorkspace: (() -> Void)?
  let compose: (() -> Void)?
  let openWorkspace: (ReaderGroup?,Bool) -> Void
  let openDocument: (String) -> Void
  let directory: [DemoAudience.Reader]
  let joined: [Room]
  let personal: [Record]
  let reveal: (Record) -> Void
  let hasTranscript: Bool
  let stop: () -> Void
  let storageFailed: Bool
  let select: (Room) -> Void
  let browse: (DemoAudience.Reader?) -> Void
  let person: DemoAudience.Reader?
  @Environment(\.colorScheme) private var scheme
  @Binding var panel: Panel?

  func shortcut(_ title: String, _ key: String, _ icon: String, _ target: Panel) -> some View {
    Button { panel = target } label: {
      HStack {
        Image(systemName: icon).frame(width: 20)
        Text(title)
        Spacer()
        Text(key).foregroundStyle(.secondary).font(.callout)
      }.padding(.horizontal, 9).frame(height: 31).contentShape(Rectangle())
    }.buttonStyle(TranscriptRowStyle()).help(title + " (" + key + ")")
  }

  func workspaceRow(_ group:ReaderGroup,roster:PilotRoster) -> some View {
    let names = group.names(roster)
    return Button { openWorkspace(group,true) } label: {
      HStack(spacing:9) {
        FaceStack(names:names,size:25)
        Text(names.count > 1 ? names.map { String($0.prefix { $0 != " " }) }.joined(separator:", ") : names[0]).lineLimit(1)
        Spacer(minLength:0)
        if roster.rooms.contains(where:{ReaderGroup($0.readers,excluding:roster.me) == group}) {
          Circle().fill(StageInk.accent).frame(width:7,height:7).accessibilityLabel("Live transcript")
        }
      }.padding(.horizontal,8).frame(height:34).contentShape(Rectangle())
        .background(workspace && group == workspaceSelection && (browsingWorkspace || roster.joined == nil) ? Color.primary.opacity(0.07) : .clear,in:RoundedRectangle(cornerRadius:9))
    }.buttonStyle(TranscriptRowStyle()).help(names.joined(separator:", "))
  }

  func heading(_ text: String) -> some View {
    Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
      .padding(.leading, 10).padding(.top, 10).padding(.bottom, 2)
  }

  func item(_ target: Room) -> some View {
    let selected = !workspace && target == room && person == nil
    return Button { select(target) } label: {
      HStack(spacing: 10) {
        Image(systemName: target == .solo ? "text.document" : target == .library ? "square.stack" : "waveform")
          .frame(width: 20).foregroundStyle(selected ? StageInk.color(0,dark:scheme == .dark) : .secondary)
        VStack(alignment: .leading, spacing: 3) {
          Text(target == .solo ? "My transcripts" : target == .library ? "Shared examples" : target.title)
            .fontWeight(selected ? .semibold : .medium).lineLimit(1)
          if target == .solo && (hasTranscript || mic.active || mic.finishing || !mic.problem.isEmpty || storageFailed) {
            let error = !mic.problem.isEmpty || storageFailed
            let status = error ? "Check capture" : mic.finishing ? "Finishing" : mic.active ? (hasTranscript ? "Live" : "Starting") : "Paused"
            Label(status, systemImage: error ? "exclamationmark.triangle" : mic.active ? "waveform" : "pause.fill")
              .font(.caption.weight(.medium)).foregroundStyle(error ? Color.orange : mic.active ? Color.red : Color.secondary)
              .help(error ? "Open My transcripts for details" : mic.status)
          }
        }
        Spacer()
      }.padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
        .background(selected ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 9))
    }.buttonStyle(TranscriptRowStyle())
  }

  @ViewState private var overSettings = false
  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack {
        StenoWordmark()
        Spacer()
        Button { panel = .settings } label: {
          Image(systemName:"gearshape").frame(width:30,height:30).contentShape(Rectangle())
            .background(.primary.opacity(overSettings ? 0.10 : 0),in:RoundedRectangle(cornerRadius:8))
            .overlay(alignment:.trailing) {
              if overSettings {
                Text("⌘,").font(.callout.weight(.medium)).fixedSize().offset(x:-34).allowsHitTesting(false)
              }
            }
        }.onHover { overSettings = $0 }
          .buttonStyle(.plain).help("Settings (⌘,)").accessibilityLabel("Settings")
      }.padding(10)
      shortcut("Quick open", "⌘K", "magnifyingglass", .switcher)
      if BuildFeatures.examples { shortcut("Commands", "⇧⌘P", "command", .commands) }
      Divider().padding(.vertical, 8)
      HStack(spacing: 4) {
        item(.solo)
        if room != .solo && (mic.active || hasTranscript) {
          Button(action: stop) { Image(systemName: "stop.circle").font(.title3) }
            .buttonStyle(.plain).disabled(mic.finishing).help("Stop private transcript")
            .accessibilityLabel("Stop private transcript")
        }
      }
      if workspaceName != nil && joined.isEmpty {
        HStack(spacing:2) {
          Button { openWorkspace(nil,true) } label: {
            Label("Shared",systemImage:"person.2")
              .lineLimit(1).fontWeight(workspace && workspaceSelection == nil ? .semibold : .regular)
              .padding(.horizontal,8).frame(maxWidth:.infinity,minHeight:32,alignment:.leading)
              .contentShape(Rectangle())
          }.buttonStyle(TranscriptRowStyle())
          if let compose {
            Button(action:compose) {
              Image(systemName:"square.and.pencil").font(.system(size:15,weight:.semibold))
                .foregroundStyle(StageInk.accent).frame(width:28,height:28).contentShape(Rectangle())
            }
              .buttonStyle(.plain).help("New Steno (⌘N)").accessibilityLabel("New Steno")
          }
        }.background(workspace && workspaceSelection == nil ? Color.primary.opacity(0.07) : .clear,in:RoundedRectangle(cornerRadius:9))
          .disabled(hasTranscript || mic.active || mic.finishing)
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 4) {
          if let roster = pilot.roster, !hasTranscript && !mic.active && !mic.finishing && joined.isEmpty {

            let incoming = roster.rooms.filter { $0.recorder != nil && $0.recorder != roster.me && $0.readers.contains(roster.me) }
            if !incoming.isEmpty { heading("Live") }
            ForEach(incoming) { recording in
              let label = pilot.vault?.store.lines.values.first(where:{ $0.room == recording.id })?.title ?? ""
              Button { openDocument(recording.id) } label: {
                HStack(spacing:8) {
                  Circle().fill(StageInk.accent).frame(width:7,height:7)
                  Text(label.isEmpty ? roster.displayName(recording.recorder ?? "") ?? "Live Steno" : label)
                    .lineLimit(1).fontWeight(.medium)
                }.padding(.horizontal,10).frame(maxWidth:.infinity,minHeight:34,alignment:.leading).contentShape(Rectangle())
              }.buttonStyle(TranscriptRowStyle()).help("View live transcript")
            }
            if roster.members.count > 1 { heading("People") }
            ForEach(ReaderGroup.people(Array(pilot.vault?.store.lines.values ?? [:].values),roster:roster).prefix(10)) { member in
              workspaceRow(ReaderGroup([member.id],excluding:roster.me), roster:roster)
            }
            let recent = ReaderGroup.recent(Array(pilot.vault?.store.lines.values ?? [:].values),roster:roster)
            if !recent.isEmpty {
              heading("Groups")
              ForEach(recent) { group in workspaceRow(group,roster:roster) }
            }
          } else if !workspace && room != .solo {
            heading("People · Demo")
            ForEach(directory, id: \.self) { reader in
              Button { browse(reader) } label: {
                HStack(spacing: 9) {
                  Avatar(name: reader.rawValue, size: 26)
                  Text(reader.rawValue)
                  Spacer()
                }.padding(.horizontal, 8).frame(height: 33).contentShape(Rectangle())
                .background(person == reader ? Color.primary.opacity(0.07) : .clear,in:RoundedRectangle(cornerRadius:9))
              }.buttonStyle(.plain).help("Transcripts with " + reader.first)
            }
          } else if !workspace && hasTranscript && !personal.isEmpty { heading("Recent transcripts") }
          ForEach(personal.prefix(!workspace && room == .solo && hasTranscript ? 8 : 0)) { record in
            Button { reveal(record) } label: {
              VStack(alignment: .leading, spacing: 3) {
                Text(record.text.isEmpty ? record.preview ?? record.title : record.title).lineLimit(1)
                Text(record.date, format: .dateTime.month().day().hour().minute())
                  .foregroundStyle(.secondary).font(.caption)
              }.padding(.vertical, 6).padding(.horizontal, 9)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(TranscriptRowStyle())
          }
        }
      }
      if access.sharedRoom != nil { AccessIndicator(access:access).padding(.horizontal,8).padding(.bottom,6) }
      if !joined.isEmpty || pilot.roster != nil || switchWorkspace != nil { Divider().padding(.vertical, 6) }
      if !joined.isEmpty {
        heading("Joined · Demo")
        ForEach(joined, id: \.self) { item($0) }
      }
      if joined.isEmpty {
        if let live = pilot.roster?.joined, let roster = pilot.roster, pilot.broadcasting != nil {
          HStack {
            Button { select(.solo) } label: {
              Label("Sharing live",systemImage:"person.2").fontWeight(.semibold)
            }.buttonStyle(.plain).help(live.readers.compactMap(roster.displayName).joined(separator:", "))
            Spacer()
            Button { if let id = pilot.broadcasting { pilot.endBroadcast(id) } } label: {
              Image(systemName:"stop.circle")
            }.buttonStyle(.plain).help("Stop sharing and keep transcribing privately")
          }.padding(.horizontal,9).frame(height:40)
        } else if let live = pilot.roster?.joined, let roster = pilot.roster {
          HStack {
            Button { openWorkspace(ReaderGroup(live.readers,excluding:roster.me),false) } label: {
              Label(sharedMic.active ? "Live" : "Viewing",systemImage:"waveform")
                .fontWeight(.semibold).frame(maxWidth:.infinity,alignment:.leading)
            }.buttonStyle(.plain)
            SharedLinkButton(pilot:pilot,roster:roster,room:live.id,live:true)
            if sharedMic.active {
              StageButton(label:"Mute",icon:"mic.slash",iconOnly:true,perform:{sharedMic.stop()})
            }
          }.padding(.horizontal,9).frame(height:40)
            .background(Color.primary.opacity(0.07),in:RoundedRectangle(cornerRadius:9))
        }
        if let switchWorkspace {
        Button(action:switchWorkspace) {
          HStack(spacing:9) {
            Image(systemName:"square.stack.3d.up").frame(width:20)
            Text(workspaceName ?? "Workspaces").lineLimit(1)
            Spacer()
            Image(systemName:"chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
          }.padding(.horizontal,9).frame(minHeight:36).contentShape(Rectangle())
        }.buttonStyle(.plain).help("Switch workspaces").accessibilityLabel("Workspaces")
          .disabled(hasTranscript || mic.active || mic.finishing)
        } else if let roster = pilot.roster, let me = roster.member(roster.me) {
          HStack(spacing:10) {
            Avatar(name:me.name,size:28)
            VStack(alignment:.leading,spacing:2) {
              Text(roster.display(me)).font(.callout.weight(.medium)).lineLimit(1)
              Text(workspaceName ?? "Connected").font(.caption).lineLimit(1).foregroundStyle(.secondary)
            }
          }.padding(.horizontal,9).frame(height:42)
        }
      }
      if BuildFeatures.examples && pilot.roster?.joined == nil && pilot.entering == nil { item(.library) }
    }.padding(.horizontal, 12).padding(.vertical, 12).frame(width: 216).background(Color(nsColor: .windowBackgroundColor))
  }
}
