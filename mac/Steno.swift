import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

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
    if CommandLine.arguments.contains("--check-distribution") {
      precondition(!BuildFeatures.examples && !BuildFeatures.demoLaunch)
      print("Distribution excludes example navigation and launch modes")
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
        TranscriptCommands()
        CommandGroup(after:.newItem) {
          Button("Import Recording…") {
            NotificationCenter.default.post(name:.importRecording,object:nil)
          }.keyboardShortcut("o")
        }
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
  @ViewState private var room: Room = BuildFeatures.demoLaunch ? .library : .solo
  @ViewState private var conversations = Dictionary(uniqueKeysWithValues:
    (BuildFeatures.examples ? Room.all : []).map { ($0, Library.seed($0)) })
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
  @StateObject private var speechSetup = SpeechSetup()
  @StateObject private var localTrack = MeetingTrack()
  @ViewState private var sources: [MeetingSource] = []
  @ViewState private var startProblem = ""
  @ViewState private var libraryDocument:String?
  @ViewState private var libraryScope:LibraryScope = .all
  @ViewState private var sharedSearchTarget: SharedSearchTarget?
  @ViewState private var workspaces: WorkspaceDirectory
  @ViewState private var workspace: Bool
  @ViewState private var invitationProblem = ""
  @ViewState private var sharedPage = UUID()

  init(panel:Binding<Panel?>) {
    self._panel = panel
    let directory = WorkspaceDirectory.load()
    self._workspaces = State(initialValue:directory)
    self._workspace = State(initialValue:false)
  }
  @ViewState private var pickingWorkspace = false
  @ViewState private var cleaning = false
  @ViewState private var selection = TranscriptSelection()
  @ViewState private var overview: UInt64?
  @ViewState private var savedMode: SavedMode = .outline
  @ViewState private var stalePhrase = false
  @StateObject private var imports = ImportQueue()
  @StateObject private var output = TranscriptOutput()

  private var acceptsImport:Bool {
    book.ready && speechSetup.ready && !privateBusy && !demo && !workspace && panel == nil &&
      !selection.enabled && libraryDocument == nil && overview == nil && !cleaning &&
      !pickingWorkspace && correction == nil && pilot.roster?.joined == nil && pilot.entering == nil
  }

  private func importFiles(_ files:[URL]) -> Bool {
    guard acceptsImport, !files.isEmpty, files.allSatisfy(\.isFileURL) else { return false }
    imports.start(files,book:book)
    return true
  }

  private func chooseRecording() {
    guard acceptsImport else {
      imports.issue = "Open My transcripts with no capture or import in progress and wait for the speech model to be ready."
      return
    }
    let picker = NSOpenPanel()
    picker.allowedContentTypes = [.audio,.movie,.audiovisualContent]
    picker.allowsMultipleSelection = true
    picker.canChooseDirectories = false
    picker.prompt = "Transcribe"
    if picker.runModal() == .OK { _ = importFiles(picker.urls) }
  }
  private var privateBusy: Bool {
    return imports.running || book.active != nil || mic.active || mic.finishing || ending || localTrack.active
  }
  @ViewState private var choosingApp = false
  @ViewState private var changingAudio = false
  private static var audioDefaults: UserDefaults {
    #if STENO_UI_CHECK
    SessionCheck.audioDefaults
    #else
    .standard
    #endif
  }

  private func refreshSources() {
    #if !STENO_UI_CHECK
    sources = MeetingAudio.choices()
    #endif
  }
  @ViewState private var liveTitle = ""
  @ViewState private var draft = StenoDraft()
  @ViewState private var pausing = false
  private var readers: [PilotMember] { pilot.verifiedReaders }
  func newSteno(_ ids: Set<String> = []) {
    guard !privateBusy, pilot.permitsLocalStart, ids.isEmpty || pilot.canShare, !demo else { return }
    select(.solo)
    libraryScope = .all
    guard speechSetup.ready else { return }
    guard book.ready else { startProblem = "Wait for your library to open, then start again."; return }
    refreshSources()
    mic.clearError()
    mic.refreshInputs()
    draft = StenoDraft(tags:ids)
    draft.configure(sources,defaults:Self.audioDefaults)
    panel = .newSteno
  }

  private func toggleDraftAudio() {
    guard mic.problem.isEmpty else { return }
    if draft.audioIndex != nil { draft.audioIndex = nil; return }
    refreshSources()
    draft.openAudio(sources)
  }

  private func draftKey(_ code:UInt16, modifiers:NSEvent.ModifierFlags = [], repeated:Bool = false) -> Bool {
    guard panel == .newSteno else { return false }
    if mic.active || mic.finishing || mic.denied { return false }
    let submit = code == 36 || code == 76
    if modifiers == .option && code == 125 {
      if !repeated && draft.audioIndex == nil { toggleDraftAudio() }
      return true
    }
    if submit && repeated { return true }
    if submit && modifiers == .command {
      if draft.query == nil { draft.audioIndex = nil; startDraft(micOnly:true) }
      return true
    }
    guard modifiers.isEmpty else { return false }
    if draft.audioIndex != nil {
      switch code {
      case 125,126: draft.moveAudio(code == 125 ? 1 : -1,apps:sources)
      case 36,76: draft.acceptAudio(sources)
      case 53: if !repeated { draft.audioIndex = nil }
      default: return false
      }
      return true
    }
    guard draft.query != nil, [36,76,48,125,126].contains(code) else { return false }
    let options = draft.matches(pilot.readerOptions)
    guard !options.isEmpty, draft.verifying == nil else { return true }
    if code == 48 || submit { draft.choose(options[min(draft.selected,options.count-1)],in:pilot) }
    else { draft.selected = (draft.selected + (code == 125 ? 1 : -1) + options.count) % options.count }
    return true
  }

  private func startDraft(micOnly:Bool = false) {
    guard panel == .newSteno, !privateBusy, !mic.denied, speechSetup.ready, book.ready,
          pilot.permitsLocalStart, draft.tags.isEmpty || pilot.canShare else { return }
    if draft.audioIndex != nil { draft.acceptAudio(sources); return }
    if draft.query != nil { _ = draftKey(48); return }
    guard draft.tags.isSubset(of:Set(readers.map(\.id))) else { return }
    if !micOnly, draft.source != nil {
      refreshSources()
      guard draft.validateAudio(sources) else { return }
    }
    if micOnly {
      // Retry the same inputs after a failure, without changing remembered audio.
      draft.source = nil
      draft.explicitAudio = false
      draft.audioProblem = ""
    }
    let selected = draft.source
    let remember = draft.explicitAudio && !micOnly
    let tags = draft.tags, title = draft.title
    let audience = pilot.audience(tags)
    guard tags.isEmpty || audience != nil else { return }
    draft.sharingProblem = ""
    let startPanel = $panel, pendingDraft = $draft
    liveTitle = title
    localTrack.pausedSource = selected
    localTrack.clearIssue()
    book.connect(mic)
    mic.playback = localTrack.playback
    // Attach the explicitly selected app only after mic authorization and
    // successful creation of an encrypted local record. Never reopen sharing on resume.
    mic.didBegin = { [weak book,weak pilot,weak localTrack,weak mic] in
      guard let book else { return }
      let first = book.active == nil
      // A dismissed draft must never start capturing after a late permission reply.
      guard !first || startPanel.wrappedValue == .newSteno else { mic?.stop(); return }
      if first, let audience, pilot?.audience(tags) != audience {
        mic?.stop()
        pendingDraft.wrappedValue.sharingProblem = "Sharing changed. Check the readers before starting."
        return
      }
      book.begin(title:title)
      guard let id = book.active else { mic?.stop(); return }
      if first {
        pendingDraft.wrappedValue = StenoDraft()
        startPanel.wrappedValue = nil
      }
      if first && remember { AudioPreference.save(selected,in:Self.audioDefaults) }
      if first, audience != nil {
        pilot?.beginHosted(tags,title:title,local:id)
      }
      if let localTrack, let selected = localTrack.pausedSource {
        localTrack.pausedSource = nil
        Self.includeAudio(selected,in:localTrack,book:book,pilot:pilot,id:id)
      }
    }
    mic.didFinish = { [weak book,weak localTrack] in
      if book?.active == nil { localTrack?.pausedSource = nil }
    }
    mic.finalized = { [weak book,weak pilot] text,onset in
      guard let book, let id = book.active else { return }
      if let row = book.meetingPhrase(text,onset,source:"Microphone"), book.ready {
        pilot?.publishLocal(id,text:text,onset:onset,recordID:row)
      }
    }
    mic.start()
  }

  private func pauseCapture() {
    pausing = true
    choosingApp = false
    localTrack.pausedSource = localTrack.source
    localTrack.finish {
      if !mic.active && !mic.finishing { pausing = false }
    }
    mic.stop { if !localTrack.active { pausing = false } }
  }

  private static func includeAudio(_ source:MeetingSource,in localTrack:MeetingTrack,book:Notebook,pilot:Pilot?,id:UInt64) {
    localTrack.start(source) { [weak book,weak pilot] text,onset in
      guard let book, book.active == id else { return }
      if let row = book.meetingPhrase(text,onset,source:"Meeting audio"), book.ready {
        pilot?.publishLocal(id,text:text,onset:onset,recordID:row)
      }
    }
  }

  private func changeAudio(_ next:MeetingSource?) {
    guard let id = book.active, !ending, !pausing, !changingAudio, !mic.finishing else { return }
    choosingApp = false
    if !mic.active && !localTrack.active {
      localTrack.pausedSource = next
      AudioPreference.save(next,in:Self.audioDefaults)
      return
    }
    guard next != localTrack.source else { return }
    changingAudio = true
    // Drain the old tap into its original transcript. Stop may race the drain,
    // so never start its replacement on a later recording.
    localTrack.finish {
      changingAudio = false
      guard book.active == id, !ending, !pausing else { return }
      localTrack.pausedSource = nil
      localTrack.clearIssue()
      AudioPreference.save(next,in:Self.audioDefaults)
      if let next, mic.active, !mic.finishing {
        Self.includeAudio(next,in:localTrack,book:book,pilot:pilot,id:id)
      }
    }
  }

  private var audioMenu: some View {
    Button {
      mic.refreshInputs()
      refreshSources()
      choosingApp = true
    } label: {
      HStack(spacing:7) {
        if mic.active {
          SpeechIndicator(active:true,speaking:mic.status == Activity.speech.rawValue)
            .frame(width:21,height:21)
        } else {
          Image(systemName:"mic.slash").frame(width:21,height:21)
        }
        Text("Audio").font(.system(size:13,weight:.medium))
        Image(systemName:"chevron.down").font(.caption2).foregroundStyle(.secondary)
      }.padding(.horizontal,12).frame(height:36).contentShape(Capsule())
    }.buttonStyle(.plain).disabled(ending || pausing || changingAudio || mic.finishing)
    .help("Audio settings")
    .accessibilityValue(mic.active ? mic.status : "Paused")
    .popover(isPresented:$choosingApp,arrowEdge:.bottom) {
      VStack(alignment:.leading,spacing:12) {
        if !localTrack.issue.isEmpty { Text(localTrack.issue).foregroundStyle(.orange) }
        if !mic.problem.isEmpty { Text(mic.problem).foregroundStyle(.orange) }
        Text("Microphone").font(.headline)
        if mic.active {
          Text(mic.deviceLabel).lineLimit(2)
          Text("Pause to change microphone").foregroundStyle(.secondary).font(.callout)
        } else {
          inputPicker.labelsHidden()
        }
        Divider()
        if let app = localTrack.source ?? localTrack.pausedSource {
          Text((mic.active ? "Audio from " : "Resume with ") + app.name).font(.headline)
          Button(mic.active ? "Stop app audio" : "Remove app audio") { changeAudio(nil) }
        } else {
          Text("Include app audio").font(.headline)
        }
        if mic.active || !localTrack.active {
          let otherApps = sources.filter { $0 != localTrack.source && $0 != localTrack.pausedSource }
          if !otherApps.isEmpty {
            Text("Ask everyone first. All audio from the selected app is included, even other tabs.")
              .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            ScrollView {
              VStack(alignment:.leading) {
                ForEach(otherApps) { source in
                  Button { changeAudio(source) } label: {
                    Label(source.name,systemImage:"speaker.wave.2").frame(maxWidth:.infinity,alignment:.leading)
                      .padding(.vertical,5).contentShape(Rectangle())
                  }.buttonStyle(.plain)
                }
              }
            }.frame(height:min(200,CGFloat(otherApps.count)*36))
          } else if sources.isEmpty {
            Text("Play meeting audio, then reopen this menu.").foregroundStyle(.secondary)
          }
        }
      }.padding(18).frame(width:290)
    }
  }
  private var canCompose: Bool {
    speechSetup.ready && pilot.canShare && !privateBusy
  }

  // A local recording owns its audio devices. Looking up a member or
  // signing back into the selected workspace must not take them over.
  private var canOpenWorkspace:Bool {
    workspaces.selected != nil && (!privateBusy ||
      (book.active != nil && !demo && !ending && !mic.finishing && !imports.running))
  }
  private var returnToCapture:Bool { book.active != nil && !demo && !browsingPrivate }
  private func closeWorkspace() {
    if book.active != nil && !demo { workspace = false }
    else { selectLibrary(.solo) }
  }

  private func showShared(_ group:ReaderGroup? = nil, document:String? = nil) {
    guard canOpenWorkspace, let profile = workspaces.selected,
          !privateBusy || (group == nil && document == nil) else { return }
    if let document {
      selectLibrary(.solo)
      openFromLibrary(document)
      return
    }
    if let group, pilot.roster != nil {
      if group.id.isEmpty { selectLibrary(.solo); libraryScope = .shared }
      else if Set(group.id).isSubset(of:Set(readers.map(\.id))) { newSteno(Set(group.id)) }
      else { showShared() }
      return
    }
    libraryDocument = nil
    overview = nil
    sharedSearchTarget = nil
    workspaces.select(profile)
    if pilot.roster?.joined == nil && !pilot.connecting { sharedPage = UUID() }
    workspace = true
    panel = nil
  }
  private func receiveInvitation(_ url:URL) {
    guard let invite = WorkspaceInvite(url.absoluteString) else { return }
    guard let profile = workspaces.profiles.first(where: { $0.id == invite.api }),
          BuildFeatures.examples || profile.id == workspaces.selected?.id else {
      invitationProblem = "This invitation belongs to another workspace. Check the link with the sender."
      return
    }
    guard !privateBusy || (canOpenWorkspace && profile.id == workspaces.selected?.id),
          !pickingWorkspace, !cleaning, !pilot.connecting, simulations.isEmpty else {
      invitationProblem = "Finish your current activity, then reopen the invitation."
      return
    }
    if pilot.roster != nil && profile.id == workspaces.selected?.id {
      showShared()
      return
    }
    guard pilot.roster == nil && pilot.canSwitch else {
      invitationProblem = "Disconnect before opening an invitation to a different workspace."
      return
    }
    // A link can select an existing trusted configuration, never supply a server or sign in.
    pilot.reviewInvite = invite
    workspaces.select(profile)
    showShared()
  }

  private func switchWorkspace(_ profile:WorkspaceProfile) {
    guard !privateBusy else { return }
    if profile.id != workspaces.selected?.id {
      guard pilot.disconnectForSwitch() else { return }
      workspaces.select(profile)
    }
    showShared()
  }
  @StateObject private var book = Notebook()
  @StateObject private var access = AgentAccess()
  @StateObject private var offline = OfflineModel()
  @StateObject private var pairDemo = PairPreviewModel()
  @ViewState private var sharing: Record?
  @ViewState private var selectedReaders = Set<DemoAudience.Reader>()
  @ViewState private var tagging: Record?
  @ViewState private var highlight: UInt64?
  @ViewState private var jumpToken = UUID()
  private var demo: Bool { room != .solo }
  private var destination: Destination { room.destination }
  private var messages: [Message] { conversations[room] ?? [] }
  @ViewState private var keyMonitor: Any?
  @ViewState private var zoom = 0
  @ViewState private var railZoom = 1
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ViewState private var ending = false
  @StateObject var mic = Microphone()
  @Binding var panel: Panel?
  @AppStorage("appearance") var appearance = Appearance.auto
  private var primaryAction: Action? {
    if workspace || (book.active == nil && !pilot.permitsLocalStart) { return nil }
    if demo {
      guard room == .library || practicing else { return nil }
      guard let current else { return .invite }
      if practicing && readingPractice.contains(room) { return .hideLive }
      return simulations.contains(current) ? .showLive : nil
    }
    guard book.ready, speechSetup.ready, !imports.running, !ending, !pausing, !changingAudio, !mic.finishing else { return nil }
    if mic.active || localTrack.active { return .pauseMic }
    return book.active == nil ? .startMic : .resumeMic
  }

  private var outputSource:TranscriptSource? {
    if overview != nil, case .trim = savedMode { return nil }
    guard !selection.enabled, !demo, !output.busy, correction == nil,
          !cleaning, !pickingWorkspace, removeRequest == nil else { return nil }
    if let room = visibleSharedDocument { return .workspace(pilot,room) }
    guard let id = visibleTranscript, let item = book.items.first(where:{ $0.id == id }) else { return nil }
    return .local(id,item.title)
  }

  private var transcriptAction: TranscriptMenuTarget.Value? {
    guard panel == nil, let source = outputSource else { return nil }
    return { [output] action in output.run(action,on:source) }
  }

  private var actions: [Action] {
    let shared: [Action] = workspace && canCompose && simulations.isEmpty ? [.newShared] : []
    let exports: [Action] = outputSource == nil ? [] : [.copyTranscript,.saveText]
    if workspace {
      let capture:[Action] = book.active != nil && !ending ? [.stopMic] : []
      return capture + shared + exports + [.solo,.switcher,.find,.settings] + Appearance.allCases.map(Action.theme)
    }
    var available: [Action] = [.settings, .find]
    available.append(.switcher)
    available += shared + exports
    if BuildFeatures.examples {
      available.append(demo ? .solo : .demo)
      if !privateBusy { available += [.pair,.offline] }
    }
    if !demo && book.active != nil && !ending { available.append(.threadLink) }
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
    overview = nil
    libraryDocument = nil
    workspace = false
    person = nil
    group = []
    if target == .solo { browsingPrivate = false; libraryScope = .all }
    room = target
    highlight = nil
    if target == .solo { book.open() }
  }

  private func selectLibrary(_ target:Room) {
    select(target)
    if target == .solo { browsingPrivate = book.active != nil }
  }

  func perform(_ action: Action) {
    panel = nil
    switch action {
    case .copyTranscript, .saveText: if let source = outputSource { output.run(action,on:source) }
    case .switcher: panel = .switcher
    case .newShared: if canCompose { newSteno() }
    case .settings: panel = .settings
    case .find: panel = .search
    case .demo: if BuildFeatures.examples { select(.library) }
    case .offline: if actions.contains(.offline) { panel = .offline }
    case .pair: if actions.contains(.pair) { panel = .pair }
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
      else if action == .startMic { newSteno() }
      else if action == .pauseMic { pauseCapture() }
      else { mic.start() }
    case .stopMic: stopTranscript()
    }
  }

  func stopTranscript() {
    guard !ending else { return }
    ending = true
    pausing = false
    localTrack.pausedSource = nil
    choosingApp = false
    let recording = book.active
    if let recording {
      let name = String(StenoHeadline.split(liveTitle).title.prefix(96))
      if book.items.first(where:{ $0.id == recording })?.text != name { book.rename(recording,name) }
    }
    let drain = DispatchGroup()
    drain.enter()
    localTrack.finish { drain.leave() }
    mic.stop {
      let done = {
        if let recording { pilot.endBroadcast(recording) }
        book.finish()
        book.connect(mic)
        localTrack.clearIssue()
        ending = false
      }
      if drain.wait(timeout:.now()) == .success { done() }
      else { drain.notify(queue:.main,execute:done) }
    }
  }
  func reviewLink(_ record: Record) {
    guard book.ready, record.kind == "session", !demo else { return }
    if record.id == book.active { perform(.threadLink) }
    else { sharing = record; panel = .agent }
  }

  private func openMatch(_ record:Record, find:ReaderFind?) {
    let id = record.parent ?? record.id
    guard book.active != id, book.items.contains(where:{ $0.id == id && $0.kind == "session" }) else {
      reveal(record)
      return
    }
    panel = nil
    if overview != id {
      select(.solo)
      browsingPrivate = book.active != nil
      overview = id
    }
    savedMode = .reading(record.parent == nil ? nil : record.id,find:find)
  }

  func reveal(_ record: Record) {
    panel = nil
    if let overview, (record.parent ?? record.id) == overview {
      savedMode = .reading(record.parent == nil ? nil : record.id)
      return
    }
    select(.solo)
    browsingPrivate = book.active != nil && (record.parent ?? record.id) != book.active
    if record.kind == "session" && !book.expanded.contains(record.id) { book.toggle(record) }
    DispatchQueue.main.async { book.reveal(record) }
  }

  @ViewState private var removeRequest: Correction?

  // Never fan an edit out to distinct audiences. If a phrase has been
  // published into several transcripts, select the intended shared copy there.
  private func changeFor(_ message:Message, parent:UInt64?) -> Correction {
    var change = Correction(room:room,message:message,parent:parent)
    guard room == .solo, parent != nil, let vault = pilot.vault,
          let links = vault.store.localRecordIDs else { return change }
    let matches = links.compactMap { ref,record -> PilotLine? in
      guard record == message.id, let suffix = ref.split(separator:".").last,
            let line = vault.store.lines[String(suffix)], line.revision != nil,
            line.sender == vault.store.me, line.room + "." + line.id == ref,
            let expires = line.expires, expires > UInt64(Date().timeIntervalSince1970) else { return nil }
      return line
    }
    if matches.count == 1, matches[0].text == message.entry.text { change.sharedLine = matches[0] }
    return change
  }

  private func confirmRemoval(_ message:Message, _ parent:UInt64) {
    guard message.canRedact else { return }
    removeRequest = changeFor(message,parent:parent)
  }

  func edit(_ message: Message, parent: UInt64? = nil) {
    guard message.canRedact else { return }
    correction = changeFor(message,parent:parent)
  }

  private func invalidateAccess(_ parent:UInt64) {
    if access.sharedRoom == nil && access.transcript == parent { access.revoke() }
  }

  private func modifySaved(_ change:Correction, parent:UInt64, text:String? = nil) {
    do {
      try book.changeSaved(parent,phrases:[change.message],replacement:text)
      invalidateAccess(parent)
    } catch { stalePhrase = true }
  }

  func save(_ change: Correction, _ text: String) {
    let owner = change.room
    let id = change.id
    if let line = change.sharedLine { pilot.correct(line,text:text); return }
    if owner == .solo, let parent = change.parent, parent != book.active {
      modifySaved(change,parent:parent,text:text)
      return
    }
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
    guard demo, !workspace else { return }
    selectedReaders = readers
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
    if overview != nil, case .trim = savedMode, panel == nil {
      switch event.charactersIgnoringModifiers {
      case "+", "=": railZoom = min(3,railZoom+1)
      case "-", "−": railZoom = max(0,railZoom-1)
      case "0": railZoom = 1
      default: return false
      }
      return true
    }
    switch event.charactersIgnoringModifiers {
    case "+", "=": zoom = min(7, zoom + 1)
    case "-", "−": zoom = max(-3, zoom - 1)
    case "0": zoom = 0
    default: return false
    }
    return true
  }

  func handleCaptureKey(_ event: NSEvent) -> Bool {
    if event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command],
       event.charactersIgnoringModifiers?.lowercased() == "n", panel == nil, correction == nil,
       !privateBusy, !demo, pilot.permitsLocalStart {
      if !event.isARepeat { newSteno() }
      return true
    }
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

  private var canStartInHeader: Bool {
    speechSetup.ready && !demo && book.ready && !privateBusy && pilot.permitsLocalStart
  }

  func header(wide:Bool) -> some View {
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
          .font(.system(size: demo ? 26 : 32, weight: .medium,design:.serif)).lineLimit(1).minimumScaleFactor(0.75)
        if demo {
          Text(subtitle).lineLimit(1).help(subtitle)
            .font(.callout).foregroundStyle(.secondary)
        }
      }
      Spacer()
      AccessIndicator(access: access)
      if selection.enabled {
        StageButton(label:"Done",icon:"checkmark") { selection = TranscriptSelection() }.help("Finish selection (Esc)")
      } else if !demo && book.ready && !privateBusy && (acceptsImport || !book.items.isEmpty) {
        Menu {
          if acceptsImport { Button("Import recording…",systemImage:"square.and.arrow.down",action:chooseRecording) }
          if libraryScope != .shared && !book.selectable.isEmpty {
            Button("Select local transcripts",systemImage:"checkmark.circle") { selection.enabled = true }
          }
          if !book.items.isEmpty {
            Divider()
            Button("Manage history…",systemImage:"calendar") { cleaning = true }
          }
        } label: {
          Image(systemName:"ellipsis").font(.title3.weight(.medium)).frame(width:34,height:32)
            .contentShape(Rectangle())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .help("Library options · Import (⌘O), select or manage history")
          .accessibilityLabel("Library options")
      }
      if !selection.enabled && canStartInHeader && speechSetup.ready {
        micButton
          .disabled(ending || pilot.entering != nil)
      }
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
      HStack(spacing:9) {
        Label("New Steno",systemImage:"plus")
        Text("⌘N").font(.callout.weight(.medium)).opacity(0.78)
      }
    }.buttonStyle(InkAction()).disabled(mic.active || mic.finishing || !book.ready)
      .help("New Steno (⌘N)")
  }

  private var inputPicker: some View {
    Picker("Microphone", selection: Binding(get: { mic.selection }, set: mic.select)) {
      Text("System default").tag("")
      if !mic.selection.isEmpty && mic.selected == nil {
        Text(mic.savedName + " (disconnected)").tag(mic.selection).disabled(true)
      }
      ForEach(mic.inputs.devices) { input in Text(input.name).tag(input.id) }
    }.disabled(mic.active || mic.finishing)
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
      header(wide:wide)
      if let item = imports.current { ImportStatus(item:item,cancel:imports.cancel).id(ObjectIdentifier(item)) }
      if !demo && !speechSetup.ready { SpeechSetupView(setup:speechSetup) }
      if demo { Divider() }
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
        if !selection.enabled && pilot.roster != nil {
          HStack(spacing:12) {
            Picker("Transcripts",selection:$libraryScope) {
              ForEach(LibraryScope.allCases,id:\.self) { value in Text(value.rawValue).tag(value) }
            }.labelsHidden().pickerStyle(.segmented).frame(width:232)
            Spacer()
            if !pilot.pendingSenders.isEmpty {
              Button("Verify devices…") { showShared() }.disabled(!canOpenWorkspace)
            } else { SharingStatus(pilot:pilot) }
          }.padding(.bottom,14)
        } else if pilot.reconnecting {
          SharingStatus(pilot:pilot).padding(.bottom,14)
        }
        if !pilot.issue.isEmpty {
          WorkspaceNotice(pilot:pilot,open:canOpenWorkspace ? { showShared() } : nil)
            .padding(.bottom,10)
        }
        if selection.enabled { SelectionBar(book:book,selection:$selection) }
        NotesView(book: book,selection:$selection,importing:imports.running,canSelect:!privateBusy,openSaved:{ savedMode = $1; overview = $0.id }, people: { item in tagging = item; panel = .people }, share: reviewLink,
                  wide: wide, edit: edit, removePhrase:confirmRemoval,
                  scope:selection.enabled ? .mine : libraryScope,
                  restoringShared:pilot.restoringReader,
                  incoming:libraryScope == .mine ? [] : libraryScope == .shared ? pilot.sharedLibrary : pilot.incoming,
                  openIncoming:openFromLibrary,
                  activeStatus:ending || mic.finishing ? "Finishing" : localTrack.status ?? (!mic.problem.isEmpty ? "Check Audio" : mic.active ? "Live" : "Paused"),
                  openActive:{ browsingPrivate = false },stopActive:stopTranscript)
      } else if book.problem.isEmpty {
        ProgressView().accessibilityLabel("Opening transcripts").frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        VStack(spacing: 14) {
          Image(systemName: "lock.trianglebadge.exclamationmark").font(.largeTitle)
          Text(book.problem).multilineTextAlignment(.center)
          Button("Retry") { book.open() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.padding(.horizontal, demo ? 22 : (wide ? 44 : 22))
      .padding(.top, demo ? 0 : 8)
  }

  private func openFromLibrary(_ id:String) {
    guard pilot.sharedLibrary.contains(where:{ $0.id == id }) else { return }
    sharedSearchTarget = nil
    overview = nil
    libraryDocument = id
  }

  private var visibleTranscript: UInt64? {
    guard !workspace, !demo, libraryDocument == nil else { return nil }
    if let overview { return overview }
    if let active = book.active, !browsingPrivate { return active }
    return libraryScope == .shared ? nil : book.expanded.last { $0 != book.active }
  }

  private var searchableSharedLines:[PilotLine] {
    pilot.searchableLines(in:privateBusy ? libraryDocument : nil)
  }

  private var visibleSharedDocument: String? {
    workspace ? nil : libraryDocument
  }

  private func openSearchDocument(_ room:String, phrase:UInt64?) {
    if visibleSharedDocument != room {
      if !workspace && !demo && pilot.sharedLibrary.contains(where:{ $0.id == room }) {
        openFromLibrary(room)
      } else { showShared(document:room) }
    }
    sharedSearchTarget = phrase.map { SharedSearchTarget(room:room,phrase:$0) }
  }

  @ViewBuilder var overlay: some View {
    if let panel {
      ZStack {
        Color.black.opacity(panel == .pair || panel == .offline || panel == .newSteno ? 0.18 : 0)
          .contentShape(Rectangle()).onTapGesture {
            if panel == .newSteno { cancelDraft() }
            else if panel != .pair { self.panel = nil }
          }
        Group {
          if panel == .newSteno {
            QuickStart(draft:$draft,mic:mic,pilot:pilot,apps:sources,
                       inputPicker:inputPicker,cancel:cancelDraft,
                       toggleAudio:toggleDraftAudio,start:{ startDraft() })
          } else if panel == .directory {
            DirectoryPicker(selection:$selectedReaders,start:startShared) { self.panel = nil }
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
            Preferences(mic:mic,manageHistory:book.ready && !privateBusy && !demo ? {
              self.panel = nil
              cleaning = true
            } : nil,workspaceName:pilot.roster == nil ? nil : workspaces.selected?.name,
              manageWorkspace:canOpenWorkspace && !demo ? {
                self.panel = nil
                showShared()
              } : nil) { self.panel = nil }
          } else if panel == .search || panel == .switcher {
            SearchPane(panel: $panel, room: workspace ? .solo : room,
                       workspaceName: !privateBusy && (!demo || workspace) ? workspaces.selected?.name : nil,
                       roster: pilot.roster, sharedLines: searchableSharedLines,
                       sharedFirst: workspace, openShared: { choice in
                         if choice == nil && pilot.roster != nil { selectLibrary(.solo); libraryScope = .shared }
                         else { showShared(choice) }
                       }, openDocument: openSearchDocument,
                       currentTranscript:visibleTranscript,currentDocument:visibleSharedDocument, select: select,
                       library: conversations.filter { $0.key != .solo }, audiences: audiences,
                       notes: book, openMatch:openMatch, initialQuery:overview == nil ? "" : savedMode.query, link: reviewLink, directory: openPeople) { hit in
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

  private func cancelDraft() {
    guard panel == .newSteno else { return }
    panel = nil
    discardPendingStart()
  }

  private func discardPendingStart() {
    guard book.active == nil else { return }
    if mic.active { mic.stop() }
    book.connect(mic)
    mic.clearError()
    localTrack.pausedSource = nil
    draft = StenoDraft()
  }

  // Escape may cancel a pending start, never a running recording.
  private func goBack() {
    if panel == .newSteno && draft.audioIndex != nil { draft.audioIndex = nil; return }
    if panel == .newSteno { cancelDraft(); return }
    if panel != nil {
      if panel == .search, overview != nil { savedMode.dismissSearch() }
      panel = nil
      return
    }
    if selection.enabled { selection = TranscriptSelection(); return }
    if overview != nil, savedMode.dismissSearch() { return }
    if overview != nil, case .trim(let start) = savedMode { savedMode = .reading(start); return }
    if overview != nil { overview = nil; return }
    if workspace { closeWorkspace(); return }
    if libraryDocument != nil { libraryDocument = nil; return }
    if demo {
      highlight = nil
      if readingPractice.remove(room) != nil { return }
      if room != .library { room = .library }
      else if !group.isEmpty { group = [] }
      else { person = nil }
      return
    }
    if let active = book.active, !browsingPrivate {
      if book.expanded.contains(active) { book.collapse(active) }
      else { browsingPrivate = true }
    } else if let last = book.expanded.last(where: { $0 != book.active }) {
      book.collapse(last)
    }
  }

  var body: some View {
    libraryScreen
      .modifier(RecordingDrop(enabled:acceptsImport,queue:imports,choose:chooseRecording,receive:importFiles))
      .environmentObject(output)
      .focusedSceneValue(\.transcriptAction, transcriptAction)
      .overlay(alignment:.top) {
        if !output.feedback.isEmpty {
          Text(output.feedback).font(.callout.weight(.medium))
            .padding(.horizontal,14).padding(.vertical,8).background(.regularMaterial,in:Capsule())
            .padding(.top,10).allowsHitTesting(false)
        }
      }
      .environmentObject(access).frame(minWidth: 740, minHeight: 540)
      .modifier(HistoryRetention(book:book,blocked:overview != nil || selection.enabled || cleaning || panel != nil || privateBusy || demo || correction != nil))
      .allowsHitTesting(panel == nil).accessibilityHidden(panel != nil)
      .overlay { overlay }
      .tint(StageInk.accent)
      .alert("Couldn’t start Steno",isPresented:Binding(get:{!startProblem.isEmpty},set:{if !$0 { startProblem = "" }})) {
        Button("OK",role:.cancel) {}
      } message: { Text(startProblem) }
      .alert("Leave the current transcript?",isPresented:Binding(get:{ switchAction != nil },set:{ if !$0 {switchAction = nil} }),presenting:switchAction) { action in
        Button("Leave and switch") { action() }
        Button("Cancel",role:.cancel) {}
      } message: { _ in Text("Only one shared transcript can be live at a time. Your saved words stay in the library.") }
      .onOpenURL(perform:receiveInvitation)
      .alert("Can’t open the invitation",isPresented:Binding(get:{!invitationProblem.isEmpty},set:{if !$0 { invitationProblem = "" }})) {
        Button("OK",role:.cancel) {}
      } message: { Text(invitationProblem) }
      .sheet(isPresented:$pickingWorkspace) {
        WorkspacePicker(directory:workspaces,connected:pilot.roster != nil,locked:!pilot.canSwitch || privateBusy,
                        choose:switchWorkspace,initialInvite:"",review:{ profile,invite in
          guard !privateBusy && pilot.canSwitch else { return }
          switchWorkspace(profile)
          pilot.reviewInvite = invite
        },add:{ profile in
          guard pilot.canSwitch && !privateBusy else { throw PilotError.invalid }
          try workspaces.add(profile)
          switchWorkspace(profile)
        })
      }
      .sheet(isPresented:$cleaning) { HistoryCleanup(book:book) }
      .sheet(item: $correction) { change in
        CorrectionSheet(correction:change,maxBytes:change.sharedLine == nil ? nil : 1024,
                        shared:change.sharedLine != nil) { save(change, $0) }
      }
      .alert("Couldn’t change that phrase",isPresented:$stalePhrase) {
        Button("OK") {}
      } message: { Text("Reopen the transcript and check the text before trying again.") }
      .alert(removeRequest?.sharedLine == nil ? "Remove from this Mac?" : "Redact for everyone?",
             isPresented:Binding(get:{ removeRequest != nil },set:{ if !$0 { removeRequest = nil } }),
             presenting:removeRequest) { change in
        Button("Redact",role:.destructive) {
          if let line = change.sharedLine { pilot.redact(line) }
          else if let parent = change.parent, parent != book.active, change.message.entry.speech {
            modifySaved(change,parent:parent)
          } else { book.redact(change.id,parent:change.parent) }
        }
        Button("Cancel",role:.cancel) {}
      } message: { change in
        Text(change.sharedLine == nil ? "This removes the local phrase only. Shared copies stay unchanged." :
             "Readers lose this phrase when they sync. Exported copies can’t be recalled.")
      }
      .onAppear {
        pilot.canShareLocal = { id,text in
          (try? HistoryDB.call("matchesPhrase",id:id,text:text).id) == id
        }
        pilot.didChangeDocument = { [weak access = access] room in
          if access?.sharedRoom == room { access?.revoke() }
        }
        pilot.didReviseLocal = { [weak book = book,weak access = access] id, text in
          if access?.sharedRoom == nil { access?.revoke() }
          return book?.applyRevision(id,text:text) == true
        }
        // Window shortcuts also work when no SwiftUI control has focus.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
          guard event.window == NSApp.keyWindow, event.window?.sheetParent == nil,
            event.window?.attachedSheet == nil else { return event }
          if handleZoomKey(event) || handleCaptureKey(event) { return nil }
          let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
          if event.window?.isMainWindow == true,
             (event.window?.firstResponder as? NSTextView)?.hasMarkedText() != true,
             draftKey(event.keyCode,modifiers:modifiers,repeated:event.isARepeat) { return nil }
          guard modifiers.isEmpty else { return event }
          if event.keyCode == 48 && (panel == .search || panel == .switcher) {
            panel = panel == .search ? .switcher : .search
            return nil
          }
          if event.keyCode == 53 {
            // Leave sheets, popovers and input-method composition to AppKit.
            guard event.window?.isMainWindow == true,
                  (event.window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
            if panel == nil, let text = event.window?.firstResponder as? TranscriptTextView,
               text.requestCut != nil, text.selectedRange().length > 0 {
              if !event.isARepeat {
                text.setSelectedRange(NSRange(location:text.selectedRange().location,length:0))
                savedMode.dismissSearch()
              }
              return nil
            }
            if !event.isARepeat { goBack() }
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
        speechSetup.prepare()
        mic.refreshInputs()
        pilot.mic.refreshInputs()
        if room == .solo && !workspace { book.open() }
        if BuildFeatures.examples && CommandLine.arguments.contains("--mailbox-demo") { perform(.offline) }
        else if BuildFeatures.examples && CommandLine.arguments.contains("--pair-demo") { perform(.pair) }
        else if demo && CommandLine.arguments.contains("--practice") { joinDemo(preview: true) }
        #endif
      }
      .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
        .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification),
               NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
        .receive(on: DispatchQueue.main)) { _ in mic.refreshInputs(); pilot.mic.refreshInputs() }
      .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
        pilot.becameActive(viewing:visibleSharedDocument)
      }
      .onChange(of:pilot.roster?.version) { access.updateConnection(pilot.roster) }
      .onChange(of:pilot.roster?.me) { access.updateConnection(pilot.roster) }
      .onChange(of:pilot.roster == nil && !pilot.reconnecting) { _, disconnected in
        if disconnected { libraryScope = .all }
      }
      .onChange(of:libraryDocument.map { pilot.keepReaderOpen($0) }) { _, visible in
        if visible == false { libraryDocument = nil }
      }
      .onChange(of:libraryDocument) { _, id in
        if sharedSearchTarget?.room != id { sharedSearchTarget = nil }
      }
      .onChange(of:workspace) {
        if workspace { pilot.mic.refreshInputs() } else { mic.refreshInputs() }
      }
      .onChange(of:workspace || demo || privateBusy || panel != nil || libraryDocument != nil || !book.ready) { _, away in
        if away && selection.enabled { selection = TranscriptSelection() }
      }
      .onChange(of: panel) { old, newValue in
        if old == .newSteno && newValue != .newSteno { discardPendingStart() }
        if workspace && newValue == .search && !book.ready { book.open() }
        if newValue != .agent { sharing = nil }
        if newValue != .people { tagging = nil }
      }
      .onChange(of: book.active) { _, id in
        if id != nil { libraryDocument = nil }
        browsingPrivate = false
        if panel == .threadLink { panel = nil }
        if access.sharedRoom == nil && access.live && access.transcript != id { access.revoke() }
      }
      .onChange(of: book.revision) { _, _ in
        if let overview, !book.items.contains(where:{ $0.id == overview }) { self.overview = nil }
        if access.sharedRoom == nil, let id = access.transcript, !book.items.contains(where: { $0.id == id }) { access.revoke() }
      }
      .onChange(of: book.ready) { _, ready in
        if ready { pilot.restoreLocalEdits(); pilot.restoreDeliveries() }
        if !ready { if pilot.broadcasting != nil || pilot.entering != nil { pilot.stop() }; localTrack.finish {}; if access.sharedRoom == nil { access.revoke() } }
      }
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
      Sidebar(room: room, mic: mic, pilot:pilot, workspace:workspace,
              workspaceName:workspaces.selected?.name,
              switchWorkspace:BuildFeatures.examples ? { pickingWorkspace = true } : nil,
              openWorkspace: { showShared() },canOpenWorkspace:canOpenWorkspace,
              directory: DemoAudience.Reader.allCases, joined: simulations.sorted { $0.title < $1.title },
              personal: book.items.filter { $0.kind == "session" && $0.id != book.active }, reveal: reveal, hasTranscript: book.active != nil,
              stop: stopTranscript, storageFailed: !book.problem.isEmpty, select: selectLibrary, browse: browse, person: person, panel: $panel)
      Divider()
      if workspace, let profile = workspaces.selected {
        VStack(spacing:0) {
          if !speechSetup.ready { SpeechSetupView(setup:speechSetup).padding(.top,24) }
          WorkspaceSettings(config:profile.config,pilot:pilot,name:profile.name,
                            returnToCapture:returnToCapture,close:closeWorkspace).id(sharedPage)
        }
      } else if let libraryDocument {
        SharedDocumentPage(pilot:pilot,history:libraryDocument,searchTarget:sharedSearchTarget) {
          self.libraryDocument = nil
        }.id(libraryDocument).padding(26).frame(maxWidth:900,maxHeight:.infinity).frame(maxWidth:.infinity)
          .background(ReadingPaper(reading:true))
      } else if let overview, book.ready, let item = book.items.first(where:{ $0.id == overview }) {
        SavedOverview(item:item,book:book,pilot:pilot,back:{ self.overview = nil },mode:$savedMode,railZoom:$railZoom,
                      edit:{ edit($0,parent:item.id) },redact:{ confirmRemoval($0,item.id) },
                      revoke:{ invalidateAccess(item.id) },link:{ reviewLink(item) },search:{ panel = .search })
          .environment(\.readingSize,18 + CGFloat(zoom)*1.5)
          .id(overview)
      } else if practicing { liveScreen.id(room) }
      else if !demo, !browsingPrivate, let active = book.active { privateStage(active) }
      else { GeometryReader { geometry in
        detail(wide: geometry.size.width >= 790)
          .environment(\.readingSize, 18 + CGFloat(zoom) * 1.5)
          .frame(maxWidth: demo ? 1160 : 980).frame(maxWidth: .infinity)
          .background { if !demo { ReadingPaper(reading:true).ignoresSafeArea() } }
      } }
    }
  }
}

extension SessionView {
  private func privateStage(_ id: UInt64) -> some View {
    let records = (book.children[id] ?? []).reversed().filter { $0.kind == "phrase" && !$0.removed }
    let rows = records.map(\.message).sorted { ($0.entry.ms,$0.id) < ($1.entry.ms,$1.id) }
    let expanded = book.expanded.contains(id)
    let speaking = mic.active && mic.status == Activity.speech.rawValue
    let status = !mic.problem.isEmpty ? "Check Audio" : mic.finishing ? "Finishing…" : mic.active ? "Transcribing" : "Paused"
    let title = book.items.first(where:{ $0.id == id })?.text ?? ""
    let state = localTrack.status ?? status
    let editor = StenoHeadline(pilot:pilot,book:book,id:id,draft:$liveTitle,
                               openWorkspace:canOpenWorkspace ? { showShared() } : nil)
    return LiveStage(title:title,headline:AnyView(editor.disabled(ending).id(id)),status:ending ? "Finishing…" : state,
      people:[],rows:rows,
      speaking:speaking ? "" : nil,zoom:CGFloat(zoom),expanded:expanded,toggle:{
        if let item = book.items.first(where:{ $0.id == id }) { book.toggle(item) }
      },reveal:{ phrase in
        if let record = records.first(where: { $0.id == phrase.id }) { book.reveal(record) }
      }) {
        StageButton(label:"Library",icon:"chevron.left",iconOnly:true) { browsingPrivate = true }
      } trailing: {
        AccessIndicator(access:access)
        TranscriptButtons(source:.local(id,title)).disabled(rows.isEmpty)
        StageButton(label:"Copy thread link",icon:"link",iconOnly:true) { perform(.threadLink) }
      } controls: {
        audioMenu
        Divider().frame(height:18).padding(.horizontal,4)
        StageButton(label:mic.active || localTrack.active ? "Pause" : "Resume",icon:mic.active || localTrack.active ? "pause.fill" : "play.fill") {
          if let primaryAction { perform(primaryAction) }
        }.disabled(primaryAction == nil)
        StageButton(label:"Stop",icon:"stop.fill",destructive:true,perform:stopTranscript)
          .disabled(ending || mic.finishing)
      } reading: {
        NotesView(book:book,selection:.constant(TranscriptSelection()),people:{ tagging = $0; panel = .people },share:reviewLink,
                  wide:true, edit:edit,activeOnly:true,removePhrase:confirmRemoval)
          .environment(\.readingSize,20 + CGFloat(zoom)*1.5)
      }
  }
}
