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

// Kept only for the two-window legacy transport rehearsal.
#if STENO_UI_CHECK
struct PilotView: View {
  let config: PilotConfig
  @ObservedObject var pilot: Pilot
  let zoom: CGFloat
  @Binding var compose: Bool
  let name: String
  var backRequest = 0
  var canRecord = true
  var openDocument: Binding<String?>? = nil
  var searchTarget: SharedSearchTarget? = nil
  var create: ((Set<String>) -> Void)? = nil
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
  @ViewState private var localHistory: String?
  private var history: String? {
    get { (openDocument ?? $localHistory).wrappedValue }
    nonmutating set { (openDocument ?? $localHistory).wrappedValue = newValue }
  }
  @FocusState private var finding: Bool
  var body: some View {
    Group {
      if let roster = pilot.roster, let room = roster.joined, !browsing {
        PilotLive(pilot:pilot,mic:pilot.mic,roster:roster,room:room,zoom:zoom,verify:{ verify = $0 },
                  backRequest:backRequest, searchTarget:searchTarget, browse:{ browsing = true })
          .id(room.id)
      } else {
        lobby.onChange(of:backRequest) { goBack() }
      }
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
      .alert("Verify \(verify.flatMap { pilot.roster?.display($0) } ?? "device")",
             isPresented:Binding(get:{verify != nil},set:{if !$0 {verify = nil}}),presenting:verify) { m in
        if pilot.vault?.verified(m) != true {
          Button("Codes match") {
            pilot.verify(m)
            if composing && pilot.vault?.verified(m) == true {
              chosen.insert(m.id)
              query = ""
              finding = true
            }
          }
          Button("Cancel",role:.cancel) {}
        } else {
          Button("Done",role:.cancel) {}
        }
      } message: { m in
        Text("Compare this code together on a separate call. Both people should confirm the same code.\n\n\(pilot.vault?.code(m) ?? "")")
      }
  }

  private func goBack() {
    guard verify == nil, !pilot.connecting, pilot.entering == nil else { return }
    if history != nil { history = nil; return }
    if composing {
      composing = false; chosen.removeAll(); query = ""; finding = false
    } else if selection != nil {
      selection = nil
    } else if !query.isEmpty {
      query = ""
    }
  }

  private func verificationButton(_ member:PilotMember) -> some View {
    let trusted = pilot.vault?.verified(member) == true
    return Button { verify = member } label: {
      Label(trusted ? "Show code" : "Verify",systemImage:trusted ? "checkmark.shield" : "shield")
        .font(.callout.weight(.medium)).foregroundStyle(trusted ? Color.secondary : StageInk.accent)
    }.buttonStyle(.plain).help("Compare device codes with " + member.name)
  }

  private func begin(_ ids:Set<String>) {
    if let create { create(ids) } else { pilot.begin(with:ids,withMic:true) }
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
        StageButton(label:"Back",icon:"chevron.left",iconOnly:true,perform:goBack)
      }
      Text(composing ? "New transcript" : names.isEmpty ? "Shared transcripts" : names.formatted(.list(type:.and)))
        .font(.system(size:25,weight:.medium,design:.serif)).lineLimit(1)
        .help(names.joined(separator:", "))
      Spacer()
      if canRecord && (create == nil || roster.documents == 1) && !composing && !ids.isEmpty && rooms.isEmpty && !locked,
         ids.allSatisfy({roster.member($0).map { pilot.vault?.verified($0) == true } == true}) {
        Button { begin(Set(ids)) } label: { Label("New Steno",systemImage:"plus") }.buttonStyle(InkAction())
      }
    }
    ScrollView {
      VStack(alignment:.leading,spacing:14) {
        if !composing {
          ForEach(rooms) { room in
            let names = room.joined.compactMap(roster.displayName)
            let mine = roster.joined?.id == room.id
            let group = ReaderGroup(room.readers,excluding:roster.me)
            if let recorder = room.recorder {
              let title = pilot.contentHeld(room.id) ? "" :
                pilot.vault?.store.lines.values.first(where:{ $0.room == room.id })?.title ?? ""
              Button { history = room.id } label: {
                HStack(spacing:14) {
                  Image(systemName:"waveform").foregroundStyle(StageInk.accent).frame(width:32)
                  VStack(alignment:.leading,spacing:4) {
                    Text(title.isEmpty ? "Live Steno" : title).font(.system(size:20,weight:.medium,design:.serif)).lineLimit(1)
                    Text("Recording · " + (roster.displayName(recorder) ?? "Workspace member")).font(.callout).foregroundStyle(.secondary)
                  }
                  Spacer()
                  Text("View").fontWeight(.medium)
                  Image(systemName:"chevron.right").font(.caption)
                }.padding(16).background(StageInk.accent.opacity(0.07),in:RoundedRectangle(cornerRadius:15))
                  .contentShape(Rectangle())
              }.buttonStyle(.plain)
            } else {
              OpenThread(title:selection == nil ? group.names(roster).formatted(.list(type:.and)) : "Live transcript",names:names,joined:mine,
                         disabled:locked && !mine, withMic:create == nil ? { pilot.enter(room,withMic:true) } : nil) {
                if mine { browsing = false } else if create != nil { history = room.id } else { pilot.enter(room,withMic:false) }
              }
            }
          }
        }
        if !composing {
          let contacts = roster.members.filter { member in
            if let selection { return selection.id.contains(member.id) }
            return (!rooms.isEmpty && pilot.pendingSenders.contains(member.id)) ||
              rooms.contains(where:{ room in room.readers.contains(member.id) })
          }
          ForEach(contacts.filter { $0.id != roster.me && (selection != nil || pilot.vault?.verified($0) != true) }) { m in
            HStack(spacing:12) {
              Avatar(name:m.name,size:28)
              Text(roster.display(m)).lineLimit(1)
              Spacer()
              verificationButton(m)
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
          let people = ReaderGroup.people(Array(pilot.vault?.store.lines.values ?? [:].values),roster:roster)
            .filter { query.isEmpty || PeopleIndex.score(query,names:$0.searchNames) != nil }
          ForEach(people) { m in
            HStack(spacing:12) {
              Button {
                if !composing { selection = ReaderGroup([m.id],excluding:roster.me); query = "" }
                else if pilot.vault?.verified(m) != true { verify = m }
                else if !chosen.insert(m.id).inserted { chosen.remove(m.id) }
                else { query = ""; finding = true }
              } label: {
                HStack(spacing:12) {
                  Avatar(name:m.name)
                  Text(roster.display(m)).fontWeight(.medium).lineLimit(1)
                  Spacer()
                  if composing {
                    Image(systemName:chosen.contains(m.id) ? "checkmark.circle.fill" : "circle")
                      .foregroundStyle(chosen.contains(m.id) ? StageInk.accent : Color.secondary)
                  }
                }.contentShape(Rectangle())
              }.buttonStyle(.plain)
              if !composing { verificationButton(m) }
            }.padding(.vertical,4)
          }
          if people.isEmpty && composing && roster.members.count > 1 {
            Text("No matching people").foregroundStyle(.secondary)
          }
        }
        if roster.members.count == 1 && selection == nil {
          VStack(spacing:14) {
            StenoWordmark(initial:true).accessibilityHidden(true)
            Text("Invite your first collaborator").font(.system(size:23,weight:.medium,design:.serif))
            inviteButton.buttonStyle(InkAction())
          }.frame(maxWidth:.infinity).padding(.top,52)
        }
        if !composing && query.isEmpty { historyList(roster) }
      }.padding(.trailing,12)
    }
    if composing && roster.members.count > 1 {
      HStack {
        Text(roster.members.filter { chosen.contains($0.id) }.map(roster.display).formatted(.list(type:.and))).lineLimit(1)
        Spacer()
        Button(create == nil ? "Record" : "New Steno") { begin(chosen) }.buttonStyle(InkAction()).disabled(!canRecord || chosen.isEmpty || locked)

      }
    }

  }

  @ViewBuilder private func historyList(_ roster:PilotRoster) -> some View {
    let active = Set(roster.rooms.map(\.id))
    let lines = pilot.searchableLines()
    let groups = Dictionary(grouping:lines.filter { line in
      !active.contains(line.room) && (selection == nil || selection == ReaderGroup(line.readers,excluding:roster.me))
    },by:\.room)
    let past = groups.compactMap { $0.value.min { $0.date < $1.date } }.sorted { $0.date > $1.date }
    if !past.isEmpty { Text("Saved on this Mac").font(.headline).padding(.top,10) }
    else if selection != nil && !roster.rooms.contains(where:{ ReaderGroup($0.readers,excluding:roster.me) == selection }) { Text("No past transcripts together yet.").foregroundStyle(.secondary) }
    ForEach(past) { line in
      Button { history = line.room } label: {
        HStack {
          Text(line.title?.isEmpty == false ? (line.title ?? "") : line.text).font(.system(size:17,design:.serif)).lineLimit(1)
          Spacer()
          Text(line.date,style:.date).foregroundStyle(.secondary)
          Image(systemName:"chevron.right").foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,minHeight:48).padding(.horizontal,10)
          .contentShape(Rectangle())
      }.buttonStyle(TranscriptRowStyle())
    }
  }

  private var lobby: some View {
    VStack(alignment:.leading,spacing:18) {
      if pilot.roster != nil || pilot.connecting {
        HStack {
          Spacer()
          #if STENO_UI_CHECK
          if pilot.transport == nil { accountControls }
          #else
          accountControls
          #endif
        }.buttonStyle(.plain)
      }
      if let roster = pilot.roster {
        if create != nil && roster.documents != 1 { Text("This workspace needs an update before sharing new Stenos.").foregroundStyle(.secondary) }
        if let history {
          SharedDocumentPage(pilot:pilot,history:history,searchTarget:searchTarget,goBack:goBack).id(history)
        } else if pilot.restoringReader {
          ProgressView("Restoring shared transcripts…").controlSize(.small)
            .frame(maxWidth:.infinity,maxHeight:.infinity)
        } else {
          directory(roster)
        }
      } else {
        loginForm
      }
      if !pilot.issue.isEmpty {
        Text(pilot.issue).font(.callout).foregroundStyle(.secondary)
      } else if let pending = pilot.roster?.members.first(where:{ pilot.pendingSenders.contains($0.id) }) {
        Button { verify = pending } label: {
          Label("Verify " + pending.name + " to receive pending speech",systemImage:"shield")
        }.buttonStyle(.plain).foregroundStyle(StageInk.accent)
      }
    }.padding(26).frame(maxWidth:900,maxHeight:.infinity)
      .frame(maxWidth:.infinity).background(ReadingPaper(reading:true).ignoresSafeArea())
  }

  private var inviteButton:some View {
    Button { pilot.invite() } label: {
      Label(pilot.inviting ? "Creating invite…" : pilot.inviteCopied ? "Copied · 24 hours" : "Copy invite",
            systemImage:pilot.inviteCopied ? "checkmark" : "link")
    }.disabled(pilot.inviting || pilot.inviteCopied)
      .help("Copy a single-use invite. It expires in 24 hours and replaces your previous invite.")
  }

  @ViewBuilder private var accountControls:some View {
    if let roster = pilot.roster, roster.members.count > 1 || history != nil {
      inviteButton
    }
    if pilot.roster?.joined == nil {
      Button(pilot.connecting ? "Cancel sign-in" : "Disconnect") {
        let cancel = pilot.connecting
        pilot.stop()
        if !cancel { close() }
      }.disabled(pilot.entering != nil || pilot.mic.active || pilot.mic.finishing)
    }
  }

  private var loginForm:some View { Text("Local rehearsal") }
}
#endif

// Do not flash a status label for every successful live push.
struct SharingStatus: View {
  @ObservedObject var pilot:Pilot
  @ViewState private var visible = false
  var body:some View {
    let label = pilot.deliveryStatus
    HStack(spacing:6) {
      if visible, let label {
        ProgressView().controlSize(.mini)
        Text(label).monospacedDigit()
      }
    }.foregroundStyle(.secondary).font(.callout).lineLimit(1)
      .task(id:label != nil) {
        visible = false
        guard label != nil else { return }
        try? await Task.sleep(for:.milliseconds(550))
        if !Task.isCancelled { visible = true }
      }
  }
}

struct VerifyDevice: ViewModifier {
  @ObservedObject var pilot:Pilot
  @Binding var verify:PilotMember?
  var confirmed:((PilotMember)->Void)? = nil
  func body(content:Content) -> some View {
    content
      .alert(verify.flatMap(pilot.verificationBlock) == nil
             ? "Verify \(verify.flatMap { pilot.roster?.display($0) } ?? "device")" : "Sharing unavailable",
             isPresented:Binding(get:{verify != nil},set:{if !$0 {verify = nil}}),presenting:verify) { member in
        if pilot.verificationBlock(member) == nil && pilot.vault?.verified(member) != true {
          Button(confirmed == nil ? "Codes match" : "Codes match · Add") {
            if pilot.verify(member) { confirmed?(member) }
          }
          Button("Cancel",role:.cancel) {}
        } else { Button("Done",role:.cancel) {} }
      } message: { member in
        if let reason = pilot.verificationBlock(member) { Text(reason) }
        else {
          Text("Compare this code together on a separate call. Both people should confirm the same code.\n\n\(pilot.vault?.code(member) ?? "")")
        }
      }
  }
}

struct WorkspaceNotice: View {
  @ObservedObject var pilot:Pilot
  var open:(()->Void)? = nil
  var body:some View {
    if !pilot.issue.isEmpty {
      HStack(spacing:10) {
        Image(systemName:"info.circle").foregroundStyle(StageInk.accent)
        Text(pilot.issue).font(.callout).fixedSize(horizontal:false,vertical:true)
          .frame(maxWidth:.infinity,alignment:.leading)
        if let open, pilot.roster == nil && !pilot.connecting {
          Button("Workspace",action:open).buttonStyle(.plain)
            .foregroundStyle(StageInk.accent).fontWeight(.medium)
            .help("Open workspace settings")
        }
        StageButton(label:"Dismiss",icon:"xmark",iconOnly:true) { pilot.issue = "" }
      }.foregroundStyle(.secondary).padding(.leading,12).padding(.trailing,3).padding(.vertical,3)
        .background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:12))
    }
  }
}

