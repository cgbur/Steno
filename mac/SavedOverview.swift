import SwiftUI

enum SavedMode: Equatable {
  case outline, reading(UInt64?,find:ReaderFind? = nil), trim(UInt64?)

  mutating func step(_ delta:Int) {
    guard case .reading(let focus?,let find?) = self else { return }
    self = .reading(find.step(from:focus,by:delta),find:find)
  }

  @discardableResult mutating func dismissSearch()->Bool {
    guard case .reading(_, .some) = self else { return false }
    self = .reading(nil)
    return true
  }

  var query:String {
    if case .reading(_,let find) = self { return find?.query ?? "" }
    return ""
  }
}

// Reading a saved outline must never start audio or imply a live room.
struct SavedOverview: View {
  let item: Record
  @ObservedObject var book: Notebook
  @ObservedObject var pilot: Pilot
  let back: () -> Void
  @Binding var mode: SavedMode
  @Binding var railZoom:Int
  let edit: (Message) -> Void
  let redact: (Message) -> Void
  let revoke: () -> Void
  @ViewState private var blocks: [Moment] = []
  @ViewState private var revisionID = UUID()
  let link: () -> Void
  var search:()->Void = {}
  @ViewState private var rows: [Message] = []
  @ViewState private var records: [UInt64:Record] = [:]
  @ViewState private var loaded: Int?
  @ViewState private var failed = false
  @ViewState private var pendingCut:TranscriptCut?
  @ViewState private var cutFailed = false
  @ViewState private var sharing = false
  @ViewState private var submitted = false

  private func review(_ from:UInt64? = nil) {
    guard !rows.isEmpty else { return }
    mode = .trim(from)
  }

