import SwiftUI
import AVFoundation

struct Entry: Decodable, Identifiable {
  let id, ms, unixMS: UInt64
  let pending: Bool
  let text: String
  let speech: Bool

  static func read(_ query: String = "") -> [Entry] {
    let ptr = st_rows(query)
    defer { st_free(ptr) }
    return (try? JSONDecoder().decode([Entry].self, from: Data(bytes: ptr, count: strlen(ptr))))
      ?? []
  }
}

func clock(_ ms: UInt64) -> String {
  let seconds = Int(ms / 1000)
  return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
}

@main struct Steno: App {
  @AppStorage("appearance") var appearance = Appearance.auto
  @ViewState private var panel: Panel?
  init() {
    st_reset()
    #if STENO_UI_CHECK
    SessionCheck.run()
    #endif
    if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--test-closing-phrase" {
      do { try checkClosingPhrase(CommandLine.arguments[2]); exit(0) }
      catch { print(error.localizedDescription); exit(1) }
    }
    if CommandLine.arguments.contains("--test-audio") {
      do { try checkAudio(Array(CommandLine.arguments.dropFirst(2))); exit(0) }
      catch { print(error.localizedDescription); exit(1) }
    }
    if CommandLine.arguments.contains("--check-keychain") {
      do { try HistoryDB.checkKeychain(); exit(0) }
      catch { print("Disposable Keychain check failed: \(error)"); exit(1) }
    }
    if CommandLine.arguments.contains("--check-pair") { PairBridge.check(); exit(0) }
    if CommandLine.arguments.contains("--check-pilot") {
      guard let config = PilotConfig.current, config.endpoint.scheme == "wss",
            Bundle.main.url(forResource:"Pilot",withExtension:"json") != nil,
            !config.installed.client_secret.isEmpty else { exit(1) }
      print("Bundled workspace and Google Desktop configuration verified")
      exit(0)
    }
    if CommandLine.arguments.contains("--check") {
      st_add("Typed ✓", false, 0)
      st_add("Speech fixture", true, 0)
      precondition(Entry.read().count == 2)
      let result = Entry.read("SPEECH")
      precondition(result.count == 1 && result[0].speech)
      st_redact(result[0].id)
      precondition(Entry.read().map(\.text) == ["Typed ✓"])
      st_end()
      st_reset()
      precondition(Entry.read().isEmpty)
      do { try HistoryDB.check(); try Notebook.check() }
      catch { print("History check failed: \(error)"); exit(1) }
      Moment.check()
      InputList.check()
      PeopleIndex.check()
      DemoAudience.check()
      Hit.check()
      let examples = Message.examples()
      precondition(!Calendar.current.isDate(examples.first!.date, inSameDayAs: examples.last!.date))
      print("Search, date boundary and Swift / Rust passed. Relay ready =", st_probe())
      exit(0)
    }
  }
  var body: some Scene {
    Window("Steno", id: "solo") {
      SessionView(panel: $panel)
        .preferredColorScheme(appearance.scheme)
        .onChange(of: appearance, initial: true) { _, choice in NSApp.appearance = choice.native }
    }
      .defaultSize(width: 1180, height: 780)
      .windowStyle(.hiddenTitleBar)
      .commands {
        CommandGroup(replacing: .appSettings) {
          Button("Settings…") { panel = .settings }.keyboardShortcut(",")
          Button("Command Palette…") { panel = .commands }.keyboardShortcut("p", modifiers: [.command, .shift])
          Button("Content…") { panel = .search }.keyboardShortcut("f")
          Button("Find Transcript…") { panel = .switcher }.keyboardShortcut("k")
        }
      }
  }
}

// Select the property wrapper on Command Line Tools without SwiftUIMacros.
typealias ViewState<Value> = SwiftUI.State<Value>

struct SessionView: View {
  @ViewState private var room: Room = (CommandLine.arguments.contains("--demo") || CommandLine.arguments.contains("--pair-demo") || CommandLine.arguments.contains("--mailbox-demo")) ? .library : .solo
  @ViewState private var conversations = Dictionary(uniqueKeysWithValues:
    Room.all.map { ($0, Library.seed($0)) })
  @ViewState private var audiences: [Room:DemoAudience] = [:]
  @ViewState private var readingPractice = Set<Room>()
  @ViewState private var group = Set<DemoAudience.Reader>()
  @ViewState private var person: DemoAudience.Reader?
  @ViewState private var browsingPrivate = false
  @ViewState private var switchAction: (() -> Void)?
  @ViewState private var hikingStep = 0
  @ViewState private var demoMic = Set<Room>()
  @ViewState private var simulations = Set<Room>()
  // Incoming live metadata is separate from the local participant's readable content.
  @ViewState private var live: [Destination: Room] = [
    .group: Room(destination: .group, day: nil, simulatedAt: Date().addingTimeInterval(-180))
  ]
  @ViewState private var ended: [Room: Date] = [:]
  private var practicing: Bool { simulations.contains(room) }
  private var current: Room? { live[destination] }