struct WorkspaceSettings: View {
  let config:PilotConfig
  @ObservedObject var pilot:Pilot
  let name:String
  let returnToCapture:Bool
  let close:()->Void
  @ViewState private var verify:PilotMember?
  @ViewState private var removal:Pilot.Removal?
  @ViewState private var query = ""
  @ViewState private var invite = ""
  @ViewState private var joining = false
  @FocusState private var editingInvite:Bool
  private var ownerCode: String? { pilot.ownerCode(for:config.api) }
  private var inviteCode: String? {
    let value = invite.trimmingCharacters(in:.whitespacesAndNewlines)
    if let parsed = WorkspaceInvite(value), parsed.api == config.api { return parsed.code }
    return value.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil ? value : nil
  }
  private var inviteButton:some View {
    Button { pilot.invite() } label: {
      Label(pilot.inviting ? "Creating invite…" : pilot.inviteCopied ? "Copied · 24 hours" : "Copy invite",
            systemImage:pilot.inviteCopied ? "checkmark" : "link")
    }.buttonStyle(InkAction())
      .disabled(pilot.inviting || pilot.inviteCopied || pilot.removing != nil)
      .help("Copy a single-use invite. It expires in 24 hours and replaces your previous invite.")
  }

  var body:some View {
    VStack(alignment:.leading,spacing:20) {
      HStack {
        let back = returnToCapture ? "Live transcript" : "My transcripts"
        StageButton(label:back,icon:"chevron.left",perform:close).help(back + " (Esc)")
        Spacer()
        if let roster = pilot.roster {
          StageButton(label:"Disconnect",icon:"rectangle.portrait.and.arrow.right") { pilot.stop(); close() }
            .disabled(!pilot.canSwitch || roster.joined != nil || pilot.pendingCount > 0)
        } else if pilot.connecting {
          StageButton(label:pilot.reconnecting ? "Cancel reconnect" : "Cancel sign-in",icon:"xmark") { pilot.stop() }
        }
      }.padding(.horizontal,-12)
      if let roster = pilot.roster {
        directory(roster)
        WorkspaceNotice(pilot:pilot)
      } else if pilot.reconnecting {
        Spacer()
        ProgressView("Reconnecting to " + name + "…").frame(maxWidth:.infinity)
        Spacer()
      } else { loginForm }
    }.padding(28).frame(maxWidth:780,maxHeight:.infinity)
      .frame(maxWidth:.infinity).background(ReadingPaper(reading:true).ignoresSafeArea())
      .modifier(VerifyDevice(pilot:pilot,verify:$verify))
      .alert("Remove \(removal?.name ?? "member") from \(name)?",
             isPresented:Binding(get:{ removal != nil },set:{ if !$0 { removal = nil } }),presenting:removal) { item in
        Button("Remove member",role:.destructive) { pilot.removeMember(item) }
        Button("Cancel",role:.cancel) {}
      } message: { _ in
        Text("This ends sharing for every live Steno that includes them. Recording continues locally. They keep copies they already received and need a new invite to rejoin.")
      }
  }

