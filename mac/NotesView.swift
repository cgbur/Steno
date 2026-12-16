import SwiftUI

struct NotesView: View {
  @ObservedObject var book: Notebook
  let people: (Record) -> Void
  let share: (Record) -> Void
  let captureTitle: String
  let speaking: Bool
  let wide: Bool
  let edit: (Message, UInt64?) -> Void
  @ViewState private var renaming: Record?
  @ViewState private var deleting: Record?
  @ViewState private var title = ""
  @ViewState private var copyError = false
  @ViewState private var following = true
  @ViewState private var awayFromEnd = false
  @ViewState private var visible = Set<UInt64>()
  @ViewState private var seen = Set<UInt64>()
  @ViewState private var selected: UInt64?

  private var liveNotes: [Record] {
    guard let id = book.active else { return [] }
    return (book.children[id] ?? []).filter { $0.kind == "note" }
  }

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
          Image(systemName: "waveform").foregroundStyle(Color.accentColor)
          VStack(alignment: .leading, spacing: 4) {
            Text(item.text.isEmpty ? (item.preview ?? item.title) : item.title).font(.headline).lineLimit(1)
            if let names = item.people, !names.isEmpty {
              Text(verbatim: names.joined(separator: ", ")).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
          }
          Spacer()
          if let count = item.markCount, count > 0 {
            Label(String(count), systemImage: "bookmark.fill").foregroundStyle(Color.accentColor).font(.callout)
          }
          if book.active != item.id && book.expanded.contains(item.id) { Text(clock(item.ms)).monospacedDigit().foregroundStyle(.secondary) }
          Text(item.date, format: .dateTime.month().day().hour().minute()).foregroundStyle(.secondary)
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
        Button("People in Transcript…") { people(item) }
        Button("Rename…") { title = item.text; renaming = item }
        Button("Delete transcript…", role: .destructive) { deleting = item }.disabled(book.active == item.id)
      } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Transcript options")
    }.padding(.vertical, 8)
  }

  @ViewBuilder func row(_ item: Record) -> some View {
    if item.kind == "session" && item.id != book.active { header(item) }
    let marks = book.marks[item.id] ?? []
    if item.id == book.active || book.expanded.contains(item.id) {
      MarkedMoments(phrases: marks.map(\.message)) { phrase in
        if let record = marks.first(where: { $0.id == phrase.id }) { book.reveal(record) }
      } remove: { phrase in book.toggleMark(phrase.id, in: item.id) }
    }
    if item.id == book.active && !book.expanded.contains(item.id) {
      ForEach(liveNotes.reversed().filter { !$0.removed }) { note in
        WrittenNote(message: note.message, edit: { edit(note.message, item.id) },
                    remove: { book.redact(note.id, parent: item.id) }).id(note.id)
      }
    } else if item.kind == "session" {
      if book.expanded.contains(item.id) {
        if book.more.contains(item.id) {
          Button("Load earlier entries") { book.reload(item.id, older: true); following = false }
        }
        let blocks = moments(item.id)
        if blocks.isEmpty {
          if item.id != book.active { Text("No speech").foregroundStyle(.secondary) }
        } else {
          TranscriptPage(blocks: blocks, wide: wide, highlight: selected, solo: true,
            edit: { edit($0, item.id) }, redact: { book.redact($0.id, parent: item.id) },
            marks: Set(marks.map(\.id)), mark: { book.toggleMark($0.id, in: item.id) },
            visibility: { id, shown in
              if shown { seen.insert(id); visible.insert(id) } else { visible.remove(id) }
            }, selecting: { following = false })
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
          if book.more.contains(0) {
            Button("Load older items") { book.reload(older: true); following = false }
          }
          ForEach(book.items.reversed()) { item in
            if item.id == book.active {
              Section {
                VStack(alignment: .leading, spacing: 12) { row(item) }.id(item.id)
              } header: {
                VoiceEntry(title: captureTitle, date: item.date, expanded: book.expanded.contains(item.id),
                           speech: (book.children[item.id] ?? []).reversed().map(\.message), speaking: speaking) {
                  following = true
                  book.toggle(item)
                }.contextMenu {
                  Button("Copy Transcript") {
                    do { TranscriptCopy.copy(try HistoryDB.transcript(item.id)) }
                    catch { copyError = true }
                  }
                }.padding(.vertical, 6).background(Color(nsColor: .windowBackgroundColor))
              }
            } else {
              VStack(alignment: .leading, spacing: 12) { row(item) }.id(item.id)
            }
          }
          Color.clear.frame(height: 1).id("last")
        }.id(book.active).padding(.vertical, 16).padding(.trailing, 16)
      }
      .onScrollPhaseChange { _, phase in
        if phase == .interacting { following = false }
        if phase == .idle && !awayFromEnd { following = true }
      }
      .onChange(of: book.active) { _, _ in following = true; visible.removeAll(); seen.removeAll() }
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
        if following { DispatchQueue.main.async { if following { reader.scrollTo("last", anchor: .bottom) } } }
      }
      .overlay {
        if book.items.isEmpty {
          VStack(spacing: 10) {
            Ink(width: 110, height: 66).padding(.bottom, 8)
            Text("Your first transcript").font(.system(size: 23, weight: .semibold))
            Text("Start with your microphone. Mark a moment with ⌘B or copy a thread link for your agent.")
              .multilineTextAlignment(.center).lineSpacing(3).foregroundStyle(.secondary)
              .frame(maxWidth: 305).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if !following && awayFromEnd {
          Button {
            selected = nil; following = true; reader.scrollTo("last", anchor: .bottom)
          } label: {
            Label(book.active == nil ? "Latest" : "Follow live", systemImage: "arrow.down")
              .font(.callout.weight(.medium))
          }.buttonStyle(.borderless).padding(.vertical, 7)
            .frame(maxWidth: .infinity).background(.background)
        }
      }
      .overlay(alignment: .bottomTrailing) {
        if following, wide, let active = book.active, book.expanded.contains(active), let note = liveNotes.first(where: { !$0.removed }), seen.contains(note.id), !visible.contains(note.id) {
          Button {
            following = false; selected = note.id; reader.scrollTo(locate(note.id), anchor: .center)
          } label: {
            VStack(alignment: .leading) {
              HStack { Text("Latest note").bold(); Text(RelativeDateTimeFormatter().localizedString(for: note.date, relativeTo: Date())); Spacer(); Image(systemName: "arrow.up") }
              Text(verbatim: note.text).lineLimit(3)
            }.padding(12).frame(width: 270).background(.background, in: RoundedRectangle(cornerRadius: 10))
              .shadow(radius: 4)
          }.buttonStyle(.plain).padding(.trailing, 22).padding(.bottom, 8).help("Jump to context")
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
    } message: { Text("This removes the item and any notes inside it from this Mac. Standalone notes are kept when you delete a transcript.") }
  }
}
