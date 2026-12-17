import SwiftUI

// Stable identifiers, never display names, decide which transcripts belong together.
struct ReaderGroup: Identifiable, Hashable {
  let id: [String]
  init(_ readers:[String], excluding me:String) {
    id = Set(readers).subtracting([me]).sorted()
  }
  func names(_ roster:PilotRoster) -> [String] {
    id.map { roster.displayName($0) ?? "Former member" }
  }
  static func people(_ lines:[PilotLine],roster:PilotRoster) -> [PilotMember] {
    var last = [String:Date]()
    for line in lines {
      for id in line.readers { last[id] = max(last[id] ?? .distantPast,line.date) }
    }
    return roster.members.filter { $0.id != roster.me }.sorted {
      let a = last[$0.id] ?? .distantPast, b = last[$1.id] ?? .distantPast
      return a == b ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending : a > b
    }
  }
  static func recent(_ lines:[PilotLine], roster:PilotRoster) -> [Self] {
    var seen = Set<Self>()
    return (roster.rooms.map { $0.readers } + lines.sorted { $0.date > $1.date }.map(\.readers)).compactMap {
      let group = Self($0,excluding:roster.me)
      guard group.id.count > 1, group.id.allSatisfy({ roster.member($0) != nil }),
            seen.insert(group).inserted else { return nil }
      return group
    }
  }
}

struct PilotView: View {
  let config: PilotConfig
  @ObservedObject var pilot: Pilot
  let zoom: CGFloat
  @Binding var compose: Bool
  let name: String
  @Binding var selection: ReaderGroup?
  @Binding var browsing: Bool
  let close: () -> Void
  @ViewState private var invite = ""
  @ViewState private var joining = false
  private var ownerCode: String? { pilot.ownerCode(for:config.api) }
  private var inviteCode: String? {
    let value = invite.trimmingCharacters(in:.whitespacesAndNewlines)
    if let parsed = WorkspaceInvite(value), parsed.api == config.api { return parsed.code }
    return value.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil ? value : nil
  }
  @ViewState private var chosen = Set<String>()
  @ViewState private var verify: PilotMember?
  @ViewState private var query = ""
  @ViewState private var composing = false
  @ViewState private var history: String?
  @FocusState private var finding: Bool
  var body: some View {
    Group {
      if let roster = pilot.roster, let room = roster.joined, !browsing {
        PilotLive(pilot:pilot,mic:pilot.mic,roster:roster,room:room,zoom:zoom,verify:{ verify = $0 })
          .id(room.id)
      } else { lobby }
    }.frame(maxWidth:.infinity,maxHeight:.infinity)
      .onChange(of:pilot.roster?.me) { if pilot.roster != nil { invite = ""; joining = false } }
      .onChange(of:pilot.roster?.joined?.id) { _,id in
        browsing = false
        if id != nil { history = nil; composing = false; query = "" }
      }
      .onChange(of:selection) { history = nil; composing = false; query = ""; chosen.removeAll() }
      .onChange(of:compose, initial:true) { _,value in
        guard value else { return }
        compose = false
        guard pilot.roster != nil, pilot.roster?.joined == nil else { return }
        browsing = true; history = nil; composing = true
        chosen.removeAll(); query = ""
        DispatchQueue.main.async { finding = true }
      }
      .alert("Verify \(verify?.name ?? "device")",isPresented:Binding(get:{verify != nil},set:{if !$0 {verify = nil}}),
             presenting:verify) { m in
        Button("Codes match") { pilot.verify(m) }
        Button("Cancel",role:.cancel) {}
      } message: { m in
        Text("Compare this code with the other person on a separate call before trusting this Mac.\n\n\(pilot.vault?.code(m) ?? "")")
      }
  }

  private func begin(_ ids:Set<String>) {
    pilot.begin(with:ids,withMic:true)
    chosen.removeAll()
    composing = false
    query = ""
  }