  @ViewBuilder private func directory(_ roster:PilotRoster) -> some View {
    let peers = roster.members.filter { $0.id != roster.me }.sorted { a,b in
      if pilot.pendingSenders.contains(a.id) != pilot.pendingSenders.contains(b.id) {
        return pilot.pendingSenders.contains(a.id)
      }
      return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }
    let matches = peers.filter { member in
      peers.count <= 5 || query.isEmpty || PeopleIndex.score(query,names:member.searchNames) != nil
    }
    HStack(spacing:12) {
      VStack(alignment:.leading,spacing:6) {
        Text(name).font(.system(size:30,weight:.medium,design:.serif)).lineLimit(1)
        if let me = roster.member(roster.me) {
          Text(roster.display(me) + (roster.owner ? " · Owner" : ""))
            .foregroundStyle(.secondary).lineLimit(1).help("Signed in as " + roster.display(me))
        }
      }
      Spacer()
      inviteButton
    }
    if roster.documents != 1 {
      Text("Update the relay to share transcripts.").foregroundStyle(.secondary)
    }
    if peers.isEmpty {
      Text("Invite someone to share a Steno.").foregroundStyle(.secondary)
      Spacer()
    } else {
      if peers.count > 5 {
        TextField("Find by name or @handle",text:$query).textFieldStyle(.roundedBorder)
      }
      ScrollView {
        LazyVStack(spacing:0) {
          ForEach(matches) { member in
            memberRow(member,roster:roster)
            if member.id != matches.last?.id { Divider().padding(.leading,48) }
          }
          if matches.isEmpty { Text("No matching members").foregroundStyle(.secondary).padding() }
        }.padding(.horizontal,14).padding(.vertical,2)
          .background(.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:16))
          .padding(.trailing,10)
      }
    }
  }

  private func memberRow(_ member:PilotMember,roster:PilotRoster) -> some View {
    let trusted = pilot.vault?.verified(member) == true
    let blocked = pilot.verificationBlock(member)
    return HStack(spacing:12) {
      Avatar(name:member.name,size:36)
      VStack(alignment:.leading,spacing:3) {
        Text(roster.display(member)).fontWeight(.medium).lineLimit(1).help(roster.display(member))
        if blocked != nil {
          Text("Sharing unavailable").font(.caption).foregroundStyle(.secondary)
        } else if pilot.pendingSenders.contains(member.id) {
          Text("Transcript waiting").font(.caption).foregroundStyle(StageInk.accent)
        } else if !trusted {
          Text("Verify before sharing").font(.caption).foregroundStyle(.secondary)
        }
      }
      Spacer(minLength:0)
      if pilot.removing?.id == member.id {
        ProgressView("Removing…").controlSize(.small)
      } else {
        Button { verify = member } label: {
          Label(blocked != nil ? "Device changed" : trusted ? "Show code" : "Compare codes",
                systemImage:blocked != nil ? "lock" : trusted ? "checkmark.shield" : "shield")
            .font(.callout.weight(.medium)).foregroundStyle(trusted ? Color.secondary : StageInk.accent)
            .fixedSize().padding(.vertical,8).padding(.horizontal,6).contentShape(Rectangle())
        }.buttonStyle(TranscriptRowStyle()).help(blocked ?? ("Compare device codes with " + member.name))
        if pilot.canManageMembers {
          StageButton(label:"Remove " + roster.display(member) + " from this workspace…",
                      icon:"person.badge.minus",iconOnly:true) { removal = pilot.reviewRemoval(member) }
            .foregroundStyle(.secondary).disabled(pilot.reviewRemoval(member) == nil)
        }
      }
    }.padding(.vertical,12)
  }

  private func signIn() {
    guard !pilot.connecting, !joining || inviteCode != nil else { return }
    editingInvite = false
    pilot.connect(config,invite:ownerCode ?? (joining ? (inviteCode ?? "") : ""))
  }

  private var loginForm:some View {
    GeometryReader { bounds in
      ScrollView {
        VStack(spacing:bounds.size.height < 470 ? 12 : 18) {
          if bounds.size.height >= 440 { StenoWordmark(initial:true).accessibilityHidden(true) }
          Text(name).font(.system(size:32,weight:.medium,design:.serif)).lineLimit(1)
          if pilot.connecting {
            ProgressView("Continue in your browser").controlSize(.small)
          } else {
            if ownerCode != nil {
              Label("Owner invitation ready",systemImage:"checkmark.shield").foregroundStyle(.secondary)
            } else if joining {
              VStack(spacing:8) {
                HStack(spacing:8) {
                  Image(systemName:"link").foregroundStyle(.secondary)
                  SecureField("Paste your invite link",text:$invite)
                    .textFieldStyle(.plain).focused($editingInvite).onSubmit(signIn)
                  if inviteCode != nil { Image(systemName:"checkmark.circle.fill").foregroundStyle(StageInk.accent) }
                }.padding(12).background(.primary.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
                if !invite.isEmpty && inviteCode == nil {
                  Text("Check that the link is for this workspace.").foregroundStyle(StageInk.accent)
                } else {
                  Text("Invite links work once and expire in 24 hours.").foregroundStyle(.secondary)
                }
              }
            }
            Button(joining ? "Join with Google" : "Sign in with Google",action:signIn)
              .disabled(joining && inviteCode == nil).buttonStyle(InkAction())
            if ownerCode == nil {
              Button(joining ? "Already a member? Sign in" : "First time? Join with an invite") {
                joining.toggle(); invite = ""; pilot.issue = ""; editingInvite = joining
              }.buttonStyle(.plain).fontWeight(.medium)
            }
          }
          WorkspaceNotice(pilot:pilot)
          Text(config.endpoint.host ?? "").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }.frame(maxWidth:355).frame(maxWidth:.infinity,minHeight:bounds.size.height)
      }
    }.onAppear {
      if let link = pilot.reviewInvite, link.api == config.api, ownerCode == nil {
        invite = link.link
        joining = true
        pilot.reviewInvite = nil
      } else {
        joining = ownerCode == nil && (!invite.isEmpty || !PilotVault.exists(config.api))
      }
      editingInvite = joining && invite.isEmpty
    }
  }
}

