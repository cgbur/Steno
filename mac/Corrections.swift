import SwiftUI

struct Correction: Identifiable {
  let room: Room
  let message: Message
  let parent: UInt64?
  var sharedLine: PilotLine? = nil
  var id: UInt64 { message.id }
}

extension Message {
  func corrected(_ text: String) -> Message? {
    guard canRedact, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return Message(entry: Entry(id: id, ms: entry.ms, unixMS: entry.unixMS,
      pending: false, text: text, speech: entry.speech), author: author)
  }
}

struct CorrectionSheet: View {
  let correction: Correction
  var maxBytes: Int? = nil
  var shared = false
  let save: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @ViewState private var text = ""
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(correction.message.entry.speech ? "Edit phrase" : "Edit message").font(.title2.bold())
      if shared { Text("Changes sync to everyone with access.").foregroundStyle(.secondary) }
      else if correction.room == .solo { Text("Only this Mac").foregroundStyle(.secondary) }
      TextEditor(text: $text).focused($focused).font(.body).frame(height: 118)
        .padding(8).background(.background, in: RoundedRectangle(cornerRadius: 8))
      if let maxBytes, text.utf8.count > maxBytes {
        Text("Shorten this phrase to fit the 1,024-byte limit.").foregroundStyle(.orange)
      }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save") { save(text.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }
          .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.utf8.count > (maxBytes ?? Int.max))
          .keyboardShortcut(.defaultAction)
      }
    }.padding(22).frame(width: 450)
      .onAppear { text = correction.message.entry.text; focused = true }
  }
}

struct MessageOptions: View {
  let edit: () -> Void
  let remove: () -> Void
  var standalone = false
  var body: some View {
    ActionButton { menu in
      menu.option("Edit…",run:edit)
      menu.addItem(.separator())
      menu.option(standalone ? "Delete note…" : "Redact",destructive:true,run:remove)
    } label: { Image(systemName: "ellipsis").frame(width: 22, height: 16) }
      .accessibilityLabel("Message options").help("Message options")
  }
}
