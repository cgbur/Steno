import SwiftUI
import UniformTypeIdentifiers

// Bind actions to the transcript the user is reading, even if another
// recording is running in the background. No transcript text in menu state.
enum TranscriptSource {
  case local(UInt64,String)
  case shared(Pilot,String,String,String)

  @MainActor static func workspace(_ pilot:Pilot, _ room:String) -> Self? {
    guard let roster = pilot.roster, let vault = pilot.vault, !pilot.contentHeld(room) else { return nil }
    return .shared(pilot,room,roster.me,vault.api)
  }

  @MainActor private func sharedLines() throws -> ([PilotLine],PilotRoster,String) {
    guard case let .shared(pilot,room,me,api) = self,
          let vault = pilot.vault, vault.api == api, let roster = pilot.roster,
          roster.me == me, !pilot.contentHeld(room) else { throw HistoryError.unavailable }
    return (vault.store.lines.values.filter { $0.room == room && $0.readers.contains(me) },roster,room)
  }

  @MainActor var filename:String {
    let title:String
    switch self {
    case .local(_, let name): title = name
    case .shared: title = (try? sharedLines().0.compactMap(\.title).first) ?? ""
    }
    let clean = title.components(separatedBy:CharacterSet(charactersIn:"/:").union(.controlCharacters))
      .joined(separator:"-").trimmingCharacters(in:.whitespacesAndNewlines.union(CharacterSet(charactersIn:".")))
    let base = clean.isEmpty ? "Transcript" : String(clean.prefix(55))
    return base.lowercased().hasSuffix(".txt") ? base : base + ".txt"
  }

  @MainActor func text(timestamps:Bool) async throws -> String {
    // Save resolves the current revision after the panel closes. A redaction
    // that arrived while choosing a folder must not be in the exported file.
    switch self {
    case .local(let id,_):
      return try await Task.detached(priority:.userInitiated) {
        TranscriptCopy.text(try HistoryDB.transcript(id),timestamps:timestamps)
      }.value
    case .shared:
      let (lines,roster,room) = try sharedLines()
      return await Task.detached(priority:.userInitiated) {
        let rows = SharedSpeech(lines:lines,room:room,roster:roster).rows
        return TranscriptCopy.text(rows,timestamps:timestamps)
      }.value
    }
  }
}

@MainActor final class TranscriptOutput: ObservableObject {
  @Published private(set) var busy = false
  @Published private(set) var feedback = ""
  private var clear:Task<Void,Never>?

  enum Destination { case clipboard(NSPasteboard), file(URL) }
  enum Failure: Error { case empty }

  static func write(_ text:String, to destination:Destination) async throws {
    guard !text.isEmpty else { throw Failure.empty }
    switch destination {
    case .clipboard(let board):
      board.clearContents()
      guard board.setString(text,forType:.string) else { throw HistoryError.unavailable }
    case .file(let url):
      try await Task.detached(priority:.userInitiated) {
        try text.write(to:url,atomically:true,encoding:.utf8)
      }.value
    }
  }

  func run(_ action:Action, on source:TranscriptSource) {
    guard !busy, action == .copyTranscript || action == .saveText else { return }
    let window = NSApp.mainWindow ?? NSApp.keyWindow
    busy = true
    clear?.cancel()
    feedback = ""
    Task {
      defer { busy = false }
      let destination:Destination
      if action == .saveText {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = source.filename
        panel.prompt = "Save"
        guard await panel.beginSheetModal(for:window) == .OK, let url = panel.url else { return }
        destination = .file(url)
      } else {
        destination = .clipboard(.general)
      }
      do {
        let value = try await source.text(timestamps:UserDefaults.standard.bool(forKey:TranscriptCopy.timestampsKey))
        try await Self.write(value,to:destination)
        feedback = action == .copyTranscript ? "Transcript copied" : "Text file saved"
      } catch Failure.empty {
        feedback = "No finished text yet"
      } catch {
        feedback = action == .copyTranscript ? "Couldn’t copy transcript" : "Couldn’t save text file"
      }
      clear = Task {
        try? await Task.sleep(for:.seconds(2))
        if !Task.isCancelled { feedback = "" }
      }
    }
  }
}

struct TranscriptButtons: View {
  @EnvironmentObject private var output: TranscriptOutput
  let source:TranscriptSource?
  var body:some View {
    HStack(spacing:0) {
      StageButton(label:"Copy Transcript (⇧⌘C)",icon:Action.copyTranscript.icon,iconOnly:true) {
        if let source { output.run(.copyTranscript,on:source) }
      }
      StageButton(label:"Save as Text… (⇧⌘S)",icon:Action.saveText.icon,iconOnly:true) {
        if let source { output.run(.saveText,on:source) }
      }
    }.disabled(source == nil || output.busy)
  }
}

struct TranscriptMenuTarget: FocusedValueKey {
  typealias Value = (Action) -> Void
}
extension FocusedValues {
  var transcriptAction:TranscriptMenuTarget.Value? {
    get { self[TranscriptMenuTarget.self] }
    set { self[TranscriptMenuTarget.self] = newValue }
  }
}

struct TranscriptCommands: Commands {
  @FocusedValue(\.transcriptAction) private var run
  var body:some Commands {
    CommandGroup(after:.pasteboard) {
      Button(Action.copyTranscript.label) { run?(.copyTranscript) }
        .keyboardShortcut("c",modifiers:[.command,.shift]).disabled(run == nil)
    }
    CommandGroup(after:.saveItem) {
      Button(Action.saveText.label) { run?(.saveText) }
        .keyboardShortcut("s",modifiers:[.command,.shift]).disabled(run == nil)
    }
  }
}