  private var archives: [Room] {
    conversations.keys.filter { live[$0.destination] != $0 }.sorted { a, b in
      let first = ended[a] ?? conversations[a]?.last?.date ?? .distantPast
      let second = ended[b] ?? conversations[b]?.last?.date ?? .distantPast
      return first == second ? a.title < b.title : first > second
    }
  }
  @ViewState private var correction: Correction?
  @StateObject private var pilot = Pilot()
  @ViewState private var workspaceSelection: ReaderGroup?
  @ViewState private var browsingWorkspace = false
  @ViewState private var workspace = PilotConfig.current != nil &&
    (CommandLine.arguments.contains("--setup-workspace") ||
      (Bundle.main.url(forResource:"Pilot",withExtension:"json") != nil &&
       !CommandLine.arguments.contains("--demo") && !CommandLine.arguments.contains("--pair-demo") &&
       !CommandLine.arguments.contains("--mailbox-demo")))
  @ViewState private var workspaceFind = 0
  @StateObject private var book = Notebook()
  @StateObject private var access = AgentAccess()
  @StateObject private var offline = OfflineModel()
  @StateObject private var pairDemo = PairPreviewModel()
  @ViewState private var sharing: Record?
  @ViewState private var selectedReaders = Set<DemoAudience.Reader>()
  @ViewState private var localLabels: [String] = []
  @ViewState private var initialPerson: String?
  @ViewState private var tagging: Record?
  @ViewState private var highlight: UInt64?
  @ViewState private var jumpToken = UUID()
  private var demo: Bool { room != .solo }
  private var destination: Destination { room.destination }
  private var messages: [Message] { conversations[room] ?? [] }
  @ViewState private var keyMonitor: Any?
  @ViewState private var zoom = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ViewState private var ending = false
  @StateObject var mic = Microphone()
  @Binding var panel: Panel?
  @AppStorage("appearance") var appearance = Appearance.auto
  private var primaryAction: Action? {
    if workspace || pilot.entering != nil || pilot.roster?.joined != nil { return nil }
    if demo {
      guard room == .library || practicing else { return nil }
      guard let current else { return .invite }
      if practicing && readingPractice.contains(room) { return .hideLive }
      return simulations.contains(current) ? .showLive : nil
    }
    guard book.ready, !ending, !mic.finishing else { return nil }
    if mic.active { return .pauseMic }
    return book.active == nil ? .startMic : .resumeMic
  }

  private var actions: [Action] {
    if workspace { return [.settings,.switcher] + Appearance.allCases.map(Action.theme) }
    var available: [Action] = [.settings, .find, .directory]
    available += [.switcher, demo ? .solo : .demo]
    if book.active == nil && !mic.active && !mic.finishing { available += [.pair,.offline] }
    if !demo && book.active != nil && !ending { available += [.threadLink, .people] }
    if let primaryAction { available.append(primaryAction) }
    if (mic.active || book.active != nil) && !ending { available.append(.stopMic) }
    return available + Appearance.allCases.map(Action.theme)
  }

  func browse(_ reader: DemoAudience.Reader?) {
    guard let reader else { openPeople([]); return }
    select(.library)
    person = reader
  }

  func select(_ target: Room) {
    workspace = false
    person = nil
    group = []
    if target == .solo { browsingPrivate = false }
    room = target
    highlight = nil
    if target == .solo { book.open() }
  }

  func perform(_ action: Action) {
    panel = nil
    switch action {
    case .directory: openPeople([])
    case .switcher: panel = .switcher
    case .settings: panel = .settings
    case .find: panel = .search
    case .demo: select(.library)
    case .offline: if actions.contains(.offline) { panel = .offline }
    case .pair: if actions.contains(.pair) { panel = .pair }
    case .people:
      if !demo, let active = book.active, let item = book.items.first(where: { $0.id == active }) {
        tagging = item
        panel = .people
      }
    case .threadLink: if actions.contains(.threadLink) { panel = .threadLink }
    case .solo: select(.solo)
    case .theme(let choice): appearance = choice
    case .showLive, .hideLive, .invite, .startMic, .resumeMic, .pauseMic:
      guard action == primaryAction, correction == nil else { return }
      if action == .invite { openPeople([]) }
      else if action == .showLive, let current {
        if practicing { readingPractice.insert(current) } else { select(current) }
      }
      else if action == .hideLive { readingPractice.remove(room) }
      else if action == .pauseMic { mic.stop() }
      else { mic.start() }
    case .stopMic: stopTranscript()
    }
  }

