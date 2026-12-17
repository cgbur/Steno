import SwiftUI

struct PilotView: View {
  let config: PilotConfig
  @StateObject private var pilot = Pilot()
  @Environment(\.dismiss) private var dismiss
  @ViewState private var invite = ""
  @ViewState private var chosen = Set<String>()
  @ViewState private var verify: PilotMember?
  @ViewState private var query = ""
  @ViewState private var contact: String?
  @ViewState private var composing = false
  @ViewState private var history: String?
  @FocusState private var finding: Bool
  var body: some View {
    Group {
      if let roster = pilot.roster, let room = roster.joined {
        PilotLive(pilot:pilot,mic:pilot.mic,roster:roster,room:room,verify:{ verify = $0 })
          .id(room.id).frame(width:720,height:510)
      } else { lobby }
    }.interactiveDismissDisabled(pilot.roster != nil)
      .onDisappear { pilot.stop() }
      .alert("Verify \(verify?.name ?? "device")",isPresented:Binding(get:{verify != nil},set:{if !$0 {verify = nil}}),
             presenting:verify) { m in
        Button("Codes match") { pilot.verify(m) }
        Button("Cancel",role:.cancel) {}
      } message: { m in
        Text("Compare this code with the other person on a separate call before trusting this Mac.\n\n\(pilot.vault?.code(m) ?? "")")
      }
  }

  private func begin(_ ids:Set<String>) {
    pilot.begin(with:ids)
    chosen.removeAll()
    composing = false
    query = ""
  }

  @ViewBuilder private func directory(_ roster:PilotRoster) -> some View {
    let person = contact.flatMap { roster.member($0) }
    HStack {
      if composing || person != nil {
        StageButton(label:"All",icon:"chevron.left") {
          contact = nil; composing = false; chosen.removeAll(); query = ""
        }
      }
      if let person, !composing { Avatar(name:person.name) }
      Text(composing ? "New transcript" : person?.name ?? "Shared transcripts")
        .font(.system(size:22,weight:.medium,design:.serif)).lineLimit(1)
      Spacer()
      if !composing {
        if let person {
          if pilot.vault?.verified(person) == true {
            Button("Start transcript") { begin([person.id]) }.buttonStyle(InkAction())
          } else { Button("Verify device…") { verify = person }.buttonStyle(InkAction()) }
        }
        StageButton(label:"New transcript",icon:"square.and.pencil",iconOnly:true,selected:true) {
          chosen.removeAll()
          if let person, pilot.vault?.verified(person) == true { chosen.insert(person.id) }
          composing = true; query = ""; finding = true
        }
      }
    }.disabled(pilot.entering != nil)
    ScrollView {
      VStack(alignment:.leading,spacing:14) {
        if !composing {
          ForEach(roster.rooms.filter { person == nil || $0.readers.contains(person!.id) }) { room in
            let names = room.joined.compactMap { roster.member($0)?.name }
            OpenThread(title:"Shared transcript",names:names,joined:false,disabled:pilot.entering != nil,
                       withMic:{ pilot.enter(room,withMic:true) }) { pilot.enter(room,withMic:false) }
          }
        }
        if composing || person == nil {
          TextField("Find people",text:$query).textFieldStyle(.roundedBorder).focused($finding)
          ForEach(roster.members.filter { m in m.id != roster.me && (query.isEmpty || PeopleIndex.score(query,names:[m.name]) != nil) }) { m in
            Button {
              if !composing { contact = m.id; query = "" }
              else if pilot.vault?.verified(m) != true { verify = m }
              else if !chosen.insert(m.id).inserted { chosen.remove(m.id) }
            } label: {
              HStack(spacing:12) {
                Avatar(name:m.name)
                Text(m.name).fontWeight(.medium)
                Spacer()
                if composing && pilot.vault?.verified(m) != true { Text("Verify device…") }
                else { Image(systemName:composing ? chosen.contains(m.id) ? "checkmark.circle.fill" : "circle" : "chevron.right") }
              }.contentShape(Rectangle())
            }.buttonStyle(.plain)
          }
          if roster.members.count == 1 { Text("Invite someone to share your first transcript.").foregroundStyle(.secondary) }
        }
        if !composing { historyList(roster,person:person) }
      }.padding(.trailing,12)
    }
    if composing {
      HStack {
        Text(roster.members.filter { chosen.contains($0.id) }.map(\.name).formatted(.list(type:.and))).lineLimit(1)
        Spacer()
        Button("Start transcript") { begin(chosen) }.buttonStyle(InkAction()).disabled(chosen.isEmpty || pilot.entering != nil)
      }
    }
    Button("Find people") { contact = nil; finding = true }.keyboardShortcut("k").frame(height:0).hidden()
  }

