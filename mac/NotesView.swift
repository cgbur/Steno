import SwiftUI

struct TranscriptRowStyle: ButtonStyle {
  @ViewState private var hover = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .background(Color.primary.opacity(configuration.isPressed ? 0.10 : hover ? 0.05 : 0),
                  in: RoundedRectangle(cornerRadius: 9))
      .onHover { hover = $0 }
  }
}

// Echo the live strip, with one stroke per ten minutes, up to 90 minutes.
// A short last stroke represents a partial interval.
private struct DurationMarks: View {
  let ms: UInt64
  var body: some View {
    let intervals = min(9, CGFloat(ms) / 600_000)
    return HStack(spacing: 2) {
      ForEach(0..<Int(ceil(intervals)), id:\.self) { index in
        let portion = min(1, intervals - CGFloat(index))
        Capsule().fill(StageInk.accent.opacity(0.62)).frame(width: max(3, 8 * portion), height: 3)
      }
    }.accessibilityHidden(true)
  }
}

private struct EmptyLibrary: View {
  @Environment(\.colorScheme) private var scheme
  private var paper: Color { Color(white: scheme == .dark ? 0.19 : 1) }

  var body: some View {
    VStack(spacing: 18) {
      ZStack {
        RoundedRectangle(cornerRadius: 9).fill(StageInk.accent.gradient)
          .rotationEffect(.degrees(-13)).offset(x:-11, y:2)
        RoundedRectangle(cornerRadius: 9).fill(paper)
          .overlay(RoundedRectangle(cornerRadius: 9).stroke(.primary.opacity(0.09)))
          .overlay {
            VStack(alignment:.leading,spacing:6) {
              Image(systemName:"quote.opening").font(.system(size:14, weight:.bold)).foregroundStyle(StageInk.accent)
              ForEach([49,41,46,28], id:\.self) { length in
                Capsule().fill(.primary.opacity(0.17)).frame(width:CGFloat(length),height:2.5)
              }
            }
          }.rotationEffect(.degrees(5))
      }.frame(width:74,height:92).offset(x:7)
        .shadow(color:.black.opacity(0.07),radius:9,y:5).accessibilityHidden(true)
      Text("Your Stenos will appear here")
        .font(.system(size:21,weight:.medium,design:.serif)).foregroundStyle(.primary.opacity(0.68))
        .multilineTextAlignment(.center)
      Text("Drop a recording here or press ⌘O").foregroundStyle(.secondary)
    }.padding(20)
  }
}

// Only derive rows from the connected account. A live document can arrive
// before its first encrypted phrase. The host already has a local row.
struct IncomingSteno: Identifiable {
  let id:String
  let title:String
  let recorder:String
  let date:Date?
  let live:Bool

  var locked = false

  static func list(_ roster:PilotRoster, _ lines:Dictionary<String,PilotLine>.Values,
                   includeOwned:Bool = false, held:[String:HeldDocument] = [:]) -> [Self] {
    var first = [String:PilotLine]()
    for line in lines where (includeOwned || line.sender != roster.me) && line.readers.contains(roster.me) {
      if let prior = first[line.room], (prior.date,prior.nonce) <= (line.date,line.nonce) { continue }
      first[line.room] = line
    }
    func entry(_ room:String,_ sender:String,_ line:PilotLine?,_ live:Bool) -> Self {
      let pending = held[room]
      let title = line?.title ?? ""
      let preview = String((line?.text ?? "").prefix(96))
      let heading = title.isEmpty ? (preview.isEmpty ? "Untitled Steno" : preview) : title
      return Self(id:room,title:pending == nil ? heading : (live ? "Live transcript" : "Shared transcript"),
                  recorder:sender == roster.me ? "Shared by you" : roster.displayName(sender) ?? "Shared",
                  date:line?.date ?? pending?.date,live:live,locked:pending != nil)
    }
    var result = [Self]()
    for room in roster.rooms {
      guard let recorder = room.recorder, includeOwned || recorder != roster.me, room.readers.contains(roster.me) else { continue }
      result.append(entry(room.id,recorder,first.removeValue(forKey:room.id),true))
    }
    result += first.values.map { entry($0.room,$0.sender,$0,false) }
    if !held.isEmpty {
      let known = Set(result.map(\.id))
      for (room,pending) in held where !known.contains(room) && (includeOwned || pending.recorder != roster.me) {
        result.append(entry(room,pending.recorder,nil,false))
      }
    }
    return result
  }
}