  private var page:some View {
    VStack(spacing:0) {
      HStack(spacing:10) {
        StageButton(label:"Library",icon:"chevron.left",iconOnly:true,perform:back)
        VStack(alignment:.leading,spacing:4) {
          Text(verbatim:item.title).font(.system(size:20,weight:.medium,design:.serif)).lineLimit(1)
          ViewThatFits(in:.horizontal) {
            Text(item.date.formatted(date:.abbreviated,time:.shortened) + "  ·  " + clock(item.ms))
            Text(item.date.formatted(date:.abbreviated,time:.omitted) + "  ·  " + clock(item.ms))
            Text(clock(item.ms))
          }.font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .layoutPriority(1)
        Spacer(minLength:0)
        HStack(spacing:0) {
          let outline = mode == .outline
          let toggle = { mode = outline ? .reading(nil) : .outline }
          ViewThatFits(in:.horizontal) {
            StageButton(label:outline ? "Transcript" : "Overview",icon:outline ? "text.alignleft" : "text.justify.left",perform:toggle)
            StageButton(label:outline ? "Transcript" : "Overview",icon:outline ? "text.alignleft" : "text.justify.left",iconOnly:true,perform:toggle)
          }
          TranscriptButtons(source:.local(item.id,item.title))
            .disabled(loaded != book.revision || rows.isEmpty)
          Menu {
            Button("Redact multiple phrases…",systemImage:"checklist") { review() }
              .disabled(rows.isEmpty || loaded != book.revision)
            Button("Copy thread link",systemImage:"link",action:link)
          } label: { Image(systemName:"ellipsis").frame(width:32,height:32).contentShape(Rectangle()) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("More transcript actions").accessibilityLabel("More transcript actions")
        }
        if pilot.roster?.documents == 1 {
          StageButton(label:"Share",icon:"person.badge.plus",iconOnly:true) { sharing = true }
            .disabled(loaded != book.revision || rows.isEmpty || !pilot.canShare || book.active != nil)
            .popover(isPresented:$sharing) {
              ShareRecording(pilot:pilot,item:item,history:records,submitted:$submitted)
            }
        }
      }.padding(.horizontal,22).padding(.top,22)
      if submitted {
        if !pilot.issue.isEmpty { Text(pilot.issue).font(.callout) }
        else if pilot.reconnecting { SharingStatus(pilot:pilot) }
        else if pilot.roster == nil { Text("Reconnect to check delivery.").font(.callout) }
        else if !pilot.canShare { SharingStatus(pilot:pilot) }
        else { Label("Shared",systemImage:"checkmark").font(.callout).foregroundStyle(.secondary) }
      }
      if failed {
        Text("Couldn’t read this transcript.").frame(maxHeight:.infinity)
      } else if loaded == nil {
        ProgressView().frame(maxHeight:.infinity)
      } else if case .reading(let focus,let find) = mode, !blocks.isEmpty {
        if let find, let focus, let index = find.ids.firstIndex(of:focus) {
          HStack(spacing:8) {
            Button(action:search) {
              HStack(spacing:6) {
                Image(systemName:"magnifyingglass")
                Text(verbatim:find.query).lineLimit(1).truncationMode(.middle)
              }.padding(.horizontal,6).frame(height:26)
            }.help("Edit search (⌘F)")
            Spacer(minLength:4)
            Text("\(index+1) of \(find.ids.count)").monospacedDigit()
            if find.ids.count > 1 {
              Button { mode.step(-1) } label: {
                Image(systemName:"chevron.up").frame(width:26,height:26)
              }.keyboardShortcut("g",modifiers:[.command,.shift]).help("Previous passage (⇧⌘G)").accessibilityLabel("Previous passage")
              Button { mode.step(1) } label: {
                Image(systemName:"chevron.down").frame(width:26,height:26)
              }.keyboardShortcut("g").help("Next passage (⌘G)").accessibilityLabel("Next passage")
            }
            Button { mode = .reading(nil) } label: {
              Image(systemName:"xmark").frame(width:26,height:26)
            }.help("Dismiss results (Esc)").accessibilityLabel("Dismiss results")
          }.font(.callout).foregroundStyle(.secondary).buttonStyle(TranscriptRowStyle())
            .padding(.horizontal,24).padding(.vertical,5).background(.primary.opacity(0.035))
        }
        SavedReader(page:TranscriptPage(blocks:blocks,wide:false,highlight:focus,solo:true,emphasizeEdits:true,
          edit:edit,redact:redact,cutFrom:{ review($0.id) },cutSelection:{ pendingCut = $0 },find:find),revision:revisionID) { id in
            guard var next = find else { return }
            next.request = UUID()
            mode = .reading(id,find:next)
          }
      } else if rows.isEmpty {
        Text("No speech to display").foregroundStyle(.secondary).frame(maxHeight:.infinity)
      } else {
        if rows.count <= 4 { Spacer(minLength:0) }
        GeometryReader { geo in
          let width = min(216,max(96,geo.size.width*0.30))
          ScrollingOutline(rows:rows,read:{ phrase in
            if let record = records[phrase.id] { mode = .reading(record.id) }
          },column:width,aside:min(290,max(142,(geo.size.width-width)/2-22)))
          .frame(maxWidth:.infinity,maxHeight:.infinity)
        }.frame(maxHeight:rows.count <= 4 ? OutlineSection.make(rows).first?.height : .infinity).padding(.vertical,rows.count <= 4 ? 0 : 32)
        if rows.count <= 4, let first = rows.first, let record = records[first.id] {
          Button { mode = .reading(record.id) } label: {
            Text(verbatim:first.entry.text).font(.system(size:24,design:.serif))
              .multilineTextAlignment(.center).lineSpacing(4).lineLimit(4)
          }.buttonStyle(.plain).frame(maxWidth:500).padding(.horizontal,28).help("Read transcript")
          Spacer(minLength:0)
        }
      }
    }
  }

  var body:some View {
    Group {
      if case .trim(let start) = mode, !rows.isEmpty {
        RangeEditor(review:RangeReview(rows:rows,from:start),zoom:$railZoom,cancel:{ mode = .reading(start) }) { phrases in
          try book.changeSaved(item.id,phrases:phrases)
          revoke()
        }.id(revisionID)
      } else { page }
    }
    .background(ReadingPaper(reading:true))
    .alert("Redact selected text on this Mac?",isPresented:Binding(
      get:{ pendingCut != nil },set:{ if !$0 { pendingCut = nil } }),presenting:pendingCut) { cut in
      Button("Redact",role:.destructive) {
        do { try book.redactSelection(item.id,cut:cut); revoke() }
        catch { cutFailed = true }
      }
      Button("Cancel",role:.cancel) {}
    } message:{ cut in
      Text("“\(cut.excerpt)”\n\nThis can’t be undone. Shared copies, exports and original media stay unchanged.")
    }
    .alert("Couldn’t redact the selection",isPresented:$cutFailed) {
      Button("OK") {}
    } message:{ Text("Check the current transcript and select the text again.") }
    .task(id:book.revision) {
      let revision = book.revision, id = item.id
      failed = false
      let work = Task.detached(priority:.userInitiated) { try HistoryDB.records(id) }
      do {
        let values = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, revision == book.revision else { return }
        let speech = values.filter { $0.kind == "phrase" && !$0.removed }
        if speech.count != rows.count || !zip(speech,rows).allSatisfy({ $0.id == $1.id && $0.text == $1.entry.text }) {
          if loaded != nil, case .reading(_, .some) = mode { mode = .reading(nil) }
          revisionID = UUID()
        }
        records = Dictionary(uniqueKeysWithValues:speech.map { ($0.id,$0) })
        rows = speech.map(\.message)
        blocks = Moment.group(values.map(\.message)).filter { $0.notice?.fixture != .removed }
        if case .trim = mode, rows.isEmpty { mode = .reading(nil) }
        loaded = revision
      } catch { if !Task.isCancelled { failed = true } }
    }
  }
}

private struct ShareRecording: View {
  @ObservedObject var pilot: Pilot
  let item: Record
  let history: [UInt64:Record]
  @Binding var submitted: Bool
  @Environment(\.dismiss) private var dismiss
  @ViewState private var draft = StenoDraft(text:"@")
  @FocusState private var focused:Bool

  private func add(_ member:PilotMember) {
    draft.choose(member,in:pilot)
    guard draft.verifying == nil else { return }
    draft.text = "@"
    focused = true
  }

  var body: some View {
    let readers = pilot.verifiedReaders
    let options = draft.matches(pilot.readerOptions)
    VStack(alignment:.leading,spacing:14) {
      Text("Share transcript").font(.headline)
      if pilot.readerOptions.isEmpty {
        Text(pilot.roster == nil ? "Reconnect to share this Steno." : "Invite a reader in Workspace first.").foregroundStyle(.secondary)
      } else {
        TextField("@name",text:$draft.text).textFieldStyle(.roundedBorder).focused($focused)
          .onAppear { focused = true }
          .onChange(of:draft.text) { _,text in
            draft.selected = 0
            if !text.hasPrefix("@") { draft.text = "@" + text }
          }
          .onKeyPress(keys:[.tab,.return,.downArrow,.upArrow]) { event in
            guard !options.isEmpty else { return .ignored }
            if event.key == .tab || event.key == .return {
              add(options[min(draft.selected,options.count-1)])
            } else {
              draft.selected = (draft.selected + (event.key == .downArrow ? 1 : -1) + options.count) % options.count
            }
            return .handled
          }
        if !draft.tags.isEmpty {
          ScrollView(.horizontal,showsIndicators:false) {
            HStack {
              ForEach(readers.filter { draft.tags.contains($0.id) }) { member in
                Button { draft.tags.remove(member.id) } label: {
                  HStack { Text(member.alias ?? member.name); Image(systemName:"xmark").font(.caption) }
                    .padding(6).background(StageInk.accent.opacity(0.1),in:Capsule())
                }.buttonStyle(.plain).help("Remove " + member.name)
              }
            }
          }
        }
        ForEach(Array(options.enumerated()),id:\.element.id) { index,member in
          Button { add(member) } label: {
            ReaderOption(pilot:pilot,member:member,selected:index == draft.selected)
          }.buttonStyle(TranscriptRowStyle())
        }
        if !draft.tags.isSubset(of:Set(readers.map(\.id))) {
          Button("Remove unavailable people") { draft.tags.formIntersection(readers.map(\.id)) }
        }
        if options.isEmpty && draft.text != "@" { Text("No matching people").foregroundStyle(.secondary) }
        Text("Everyone selected can read, edit and redact the full transcript.")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        Button("Share full transcript") {
          pilot.shareFinished(draft.tags,item:item,history:Array(history.values))
          submitted = true
          dismiss()
        }.buttonStyle(InkAction())
          .disabled(draft.tags.isEmpty || draft.text != "@" || !draft.tags.isSubset(of:Set(readers.map(\.id))) ||
                    !pilot.canShare)
      }
    }.padding(20).frame(width:360)
      .modifier(VerifyDevice(pilot:pilot,verify:$draft.verifying,confirmed:{ member in
        draft.add(member)
        draft.text = "@"
        focused = true
      }))
  }
}
