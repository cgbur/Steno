import SwiftUI

struct NotesView: View {
  @ObservedObject var book: Notebook
  let wide: Bool
  let quiet: Bool
  @ViewState private var renaming: Record?
  @ViewState private var deleting: Record?
  @ViewState private var title = ""
  @ViewState private var following = true
  @ViewState private var visible = Set<UInt64>()
  @ViewState private var seen = Set<UInt64>()
  @ViewState private var selected: UInt64?

  private var liveNotes: [Record] {
    guard let id = book.active else { return [] }
    return book.items.filter { $0.kind == "note" && $0.id > id }
  }

  private func moments(_ id: UInt64) -> [Moment] {
    var messages = (book.children[id] ?? []).map(\.message)
    if book.active == id { messages += liveNotes.map(\.message) + book.pending }
    return Moment.group(messages.sorted { ($0.entry.unixMS, $0.id) < ($1.entry.unixMS, $1.id) })
  }

  private var top: [Record] {
    var list = book.items.filter { item in
      guard let id = book.active else { return true }
      return item.id <= id
    }
    if let item = book.activeItem, !list.contains(where: { $0.id == item.id }) { list.insert(item, at: 0) }
    return list
  }

  func header(_ item: Record) -> some View {
    HStack {
      Button { book.toggle(item) } label: {
        HStack(spacing: 10) {
          if book.active != item.id { Image(systemName: book.expanded.contains(item.id) ? "chevron.down" : "chevron.right") }
          Image(systemName: "waveform").foregroundStyle(Color.accentColor)
          Text(item.title).font(.headline).lineLimit(1)
          Spacer()
          if book.active != item.id && book.expanded.contains(item.id) { Text(clock(item.ms)).monospacedDigit().foregroundStyle(.secondary) }
          Text(item.date, format: .dateTime.month().day().hour().minute()).foregroundStyle(.secondary)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).allowsHitTesting(book.active != item.id)
      Menu {
        Button("Rename…") { title = item.text; renaming = item }
        Button("Delete transcript…", role: .destructive) { deleting = item }.allowsHitTesting(book.active != item.id)
      } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Transcript options")
    }.padding(.vertical, 8)
  }

  @ViewBuilder func row(_ item: Record) -> some View {
    if item.kind == "session" {
      header(item)
      if book.expanded.contains(item.id) {
        if book.more.contains(item.id) {
          Button("Load earlier phrases") { book.reload(item.id, older: true); following = false }
        }
        let blocks = moments(item.id)
        if item.id != book.active {
          SpeakerIndex(messages: blocks.flatMap(\.speech)) { id in
            book.target = id
            book.jump = UUID()
          }
        }
        if blocks.isEmpty { Text("No speech yet").foregroundStyle(.secondary) }
        ForEach(blocks) { block in
          TranscriptBlock(moment: block, wide: wide, highlight: selected, redact: { message in
            book.redact(message.id, parent: message.entry.speech ? item.id : nil)
          }, visibility: { id, shown in
            if shown { seen.insert(id); visible.insert(id) } else { visible.remove(id) }
          }).id(block.id)
        }
      } else {
        Text(item.preview ?? "No speech").foregroundStyle(.secondary).lineLimit(2)
      }
    } else {
      HStack(alignment: .top) {
        MessageRow(message: item.message, wide: false, highlighted: selected == item.id,
                   redact: nil).card
        Button { deleting = item } label: { Image(systemName: "trash") }
          .buttonStyle(.plain).foregroundStyle(.secondary).help("Delete note").padding(.top, 12)
      }
    }
  }

  func locate(_ id: UInt64) -> UInt64 {
    for item in top where item.kind == "session" && book.expanded.contains(item.id) {
      if let match = moments(item.id).first(where: { $0.contains(id) }) { return match.id }
    }
    return id
  }

  var body: some View {
    ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 12) {
          if book.more.contains(0) {
            Button("Load older items") { book.reload(older: true); following = false }
          }
          ForEach(top.reversed()) { item in
            VStack(alignment: .leading, spacing: 12) {
              row(item)
            }.id(item.id)
          }
          Color.clear.frame(height: 1).id("last")
        }.padding(.vertical, 16)
      }
      .onScrollPhaseChange { _, phase in
        if phase == .interacting || phase == .tracking { following = false }
      }
      .onChange(of: book.active) { _, _ in following = true; visible.removeAll(); seen.removeAll() }
      .onChange(of: quiet) { _, hidden in
        if !hidden && following { reader.scrollTo("last", anchor: .bottom) }
      }
      .onChange(of: book.jump) { _, _ in
        following = false
        selected = book.target
        if let id = selected { DispatchQueue.main.async { reader.scrollTo(locate(id), anchor: .center) } }
      }
      .onChange(of: book.revision, initial: true) { _, _ in
        if following && !quiet { DispatchQueue.main.async { reader.scrollTo("last", anchor: .bottom) } }
      }
      .overlay {
        if book.items.isEmpty {
          VStack(spacing: 10) {
            Image(systemName: "note.text").font(.largeTitle).foregroundStyle(Color.accentColor)
            Text("My Notes").font(.title2.bold())
            Text("Type a note or start a transcript. Both stay on this Mac.").foregroundStyle(.secondary)
          }
        }
      }
      .overlay(alignment: .bottomTrailing) {
        if !following {
          Button(book.active == nil ? "Latest" : "Follow live") {
            selected = nil; following = true; reader.scrollTo("last", anchor: .bottom)
          }.buttonStyle(.borderedProminent).padding(6)
        } else if wide, let note = liveNotes.first(where: { !$0.removed }), seen.contains(note.id), !visible.contains(note.id) {
          Button {
            following = false; selected = note.id; reader.scrollTo(locate(note.id), anchor: .center)
          } label: {
            VStack(alignment: .leading) {
              HStack { Text("Latest note").bold(); Text(RelativeDateTimeFormatter().localizedString(for: note.date, relativeTo: Date())); Spacer(); Image(systemName: "arrow.up") }
              Text(verbatim: note.text).lineLimit(3)
            }.padding(12).frame(width: 290).background(.background, in: RoundedRectangle(cornerRadius: 10))
              .shadow(radius: 4)
          }.buttonStyle(.plain).padding(5).help("Jump to context")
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
    } message: { Text("This permanently removes it from this Mac. Independent notes are kept when you delete a transcript.") }
  }
}