private enum LibraryItem:Identifiable {
  case local(Record), shared(IncomingSteno)
  var id:String {
    switch self { case .local(let row): return "local-\(row.id)"; case .shared(let row): return "shared-"+row.id }
  }
  var date:Date {
    switch self { case .local(let row): return row.date; case .shared(let row): return row.date ?? .distantPast }
  }
}

enum LibraryScope: String, CaseIterable { case all = "All", mine = "Mine", shared = "Shared" }

struct NotesView: View {
  @ObservedObject var book: Notebook
  @Binding var selection:TranscriptSelection
  var importing = false
  var canSelect = true
  var openSaved: ((Record,SavedMode)->Void)? = nil
  let people: (Record) -> Void
  let share: (Record) -> Void
  let wide: Bool
  let edit: (Message, UInt64?) -> Void
  var activeOnly = false
  var removePhrase: ((Message,UInt64) -> Void)? = nil
  var scope:LibraryScope = .all
  var restoringShared = false
  var incoming:[IncomingSteno] = []
  var openIncoming:(String)->Void = { _ in }
  var activeStatus = "Live"
  var openActive:()->Void = {}
  var stopActive: (() -> Void)?
  @ViewState private var renaming: Record?
  @ViewState private var deleting: Record?
  @ViewState private var title = ""
  @EnvironmentObject private var output:TranscriptOutput
  @ViewState private var following = true
  @ViewState private var awayFromEnd = false
  @ViewState private var selected: UInt64?

  private func moments(_ id: UInt64) -> [Moment] {
    var messages = (book.children[id] ?? []).map(\.message)
    if book.active == id { messages += book.pending }
    return Moment.group(messages.sorted { ($0.entry.unixMS, $0.id) < ($1.entry.unixMS, $1.id) }).filter { $0.notice?.fixture != .removed }
  }

  @Environment(\.calendar) private var calendar
  @Environment(\.colorScheme) private var scheme
  @ViewState private var hovered: UInt64?

  private var accent: Color { StageInk.color(0,dark:scheme == .dark) }

  private func day(_ date:Date) -> String {
    if calendar.isDateInToday(date) { return "Today" }
    if calendar.isDateInYesterday(date) { return "Yesterday" }
    let style = Date.FormatStyle.dateTime.weekday(.wide).month(.abbreviated).day()
    return date.formatted(calendar.isDate(date,equalTo:Date(),toGranularity:.year) ? style : style.year())
  }

  private func heading(_ date:Date) -> some View {
    HStack(spacing:10) {
      Text(day(date)).font(.system(size:14,weight:.semibold))
        .foregroundStyle(calendar.isDateInToday(date) ? accent : .primary)
      if calendar.isDateInToday(date) || calendar.isDateInYesterday(date) {
        Text(date,format:.dateTime.month(.abbreviated).day())
          .font(.system(size:13)).foregroundStyle(.secondary)
      }
      Rectangle().fill(.primary.opacity(0.09)).frame(height:1)
    }.padding(.horizontal,10).padding(.top,19).padding(.bottom,3).accessibilityAddTraits(.isHeader)
  }