// Match only in one room. Arrival order and decoder speed cannot establish who
// spoke. Preserve both originals in the encrypted store for review.
struct SharedSpeech {
  let originals: [Message]
  let rows: [Message]

  init(lines: [PilotLine], room: String, roster: PilotRoster) {
    // PilotLine.id is derived from the envelope. Compute it once per
    // phrase instead of hashing and formatting it at every sort comparison.
    let source = lines.compactMap { line -> (line:PilotLine, id:String)? in
      guard line.room == room && line.readers.contains(roster.me) else { return nil }
      return (line,line.id)
    }.sorted { ($0.line.date,$0.id) < ($1.line.date,$1.id) }
    let start = source.first?.line.date ?? .distantPast
    var raw: [Message] = [], result: [Message] = []
    var recent: [(time:Date, words:[Substring], senders:Set<String>)] = []
    for (line,identifier) in source {
      let wall = line.date.timeIntervalSince1970 * 1000
      let offset = line.date.timeIntervalSince(start) * 1000
      guard let id = UInt64(identifier.prefix(16),radix:16), wall >= 0, wall < Double(Int64.max),
            offset >= 0, offset < Double(Int64.max), line.readers.contains(line.sender) else { continue }
      let entry = Entry(id:id,ms:UInt64(offset),unixMS:UInt64(wall),pending:false,text:line.text,speech:true)
      let input = line.sender
      let message = Message(entry:entry,author:"",sourceID:line.revision == nil ? nil : "shared-phrase")
      raw.append(message)
      // Only legacy rooms mix independent microphones.
      if line.revision != nil { result.append(message); continue }
      // Keep internal punctuation (e.g. decimals, minus signs, contractions).
      let words = line.text.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        .trimmingCharacters(in:CharacterSet(charactersIn:".,!?…")).split(whereSeparator:\.isWhitespace)
      recent.removeAll { line.date.timeIntervalSince($0.time) > 2.5 }
      if words.count >= 5, let match = recent.lastIndex(where: { $0.words == words }),
         !recent[match].senders.contains(input) {
        recent[match].senders.insert(input)
      } else {
        if words.count >= 5 {
          if recent.count >= 12 { recent.removeFirst() }
          recent.append((line.date,words,[input]))
        }
        result.append(message)
      }
    }
    originals = raw
    rows = result
  }
}