  func stopTranscript() {
    ending = true
    mic.stop { book.finish(); ending = false }
  }
  func reviewLink(_ record: Record) {
    guard book.ready, record.kind == "session", !demo else { return }
    if record.id == book.active { perform(.threadLink) }
    else { sharing = record; panel = .agent }
  }

  func reveal(_ record: Record) {
    panel = nil
    select(.solo)
    browsingPrivate = book.active != nil && (record.parent ?? record.id) != book.active
    if record.kind == "session" && !book.expanded.contains(record.id) { book.toggle(record) }
    DispatchQueue.main.async { book.reveal(record) }
  }

  func edit(_ message: Message, parent: UInt64? = nil) {
    guard message.canRedact else { return }
    correction = Correction(room: room, message: message, parent: parent)
  }

  func save(_ change: Correction, _ text: String) {
    let owner = change.room
    let id = change.id
    if owner == .solo { book.edit(id, parent: change.parent, text: text); return }
    guard let index = conversations[owner]?.firstIndex(where: { $0.id == id }),
          let replacement = conversations[owner]?[index].corrected(text) else { return }
    conversations[owner]?[index] = replacement
  }

  func redact(_ message: Message) {
    guard message.canRedact else { return }
    if demo {
      guard let index = conversations[room]?.firstIndex(where: { $0.id == message.id }) else { return }
      conversations[room]?[index] = message.erased
    }
    highlight = nil
  }

  func openPeople(_ readers: Set<DemoAudience.Reader>) {
    selectedReaders = demo ? readers : []
    localLabels = !demo && book.ready ? (try? PeopleIndex.load().names) ?? [] : []
    panel = .directory
  }

  private func switchIfNeeded(to target:Room?, then action:@escaping () -> Void) -> Bool {
    guard let prior = simulations.first, prior != target else { return false }
    switchAction = {
      guard simulations.contains(prior) else { return }
      leaveDemo(prior)
      action()
    }
    return true
  }

  func startShared() {
    guard pilot.roster?.joined == nil, pilot.entering == nil, demo, panel == .directory, !selectedReaders.isEmpty else { return }
    if let existing = live.values.first(where:{ readers(for:$0) == selectedReaders }) {
      if !simulations.contains(existing) {
        joinDemo(existing)
        return
      }
      panel = nil
      select(existing)
      return
    }
    if switchIfNeeded(to:nil,then:startShared) { return }
    let target = Room(destination: .night, day: nil, simulatedAt: Date().addingTimeInterval(-90),
                      directoryDemo: true)
    conversations[target] = []
    audiences[target] = DemoAudience(readers: selectedReaders)
    live[.night] = target
    simulations.insert(target)
    panel = nil
    select(target)
    advanceExample()
  }

  func joinDemo(_ invited: Room? = nil, preview: Bool = false, withMic: Bool = false) {
    guard pilot.roster?.joined == nil, pilot.entering == nil, demo && !practicing else { return }
    let now = Date()
    let start = now.addingTimeInterval(preview ? -180 : 0)
    if let invited, live[invited.destination] != invited { return }
    let target = invited ?? current ?? Room(destination: .night, day: nil, simulatedAt: start)
    if switchIfNeeded(to:target,then:{ joinDemo(invited,preview:preview,withMic:withMic) }) { return }
    if conversations[target] == nil {
      conversations[target] = preview && current == nil ? Room.practice(start) : target.simulation(joinedAt: now)
    }
    audiences[target] = audiences[target] ?? DemoAudience(readers:readers(for:target),custom:false)
    live[target.destination] = target
    simulations.insert(target)
    panel = nil
    select(target)
    if withMic && target.destination == .group && !demoMic.contains(target) { toggleDemoMic() }
  }

  // Only the staged hikers conversation has a simulated mic. It never touches
  // the private recorder, which may still be running in another pane.
  func toggleDemoMic() {
    guard practicing, destination == .group else { return }
    if demoMic.remove(room) != nil { return }
    demoMic.insert(room)
    if !messages.contains(where:{ $0.author == "You" }) {
      appendExample("You","I’ll send everyone the trail map tonight. The lower lot fills up early, so let’s leave one car by the bridge.",nil)
    }
  }