  func header(_ item: Record) -> some View {
    let open = !selection.enabled && book.expanded.contains(item.id)
    let checked = selection.ids.contains(item.id)
    let duration = item.ms >= 3_600_000 ? clock(item.ms) : String(clock(item.ms).dropFirst(3))
    let secondary = Color.primary.opacity(scheme == .dark ? 0.71 : 0.67)
    let preview = item.preview?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
    return HStack(spacing:4) {
      Button {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if canSelect && !importing && book.active == nil && (selection.enabled || flags.contains(.command) || flags.contains(.shift)) {
          selection.toggle(item.id,among:book.selectable,extending:flags.contains(.shift))
        } else if let openSaved { openSaved(item,.reading(nil)) }
        else { book.toggle(item) }
      } label: {
        HStack(spacing:0) {
          if selection.enabled {
            Image(systemName:checked ? "checkmark.circle.fill" : "circle")
              .font(.title3).foregroundStyle(checked ? accent : .secondary).padding(.trailing,10)
          }
          VStack(alignment:.leading,spacing:4) {
            Text(item.date,style:.time).fontWeight(.medium)
            if !wide && item.ms > 0 { Text(duration).font(.caption) }
          }.monospacedDigit().font(.callout).foregroundStyle(secondary)
            .frame(width:72,alignment:.leading).lineLimit(1).minimumScaleFactor(0.83)
          VStack(alignment:.leading,spacing:5) {
            Text(verbatim:item.text.isEmpty && !preview.isEmpty ? preview : item.title)
              .font(.system(size:wide ? 22 : 18,weight:.medium,design:.serif)).lineLimit(item.text.isEmpty ? 2 : 1)
              .multilineTextAlignment(.leading)
            if !open && !item.text.isEmpty && !preview.isEmpty && preview != item.title {
              Text(verbatim:preview).font(.system(size:14)).foregroundStyle(secondary).lineLimit(1)
            }
            if let names = item.people, !names.isEmpty {
              Text(verbatim:names.joined(separator:", ")).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
          }.frame(maxWidth:.infinity,alignment:.leading)
          if wide && item.ms > 0 {
            HStack(spacing:8) {
              DurationMarks(ms:item.ms)
              Text(duration).font(.callout).monospacedDigit().foregroundStyle(secondary)
            }.fixedSize().padding(.leading,12)
          }
        }.frame(minHeight:48).padding(.vertical,12).contentShape(Rectangle())
      }.buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .help(selection.enabled ? (checked ? "Deselect" : "Select") : "Open transcript")
      if !selection.enabled {
        Button { book.toggle(item) } label: {
          Image(systemName:open ? "chevron.down" : "chevron.right")
            .font(.caption.weight(.medium)).foregroundStyle(open ? accent : Color.secondary)
            .frame(width:28,height:36).contentShape(Rectangle())
        }.buttonStyle(TranscriptRowStyle()).help(open ? "Collapse preview" : "Expand preview")
          .accessibilityLabel(open ? "Collapse preview" : "Expand preview")
        rowActions(item)
      }
    }.padding(.horizontal,10)
      .background(checked ? accent.opacity(0.12) : open ? accent.opacity(0.06) : Color.primary.opacity(hovered == item.id ? 0.055 : 0),in:RoundedRectangle(cornerRadius:11))
      .onHover { inside in
        if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
      }
  }

  @ViewBuilder private func rowActions(_ item:Record) -> some View {
      if let openSaved {
        StageButton(label:"Overview",icon:"text.alignleft",iconOnly:!book.expanded.contains(item.id)) { openSaved(item,.outline) }
          .foregroundStyle(.secondary)
      }
      if wide && !book.expanded.contains(item.id) {
        Button { share(item) } label: {
          Image(systemName:"link").frame(width:32,height:36).contentShape(Rectangle())
        }.buttonStyle(TranscriptRowStyle()).foregroundStyle(.secondary).help("Copy thread link")
          .accessibilityLabel("Copy thread link")
      }
      ActionButton { menu in
        if let openSaved {
          menu.option("Open Transcript") { openSaved(item,.reading(nil)) }
          menu.option("Overview") { openSaved(item,.outline) }
          menu.option("Redact multiple phrases…") { openSaved(item,.trim(nil)) }
        }
        menu.option("Copy thread link…") { share(item) }
        for action in [Action.copyTranscript,.saveText] {
          menu.option(action.label,enabled:!output.busy) {
            output.run(action,on:.local(item.id,item.title))
          }
        }
        menu.addItem(.separator())
        if item.people?.isEmpty == false {
          menu.option("Edit saved labels…") { people(item) }
        }
        menu.option("Rename…") { title = item.text; renaming = item }
        menu.option("Delete transcript…",enabled:book.active != item.id,destructive:true) { deleting = item }
      } label: { Image(systemName: "ellipsis").frame(width:32,height:36).contentShape(Rectangle()) }.foregroundStyle(.secondary).accessibilityLabel("Transcript options").help("Transcript options")
  }

  @ViewBuilder func row(_ item: Record) -> some View {
    if item.kind == "session" && item.id != book.active { header(item) }
    if item.kind == "session" {
      if !selection.enabled && book.expanded.contains(item.id) {
        if book.more.contains(item.id) {
          Button("Load earlier entries") { book.reload(item.id, older: true); following = false }
        }
        let blocks = moments(item.id)
        if blocks.isEmpty {
          if !activeOnly { Text("No speech").foregroundStyle(.secondary) }
        } else {
          TranscriptPage(blocks: blocks, wide: wide, highlight: selected, solo: true,
            edit: { edit($0, item.id) }, redact: { message in
              if let removePhrase { removePhrase(message,item.id) }
              else { book.redact(message.id,parent:item.id) }
            },
            selecting: { following = false }).environment(\.liveNames, ["You"])
              .padding(.horizontal,activeOnly ? 0 : 10)
        }
      }
    } else {
      WrittenNote(message: item.message, edit: { edit(item.message, nil) },
                  delete: true, remove: { deleting = item })
        .background(selected == item.id ? StageInk.accent.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 9))
    }
  }