private struct MicVersions: View {
  let speech: SharedSpeech
  @Binding var original: Bool
  var body: some View {
    if speech.originals.count != speech.rows.count {
      Button(original ? "Group duplicate speech" : "Show duplicate phrases") { original.toggle() }
        .buttonStyle(.plain).foregroundStyle(.secondary).font(.callout).padding(.vertical,10)
        .help("Matching phrases appear once. Both originals are kept.")
    }
  }
}

struct SharedDocumentPage: View {
  @ObservedObject var pilot:Pilot
  let history:String
  let searchTarget:SharedSearchTarget?
  let goBack:()->Void
  @ViewState private var verify:PilotMember?
  @ViewState private var position = ScrollPosition()
  @ViewState private var readingAt:CGFloat?
  @ViewState private var following = true

  var body:some View {
    Group {
      if let roster = pilot.roster, !pilot.restoringReader {
        document(roster)
      } else {
        VStack(alignment:.leading) {
          Button("Back",systemImage:"chevron.left",action:goBack).buttonStyle(.plain)
          HStack(spacing:10) {
            ProgressView().controlSize(.small)
            Text(pilot.reconnecting ? "Reconnecting…" : "Restoring transcript…").foregroundStyle(.secondary)
          }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
      }
    }.onChange(of:history,initial:true) { _, id in pilot.refreshShared(id) }
  }

  private func document(_ roster:PilotRoster) -> some View {
    let active = roster.rooms.first { $0.id == history }
    let live = active != nil
    let held = pilot.contentHeld(history)
    let record = held ? nil : pilot.vault?.store.lines.values.first { $0.room == history }
    let recorder = active?.recorder ?? record?.sender
    let participants = record?.readers ?? active?.readers ?? []
    let waiting = pilot.needsVerification(history)
    return VStack(alignment:.leading,spacing:18) {
      HStack {
        Button("Back",systemImage:"chevron.left",action:goBack).buttonStyle(.plain)
        Spacer()
        SharingStatus(pilot:pilot)
        if live { Label("Live",systemImage:"circle.fill").foregroundStyle(StageInk.accent) }
        if record != nil {
          TranscriptButtons(source:.workspace(pilot,history))
          SharedLinkButton(pilot:pilot,roster:roster,room:history,live:live)
        }
      }
      let owner = recorder == roster.me
      let audience = participants.filter { $0 != roster.me && (owner || $0 != recorder) }
        .map { roster.displayName($0) ?? "Former member" }.formatted(.list(type:.and))
      let from = recorder.flatMap(roster.displayName) ?? "Former member"
      let byline = owner ? "Shared with " + audience :
        "From " + from + (audience.isEmpty ? "" : " · Also shared with " + audience)
      VStack(alignment:.leading,spacing:5) {
        let title = record?.title ?? ""
        Text(title.isEmpty ? (live ? "Live transcript" : "Shared transcript") : title)
          .font(.system(size:27,weight:.medium,design:.serif)).lineLimit(2)
        if recorder != nil && !held {
          Label(byline,systemImage:"person.2").font(.callout)
            .lineLimit(1).foregroundStyle(.secondary).help(byline)
        }
      }
      WorkspaceNotice(pilot:pilot)
      if let waiting, let reason = pilot.verificationBlock(waiting) {
        Label(reason,systemImage:"lock").foregroundStyle(.secondary)
        Spacer()
      } else if let waiting {
        HStack(spacing:14) {
          Avatar(name:waiting.name,size:34)
          VStack(alignment:.leading,spacing:3) {
            Text(roster.display(waiting)).font(.headline).lineLimit(1)
            Text(live ? "Verify their device to read along." : "Verify their device to open this Steno.").font(.callout).foregroundStyle(.secondary)
          }
          Spacer()
          Button("Compare codes") { verify = waiting }.buttonStyle(InkAction())
        }.padding(16).background(.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:14))
        Spacer()
      } else if held {
        if pilot.syncing {
          Label("Checking changes…",systemImage:"lock").foregroundStyle(.secondary)
        } else if pilot.missingContributor(history) {
          Label("A contributor left before you could verify their changes.",systemImage:"lock")
            .foregroundStyle(.secondary)
        } else {
          Text(pilot.needsStorageRetry(history) ? "Changes haven’t been saved on this Mac." :
                 "The latest changes couldn’t be verified.").foregroundStyle(.secondary)
          Button("Try again") { pilot.refreshShared(history) }
        }
        Spacer()
      } else {
        GeometryReader { bounds in
          let match = searchTarget?.room == history ? searchTarget : nil
          ScrollViewReader { reader in
            ScrollView {
              PilotText(pilot:pilot,roster:roster,room:history,highlight:match?.phrase)
                .frame(width:max(1,bounds.size.width - 18),alignment:.leading)
            }
            .frame(width:bounds.size.width,height:bounds.size.height)
            .scrollPosition($position)
            .defaultScrollAnchor(live && following ? .bottom : .top,for:.initialOffset)
            .defaultScrollAnchor(live && following ? .bottom : .top,for:.sizeChanges)
            .onScrollPhaseChange { _,phase,context in
              if phase == .interacting { following = false }
              guard phase == .idle else { return }
              let geo = context.geometry
              following = live && geo.contentSize.height - geo.visibleRect.maxY < 32
              readingAt = following ? nil : max(0,geo.visibleRect.minY)
            }
            .overlay(alignment:.bottomTrailing) {
              if live && !following {
                FollowLive {
                  following = true
                  readingAt = nil
                  position.scrollTo(edge:.bottom)
                }
              }
            }
            .onAppear { if let readingAt { position.scrollTo(y:readingAt) } }
            .onChange(of:match,initial:true) { _, target in
              guard let target else { return }
              following = false
              let blocks = Moment.group(pilot.speech(in:history,roster:roster).rows)
              let id = Moment.anchor(for:target.phrase,in:blocks)
              DispatchQueue.main.async { reader.scrollTo(id,anchor:.center) }
            }
          }
        }.id(history)
      }
    }.modifier(VerifyDevice(pilot:pilot,verify:$verify))
  }
}

