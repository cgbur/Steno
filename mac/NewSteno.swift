import SwiftUI

// A draft is never authority to publish. Resolve a mention to a pinned device,
// then require an explicit Share action with the complete recipient list.
struct StenoHeadline: View {
  @ObservedObject var pilot: Pilot
  @ObservedObject var book: Notebook
  let id: UInt64
  @Binding var draft: String
  let openWorkspace:(()->Void)?
  @ViewState private var tags = Set<String>()
  @ViewState private var verify:PilotMember?
  @ViewState private var highlighted = 0
  @ViewState private var attempted = false
  @ViewState private var historyFailed = false
  @FocusState private var focused: Bool

  private var readers:[PilotMember] { pilot.verifiedReaders }
  static func split(_ draft:String) -> (title:String,query:String?) {
    let words = draft.split(whereSeparator:\.isWhitespace)
    if let last = words.last, last.first == "@" {
      return (String(draft[..<last.startIndex]).trimmingCharacters(in:.whitespacesAndNewlines),String(last.dropFirst()))
    }
    return (draft.trimmingCharacters(in:.whitespacesAndNewlines),nil)
  }
  private var saved:String { book.items.first { $0.id == id }?.text ?? "" }
  private var title:String { String(Self.split(draft).title.prefix(96)) }
  private var query:String? { Self.split(draft).query }
  private var options:[PilotMember] {
    StenoDraft(text:draft,tags:tags).matches(pilot.readerOptions)
  }
  private func save() {
    if book.active == id && title != saved { book.rename(id,title) }
  }
  private func add(_ reader:PilotMember) {
    guard pilot.isTrustedReader(reader) else { verify = reader; return }
    tags.insert(reader.id)
    draft = title + (title.isEmpty ? "" : " ")
    focused = true
  }
  private func name(_ m:PilotMember) -> String { pilot.roster?.display(m) ?? m.name }

  var body: some View {
    let selected = readers.filter { tags.contains($0.id) }
    let sharing = pilot.broadcasting == id
    let busy = pilot.isOpening(id) || (sharing && pilot.leaving)
    VStack(alignment:.leading,spacing:6) {
      if sharing || busy {
        Text(saved.isEmpty ? "Live transcript" : saved).lineLimit(1)
          .font(.system(size:19,weight:.medium,design:.serif))
        HStack {
          if sharing {
            let audience = pilot.roster?.joined?.readers.filter { $0 != pilot.roster?.me } ?? []
            ScrollView(.horizontal,showsIndicators:false) {
              HStack(spacing:6) {
                ForEach(audience,id:\.self) { key in
                  let member = pilot.roster?.member(key)
                  Text(member?.alias ?? pilot.roster?.displayName(key) ?? "Unavailable reader")
                    .lineLimit(1).padding(.horizontal,9).padding(.vertical,4)
                    .background(StageInk.accent.opacity(0.10),in:Capsule())
                    .help(pilot.roster?.displayName(key) ?? "Unavailable reader")
                }
              }
            }.frame(height:28).accessibilityLabel("Shared with")
          } else { Text("Updating sharing…").foregroundStyle(.secondary) }
          Button("Stop sharing") { pilot.endBroadcast(id) }.disabled(busy)
        }.font(.callout)
      } else {
        TextField(pilot.roster == nil ? "Untitled Steno" : "Title or @name",text:$draft)
          .textFieldStyle(.plain).font(.system(size:20,weight:.medium,design:.serif))
          .focused($focused).accessibilityLabel("Transcript title")
          .onKeyPress(keys:[.tab,.downArrow,.upArrow]) { key in
            guard !options.isEmpty else { return .ignored }
            if key.key == .tab { add(options[min(highlighted,options.count-1)]) }
            else { highlighted = (highlighted + (key.key == .downArrow ? 1 : -1) + options.count) % options.count }
            return .handled
          }
          .onSubmit {
            if !options.isEmpty { add(options[min(highlighted,options.count-1)]) }
            else if query == nil { save(); focused = false }
          }
          .onChange(of:focused) { if !focused { save() } }
          .onChange(of:draft) { highlighted = 0; if draft.count > 160 { draft = String(draft.prefix(160)) } }
        if query != nil {
          if pilot.roster == nil, let openWorkspace {
            Button(action:openWorkspace) {
              Label(pilot.connecting ? "Open workspace" : "Sign in to share",systemImage:"person.2")
                .font(.callout.weight(.medium)).padding(.horizontal,9).padding(.vertical,6)
            }.buttonStyle(TranscriptRowStyle())
          } else if options.isEmpty {
            Text(pilot.roster == nil ? "Sharing needs a workspace." : "No matching people.").font(.callout)
          } else {
            ForEach(Array(options.enumerated()),id:\.element.id) { index,member in
              Button { add(member) } label: {
                ReaderOption(pilot:pilot,member:member,selected:index == highlighted)
              }.buttonStyle(TranscriptRowStyle())
            }
          }
        }
        if !tags.isEmpty {
          ScrollView(.horizontal,showsIndicators:false) {
            HStack {
              ForEach(selected) { m in
                Button { tags.remove(m.id) } label: {
                  HStack { Text(m.alias ?? name(m)); Image(systemName:"xmark").font(.caption2) }
                    .padding(.horizontal,9).padding(.vertical,5).background(.primary.opacity(0.06),in:Capsule())
                }.buttonStyle(.plain).help("Remove " + name(m))
              }
            }
          }.frame(height:29)
          if tags.count != selected.count {
            Button("Clear unavailable readers") { tags = Set(selected.map(\.id)) }
          } else {
            Text("Everyone listed can read, correct and redact the entire transcript, including earlier speech.")
              .font(.caption).fixedSize(horizontal:false,vertical:true)
            HStack {
              Button("Share full transcript") {
                save()
                guard book.ready, book.active == id else { return }
                attempted = true
                focused = false
                do {
                  let history = try HistoryDB.records(id)
                  historyFailed = false
                  pilot.beginHosted(tags,title:title,local:id,history:history)
                } catch { historyFailed = true }
              }.buttonStyle(.bordered).disabled(query != nil || !pilot.canShare)
              Button("Cancel") { tags.removeAll() }.buttonStyle(.plain)
            }
          }
        }
      }
      if !tags.isEmpty && !sharing && !busy && !pilot.canShare { SharingStatus(pilot:pilot) }
      if historyFailed { Text("Can’t read earlier speech. Nothing was shared.").font(.caption) }
      if (attempted || pilot.lastShareAttempt == id || sharing) && !pilot.issue.isEmpty { Text(pilot.issue).font(.caption).foregroundStyle(.secondary) }
    }
    .frame(maxWidth:.infinity,alignment:.leading)
    .onChange(of:pilot.broadcasting) { old,now in
      if old == id && now == nil { tags.removeAll() }
    }
    .modifier(VerifyDevice(pilot:pilot,verify:$verify,confirmed:{ member in
      if book.active == id && query != nil { add(member) }
    }))
    .onDisappear { save() }
  }
}
