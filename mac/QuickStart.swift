import SwiftUI

struct StenoDraft {
  var text = ""
  var tags = Set<String>()
  var selected = 0
  var source: MeetingSource?
  var suggestion: MeetingSource?
  var audioIndex: Int?
  var explicitAudio = false
  var audioProblem = ""
  var sharingProblem = ""
  var verifying:PilotMember?

  mutating func configure(_ apps:[MeetingSource], defaults:UserDefaults = .standard) {
    let mode = AudioPreference.current(in:defaults)
    let match = mode.match(apps,in:defaults)
    source = mode == .remember ? match : nil
    suggestion = mode == .smart ? match : nil
    explicitAudio = false
    audioProblem = ""
    audioIndex = nil
  }

  mutating func chooseAudio(_ app:MeetingSource?) {
    source = app
    suggestion = nil
    audioIndex = nil
    audioProblem = ""
    explicitAudio = true
  }

  mutating func openAudio(_ apps:[MeetingSource]) {
    let current = source ?? suggestion
    audioIndex = current.flatMap { apps.firstIndex(of:$0) }.map { $0+1 } ?? 0
  }

  mutating func moveAudio(_ step:Int, apps:[MeetingSource]) {
    guard let i = audioIndex else { return }
    let count = apps.count+1
    audioIndex = (i+step+count) % count
  }

  mutating func acceptAudio(_ apps:[MeetingSource]) {
    guard let i = audioIndex else { return }
    if i == 0 { chooseAudio(nil) }
    else if apps.indices.contains(i-1) { chooseAudio(apps[i-1]) }
    else { audioIndex = nil }
  }

  mutating func validateAudio(_ apps:[MeetingSource]) -> Bool {
    guard let source, !apps.contains(source) else { return true }
    audioProblem = source.name + " stopped or restarted. Choose audio again, or press ⌘Return for mic only."
    openAudio(apps)
    return false
  }
  var query: String? { StenoHeadline.split(text).query }
  var title: String { String(StenoHeadline.split(text).title.prefix(96)) }

  func matches(_ members: [PilotMember]) -> [PilotMember] {
    guard let query else { return [] }
    return members.filter { !tags.contains($0.id) }.compactMap { member -> (PilotMember,Int)? in
      if query.isEmpty { return (member,0) }
      return PeopleIndex.score(query,names:member.searchNames).map { (member,$0) }
    }.sorted { ($0.1,$0.0.name,$0.0.id) < ($1.1,$1.0.name,$1.0.id) }.prefix(5).map(\.0)
  }

  @MainActor mutating func choose(_ member:PilotMember,in pilot:Pilot) {
    if pilot.isTrustedReader(member) { add(member) }
    else { verifying = member }
  }

  mutating func add(_ member:PilotMember) {
    tags.insert(member.id)
    text = title + (title.isEmpty ? "" : " ")
    selected = 0
  }
}

struct ReaderOption:View {
  let pilot:Pilot
  let member:PilotMember
  let selected:Bool

  var body:some View {
    HStack(spacing:9) {
      Avatar(name:member.name,size:24)
      Text(pilot.roster?.display(member) ?? member.name).lineLimit(1)
      Spacer(minLength:0)
      if !pilot.isTrustedReader(member) {
        let changed = pilot.verificationBlock(member) != nil
        Label(changed ? "Device changed" : "Compare codes",systemImage:changed ? "lock" : "shield")
          .font(.callout).foregroundStyle(StageInk.accent)
          .fixedSize()
      }
      if selected { Image(systemName:"arrow.right.to.line").font(.callout).foregroundStyle(.secondary) }
    }.padding(.horizontal,9).frame(height:36).contentShape(Rectangle())
      .background(.primary.opacity(selected ? 0.06 : 0),in:RoundedRectangle(cornerRadius:9))
  }
}

struct QuickStart<Input:View>: View {
  @Binding var draft: StenoDraft
  @ObservedObject var mic: Microphone
  @ObservedObject var pilot:Pilot
  let apps: [MeetingSource]
  let inputPicker:Input
  let cancel: () -> Void
  let toggleAudio: () -> Void
  let start: () -> Void
  @FocusState private var focused: Bool