private struct PilotText: View {
  @ObservedObject var pilot: Pilot
  let roster: PilotRoster
  let room: String
  let highlight: UInt64?
  @ViewState private var original = false
  @ViewState private var editing: PilotLine?
  @ViewState private var deleting: PilotLine?

  // Identify the exact revision selected, even if another device edits while
  // a sheet is open. Ambiguous shortened UI identifiers never authorize edits.
  private func phrase(_ message: Message) -> PilotLine? {
    let matches = pilot.vault?.store.lines.values.filter {
      $0.revision != nil && $0.room == room && $0.readers.contains(roster.me)
        && UInt64($0.id.prefix(16),radix:16) == message.id
    } ?? []
    guard matches.count == 1, matches.first?.text == message.entry.text else { return nil }
    return matches.first
  }

  var body: some View {
    let speech = pilot.speech(in:room, roster:roster)
    let rows = original ? speech.originals : speech.rows
    let editable = roster.documents == 1 && rows.contains { $0.sourceID == "shared-phrase" }
    VStack(alignment:.leading,spacing:8) {
      if !rows.isEmpty {
        MicVersions(speech:speech,original:$original)
        TranscriptPage(blocks:Moment.group(rows),wide:false,highlight:highlight,solo:true,allowEdits:editable,
                       edit:{ editing = phrase($0) },redact:{ deleting = phrase($0) })
          .environment(\.readingSize,19)
          .padding(.trailing,14)
      } else {
        Text(pilot.syncing ? "Loading transcript…" :
          roster.rooms.contains(where:{ $0.id == room }) ? "Waiting for speech…" : "No remaining speech")
          .foregroundStyle(.secondary).padding(.vertical,28)
      }
    }
    .sheet(item:$editing) { line in
      if let message = rows.first(where:{ $0.id == UInt64(line.id.prefix(16),radix:16) && $0.entry.text == line.text }) {
        CorrectionSheet(correction:Correction(room:.solo,message:message,parent:nil),maxBytes:1024,shared:true) {
          pilot.correct(line,text:$0)
        }
      } else {
        VStack { Text("This phrase changed. Review the latest version."); Button("Close") { editing = nil } }.padding()
      }
    }
    .alert("Redact for everyone?",isPresented:Binding(get:{ deleting != nil },set:{ if !$0 { deleting = nil } }),presenting:deleting) { line in
      Button("Redact",role:.destructive) { pilot.redact(line) }
      Button("Cancel",role:.cancel) {}
    } message: { _ in
      Text("This removes the phrase when each reader syncs. It can’t be undone or recall exported copies.")
    }
  }
}

