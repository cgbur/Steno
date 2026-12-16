import SwiftUI

struct PilotView: View {
  let config: PilotConfig
  @StateObject private var pilot = Pilot()
  @Environment(\.dismiss) private var dismiss
  @ViewState private var invite = ""
  @ViewState private var chosen = Set<String>()
  @ViewState private var verify: PilotMember?
  @ViewState private var query = ""
  @ViewState private var history: String?
  @FocusState private var finding: Bool
  var body: some View {
    Group {
      if let roster = pilot.roster, let room = roster.joined {
        PilotLive(pilot:pilot,mic:pilot.mic,roster:roster,room:room)
          .frame(width:720,height:510)
      } else { lobby }
    }.interactiveDismissDisabled(pilot.roster != nil)
      .onDisappear { pilot.stop() }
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
          ScrollView {
            VStack(alignment:.leading,spacing:16) {
              ForEach(roster.rooms) { room in
                let names = room.joined.compactMap { roster.member($0)?.name }
                OpenThread(title: "Shared transcript", names:names, joined:false) {
                  pilot.send(["action":"join","room":room.id])
                }
              }
              TextField("Find people",text:$query).textFieldStyle(.roundedBorder).focused($finding)
              ForEach(roster.members.filter { m in m.id != roster.me && (query.isEmpty || PeopleIndex.score(query,names:[m.name]) != nil) }) { m in
                HStack(spacing:12) {
                  Avatar(name:m.name)
                  Text(m.name).fontWeight(.medium)
                  Spacer()
                  if pilot.vault?.verified(m) == true {
                    Button(chosen.contains(m.id) ? "Selected" : "Select") {
                      if !chosen.insert(m.id).inserted { chosen.remove(m.id) }
                    }
                  } else { Button("Verify device…") { verify = m } }
                }
              }
              if roster.members.count == 1 {
                Text("Invite someone to share your first transcript.").foregroundStyle(.secondary)
              }
              let active = Set(roster.rooms.map(\.id))
              let lines = Array(pilot.vault?.store.lines.values ?? [:].values)
              let groups = Dictionary(grouping:lines.filter { !active.contains($0.room) },by:\.room)
              let past = groups.compactMap { $0.value.min { $0.date < $1.date } }.sorted { $0.date > $1.date }
              if !past.isEmpty { Text("Saved on this Mac").font(.headline).padding(.top,10) }
              ForEach(past) { line in
                Button { history = line.room } label: {
                  HStack {
                    Text(line.text).lineLimit(1)
                    Spacer()
                    Text(line.date,style:.date).foregroundStyle(.secondary)
                    Image(systemName:"chevron.right")
                  }.contentShape(Rectangle())
                }.buttonStyle(.plain)
              }
            }.padding(.trailing,12)
          }
          HStack {
            Text(roster.members.filter { chosen.contains($0.id) }.map(\.name).formatted(.list(type:.and))).lineLimit(1)
            Spacer()
            Button("Start transcript") {
              pilot.send(["action":"start","room":freshCode(),"readers":Array(chosen.union([roster.me]))])
              chosen.removeAll()
            }.buttonStyle(.borderedProminent).disabled(chosen.isEmpty)
          }
          Button("Find people") { finding = true }.keyboardShortcut("k").frame(height:0).hidden()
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
          }.disabled(pilot.connecting).buttonStyle(.borderedProminent).controlSize(.large)
          Text(config.endpoint.host ?? "").font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity)
        Spacer()
      }
      if !pilot.issue.isEmpty { Text(pilot.issue).font(.callout).foregroundStyle(.secondary) }
    }.padding(26).frame(width:660,height:510)
      .alert("Verify \(verify?.name ?? "device")",isPresented:Binding(get:{verify != nil},set:{if !$0 {verify = nil}}),
             presenting:verify) { m in
        Button("Codes match") { pilot.verify(m) }
        Button("Cancel",role:.cancel) {}
      } message: { m in
        Text("Compare this code with the other person on a separate call before trusting this Mac.\n\n\(pilot.vault?.code(m) ?? "")")
      }
  }
}

private struct PilotText: View {
  @ObservedObject var pilot: Pilot
  let roster: PilotRoster
  let room: String
  var body: some View {
    let rows = Array(pilot.vault?.store.lines.values ?? [:].values).filter { $0.room == room }.sorted { $0.date < $1.date }
    let copy = rows.map { line in
      let speaker = roster.member(line.sender)?.name ?? "Former member"
      return "\(speaker)    \(line.date.formatted(date:.omitted,time:.standard))\n\(line.text)"
    }.joined(separator:"\n\n")
    Text(copy.isEmpty ? "No saved phrases yet" : copy).lineSpacing(4).textSelection(.enabled)
      .frame(maxWidth:.infinity,alignment:.leading)
  }
}

private struct PilotLive: View {
  @ObservedObject var pilot: Pilot
  @ObservedObject var mic: Microphone
  let roster: PilotRoster
  let room: PilotRoom
  @ViewState private var expanded = false
  @ViewState private var ready = false
  @ViewState private var readFrom: UInt64?
  @ViewState private var readersOpen = false
  var body: some View {
    let names = room.joined.compactMap { roster.member($0)?.name }
    let readers = room.readers.filter { $0 != roster.me }.compactMap { roster.member($0) }
    let ok = readers.count == room.readers.count - 1 && readers.allSatisfy { pilot.vault?.verified($0) == true }
    let rows = Array(pilot.vault?.store.lines.values ?? [:].values).filter { $0.room == room.id }.sorted { $0.date < $1.date }
    let origin = rows.first?.date ?? Date()
    let speech = rows.compactMap { line -> Message? in
      guard let author = roster.member(line.sender)?.name, let id = UInt64(line.id.prefix(16),radix:16) else { return nil }
      return Message(entry:Entry(id:id, ms:UInt64(max(0,line.date.timeIntervalSince(origin)*1000)), unixMS:UInt64(max(0,line.date.timeIntervalSince1970*1000)), pending:false, text:line.text,speech:true),author:author,displayName:author)
    }
    let problem = !mic.problem.isEmpty ? mic.problem : !ok ? "Verify readers before sharing" :
      !pilot.issue.isEmpty ? pilot.issue : !pilot.awaiting.isEmpty ? "Sending…" :
      mic.active ? "Sharing my speech" : "Microphone off"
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
      StageButton(label:mic.active ? "Mute" : "Share my speech",icon:mic.active ? "mic.fill" : "mic.slash") {
        if mic.active { mic.stop() } else { ready = true }
      }.disabled(!ok || mic.finishing)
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
    .confirmationDialog("Share your speech with " + readers.map(\.name).formatted(.list(type:.and)) + "?",isPresented:$ready,titleVisibility:.visible) {
      Button("Turn on microphone") { pilot.contribute(room) }
    } message: { Text("Readers can receive the text even while offline.") }
  }
}
