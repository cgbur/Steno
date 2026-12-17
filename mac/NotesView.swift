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

struct NotesView: View {
  @ObservedObject var book: Notebook
  let people: (Record) -> Void
  let share: (Record) -> Void
  let wide: Bool
  let edit: (Message, UInt64?) -> Void
  var activeOnly = false
  @ViewState private var renaming: Record?
  @ViewState private var deleting: Record?
  @ViewState private var title = ""
  @ViewState private var copyError = false
  @ViewState private var following = true
  @ViewState private var awayFromEnd = false
  @ViewState private var selected: UInt64?

  private func moments(_ id: UInt64) -> [Moment] {
    var messages = (book.children[id] ?? []).map(\.message)
    if book.active == id { messages += book.pending }
    return Moment.group(messages.sorted { ($0.entry.unixMS, $0.id) < ($1.entry.unixMS, $1.id) })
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
    HStack(spacing:12) {
      Text(day(date)).font(.system(size:13,weight:.semibold)).foregroundStyle(accent)
      Rectangle().fill(.primary.opacity(0.09)).frame(height:1)
    }.padding(.top,16).padding(.bottom,4).accessibilityAddTraits(.isHeader)
  }

  func header(_ item: Record) -> some View {
    let open = book.expanded.contains(item.id)
    let duration = item.ms >= 3_600_000 ? clock(item.ms) : String(clock(item.ms).dropFirst(3))
    let secondary = Color.primary.opacity(scheme == .dark ? 0.71 : 0.67)
    let preview = item.preview?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
    return HStack(spacing:10) {
      Button { book.toggle(item) } label: {
        HStack(spacing:wide ? 18 : 10) {
          VStack(alignment:.leading,spacing:4) {
            Text(item.date,style:.time)
            if !wide && item.ms > 0 { Text(duration).font(.caption) }
          }.monospacedDigit().font(.callout).foregroundStyle(secondary)
            .frame(minWidth:wide ? 80 : 65,alignment:.leading).fixedSize()
          VStack(alignment:.leading,spacing:5) {
            Text(verbatim:item.text.isEmpty && !preview.isEmpty ? preview : item.title)
              .font(.system(size:wide ? 21 : 18,weight:.medium,design:.serif)).lineLimit(item.text.isEmpty ? 2 : 1)
              .multilineTextAlignment(.leading)
            if !open && !item.text.isEmpty && !preview.isEmpty && preview != item.title {
              Text(verbatim:preview).font(.system(size:14)).foregroundStyle(secondary).lineLimit(1)
            }
            if let names = item.people, !names.isEmpty {
              Text(verbatim:names.joined(separator:", ")).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
          }.frame(maxWidth:.infinity,alignment:.leading)
          if wide && item.ms > 0 {
            Text(duration).font(.callout).monospacedDigit().foregroundStyle(secondary).fixedSize()
          }
          Image(systemName:open ? "chevron.down" : "chevron.right")
            .font(.caption.weight(.medium)).foregroundStyle(open ? accent : Color.secondary).frame(width:12)
        }.frame(minHeight:46).padding(.vertical,10).contentShape(Rectangle())
      }.buttonStyle(.plain).help(open ? "Collapse transcript" : "Read transcript")
      Button { share(item) } label: {
        Image(systemName: "link").frame(width: 32, height: 36).contentShape(Rectangle())
      }.buttonStyle(.plain).foregroundStyle(.secondary).help("Copy thread link")
        .accessibilityLabel("Copy thread link")
      Menu {
        Button("Copy Transcript") {
          do { TranscriptCopy.copy(try HistoryDB.transcript(item.id)) }
          catch { copyError = true }
        }
        Divider()
        if item.people?.isEmpty == false {
          Button("Edit saved labels…") { people(item) }
        }
        Button("Rename…") { title = item.text; renaming = item }
        Button("Delete transcript…", role: .destructive) { deleting = item }.disabled(book.active == item.id)
      } label: { Image(systemName: "ellipsis").frame(width:32,height:36).contentShape(Rectangle()) }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Transcript options")
    }.padding(.horizontal,8)
      .background(Color.primary.opacity(hovered == item.id ? 0.065 : open ? 0.04 : 0),in:RoundedRectangle(cornerRadius:12))
      .onHover { inside in
        if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
      }
  }

  @ViewBuilder func row(_ item: Record) -> some View {
    if item.kind == "session" && item.id != book.active { header(item) }
    if item.kind == "session" {
      if book.expanded.contains(item.id) {
        if book.more.contains(item.id) {
          Button("Load earlier entries") { book.reload(item.id, older: true); following = false }
        }
        let blocks = moments(item.id)
        if blocks.isEmpty {
          if !activeOnly { Text("No speech").foregroundStyle(.secondary) }
        } else {
          let meeting = blocks.contains { $0.speech.contains { $0.sourceID == "local-meeting:Meeting audio" } }
          TranscriptPage(blocks: blocks, wide: wide, highlight: selected, solo: !meeting,
            edit: { edit($0, item.id) }, redact: { book.redact($0.id, parent: item.id) },
            selecting: { following = false }).environment(\.liveNames, meeting ? ["Microphone","Meeting audio"] : ["You"])
        }
      }
    } else {
      WrittenNote(message: item.message, edit: { edit(item.message, nil) },
                  delete: true, remove: { deleting = item })
        .background(selected == item.id ? StageInk.accent.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 9))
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
            let items = book.items.filter { $0.id != book.active }
            ForEach(Array(items.enumerated()),id:\.element.id) { i, item in
              VStack(alignment:.leading,spacing:8) {
                if i == 0 || !calendar.isDate(items[i-1].date,inSameDayAs:item.date) {
                  heading(item.date)
                }
                row(item)
              }.id(item.id)
            }
            if book.more.contains(0) {
              Button("Load older items") { book.reload(older: true); following = false }
            }
          }
          Color.clear.frame(height: 1).id("last")
        }.id(book.active).padding(.vertical, activeOnly ? 16 : 6).padding(.trailing, 16)
      }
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
        }
      }
      .onChange(of: book.revision, initial: true) { _, _ in
        if activeOnly && following { DispatchQueue.main.async { if following { reader.scrollTo("last", anchor: .bottom) } } }
      }
      .overlay {
        if book.items.isEmpty {
          StenoWordmark(initial:true).opacity(0.22).accessibilityHidden(true)
        }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if activeOnly && !following && awayFromEnd {
          Button {
            selected = nil; following = true; reader.scrollTo("last", anchor: .bottom)
          } label: {
            Label(book.active == nil ? "Latest" : "Follow live", systemImage: "arrow.down")
              .font(.callout.weight(.medium))
          }.buttonStyle(.borderless).padding(.vertical, 7)
            .frame(maxWidth: .infinity).background(.background)
        }
      }
    }
    .alert("Couldn’t read this transcript", isPresented: $copyError) { Button("OK") {} }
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