  @ViewBuilder private func directory(_ roster:PilotRoster) -> some View {
    let ids = selection?.id ?? []
    let rooms = roster.rooms.filter { selection == nil || selection == ReaderGroup($0.readers,excluding:roster.me) }
    let locked = pilot.entering != nil || roster.joined != nil
    let names = selection?.names(roster) ?? []
    HStack(spacing:10) {
      if composing || selection != nil {
        StageButton(label:"All transcripts",icon:"chevron.left",iconOnly:true) {
          if !composing { selection = nil }
          composing = false; chosen.removeAll(); query = ""
        }
      }
      Text(composing ? "New transcript" : names.isEmpty ? "Shared transcripts" : names.formatted(.list(type:.and)))
        .font(.system(size:25,weight:.medium,design:.serif)).lineLimit(1)
        .help(names.joined(separator:", "))
      Spacer()
      if !composing && !locked {
        if !ids.isEmpty && rooms.isEmpty && ids.allSatisfy({roster.member($0) != nil}) {
          if let next = ids.compactMap({roster.member($0)}).first(where:{pilot.vault?.verified($0) != true}) {
            Button("Verify device…") { verify = next }.buttonStyle(InkAction())
          } else {
            Button { begin(Set(ids)) } label: { Label("Record",systemImage:"mic.fill") }.buttonStyle(InkAction())
          }
        }
      }
    }
    ScrollView {
      VStack(alignment:.leading,spacing:14) {
        if !composing {
          ForEach(rooms) { room in
            let names = room.joined.compactMap(roster.displayName)
            let mine = roster.joined?.id == room.id
            let group = ReaderGroup(room.readers,excluding:roster.me)
            OpenThread(title:selection == nil ? group.names(roster).formatted(.list(type:.and)) : "Live transcript",names:names,joined:mine,
                       disabled:locked && !mine, withMic:{ pilot.enter(room,withMic:true) }) {
              if mine { browsing = false } else { pilot.enter(room,withMic:false) }
            }
          }
        }
        if composing || (selection == nil && roster.members.count > 1 && rooms.isEmpty) {
          HStack(spacing:9) {
            Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
            TextField("Find people",text:$query).textFieldStyle(.plain).focused($finding)
            if !query.isEmpty {
              Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }.buttonStyle(.plain).help("Clear search")
            }
          }.padding(11).background(.primary.opacity(0.052),in:RoundedRectangle(cornerRadius:12))
          if !composing && !query.isEmpty {
            ForEach(ReaderGroup.recent(Array(pilot.vault?.store.lines.values ?? [:].values),roster:roster)
              .filter { query.isEmpty || PeopleIndex.score(query,names:$0.names(roster)) != nil }) { group in
              Button { selection = group } label: {
                HStack(spacing:12) {
                  FaceStack(names:group.names(roster))
                  Text(group.names(roster).formatted(.list(type:.and))).lineLimit(1)
                  Spacer()
                  Image(systemName:"chevron.right")
                }.contentShape(Rectangle())
              }.buttonStyle(.plain)
            }
          }
          ForEach(ReaderGroup.people(Array(pilot.vault?.store.lines.values ?? [:].values),roster:roster)
            .filter { query.isEmpty || PeopleIndex.score(query,names:$0.searchNames) != nil }) { m in
            Button {
              if !composing { selection = ReaderGroup([m.id],excluding:roster.me); query = "" }
              else if pilot.vault?.verified(m) != true { verify = m }
              else if !chosen.insert(m.id).inserted { chosen.remove(m.id) }
            } label: {
              HStack(spacing:12) {
                Avatar(name:m.name)
                Text(roster.display(m)).fontWeight(.medium)
                Spacer()
                if composing && pilot.vault?.verified(m) != true { Text("Verify device…") }
                else { Image(systemName:composing ? chosen.contains(m.id) ? "checkmark.circle.fill" : "circle" : "chevron.right") }
              }.contentShape(Rectangle())
            }.buttonStyle(.plain)
          }
        }
        if roster.members.count == 1 && !composing && selection == nil {
          VStack(spacing:14) {
            StenoWordmark(initial:true).opacity(0.24).accessibilityHidden(true)
            Text("Invite your first collaborator").font(.system(size:23,weight:.medium,design:.serif))
            if roster.owner {
              Button("Copy invite") { pilot.invite() }.buttonStyle(InkAction())
            }
          }.frame(maxWidth:.infinity).padding(.top,64)
        }
        if !composing && query.isEmpty { historyList(roster) }
      }.padding(.trailing,12)
    }
    if composing {
      HStack {
        Text(roster.members.filter { chosen.contains($0.id) }.map(roster.display).formatted(.list(type:.and))).lineLimit(1)
        Spacer()
        Button("Record") { begin(chosen) }.buttonStyle(InkAction()).disabled(chosen.isEmpty || locked)

      }
    }

  }

  @ViewBuilder private func historyList(_ roster:PilotRoster) -> some View {
    let active = Set(roster.rooms.map(\.id))
    let lines = Array(pilot.vault?.store.lines.values ?? [:].values)
    let groups = Dictionary(grouping:lines.filter { line in
      !active.contains(line.room) && (selection == nil || selection == ReaderGroup(line.readers,excluding:roster.me))
    },by:\.room)
    let past = groups.compactMap { $0.value.min { $0.date < $1.date } }.sorted { $0.date > $1.date }
    if !past.isEmpty { Text("Saved on this Mac").font(.headline).padding(.top,10) }
    else if selection != nil && !roster.rooms.contains(where:{ ReaderGroup($0.readers,excluding:roster.me) == selection }) { Text("No past transcripts together yet.").foregroundStyle(.secondary) }
    ForEach(past) { line in
      Button { history = line.room } label: {
        HStack {
          Text(line.text).font(.system(size:17,design:.serif)).lineLimit(1)
          Spacer()
          Text(line.date,style:.date).foregroundStyle(.secondary)
          Image(systemName:"chevron.right")
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
    }
  }

  private var lobby: some View {
    VStack(alignment:.leading,spacing:18) {
      HStack {
        Label(name,systemImage:"person.2").font(.callout.weight(.medium)).foregroundStyle(.secondary)
        Spacer()
        #if STENO_UI_CHECK
        if pilot.transport == nil { accountControls }
        #else
        accountControls
        #endif
      }.buttonStyle(.plain)
      if let roster = pilot.roster {
        if let history {
          Button("Back to shared transcripts",systemImage:"chevron.left"){self.history = nil}.buttonStyle(.plain)
          ScrollView { PilotText(pilot:pilot,roster:roster,room:history) }
        } else {
          directory(roster)
        }
      } else {
        loginForm
      }
      if !pilot.issue.isEmpty { Text(pilot.issue).font(.callout).foregroundStyle(.secondary) }
    }.padding(26).frame(maxWidth:900,maxHeight:.infinity)
      .frame(maxWidth:.infinity).background(ReadingPaper(reading:true).ignoresSafeArea())
  }

  @ViewBuilder private var accountControls:some View {
        if pilot.roster?.owner == true && (pilot.roster?.members.count != 1 || composing) {
          Button { pilot.invite() } label: { Label("Copy invite",systemImage:"link") }
            .help("Copy a single-use workspace link, valid for 15 minutes")
        }
        if pilot.roster?.joined == nil {
          Button(pilot.roster == nil ? "Use locally" : "Disconnect") { pilot.stop();close() }
            .disabled(pilot.entering != nil || pilot.mic.active || pilot.mic.finishing)
        }
  }

  @ViewBuilder private var loginForm:some View {
        Spacer()
        VStack(spacing:20) {
          Image(systemName:"person.2.wave.2").font(.system(size:36)).foregroundStyle(.secondary)
          Text(name).font(.system(size:36,weight:.medium,design:.serif)).lineLimit(1)
            .onAppear {
              if let link = pilot.reviewInvite, link.api == config.api, ownerCode == nil {
                invite = link.link
                joining = true
                pilot.reviewInvite = nil
              } else {
                joining = ownerCode == nil && (!invite.isEmpty || !PilotVault.exists(config.api))
              }
            }
          if ownerCode != nil {
            Label("Owner invitation ready",systemImage:"checkmark.shield").foregroundStyle(.secondary)
          } else if joining {
            SecureField("Paste your invite link",text:$invite)
              .textFieldStyle(.plain).padding(12).frame(width:300)
              .background(.primary.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
            Text("Ask the owner for a link. It expires in 15 minutes.").foregroundStyle(.secondary)
          }
          if joining && !invite.isEmpty && inviteCode == nil {
            Text("Check the link and workspace name.").foregroundStyle(.secondary)
          }
          Button(pilot.connecting ? "Connecting…" : joining ? "Join with Google" : "Sign in with Google") {
            pilot.connect(config,invite:ownerCode ?? (joining ? (inviteCode ?? "") : ""))
          }.disabled(pilot.connecting || (joining && inviteCode == nil))
            .buttonStyle(InkAction()).controlSize(.large)
          if ownerCode == nil && !pilot.connecting {
            Button(joining ? "Already a member? Sign in" : "First time? Join with an invite") {
              joining.toggle(); invite = ""; pilot.issue = ""
            }.buttonStyle(.plain).fontWeight(.medium)
          }
          Text(config.endpoint.host ?? "").font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity)
        Spacer()
  }
}

private extension Pilot {
  func speech(in room:String, roster:PilotRoster) -> [Message] {
    let rows = Array(vault?.store.lines.values ?? [:].values).filter { $0.room == room }
      .sorted { ($0.date,$0.id) < ($1.date,$1.id) }
    guard let origin = rows.first?.date else { return [] }
    return rows.compactMap { line in
      guard let id = UInt64(line.id.prefix(16),radix:16) else { return nil }
      let name = roster.displayName(line.sender) ?? "Former member"
      let entry = Entry(id:id, ms:UInt64(max(0,line.date.timeIntervalSince(origin)*1000)),
                        unixMS:UInt64(max(0,line.date.timeIntervalSince1970*1000)),
                        pending:false,text:line.text,speech:true)
      return Message(entry:entry,author:name,displayName:name,sourceID:line.sender)
    }
  }
}

private struct PilotText: View {
  @ObservedObject var pilot: Pilot
  let roster: PilotRoster
  let room: String
  var body: some View {
    let rows = pilot.speech(in:room, roster:roster)
    if !rows.isEmpty {
      TranscriptPage(blocks:Moment.group(rows),wide:false,highlight:nil,allowEdits:false,
                     edit:{ _ in },redact:{ _ in })
        .environment(\.liveNames,rows.reduce(into:[String]()){ names,line in
          if !names.contains(line.author) { names.append(line.author) }
        })
        .environment(\.readingSize,17)
        .padding(.trailing,14)
    }
  }
}

private struct PilotLive: View {
  @ObservedObject var pilot: Pilot
  @ObservedObject var mic: Microphone
  let roster: PilotRoster
  let room: PilotRoom
  let zoom: CGFloat
  let verify: (PilotMember) -> Void
  @ViewState private var expanded = false
  @ViewState private var ready = false
  @ViewState private var readFrom: UInt64?
  @ViewState private var readersOpen = false
  var body: some View {
    let names = room.joined.compactMap(roster.displayName)
    let palette = ([roster.me] + room.readers.filter { $0 != roster.me }).compactMap(roster.displayName)
    let readers = room.readers.filter { $0 != roster.me }.compactMap { roster.member($0) }
    let unverified = readers.first { pilot.vault?.verified($0) != true }
    let ok = readers.count == room.readers.count - 1 && unverified == nil
    let speech = pilot.speech(in:room.id,roster:roster)
    let problem = !mic.problem.isEmpty ? mic.problem : !ok ? "Mic off · Verify readers to share" :
      !pilot.issue.isEmpty ? pilot.issue : !pilot.awaiting.isEmpty ? "Sending…" :
      mic.active ? "Sharing my speech" : "Viewing · Mic off"
    LiveStage(title:readers.map(roster.display).formatted(.list(type:.and)),status:problem,people:names,rows:speech,palette:palette,
      speaking:mic.status == Activity.speech.rawValue ? roster.displayName(roster.me) : nil,
      zoom:zoom,expanded:expanded,toggle:{ readFrom = nil; expanded.toggle() },
      reveal:{ item in readFrom = item.id; expanded = true }) {
      EmptyView()
    } trailing: {
      StageButton(label:"Readers",icon:"person.2",iconOnly:true) { readersOpen.toggle() }
        .popover(isPresented:$readersOpen) {
          VStack(alignment:.leading,spacing:10) {
            Text("Can read this transcript").font(.headline)
            ForEach(readers) { member in Text(roster.display(member)) }
          }.padding()
        }
      StageButton(label:"Copy transcript",icon:"doc.on.doc",iconOnly:true) { TranscriptCopy.copy(speech) }.disabled(speech.isEmpty)
    } controls: {
      if !mic.active, let unverified {
        StageButton(label:"Verify reader…",icon:"checkmark.shield") { verify(unverified) }
      } else {
        StageButton(label:mic.active ? "Mute" : "Record",icon:mic.active ? "mic.slash.fill" : "mic.fill",primary:!mic.active,selected:mic.active) {
          if mic.active { mic.stop() } else { ready = true }
        }.disabled((!ok && !mic.active) || mic.finishing)
      }
      StageButton(label:"Leave",icon:"rectangle.portrait.and.arrow.right",destructive:true) {
        mic.stop { pilot.send(["action":"leave","room":room.id]) }
      }.disabled(mic.finishing)
    } reading: {
      let blocks = Moment.group(speech)
      ScrollViewReader { reader in
        ScrollView {
          TranscriptPage(blocks:blocks,wide:false,highlight:readFrom,allowEdits:false,
                         edit:{ _ in },redact:{ _ in })
            .environment(\.readingSize,18+zoom*1.5)
            .padding(.trailing,14)
        }.onAppear {
          if let id = readFrom ?? speech.last?.id {
            let anchor = Moment.anchor(for:id,in:blocks)
            DispatchQueue.main.async { reader.scrollTo(anchor,anchor:.center) }
          }
        }
      }
    }
    .onAppear {
      if pilot.takeMicRequest(for:room) {
        if ok { ready = true }
        else if let unverified { verify(unverified) }
      }
    }
    .confirmationDialog("Share your speech with " + readers.map(roster.display).formatted(.list(type:.and)) + "?",isPresented:$ready,titleVisibility:.visible) {
      Button("Turn on microphone") { pilot.contribute(room) }
      Button("Keep viewing",role:.cancel) {}
    } message: { Text("Readers can receive the text even while offline.") }
  }
}
