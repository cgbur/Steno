import SwiftUI

enum SavedMode: Equatable {
  case outline, reading(UInt64?), trim(UInt64?)
}

// Reading a saved outline must never start audio or imply a live room.
struct SavedOverview: View {
  let item: Record
  @ObservedObject var book: Notebook
  @ObservedObject var pilot: Pilot
  let back: () -> Void
  @Binding var mode: SavedMode
  let edit: (Message) -> Void
  let redact: (Message) -> Void
  let revoke: () -> Void
  @ViewState private var blocks: [Moment] = []
  @ViewState private var revisionID = UUID()
  let link: () -> Void
  @ViewState private var preview: UInt64?
  @ViewState private var rows: [Message] = []
  @ViewState private var records: [UInt64:Record] = [:]
  @ViewState private var loaded: Int?
  @ViewState private var failed = false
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
          ViewThatFits(in:.horizontal) {
            StageButton(label:"Redact range…",icon:"scissors",perform:{ review() })
            StageButton(label:"Redact range…",icon:"scissors",iconOnly:true,perform:{ review() })
          }.disabled(rows.isEmpty || loaded != book.revision)
          TranscriptButtons(source:.local(item.id,item.title))
            .disabled(loaded != book.revision || rows.isEmpty)
          StageButton(label:"Copy thread link",icon:"link",iconOnly:true,perform:link)
        }
        if pilot.roster?.documents == 1 {
          StageButton(label:"Share",icon:"person.badge.plus",iconOnly:true) { sharing = true }
            .disabled(loaded != book.revision || rows.isEmpty || pilot.entering != nil ||
                      pilot.roster?.joined != nil || book.active != nil)
            .popover(isPresented:$sharing) {
              ShareRecording(pilot:pilot,item:item,history:records,submitted:$submitted)
            }
        }
      }.padding(.horizontal,22).padding(.top,22)
      if submitted {
        if !pilot.issue.isEmpty { Text(pilot.issue).font(.callout) }
        else if pilot.roster == nil { Text("Disconnected. Check delivery in Shared.").font(.callout) }
        else if pilot.entering != nil || pilot.broadcasting == item.id || pilot.leaving || !pilot.awaiting.isEmpty {
          ProgressView("Sharing transcript…").controlSize(.small)
        } else { Text("Sharing finished").font(.callout).foregroundStyle(.secondary) }
      }
      if failed {
        Text("Couldn’t read this transcript.").frame(maxHeight:.infinity)
      } else if loaded == nil {
        ProgressView().frame(maxHeight:.infinity)
      } else if case .reading(let focus) = mode, !blocks.isEmpty {
        ScrollViewReader { reader in
          ScrollView {
            TranscriptPage(blocks:blocks,wide:false,highlight:focus,solo:true,emphasizeEdits:true,
              edit:edit,redact:redact,cutFrom:{ review($0.id) })
              .environment(\.liveNames,["You"]).frame(maxWidth:790).padding(.horizontal,32).padding(.vertical,30)
              .frame(maxWidth:.infinity)
          }
          .onChange(of:focus,initial:true) { _,id in
            if let id { DispatchQueue.main.async { reader.scrollTo(Moment.anchor(for:id,in:blocks),anchor:.center) } }
          }
        }
      } else if rows.isEmpty {
        Text("No speech to display").foregroundStyle(.secondary).frame(maxHeight:.infinity)
      } else {
        if rows.count <= 4 { Spacer(minLength:0) }
        GeometryReader { geo in
          let width = min(216,max(96,geo.size.width*0.30))
          PassageStrip(rows:rows,preview:$preview,read:{ phrase in
            if let record = records[phrase.id] { mode = .reading(record.id) }
          },vertical:true,excerptWidth:min(290,max(142,(geo.size.width-width)/2-22)),columnWidth:width)
          .frame(maxWidth:.infinity,maxHeight:.infinity)
        }.frame(maxHeight:rows.count <= 4 ? 132 : .infinity).padding(.vertical,rows.count <= 4 ? 0 : 32)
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
        RangeEditor(review:RangeReview(rows:rows,duration:item.ms,from:start),cancel:{ mode = .reading(start) }) { phrases in
          try book.changeSaved(item.id,phrases:phrases)
          revoke()
        }.id(revisionID)
      } else { page }
    }
    .background(ReadingPaper(reading:true))
    .task(id:book.revision) {
      let revision = book.revision, id = item.id
      preview = nil
      failed = false
      let work = Task.detached(priority:.userInitiated) { try HistoryDB.records(id) }
      do {
        let values = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, revision == book.revision else { return }
        let speech = values.filter { $0.kind == "phrase" && !$0.removed }
        if speech.count != rows.count || !zip(speech,rows).allSatisfy({ $0.id == $1.id && $0.text == $1.entry.text }) {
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
  @ViewState private var selected = Set<String>()

  var body: some View {
    let readers = (pilot.roster?.members ?? []).filter { $0.id != pilot.roster?.me && pilot.vault?.verified($0) == true }
    VStack(alignment:.leading,spacing:14) {
      Text("Share transcript").font(.headline)
      if readers.isEmpty {
        Text("Verify a reader in Shared first.").foregroundStyle(.secondary)
      } else {
        ScrollView {
          LazyVStack(alignment:.leading,spacing:9) {
            ForEach(readers) { person in
              Toggle(pilot.roster?.display(person) ?? person.name,isOn:Binding(
                get:{ selected.contains(person.id) },
                set:{ if $0 { selected.insert(person.id) } else { selected.remove(person.id) } }))
            }
          }
        }.frame(height:min(175,CGFloat(readers.count*30)))
        Text("Selected readers can read, edit and redact the full transcript. Audio stays on this Mac.")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        Button("Share full transcript") {
          pilot.shareFinished(selected,item:item,history:Array(history.values))
          submitted = true
          dismiss()
        }.disabled(selected.isEmpty || !selected.isSubset(of:Set(readers.map(\.id))) || pilot.entering != nil || pilot.roster?.joined != nil)
      }
    }.padding(20).frame(width:310)
  }
}
