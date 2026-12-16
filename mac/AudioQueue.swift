import Foundation

// Account for samples and per-buffer overhead. A 64-frame interface and a
// 1024-frame interface get the same time budget under ordinary PCM formats.
final class AudioBudget {
  private let lock = NSLock()
  private let seconds: Double
  private let bytes: Int
  private var used = 0.0
  private var memory = 0
  private var peak = 0.0
  var highWaterMS: Int { lock.withLock { Int(peak * 1000) } }

  init(seconds: Double, bytes: Int) {
    self.seconds = seconds
    self.bytes = bytes
  }

  func reserve(duration: Double, size: Int) -> Bool {
    lock.withLock {
      guard duration > 0, used + duration <= seconds, memory + size <= bytes else { return false }
      used += duration
      memory += size
      peak = max(used, peak)
      return true
    }
  }

  func release(duration: Double, size: Int) {
    lock.withLock {
      used = max(0, used - duration)
      memory -= size
    }
  }
}

// One model, one serial decoder. Only stop/flush waits for this queue.
final class PhraseQueue {
  private let queue = DispatchQueue(label: "steno.inference", qos: .userInitiated)
  let budget = AudioBudget(seconds: 60, bytes: 5 * 1024 * 1024)
  private let failure: (String) -> Void

  init(failure: @escaping (String) -> Void) { self.failure = failure }

  func submit(_ samples: [Float], work: @escaping () throws -> Void) throws {
    let duration = Double(samples.count) / 16000
    let size = samples.count * MemoryLayout<Float>.size + 1024
    guard budget.reserve(duration: duration, size: size) else {
      throw AudioFailure("Decoder backlog reached its limit. Capture stopped at an audio gap. Please repeat the last phrase.")
    }
    queue.async { [self] in
      defer { budget.release(duration: duration, size: size) }
      do { try work() } catch { failure(error.localizedDescription) }
    }
  }

  func drain() { queue.sync {} }
}
