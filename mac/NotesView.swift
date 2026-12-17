import SwiftUI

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

  func header(_ item: Record) -> some View {
    HStack {
      Button { book.toggle(item) } label: {
        HStack(spacing: 10) {
          Image(systemName: book.expanded.contains(item.id) ? "chevron.down" : "chevron.right").foregroundStyle(.secondary)
          VStack(alignment: .leading, spacing: 4) {
            Text(item.text.isEmpty ? (item.preview ?? item.title) : item.title).font(.system(size:20,weight:.medium,design:.serif)).lineLimit(1)
            if let names = item.people, !names.isEmpty {
              Text(verbatim: names.joined(separator: ", ")).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
          }
          Spacer()
          if book.active != item.id && book.expanded.contains(item.id) { Text(clock(item.ms)).monospacedDigit().foregroundStyle(.secondary) }
          Text(item.date, format: .dateTime.month().day().hour().minute()).font(.callout).foregroundStyle(.secondary)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).help(item.id == book.active ? "Hide live words" : "Toggle transcript")
      Button { share(item) } label: {
        Image(systemName: "link").frame(width: 24, height: 24).contentShape(Rectangle())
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
      } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Transcript options")
    }.padding(.vertical, 8)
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
          TranscriptPage(blocks: blocks, wide: wide, highlight: selected, solo: true,
            edit: { edit($0, item.id) }, redact: { book.redact($0.id, parent: item.id) },
            selecting: { following = false }).environment(\.liveNames, ["You"])
        }
      } else if !item.text.isEmpty {
        Text(item.preview ?? "No speech").foregroundStyle(.secondary).lineLimit(2)
      }
    } else {
      WrittenNote(message: item.message, edit: { edit(item.message, nil) },
                  delete: true, remove: { deleting = item })
        .background(selected == item.id ? Color.accentColor.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 9))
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
        LazyVStack(alignment: .leading, spacing: 12, pinnedViews: [.sectionHeaders]) {
          if activeOnly {
            if let active = book.active, let item = book.items.first(where: { $0.id == active }) {
              row(item).id(item.id)
            }
          } else {
            ForEach(book.items.filter { $0.id != book.active }) { item in
              VStack(alignment: .leading, spacing: 8) {
                row(item)
                Divider().opacity(0.55)
              }.id(item.id)
            }
            if book.more.contains(0) {
              Button("Load older items") { book.reload(older: true); following = false }
            }
          }
          Color.clear.frame(height: 1).id("last")
        }.id(book.active).padding(.vertical, 16).padding(.trailing, 16)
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
          Ink(width: 110, height: 66)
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