  // A manual step makes it possible to evaluate the compact view without a timer or microphone.
  private var nextExample: (String, String, TimeInterval?)? {
    if let audience = audiences[room], audience.custom {
      let lines = [
        "Let’s settle on a route for the morning.",
        "What about the path along the river?",
        "That would give us time to stop for breakfast.",
        "The bakery by the bridge opens at seven.",
        "Let’s meet there at eight, then walk to the ferry.",
        "I’ll check the sailing times tonight.",
        "Perfect. I’ll bring a map."
      ]
      let step = messages.count
      guard lines.indices.contains(step) else { return nil }
      let speakers = ["You"] + audience.readers.map(\.first)
      return (speakers[step % speakers.count], lines[step], TimeInterval(8 + 10 * step))
    }
    let script: [(String, String, TimeInterval?)] = destination == .group ? [
      ("Maya", "I’ll bring the paper map in case we lose reception.", nil),
      ("Leo", "Can we take the lake loop back to the parking lot?", nil),
      ("Maya", "Yes, as long as we cross the footbridge before lunch. After that we can follow the lake all the way back.", nil),
      ("Leo", "Okay, that works. I’ll ask at the ranger station about the water level on Friday.", nil),
      (demoMic.contains(room) ? "You" : "Maya", "If the bridge is closed we can take the ridge instead. It’s a longer walk, but the view is worth it.", nil),
      ("Leo", "Let’s decide at the fork. We should be able to see the bridge from there.", nil)
    ] : Room.continuation
    let step = destination == .group ? hikingStep : messages.filter { $0.id >= 100 }.count
    return script.indices.contains(step) ? script[step] : nil
  }

  func advanceExample() {
    guard practicing, let (author, text, offset) = nextExample else { return }
    if destination == .group { hikingStep += 1 }
    appendExample(author,text,offset)
  }

  private func appendExample(_ author:String, _ text:String, _ offset:TimeInterval?) {
    guard let start = room.simulatedAt else { return }
    // Practice has a fixed three-minute timeline. The incoming example uses the actual join clock.
    let spokenAt = offset.map { start.addingTimeInterval($0) }
      ?? max(Date(),messages.last?.date.addingTimeInterval(5) ?? Date())
    let entry = Entry(id: max(100, (messages.last?.id ?? 0) + 1),
                      ms: UInt64(max(0, spokenAt.timeIntervalSince(start)) * 1000),
                      unixMS: UInt64(spokenAt.timeIntervalSince1970 * 1000), pending: false,
                      text: text, speech: true)
    let phrase = Message(entry: entry, author: author)
    conversations[room, default: []].append(phrase)
  }

  func endDemo() {
    guard practicing else { return }
    leaveDemo(room)
    select(.library)
  }

  private func leaveDemo(_ target:Room) {
    demoMic.remove(target)
    simulations.remove(target)
    readingPractice.remove(target)
    // The incoming hikers example has two other participants who remain.
    if target.destination != .group { finishDemo(target) }
  }

  func finishDemo(_ target: Room) {
    guard live[target.destination] == target, !simulations.contains(target) else { return }
    if conversations[target] == nil {
      conversations[target] = target.simulation(joinedAt:Date()).filter { $0.entry.speech }
      audiences[target] = DemoAudience(readers:readers(for:target),custom:false)
    }
    ended[target] = Date()
    live[target.destination] = nil
  }

  func handleZoomKey(_ event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
    guard modifiers == .command || modifiers == [.command, .shift] else { return false }
    switch event.charactersIgnoringModifiers {
    case "+", "=": zoom = min(7, zoom + 1)
    case "-", "−": zoom = max(-3, zoom - 1)
    case "0": zoom = 0
    default: return false
    }
    return true
  }