  @ViewBuilder private func historyList(_ roster:PilotRoster,person:PilotMember?) -> some View {
    let active = Set(roster.rooms.map(\.id))
    let lines = Array(pilot.vault?.store.lines.values ?? [:].values)
    let groups = Dictionary(grouping:lines.filter { line in
      !active.contains(line.room) && (person.map { line.readers.contains($0.id) } ?? true)
    },by:\.room)
    let past = groups.compactMap { $0.value.min { $0.date < $1.date } }.sorted { $0.date > $1.date }
    if !past.isEmpty { Text("Saved on this Mac").font(.headline).padding(.top,10) }
    else if person != nil { Text("No past transcripts together yet.").foregroundStyle(.secondary) }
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
        Label("Workspace",systemImage:"person.2").font(.title2.weight(.semibold))
        Spacer()
        if pilot.roster?.owner == true { Button("Copy invite") { pilot.invite() } }
        Button(pilot.roster == nil ? "Cancel" : "Disconnect") { pilot.stop();dismiss() }
          .disabled(pilot.mic.active || pilot.mic.finishing)
      }
      if let roster = pilot.roster {
        if let history {
          Button("Back to workspace",systemImage:"chevron.left"){self.history = nil}.buttonStyle(.plain)
          ScrollView { PilotText(pilot:pilot,roster:roster,room:history) }
        } else {
          directory(roster)
        }
      } else {
        Spacer()
        VStack(spacing:20) {
          Image(systemName:"person.2.wave.2").font(.system(size:36)).foregroundStyle(.indigo)
          Text("Transcribe together").font(.largeTitle.weight(.semibold))
          Text("Everyone you select can read the transcript, even if they’re offline.").foregroundStyle(.secondary)
          SecureField("Invitation code for first sign-in",text:$invite).textFieldStyle(.roundedBorder).frame(width:300)
          Button(pilot.connecting ? "Connecting…" : "Sign in with Google") {
            pilot.connect(config,invite:invite.trimmingCharacters(in:.whitespacesAndNewlines));invite = ""
          }.disabled(pilot.connecting).buttonStyle(InkAction()).controlSize(.large)
          Text(config.endpoint.host ?? "").font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity)
        Spacer()
      }
      if !pilot.issue.isEmpty { Text(pilot.issue).font(.callout).foregroundStyle(.secondary) }
    }.padding(26).frame(width:660,height:510)
  }
}

private extension Pilot {
  func speech(in room:String, roster:PilotRoster) -> [Message] {
    let rows = Array(vault?.store.lines.values ?? [:].values).filter { $0.room == room }
      .sorted { ($0.date,$0.id) < ($1.date,$1.id) }
    guard let origin = rows.first?.date else { return [] }
    return rows.compactMap { line in
      guard let id = UInt64(line.id.prefix(16),radix:16) else { return nil }
      let name = roster.member(line.sender)?.name ?? "Former member"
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
    if rows.isEmpty { Text("No saved phrases yet") }
    else {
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
  let verify: (PilotMember) -> Void
  @ViewState private var expanded = false
  @ViewState private var ready = false
  @ViewState private var readFrom: UInt64?
  @ViewState private var readersOpen = false
  var body: some View {
    let names = room.joined.compactMap { roster.member($0)?.name }
    let readers = room.readers.filter { $0 != roster.me }.compactMap { roster.member($0) }
    let unverified = readers.first { pilot.vault?.verified($0) != true }
    let ok = readers.count == room.readers.count - 1 && unverified == nil
    let speech = pilot.speech(in:room.id,roster:roster)
    let problem = !mic.problem.isEmpty ? mic.problem : !ok ? "Mic off · Verify readers to share" :
      !pilot.issue.isEmpty ? pilot.issue : !pilot.awaiting.isEmpty ? "Sending…" :
      mic.active ? "Sharing my speech" : "Viewing · Mic off"
    LiveStage(title:"Shared transcript",status:problem,people:names,rows:speech,
      speaking:mic.status == Activity.speech.rawValue ? roster.member(roster.me)?.name : nil,
      expanded:expanded,toggle:{ readFrom = nil; expanded.toggle() },
      reveal:{ item in readFrom = item.id; expanded = true }) {
      StageButton(label:"Readers",icon:"person.2") { readersOpen.toggle() }
        .popover(isPresented:$readersOpen) {
          VStack(alignment:.leading,spacing:10) {
            Text("Can read this transcript").font(.headline)
            ForEach(readers) { member in Text(member.name) }
          }.padding()
        }
    } trailing: {
      if mic.active { Image(systemName:"mic.fill").foregroundStyle(.mint) }
    } controls: {
      if !mic.active, let unverified {
        StageButton(label:"Verify reader…",icon:"checkmark.shield") { verify(unverified) }
      } else {
        StageButton(label:mic.active ? "Mute" : "Turn on mic",icon:mic.active ? "mic.fill" : "mic.slash",selected:mic.active) {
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
            .environment(\.readingSize,18)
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
    .confirmationDialog("Share your speech with " + readers.map(\.name).formatted(.list(type:.and)) + "?",isPresented:$ready,titleVisibility:.visible) {
      Button("Turn on microphone") { pilot.contribute(room) }
      Button("Keep viewing",role:.cancel) {}
    } message: { Text("Readers can receive the text even while offline.") }
  }
}
