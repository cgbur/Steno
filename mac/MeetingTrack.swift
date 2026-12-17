import SwiftUI

// A second, independently drained source. No loopback unless the user
// explicitly picked an application for this meeting.
@MainActor final class MeetingTrack: ObservableObject {
  @Published private(set) var source: MeetingSource?
  @Published private(set) var preparing = false
  @Published private(set) var issue = ""
  let playback = PlaybackReference()
  private var engine: MeetingAudio?
  private var startup: Task<Void, Never>?
  private var shutdown: Task<Void, Never>?

  var pausedSource: MeetingSource?
  var active: Bool { engine != nil }
  var description: String? {
    if !issue.isEmpty { return issue }
    guard let source else { return nil }
    return preparing ? "Connecting to " + source.name + "…" : "Audio from " + source.name
  }

  func start(_ selected: MeetingSource, receive: @escaping (String, UInt64) -> Void) {
    guard engine == nil, shutdown == nil else { return }
    issue = ""
    let tap = MeetingAudio()
    engine = tap
    source = selected
    preparing = true
    startup = Task { [weak self, tap, playback] in
      guard self?.engine === tap, !Task.isCancelled else { return }
      do {
        try await tap.start(selected, reference:playback, onPhrase: { [weak self, weak tap] text, onset in
          guard let tap, self?.engine === tap else { return }
          receive(text,onset)
        }, onFailure: { [weak self, weak tap] message in
          guard let tap, self?.engine === tap else { return }
          self?.issue = "Meeting audio stopped · " + message
          self?.finish {}
        })
        if self?.engine === tap { self?.preparing = false }
      } catch {
        guard self?.engine === tap, !Task.isCancelled else { return }
        self?.issue = "No meeting audio · " + error.localizedDescription
        self?.finish {}
      }
    }
  }

  func finish(_ done: @escaping () -> Void) {
    if let shutdown { Task { await shutdown.value; done() }; return }
    guard let engine else { done(); return }
    let pending = startup
    pending?.cancel()
    shutdown = Task { [self] in
      await engine.stop()
      await pending?.value
      playback.stop()
      self.engine = nil
      source = nil
      preparing = false
      startup = nil
      shutdown = nil
      done()
    }
  }

  func clearIssue() { issue = "" }
}