  var body: some View {
    let busy = mic.active || mic.finishing
    let roster = pilot.roster
    let choices = draft.matches(pilot.readerOptions)
    let recipients = pilot.verifiedReaders.filter { draft.tags.contains($0.id) }
    let valid = draft.tags.count == recipients.count
    let waiting = draft.tags.isEmpty ? nil : pilot.shareWait
    VStack(alignment:.leading,spacing:14) {
      Group {
        HStack(spacing:12) {
          Image(systemName:"mic.fill").foregroundStyle(StageInk.accent).font(.title2)
          TextField(roster == nil ? "Untitled Steno" : "Title and @people",text:$draft.text)
            .textFieldStyle(.plain).font(.system(size:23,weight:.medium,design:.serif))
            .focused($focused).accessibilityLabel("Title, optional")
            .onSubmit(start)
            .onChange(of:draft.text) { _,text in
              draft.selected = 0
              draft.audioIndex = nil
              if text.count > 96 && draft.query == nil { draft.text = String(text.prefix(96)) }
            }
        }
        if !draft.tags.isEmpty {
          ScrollView(.horizontal,showsIndicators:false) {
            HStack {
              ForEach(recipients) { member in
                Button { draft.tags.remove(member.id); focused = true } label: {
                  HStack(spacing:6) {
                    Text(member.alias ?? roster?.display(member) ?? member.name)
                    Image(systemName:"xmark").font(.caption2)
                  }.padding(.horizontal,10).padding(.vertical,5).background(.primary.opacity(0.06),in:Capsule())
                }.buttonStyle(.plain).help("Remove " + member.name)
              }
              if !valid { Button("Remove unavailable people") { draft.tags = Set(recipients.map(\.id)) } }
            }
          }.frame(height:30)
        }
        if draft.query != nil && draft.audioIndex == nil {
          if choices.isEmpty {
            Text(roster == nil ? "Connect a workspace to tag people." : "No matching people.").foregroundStyle(.secondary)
          }
          ForEach(Array(choices.enumerated()),id:\.element.id) { n,person in
            Button { draft.choose(person,in:pilot); focused = true } label: {
              ReaderOption(pilot:pilot,member:person,selected:n == draft.selected)
            }.buttonStyle(TranscriptRowStyle())
          }
        }
      }.disabled(busy)
      Divider()
      if let waiting {
        Label(waiting,systemImage:"clock").font(.callout).foregroundStyle(.secondary)
      } else if !draft.sharingProblem.isEmpty && !draft.tags.isEmpty {
        Text(draft.sharingProblem).font(.callout).foregroundStyle(.secondary)
      }
      if !mic.problem.isEmpty {
        Text(mic.problem).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        if let app = draft.source {
          Label("Also including " + app.name,systemImage:"speaker.wave.2").font(.caption).lineLimit(1)
        }
      }
      HStack(spacing:10) {
        if busy {
          ProgressView().controlSize(.small)
          Text(mic.status).foregroundStyle(.secondary)
        } else if mic.denied {
          Link("Open Microphone Settings",destination:URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            .foregroundStyle(StageInk.accent)
        } else if !mic.problem.isEmpty {
          inputPicker.labelsHidden().frame(maxWidth:235,alignment:.leading)
        } else {
          Button {
            toggleAudio()
            focused = true
          } label: {
            HStack(spacing:7) {
              Image(systemName:draft.source == nil ? "mic" : "speaker.wave.2")
              Text(draft.source.map { "Mic + " + $0.name } ?? "Microphone only")
                .lineLimit(1).truncationMode(.middle)
              Text("⌥↓").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal,10).frame(height:32)
            .background(.primary.opacity(0.055),in:Capsule())
          }.buttonStyle(.plain).help("Choose audio (⌥↓)")
        }
        Spacer(minLength:0)
        if busy || !mic.problem.isEmpty {
          Button("Cancel",action:cancel).buttonStyle(.plain).help("Cancel (Esc)")
        }
        if !busy && !mic.denied {
          Button(action:start) {
            HStack(spacing:8) {
              Text(draft.tags.isEmpty ? (mic.problem.isEmpty ? "Start" : "Retry") : "Start & share").fontWeight(.medium)
              Image(systemName:"return").font(.caption)
            }.padding(.horizontal,15).frame(height:32)
              .background(Color.primary,in:Capsule()).foregroundStyle(Color(nsColor:.controlBackgroundColor))
          }.buttonStyle(.plain).fixedSize()
            .opacity(valid && waiting == nil ? 1 : 0.48)
            .disabled(!valid || waiting != nil || draft.query != nil || draft.audioIndex != nil)
        }
      }
      if !busy && mic.problem.isEmpty {
        if !draft.audioProblem.isEmpty {
          Text(draft.audioProblem).font(.caption).foregroundStyle(StageInk.accent)
        }
        if let index = draft.audioIndex {
          ScrollViewReader { proxy in
            ScrollView {
              VStack(spacing:1) {
                ForEach(0...apps.count,id:\.self) { i in
                  let app = i == 0 ? nil : apps[i-1]
                  Button {
                    draft.chooseAudio(app)
                    focused = true
                  } label: {
                    HStack(spacing:10) {
                      Image(systemName:app == nil ? "mic" : "speaker.wave.2").frame(width:17)
                      Text(app.map { "Microphone + " + $0.name } ?? "Microphone only").lineLimit(1)
                      Spacer()
                      if app == draft.source { Image(systemName:"checkmark").foregroundStyle(StageInk.accent) }
                    }.padding(.horizontal,10).frame(height:32)
                    .background(.primary.opacity(i == index ? 0.08 : 0),in:RoundedRectangle(cornerRadius:8))
                    .contentShape(Rectangle())
                  }.buttonStyle(.plain).id(i)
                }
              }
            }
            .frame(height:min(165,CGFloat(apps.count+1)*33))
            .onAppear { proxy.scrollTo(index) }
            .onChange(of:index) { _,value in proxy.scrollTo(value) }
          }
          if apps.isEmpty { Text("No apps playing audio").font(.caption).foregroundStyle(.secondary) }
        } else if let app = draft.suggestion {
          Button {
            draft.chooseAudio(app)
            focused = true
          } label: {
            Label("Include " + app.name + " audio  ⌥↓ ↩",systemImage:"plus").lineLimit(1)
          }.buttonStyle(.plain).foregroundStyle(StageInk.accent)
        } else if let source = draft.source {
          Text("Ask everyone first. Includes all \(source.name) audio, even other tabs.  ⌘↩ for mic only.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
      }
    }.padding(22).frame(width:512)
      .modifier(VerifyDevice(pilot:pilot,verify:$draft.verifying,confirmed:{ member in
        guard draft.query != nil else { return }
        draft.add(member)
        focused = true
      }))
      // Opening this pane is an explicit user action. Take focus even
      // when the previous transcript still owns the window's text selection.
      .defaultFocus($focused, true, priority:.userInitiated)
      .onChange(of:draft.tags) { draft.sharingProblem = "" }
      .onChange(of:mic.problem) { _,problem in
        if problem.isEmpty && !busy { focused = true }
      }
      .onAppear { DispatchQueue.main.async { focused = true } }
  }
}