  private func liveRow(_ title:String, status:String, by:String?, open:@escaping ()->Void) -> some View {
    HStack(spacing:8) {
      Button(action:open) {
        HStack(spacing:0) {
          Label(status,systemImage:status == "Live" ? "waveform" : "pause.fill")
            .font(.callout.weight(.semibold)).foregroundStyle(accent)
            .frame(minWidth:72,alignment:.leading)
          VStack(alignment:.leading,spacing:4) {
            Text(verbatim:title).lineLimit(1).font(.system(size:wide ? 22 : 18,weight:.medium,design:.serif))
            if let by { Text(by).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
          }.frame(maxWidth:.infinity,alignment:.leading)
          Image(systemName:"chevron.right").font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal,10).frame(minHeight:64).contentShape(Rectangle())
      }.buttonStyle(TranscriptRowStyle())
      if by == nil, let stopActive {
        StageButton(label:"Stop",icon:"stop.fill",destructive:true,perform:stopActive)
          .disabled(status == "Finishing").padding(.trailing,10)
      }
    }.background(accent.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
  }

  private func savedRow(_ entry:LibraryItem) -> some View {
    VStack(alignment:.leading,spacing:8) {
      switch entry {
      case .local(let item):
        if item.kind == "session" && book.expanded.contains(item.id) && !selection.enabled {
          VStack(alignment:.leading,spacing:12) {
            row(item)
            Button { book.collapse(item.id) } label: {
              Label("Collapse transcript",systemImage:"chevron.up").font(.callout.weight(.medium))
                .padding(.horizontal,12).frame(height:32).contentShape(Rectangle())
            }.buttonStyle(TranscriptRowStyle()).foregroundStyle(accent).padding(.leading,4)
          }
          .padding(.bottom,8)
          .background(Color.primary.opacity(scheme == .dark ? 0.038 : 0.016),in:RoundedRectangle(cornerRadius:12))
          .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(accent.opacity(0.42),lineWidth:1).allowsHitTesting(false))
          .padding(.vertical,5).id(item.id)
        } else { row(item).id(item.id) }
      case .shared(let item):
        Button { openIncoming(item.id) } label: {
          HStack(spacing:0) {
            Text(entry.date,style:.time).font(.callout.weight(.medium)).monospacedDigit()
              .foregroundStyle(.secondary).frame(width:72,alignment:.leading)
            VStack(alignment:.leading,spacing:5) {
              Text(verbatim:item.title).font(.system(size:wide ? 22 : 18,weight:.medium,design:.serif)).lineLimit(1)
              Label(item.recorder,systemImage:item.locked ? "lock" : "person.2")
                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth:.infinity,alignment:.leading)
            Image(systemName:"chevron.right").font(.caption).foregroundStyle(.secondary)
          }.padding(.horizontal,10).frame(minHeight:72).contentShape(Rectangle())
        }.buttonStyle(TranscriptRowStyle())
      }
    }
  }

  private var saved:[LibraryItem] {
    if selection.enabled { return book.selectable.map(LibraryItem.local) }
    let local = scope == .shared ? [] : book.items.filter { $0.id != book.active }.map(LibraryItem.local)
    let shared = incoming.filter { !$0.live }.map(LibraryItem.shared)
    return (local+shared).sorted { lhs,rhs in
      if case .local(let a) = lhs, case .local(let b) = rhs { return Record.mostRecent(a,b) }
      return lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date > rhs.date
    }
  }

  func locate(_ id: UInt64) -> UInt64 {
    for item in book.items where item.kind == "session" && book.expanded.contains(item.id) {
      if book.children[item.id]?.contains(where: { $0.id == id }) == true {
        return Moment.anchor(for: id, in: moments(item.id))
      }
    }
    return id
  }

  var body: some View {
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 6) {
          if activeOnly {
            if let active = book.active, let item = book.items.first(where: { $0.id == active }) {
              row(item).id(item.id)
            }
          } else {
            if scope != .shared, let active = book.active {
              let title = book.items.first(where:{ $0.id == active })?.text ?? ""
              liveRow(title.isEmpty ? "Untitled Steno" : title,status:activeStatus,by:nil,open:openActive)
            }
            ForEach(incoming.filter { $0.live && !selection.enabled }) { item in
              liveRow(item.title,status:"Live",by:item.recorder) { openIncoming(item.id) }
            }
            let items = saved
            ForEach(Array(items.enumerated()),id:\.element.id) { i, item in
              VStack(alignment:.leading,spacing:8) {
                if i == 0 || !calendar.isDate(items[i-1].date,inSameDayAs:item.date) {
                  heading(item.date)
                }
                savedRow(item)
                if i+1 < items.count && calendar.isDate(items[i+1].date,inSameDayAs:item.date) {
                  Divider().opacity(0.62).padding(.horizontal,10)
                }
              }
            }
            if scope != .shared && book.more.contains(0) {
              Button("Load older items") { book.reload(older: true); following = false }
            }
          }
          Color.clear.frame(height: 1).id("last")
        }.id(book.active).padding(.vertical, activeOnly ? 16 : 6).padding(.trailing, 16)
      }
      // Expanding or collapsing a saved transcript can remove thousands of
      // points of height. Discard the stale viewport along with those pages.
      // New phrases and paging keep the same scroll view.
      .id(activeOnly ? [] : book.expanded)
      .onScrollPhaseChange { _, phase in
        if phase == .interacting { following = false }
        if phase == .idle && !awayFromEnd { following = true }
      }
      .onChange(of: book.active) { _, _ in following = true }
      .onScrollGeometryChange(for: Bool.self) { geometry in
        geometry.contentSize.height - geometry.visibleRect.maxY > 36
      } action: { _, away in
        awayFromEnd = away
        if !away { following = true }
      }
      .onChange(of: book.jump, initial: true) { _, _ in
        guard book.target != nil else { return }
        following = false
        selected = book.target
        if let id = selected { DispatchQueue.main.async { reader.scrollTo(locate(id), anchor: .center); book.target = nil } }
      }
      .onChange(of: book.expanded) { previous, expanded in
        if let active = book.active, previous.contains(active), !expanded.contains(active) {
          selected = nil; following = true
          DispatchQueue.main.async { reader.scrollTo("last", anchor: .bottom) }
        } else if !activeOnly, book.target == nil {
          // A deep search jump can leave LazyVStack's old scroll offset past
          // the end when the document is unloaded. Anchor back to its header.
          let closed = previous.last { !expanded.contains($0) }
          let opened = expanded.last { !previous.contains($0) }
          if let id = opened ?? closed, id != book.active {
            selected = nil
            let jump = book.jump
            DispatchQueue.main.async {
              guard book.jump == jump, book.target == nil, book.items.contains(where:{ $0.id == id }) else { return }
              reader.scrollTo(id, anchor:.top)
            }
          }
        }
      }
      .onChange(of: book.revision, initial: true) { _, _ in
        if activeOnly && following { DispatchQueue.main.async { if following { reader.scrollTo("last", anchor: .bottom) } } }
      }
      .overlay {
        if !activeOnly && restoringShared && scope != .mine &&
            (scope == .shared || (book.active == nil && book.items.isEmpty && !importing)) {
          ProgressView().controlSize(.small).accessibilityLabel("Restoring shared transcripts")
        } else if !activeOnly && scope == .shared && incoming.isEmpty {
          Label("No shared transcripts yet",systemImage:"person.2").foregroundStyle(.secondary)
        } else if !activeOnly && !importing && book.active == nil && book.items.isEmpty && incoming.isEmpty {
          EmptyLibrary()
        }
      }
      .overlay(alignment:.bottomTrailing) {
        if activeOnly && !following && awayFromEnd {
          FollowLive { selected = nil; following = true; reader.scrollTo("last", anchor:.bottom) }
        }
      }
    }
    .alert("Rename transcript", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("Title", text: $title)
      Button("Save") { if let item = renaming { book.rename(item.id, title) } }
      Button("Cancel", role: .cancel) {}
    }
    .alert("Delete this item?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
      Button("Delete", role: .destructive) { if let item = deleting { book.remove(item.id) } }
      Button("Cancel", role: .cancel) {}
    } message: { Text("This permanently removes the selected item from this Mac.") }
  }
}
