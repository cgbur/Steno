import SwiftUI

struct StenoDraft {
  var text = ""
  var tags = Set<String>()
  var selected = 0
  var source: MeetingSource?
  var query: String? { StenoHeadline.split(text).query }
  var title: String { String(StenoHeadline.split(text).title.prefix(96)) }

  func matches(_ members: [PilotMember]) -> [PilotMember] {
    guard let query else { return [] }
    return members.filter { !tags.contains($0.id) }.compactMap { member -> (PilotMember,Int)? in
      if query.isEmpty { return (member,0) }
      return PeopleIndex.score(query,names:member.searchNames).map { (member,$0) }
    }.sorted { ($0.1,$0.0.name,$0.0.id) < ($1.1,$1.0.name,$1.0.id) }.prefix(5).map(\.0)
  }

  mutating func add(_ member:PilotMember) {
    tags.insert(member.id)
    text = title + (title.isEmpty ? "" : " ")
    selected = 0
  }
}

struct QuickStart: View {
  @Binding var draft: StenoDraft
  let roster: PilotRoster?
  let readers: [PilotMember]
  let apps: [MeetingSource]
  let start: () -> Void
  @FocusState private var focused: Bool

  var body: some View {
    let choices = draft.matches(readers)
    let recipients = readers.filter { draft.tags.contains($0.id) }
    let valid = draft.tags.count == recipients.count
    VStack(alignment:.leading,spacing:14) {
      HStack(spacing:12) {
        Image(systemName:"mic.fill").foregroundStyle(StageInk.accent).font(.title2)
        TextField(roster == nil ? "Untitled Steno" : "Title and @people",text:$draft.text)
          .textFieldStyle(.plain).font(.system(size:23,weight:.medium,design:.serif))
          .focused($focused).accessibilityLabel("Title, optional")
          .onSubmit(start)
          .onChange(of:draft.text) { _,text in
            draft.selected = 0
            if text.count > 96 && draft.query == nil { draft.text = String(text.prefix(96)) }
          }
      }
      if !draft.tags.isEmpty {
        ScrollView(.horizontal,showsIndicators:false) {
          HStack {
            ForEach(recipients) { member in
              Button { draft.tags.remove(member.id); focused = true } label: {
                HStack(spacing:6) {
                  Text(roster?.display(member) ?? member.name)
                  Image(systemName:"xmark").font(.caption2)
                }.padding(.horizontal,10).padding(.vertical,5).background(.primary.opacity(0.06),in:Capsule())
              }.buttonStyle(.plain).help("Remove " + member.name)
            }
            if !valid { Button("Remove unavailable people") { draft.tags = Set(recipients.map(\.id)) } }
          }
        }.frame(height:30)
      }
      if draft.query != nil {
        if choices.isEmpty {
          Text(roster == nil ? "Connect a workspace to tag people." : "No matching verified readers.").foregroundStyle(.secondary)
        }
        ForEach(Array(choices.enumerated()),id:\.element.id) { n,person in
          Button { draft.add(person); focused = true } label: {
            HStack {
              Image(systemName:"person")
              Text(roster?.display(person) ?? person.name).lineLimit(1)
              Spacer()
              if n == draft.selected { Image(systemName:"arrow.right.to.line").foregroundStyle(.secondary) }
            }.padding(8).background(StageInk.accent.opacity(n == draft.selected ? 0.12 : 0),in:RoundedRectangle(cornerRadius:8))
          }.buttonStyle(.plain)
        }
      }
      Divider()
      HStack {
        Menu {
          Button("Microphone only") { draft.source = nil; focused = true }
          if apps.isEmpty { Text("No apps playing audio") }
          ForEach(apps) { app in
            Button("Microphone + " + app.name) { draft.source = app; focused = true }
          }
        } label: {
          Label(draft.source.map { "Mic + " + $0.name } ?? "Microphone only",systemImage:"slider.horizontal.3")
            .lineLimit(1)
        }.menuStyle(.borderlessButton).fixedSize(horizontal:false,vertical:true).frame(maxWidth:220,alignment:.leading)
        Spacer()
        Button(action:start) {
          HStack(spacing:8) {
            Text(draft.tags.isEmpty ? "Start" : "Start & share").fontWeight(.medium)
            Image(systemName:"return").font(.caption)
          }.padding(.horizontal,15).frame(height:32)
            .background(Color.primary,in:Capsule()).foregroundStyle(Color(nsColor:.controlBackgroundColor))
        }.buttonStyle(.plain).disabled(!valid || draft.query != nil)
      }
      if let source = draft.source {
        Text("Ask everyone first. Includes all audio from " + source.name + ", even other tabs.")
          .font(.caption).foregroundStyle(.secondary)
      }
    }.padding(22).frame(width:512).onAppear { focused = true }
  }
}
