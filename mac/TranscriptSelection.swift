import SwiftUI

struct TranscriptSelection: Equatable {
  var enabled = false
  var ids = Set<UInt64>()
  private var anchor:UInt64?

  mutating func toggle(_ id:UInt64, among rows:[Record], extending:Bool) {
    guard let end = rows.firstIndex(where:{ $0.id == id }) else { return }
    enabled = true
    if extending, let start = rows.firstIndex(where:{ $0.id == anchor }) {
      ids.formUnion(rows[min(start,end)...max(start,end)].map(\.id))
    } else {
      if !ids.insert(id).inserted { ids.remove(id) }
      anchor = id
    }
  }

  mutating func toggleAll(_ rows:[Record]) {
    enabled = true
    anchor = nil
    let available = Set(rows.map(\.id))
    ids = ids == available ? [] : available
  }

  // Render one transcript at a time on the copy worker. Do not expand pages
  // in the UI or put partial results on the pasteboard.
  static func text(_ rows:[Record], timestamps:Bool) throws -> String {
    var output = ""
    for row in rows {
      try Task.checkCancellation()
      let body = TranscriptCopy.text(try HistoryDB.transcript(row.id),timestamps:timestamps)
      let date = row.date.formatted(date:.abbreviated,time:.shortened)
      if !output.isEmpty { output += "\n\n———\n\n" }
      output += row.text.isEmpty ? date : row.text + " · " + date
      if !body.isEmpty { output += "\n\n" + body }
    }
    return output
  }
}

struct DeselectAllButton: View {
  let action: () -> Void
  @ViewState private var hovered = false

  var body: some View {
    Button(action:action) {
      HStack(spacing:7) {
        Text("Deselect all").font(.callout.weight(.medium))
        Text("⇧⌘A").font(.caption.weight(.medium)).foregroundStyle(.secondary).accessibilityHidden(true)
      }.fixedSize().padding(.horizontal,10).frame(height:28)
        .background(.primary.opacity(hovered ? 0.13 : 0.065),in:Capsule()).contentShape(Capsule())
    }.buttonStyle(.plain).keyboardShortcut("a",modifiers:[.command,.shift])
      .onHover { hovered = $0 }
  }
}

struct SelectionBar: View {
  @ObservedObject var book:Notebook
  @Binding var selection:TranscriptSelection
  @ViewState private var confirm:[UInt64] = []
  @ViewState private var issue = ""
  @ViewState private var copying = false

  var body:some View {
    let rows = book.selectable
    let subset = rows.filter { selection.ids.contains($0.id) }
    HStack(spacing:12) {
      Button(book.more.contains(0) ? "Select loaded" : "Select all") {
        selection.toggleAll(rows)
      }.foregroundStyle(StageInk.accent).disabled(subset.count == rows.count)
      if !subset.isEmpty {
        DeselectAllButton { selection = TranscriptSelection(); selection.enabled = true }
      }
      Text("\(subset.count) selected").foregroundStyle(.secondary).monospacedDigit()
      Spacer()
      Button { copying = true } label: {
        Label(copying ? "Copying…" : "Copy",systemImage:"doc.on.doc")
      }.disabled(subset.isEmpty)
      Button(role:.destructive) { confirm = subset.map(\.id) } label: {
        Label("Delete",systemImage:"trash").foregroundStyle(subset.isEmpty ? Color.secondary : Color.red)
      }.disabled(subset.isEmpty)
    }.buttonStyle(.plain).font(.callout.weight(.medium))
      .padding(.horizontal,12).frame(height:40)
      .background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:10))
      .padding(.trailing,16).padding(.top,10).padding(.bottom,8).disabled(copying)
      .task(id:copying) {
        guard copying else { return }
        defer { copying = false }
        let revision = book.revision
        let timestamps = UserDefaults.standard.bool(forKey:TranscriptCopy.timestampsKey)
        let work = Task.detached(priority:.userInitiated) {
          try TranscriptSelection.text(subset,timestamps:timestamps)
        }
        do {
          let value = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
          guard !Task.isCancelled, selection.enabled else { return }
          guard revision == book.revision, selection.ids == Set(subset.map(\.id)) else {
            issue = "The selection changed. Select the transcripts again before copying."
            return
          }
          NSPasteboard.general.clearContents()
          guard NSPasteboard.general.setString(value,forType:.string) else { throw HistoryError.unavailable }
          selection = TranscriptSelection()
        } catch { if !Task.isCancelled { issue = "Couldn’t copy these transcripts." } }
      }
      .alert("Delete \(confirm.count) \(confirm.count == 1 ? "transcript" : "transcripts") from this Mac?",
             isPresented:Binding(get:{ !confirm.isEmpty },set:{ if !$0 { confirm = [] } }),presenting:confirm) { ids in
        Button("Delete",role:.destructive) {
          do {
            try book.removeSelected(ids)
            selection = TranscriptSelection()
          } catch { issue = "The selection changed. No transcripts were deleted." }
        }
        Button("Cancel",role:.cancel) {}
      } message: { _ in
        Text("This permanently deletes the selected local copies. Shared copies stay available.")
      }
      .alert("Selection unavailable",isPresented:Binding(get:{ !issue.isEmpty },set:{ if !$0 { issue = "" } })) {
        Button("OK") {}
      } message: { Text(issue) }
  }
}

extension Record {
  static func mostRecent(_ lhs:Record,_ rhs:Record)->Bool {
    (lhs.unixMS,lhs.id) > (rhs.unixMS,rhs.id)
  }
}

extension Notebook {
  var selectable:[Record] { items.filter { $0.kind == "session" && $0.id != active }.sorted(by:Record.mostRecent) }
}