  func handleCaptureKey(_ event: NSEvent) -> Bool {
    guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift],
      event.charactersIgnoringModifiers?.lowercased() == "r", panel == nil, correction == nil,
      let action = primaryAction else { return false }
    if !event.isARepeat { perform(action) }
    return true
  }

  private var subtitle: String {
    if room == .library { return person == nil && group.isEmpty ? "Demo library" : "Shared transcripts · Demo" }
    guard let audience = audiences[room], practicing && audience.custom else { return room.name + "  ·  Demo" }
    let names = audience.readers.map(\.first)
    return names.isEmpty ? "Only you  ·  Demo" : "With " + names.formatted(.list(type: .and)) + "  ·  Demo"
  }

  var header: some View {
    HStack(spacing: 12) {
      if room == .library, !group.isEmpty {
        Button { group = [] } label: { Image(systemName:"chevron.left") }.buttonStyle(.plain)
      } else if room == .library, let person {
        Button { self.person = nil } label: { Image(systemName:"chevron.left") }.buttonStyle(.plain)
        Avatar(name:person.rawValue,size:40)
      } else if demo && room != .library {
        Button { room = .library } label: { Image(systemName: "chevron.left") }.buttonStyle(.plain)
          .help("Browse examples without leaving")
      }
      VStack(alignment: .leading, spacing: 3) {
        Text(room == .library ? (group.isEmpty ? person?.rawValue ?? room.name : groupNames.formatted(.list(type:.and))) : room == .solo ? room.name : room.title)
          .font(.system(size: 26, weight: .medium,design:.serif)).lineLimit(1)
        if demo {
          Text(subtitle).lineLimit(1).help(subtitle)
            .font(.callout).foregroundStyle(.secondary)
        }
      }
      Spacer()
      if !demo, let active = book.active {
        let names = book.items.first(where: { $0.id == active })?.people ?? []
        Button { perform(.people) } label: {
          Label(names.isEmpty ? "Label people" : names.count.formatted(), systemImage: "tag")
        }.buttonStyle(.plain).foregroundStyle(.secondary)
          .help(names.isEmpty ? "Label this transcript by name" : names.joined(separator: ", "))
          .accessibilityLabel("Edit people in this transcript")
      }
      AccessIndicator(access: access)
      if room == .library && group.isEmpty && person == nil && actions.contains(.pair) {
        Menu("Try sharing") {
          if current == nil { Button("Practice transcript…") { panel = .invite } }
          Button("Offline delivery…") { perform(.offline) }
          Button("Pairing demo…") { perform(.pair) }
        }.fixedSize()
      }
      if room == .library {
        let choice = person.map { Set([$0]) } ?? group
        if !choice.isEmpty && !live.values.contains(where:{ readers(for:$0) == choice }) {
          Button {
            selectedReaders = choice
            panel = .directory
            startShared()
          } label: { Label("Record",systemImage:"mic.fill") }.buttonStyle(InkAction())
        }
        Button { selectedReaders = choice; panel = .directory } label: {
          Label("New transcript", systemImage:"square.and.pencil")
            .fontWeight(.medium).labelStyle(.iconOnly).frame(width:35,height:35).background(.primary.opacity(0.07),in:Circle())
        }.buttonStyle(.plain).help("New transcript with people (⇧⌘R)")
      }
      if demo && room != .library {
        Button { TranscriptCopy.copy(messages) } label: { Image(systemName: "doc.on.doc") }
          .help("Copy Transcript")
      }
    }.padding(.vertical, 16)
  }

  var shelf: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 10) {
        ForEach(live.values.sorted { $0.title < $1.title }, id: \.self) { target in
          if (group.isEmpty || readers(for:target) == group) && (person.map { readers(for:target).contains($0) } ?? true) {
            sharedTile(target)
          }
        }
        ExampleShelf(archives: archives, library: conversations, audiences: audiences, group:Set(groupNames), open: select,
                     review: reviewGroup, person:person?.first).id(groupNames + [person?.first ?? ""])
      }.padding(.top, 20).padding(.trailing, 16).padding(.bottom, 22)
    }
  }

  func timeline(wide: Bool) -> some View {
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 12) {
          Color.clear.frame(height: 0).id("top")
          if !practicing || readingPractice.contains(room) {
            TranscriptPage(blocks: Moment.group(messages), wide: wide,
              highlight: highlight, edit: { edit($0) }, redact: redact)
          }
          Color.clear.frame(height: 1).id("bottom")
        }.padding(.bottom, 16).padding(.trailing, 16)
      }
      .onChange(of: messages.count) { _, _ in
        if panel == nil && highlight == nil && practicing {
          reader.scrollTo("bottom")
        }
      }
      .onChange(of: room) { _, _ in
        if highlight == nil {
          if demo { reader.scrollTo("top", anchor: .top) }
          else { reader.scrollTo("bottom") }
        }
      }
      .onChange(of: jumpToken, initial: true) { _, _ in
        if highlight == nil && practicing { DispatchQueue.main.async { reader.scrollTo("bottom") } }
        if let highlight {
          let id = Moment.anchor(for: highlight, in: Moment.group(messages))
          DispatchQueue.main.async { reader.scrollTo(id, anchor: .center) }
        }
      }
    }
  }

  private var micButton: some View {
    Button {
      if panel == nil, let primaryAction { perform(primaryAction) }
    } label: {
      Label(mic.problem.isEmpty ? "Start transcript" : "Retry",systemImage:"mic.fill")
    }.buttonStyle(InkAction()).disabled(mic.active || mic.finishing || !book.ready)
      .help("Start a private transcript (⇧⌘R)")
  }

  private var micInput: some View {
    Menu {
      if mic.active || mic.finishing {
        Text(mic.deviceLabel)
        Text(mic.finishing ? "Finishing…" : "Mute Steno to change input")
        Divider()
      }
      Picker("Microphone", selection: Binding(get: { mic.selection }, set: mic.select)) {
        Text("System default").tag("")
        if !mic.selection.isEmpty && mic.selected == nil {
          Text(mic.savedName + " (disconnected)").tag(mic.selection).disabled(true)
        }
        ForEach(mic.inputs.devices) { input in Text(input.name).tag(input.id) }
      }.pickerStyle(.inline).disabled(mic.active || mic.finishing)
    } label: {
      Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
        .frame(width: 18, height: 28).contentShape(Rectangle())
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(mic.deviceLabel + (mic.active ? " · " + mic.status : " · Choose microphone"))
      .accessibilityLabel("Microphone · " + mic.deviceLabel + " " + mic.status)
  }

  var captureControls: some View {
    VStack(alignment: .leading, spacing: 9) {
      if mic.finishing || (mic.active && book.active == nil) {
        Text(mic.status).foregroundStyle(.secondary)
      }
      if !mic.problem.isEmpty {
        Label(mic.problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
      }
      if mic.denied {
        Link("Open Microphone settings", destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
      }
      HStack(spacing: 6) {
        micButton
        micInput
      }
    }.padding(.top, 12).padding(.bottom, 20)
  }

  private func readers(for target: Room) -> Set<DemoAudience.Reader> {
    if let audience = audiences[target] { return Set(audience.readers) }
    return target.destination == .group ? [.maya,.leo] : [.maya,.leo,.nora]
  }

  private var groupNames: [String] {
    DemoAudience.Reader.allCases.filter(group.contains).map(\.first)
  }
  private func reviewGroup(_ names: [String]) {
    let readers = DemoAudience.Reader.allCases.filter { names.contains($0.first) }
    guard readers.count == names.count else { return }
    if readers.count == 1 { browse(readers.first) }
    else { select(.library);group = Set(readers) }
  }

  private func joinedNames(_ target: Room) -> [String] {
    if target.directoryDemo { return ["You"] + (audiences[target]?.readers.map(\.first) ?? []) }
    return (simulations.contains(target) ? ["You"] : []) + ["Maya", "Leo"]
  }

  private var liveScreen: some View {
    let target = room
    let expanded = readingPractice.contains(target)
    let speech = messages.filter { $0.entry.speech && !$0.entry.pending }
    let names = joinedNames(target)
    let sharing = demoMic.contains(target)
    let status = destination == .group ? (sharing ? "Demo · Simulated mic on" : "Demo · Mic off") : "Simulated speech"
    let title = target.directoryDemo ? readers(for:target).map(\.first).sorted().formatted(.list(type:.and)) : target.title
    return LiveStage(title:title,status:status,people:names,rows:speech,zoom:CGFloat(zoom),
      expanded:expanded,toggle:{
        highlight = nil
        if expanded { readingPractice.remove(target) } else { readingPractice.insert(target) }
      },reveal:{ item in
        highlight = item.id
        jumpToken = UUID()
        readingPractice.insert(target)
      }) {
        EmptyView()
      } trailing: {
        if let next = nextExample {
          let previous = Double(messages.last?.entry.ms ?? 0)/1000
          let delay = next.2.map { min(12,max(2.5,$0 - previous)) } ?? 5.5
          DemoTransport(next:advanceExample,step:messages.count,interval:delay,autoplay:target.destination == .group).id(target)
        }
        StageButton(label:"Copy transcript",icon:"doc.on.doc",iconOnly:true) { TranscriptCopy.copy(messages) }
      } controls: {
        if target.destination == .group {
          StageButton(label:sharing ? "Mute" : "Try demo mic",icon:sharing ? "mic.slash.fill" : "mic.fill",primary:!sharing,
                      selected:sharing,perform:toggleDemoMic)
        }
        StageButton(label:"Leave",icon:"rectangle.portrait.and.arrow.right",destructive:true,perform:endDemo)
      } reading: {
        timeline(wide:false).environment(\.readingSize,20 + CGFloat(zoom)*1.5)
      }
  }

  @ViewBuilder func sharedTile(_ target: Room) -> some View {
    let joined = simulations.contains(target)
      HStack {
        OpenThread(title: target.title, names: joinedNames(target), joined: joined, demo:true,
                   withMic:{ joinDemo(target,withMic:true) }) { joinDemo(target) }
        if !joined && target.destination == .group {
          Menu {
            Button("Simulate everyone leaving") { finishDemo(target) }
          } label: { Image(systemName: "ellipsis") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Demo controls")
        }
      }.padding(.bottom, 10)
  }

  func detail(wide: Bool) -> some View {
    VStack(spacing: 0) {
      header
      Divider()
      if demo {
        if room == .library {
          shelf
        } else {
          timeline(wide: wide)
            .environment(\.liveNames, messages.filter(\.entry.speech).reduce(into:[String]()) { names, phrase in
              if !names.contains(phrase.author) { names.append(phrase.author) }
            })
            .environment(\.readingSize,18 + CGFloat(zoom)*1.5)
        }
      } else if book.ready {
        NotesView(book: book, people: { item in tagging = item; panel = .people }, share: reviewLink,
                  wide: wide, edit: edit)
        if book.active != nil {
          HStack {
            Button { browsingPrivate = false } label: {
              Label(mic.active ? "Return to live transcript" : "Return to muted transcript",systemImage:"waveform")
            }.buttonStyle(InkAction())
            StageButton(label:"Stop",icon:"stop.fill",destructive:true,perform:stopTranscript).disabled(ending || mic.finishing)
          }.padding(.vertical,18)
        } else if pilot.roster?.joined != nil {
          Button("Return to shared transcript") { workspace = true; browsingWorkspace = false }.buttonStyle(InkAction()).padding()
        } else { captureControls.disabled(ending || pilot.entering != nil) }
      } else if book.problem.isEmpty {
        ProgressView("Opening encrypted notes…").frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        VStack(spacing: 14) {
          Image(systemName: "lock.trianglebadge.exclamationmark").font(.largeTitle)
          Text(book.problem).multilineTextAlignment(.center)
          Button("Retry") { book.open() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.padding(.horizontal, 22)
  }

  @ViewBuilder var overlay: some View {
    if let panel {
      ZStack {
        Color.black.opacity(panel == .pair || panel == .offline ? 0.18 : 0).contentShape(Rectangle()).onTapGesture { if panel != .pair { self.panel = nil } }
        Group {
          if panel == .directory {
            DirectoryPicker(demo: demo, localNames: localLabels,
                            selection: $selectedReaders, find: { initialPerson = $0; self.panel = .search },
                            privateItems:book.items.filter { $0.kind == "session" },
                            label:{ tagging = $0; self.panel = .people }, start: startShared) {
              self.panel = nil
            }.id(demo)
          } else if panel == .offline {
            OfflinePreview(model: offline, access: access) { self.panel = nil }
          } else if panel == .pair {
            PairPreview(model: pairDemo) { self.panel = nil }
          } else if panel == .people, let tagging {
            PeopleEditor(record: tagging, book: book) { self.panel = nil }
          } else if panel == .threadLink, let id = book.active {
            ThreadLinkConsent(source: .personal(id), access: access) { self.panel = nil }
          } else if panel == .agent, let sharing {
            ThreadLinkConsent(source: .finished(sharing), access: access) { self.panel = nil }
          } else if panel == .settings {
            Preferences(mic: workspace ? pilot.mic : mic, demo: demo && !workspace, workspace:workspace, connected:pilot.roster != nil, switchLibrary: {
              if workspace || demo || pilot.roster != nil { self.panel = nil; select(.solo) }
              else { select(.library); openPeople([]) }
            }) { self.panel = nil }
          } else if panel == .search || panel == .switcher {
            SearchPane(panel: $panel, room: room, select: select,
                       library: conversations.filter { $0.key != .solo }, audiences: audiences,
                       notes: book, reveal: reveal, link: reviewLink, directory: openPeople,
                       initialPerson: initialPerson) { hit in
              select(hit.room)
              if simulations.contains(hit.room) { readingPractice.insert(hit.room) }
              highlight = hit.message.id
              jumpToken = UUID()
              self.panel = nil
            } close: { self.panel = nil }
          } else if panel == .invite {
            Invite(join: { joinDemo(preview: true) }) { self.panel = nil }
          } else {
            CommandPalette(actions: actions, perform: perform)
          }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.quaternary))
        .shadow(color: .black.opacity(0.18), radius: 22, y: 8)
        .padding(panel == .pair ? 18 : 0)
      }
    }
  }

  var body: some View {
    libraryScreen.frame(minWidth: 740, minHeight: 540)
      .allowsHitTesting(panel == nil).accessibilityHidden(panel != nil)
      .overlay { overlay }
      .alert("Leave the current transcript?",isPresented:Binding(get:{ switchAction != nil },set:{ if !$0 {switchAction = nil} }),presenting:switchAction) { action in
        Button("Leave and switch") { action() }
        Button("Cancel",role:.cancel) {}
      } message: { _ in Text("Only one shared transcript can be live at a time. Your saved words stay in the library.") }
      .sheet(item: $correction) { change in
        CorrectionSheet(correction: change) { save(change, $0) }
      }
      .onAppear {
        // Window shortcuts also work when no SwiftUI control has focus.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
          guard event.window == NSApp.keyWindow, event.window?.sheetParent == nil,
            event.window?.attachedSheet == nil else { return event }
          if handleZoomKey(event) || handleCaptureKey(event) { return nil }
          guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
          else { return event }
          if event.keyCode == 48 && (panel == .search || panel == .switcher) {
            panel = panel == .search ? .switcher : .search
            return nil
          }
          if event.keyCode == 53 {
            if panel != nil { panel = nil }
            else { highlight = nil }
            return nil
          }
          if event.characters == "/", panel == nil,
            !(event.window?.firstResponder is NSTextView) {
            panel = .search
            return nil
          }
          return event
        }
        book.connect(mic)
        #if STENO_UI_CHECK
        runFixtures()
        #else
        mic.refreshInputs()
        if room == .solo && !workspace { book.open() }
        if CommandLine.arguments.contains("--mailbox-demo") { perform(.offline) }
        else if CommandLine.arguments.contains("--pair-demo") { perform(.pair) }
        else if demo && CommandLine.arguments.contains("--practice") { joinDemo(preview: true) }
        #endif
      }
      .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
        .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification),
               NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
        .receive(on: DispatchQueue.main)) { _ in mic.refreshInputs() }
      .onChange(of: panel) { _, newValue in
        if workspace, newValue == .switcher || newValue == .search {
          workspaceFind += 1
          panel = nil
          return
        }
        if newValue != .search { initialPerson = nil }
        if newValue != .agent { sharing = nil }
        if newValue != .people { tagging = nil }
      }
      .onChange(of: book.active) { _, id in
        browsingPrivate = false
        if panel == .threadLink { panel = nil }
        if access.live && access.transcript != id { access.revoke() }
      }
      .onChange(of: book.revision) { _, _ in
        if let id = access.transcript, !book.items.contains(where: { $0.id == id }) { access.revoke() }
      }
      .onChange(of: book.ready) { _, ready in if !ready { access.revoke() } }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
        pilot.stop()
        offline.shutdown()
        pairDemo.shutdown()
        access.revoke()
      }
      .onDisappear {
        access.revoke()
        pilot.stop()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if book.active != nil || mic.active { stopTranscript() }
      }
  }

  private var libraryScreen: some View {
    HStack(spacing: 0) {
      Sidebar(room: room, mic: mic, pilot:pilot, sharedMic:pilot.mic, workspace:workspace,
              workspaceSelection:workspaceSelection, browsingWorkspace:browsingWorkspace,
              openWorkspace: { choice, browse in
                workspaceSelection = choice
                browsingWorkspace = browse
                workspace = true
              }, directory: DemoAudience.Reader.allCases, joined: simulations.sorted { $0.title < $1.title },
              personal: book.items.filter { $0.kind == "session" && $0.id != book.active }, reveal: reveal, hasTranscript: book.active != nil,
              stop: stopTranscript, storageFailed: !book.problem.isEmpty, select: select, browse: browse, person: person, panel: $panel)
      Divider()
      if workspace, let config = PilotConfig.current {
        PilotView(config:config,pilot:pilot,zoom:CGFloat(zoom),find:workspaceFind,
                  selection:$workspaceSelection,browsing:$browsingWorkspace) { select(.solo) }
      } else if practicing { liveScreen.id(room) }
      else if !demo, !browsingPrivate, let active = book.active { privateStage(active) }
      else { GeometryReader { geometry in
        detail(wide: geometry.size.width >= 790)
          .environment(\.readingSize, 18 + CGFloat(zoom) * 1.5)
          .frame(maxWidth: 1160).frame(maxWidth: .infinity)
      } }
    }
  }
}

extension SessionView {
  private func privateStage(_ id: UInt64) -> some View {
    let records = (book.children[id] ?? []).reversed().filter { $0.kind == "phrase" && !$0.removed }
    let rows = records.map(\.message)
    let expanded = book.expanded.contains(id)
    let speaking = mic.active && mic.status == Activity.speech.rawValue
    let status = !mic.problem.isEmpty ? mic.problem : mic.finishing ? "Finishing…" : mic.active ? "Transcribing" : "Muted"
    return LiveStage(title:"Private transcript",status:status,people:["You"],rows:rows,
      speaking:speaking ? "You" : nil,zoom:CGFloat(zoom),expanded:expanded,toggle:{
        if let item = book.items.first(where:{ $0.id == id }) { book.toggle(item) }
      },reveal:{ phrase in
        if let record = records.first(where: { $0.id == phrase.id }) { book.reveal(record) }
      }) {
        StageButton(label:"Library",icon:"chevron.left",iconOnly:true) { browsingPrivate = true }
      } trailing: {
        AccessIndicator(access:access)
        StageButton(label:"Label people",icon:"tag",iconOnly:true) { perform(.people) }
        StageButton(label:"Copy thread link",icon:"link",iconOnly:true) { perform(.threadLink) }
      } controls: {
        SpeechIndicator(active:mic.active,speaking:speaking).frame(width:24,height:28).help(mic.status)
        StageButton(label:mic.active ? "Mute" : "Unmute",icon:mic.active ? "mic.fill" : "mic.slash") {
          if let primaryAction { perform(primaryAction) }
        }.disabled(ending || mic.finishing)
        micInput
        StageButton(label:"Stop",icon:"stop.fill",destructive:true,perform:stopTranscript)
          .disabled(ending || mic.finishing)
      } reading: {
        NotesView(book:book,people:{ tagging = $0; panel = .people },share:reviewLink,
                  wide:true, edit:edit,activeOnly:true)
          .environment(\.readingSize,20 + CGFloat(zoom)*1.5)
      }
  }
}
