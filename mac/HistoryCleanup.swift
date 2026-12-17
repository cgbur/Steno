import SwiftUI

struct HistoryCleanup: View {
  @ObservedObject var book: Notebook
  @Environment(\.dismiss) private var dismiss
  @Environment(\.calendar) private var calendar
  @ViewState private var date = Date()
  @ViewState private var all = false
  @ViewState private var ids: [UInt64] = []
  @ViewState private var error = ""
  @ViewState private var confirm = false

  private var cutoff: UInt64 {
    all ? UInt64(Int64.max) : UInt64(max(1,calendar.startOfDay(for:date).timeIntervalSince1970 * 1000))
  }
  private func preview() {
    do {
      guard book.ready, book.active == nil,
            let found = try HistoryDB.call("previewCleanup",before:cutoff).threads else { throw HistoryError.invalid }
      ids = found
      error = ""
    } catch { ids = []; self.error = "Couldn’t load the preview." }
  }
  var body: some View {
    VStack(alignment:.leading,spacing:18) {
      Text("Manage transcripts").font(.system(size:26,weight:.medium,design:.serif))
      Picker("Delete",selection:$all) {
        Text("Started before").tag(false)
        Text("All completed").tag(true)
      }.pickerStyle(.segmented).labelsHidden()
      if !all { DatePicker("Before",selection:$date,in:...Date(),displayedComponents:.date) }
      Text(error.isEmpty ? "\(ids.count) private \(ids.count == 1 ? "transcript" : "transcripts") on this Mac" : error)
        .font(.headline)
      Text("Shared transcripts and active recordings stay untouched.").foregroundStyle(.secondary)
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Delete…",role:.destructive) { confirm = true }.disabled(ids.isEmpty || book.active != nil)
      }
    }.padding(24).frame(width:410)
      .onChange(of:cutoff,initial:true) { preview() }
      .alert("Permanently delete \(ids.count) \(ids.count == 1 ? "transcript" : "transcripts")?",isPresented:$confirm) {
        Button("Cancel",role:.cancel) {}
        Button("Delete",role:.destructive) {
          do { try book.removePreview(ids,before:cutoff); dismiss() }
          catch { ids = []; self.error = "Couldn’t apply this preview. Reopen it to check your library." }
        }
      } message: {
        Text(all ? "This removes all completed private transcripts from this Mac. You can’t undo this." :
          "This removes completed private transcripts started before \(date.formatted(date:.long,time:.omitted)). You can’t undo this.")
      }
  }
}