#if STENO_UI_CHECK
private struct PilotLive: View {
  @ObservedObject var pilot: Pilot
  @ObservedObject var mic: Microphone
  let roster: PilotRoster
  let room: PilotRoom
  let zoom: CGFloat
  let verify: (PilotMember) -> Void
  let backRequest: Int
  let searchTarget: SharedSearchTarget?
  let browse: () -> Void
  @ViewState private var expanded = false
  @ViewState private var ready = false
  @ViewState private var readFrom: UInt64?
  @ViewState private var readersOpen = false
  @ViewState private var original = false
  var body: some View {
    let names = room.joined.compactMap(roster.displayName)
    let palette = ([roster.me] + room.readers.filter { $0 != roster.me }).compactMap(roster.displayName)
    let readers = room.readers.filter { $0 != roster.me }.compactMap { roster.member($0) }
    let unverified = readers.first { pilot.vault?.verified($0) != true }
    let ok = readers.count == room.readers.count - 1 && unverified == nil
    let captures = pilot.speech(in:room.id,roster:roster)
    let speech = captures.rows
    let resume = pilot.canUnmute(room)
    let problem = pilot.leaving ? "Finishing…" : !mic.problem.isEmpty ? mic.problem : !ok ? "Verify to receive and share speech" :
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
            ForEach(readers) { member in
              HStack {
                Text(roster.display(member))
                Spacer()
                Button(pilot.vault?.verified(member) == true ? "Show code" : "Verify") {
                  readersOpen = false
                  DispatchQueue.main.async { verify(member) }
                }
              }
            }
          }.padding()
        }
      TranscriptButtons(source:.workspace(pilot,room.id)).disabled(speech.isEmpty)
    } controls: {
      if !mic.active, let unverified {
        StageButton(label:"Verify reader…",icon:"checkmark.shield") { verify(unverified) }
      } else {
        if mic.active || resume {
          SpeechIndicator(active:mic.active,speaking:mic.active && mic.status == Activity.speech.rawValue)
            .frame(width:24,height:28).help(mic.active ? mic.deviceLabel + " · " + mic.status : "Muted")
        }
        StageButton(label:mic.active ? "Mute" : resume ? "Unmute" : "Record",icon:mic.active ? "mic.slash.fill" : "mic.fill",primary:!mic.active,selected:mic.active) {
          if mic.active { mic.stop() }
          else if resume { pilot.contribute(room) }
          else { ready = true }
        }.disabled((!ok && !mic.active) || mic.finishing || pilot.leaving)
      }
      StageButton(label:"Leave",icon: "rectangle.portrait.and.arrow.right",destructive:true) {
        pilot.leave(room)
      }.disabled(mic.finishing || pilot.leaving)
    } reading: {
      let blocks = Moment.group(original ? captures.originals : speech)
      ScrollViewReader { reader in
        ScrollView {
          MicVersions(speech:captures,original:$original)
          TranscriptPage(blocks:blocks,wide:false,highlight:readFrom,allowEdits:false,
                         edit:{ _ in },redact:{ _ in })
            .environment(\.readingSize,18+zoom*1.5)
            .padding(.trailing,14)
        }.onChange(of:searchTarget,initial:true) { _, _ in
          if let id = readFrom ?? speech.last?.id {
            let anchor = Moment.anchor(for:id,in:blocks)
            DispatchQueue.main.async { reader.scrollTo(anchor,anchor:.center) }
          }
        }
      }
    }
    .onChange(of:searchTarget,initial:true) { _, target in
      guard let target, target.room == room.id else { return }
      readFrom = target.phrase
      expanded = true
    }
    .onChange(of:backRequest) {
      guard !ready, !pilot.leaveWarning else { return }
      if readersOpen { readersOpen = false }
      else if expanded { readFrom = nil; expanded = false }
      else { browse() }
    }
    .onAppear {
      if pilot.takeMicRequest(for:room) {
        if ok { ready = true }
        else if let unverified { verify(unverified) }
      }
    }
    .alert("Delivery is still pending",isPresented:$pilot.leaveWarning) {
      Button("Stay",role:.cancel) {}
      Button("Leave anyway",role:.destructive) { pilot.finishLeave(room) }
    } message: { Text("Your last words are saved on this Mac. Other readers may not receive them if you leave now.") }
    .confirmationDialog("Share your speech with " + readers.map(roster.display).formatted(.list(type:.and)) + "?",isPresented:$ready,titleVisibility:.visible) {
      Button("Turn on microphone") { pilot.contribute(room) }
      Button("Keep viewing",role:.cancel) {}
    } message: { Text("Offline readers get the transcript too. Use headphones to avoid recording other voices twice.") }
  }
}
#endif
