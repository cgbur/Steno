import Foundation

// The selected app's serial worker writes resampled playback. Only the mic's
// worker reads it. Absolute sample positions avoid queue jitter and allow us
// to reject stale audio after a tap stops or changes. No work on the HAL thread.
final class PlaybackReference: @unchecked Sendable {
  private let lock = NSLock()
  private var ring = [Float](repeating:0,count:16_000)
  private var start = 0, end = 0
  private var generation = 0
  private var running = false

  func begin(at ms:UInt64) {
    lock.withLock {
      generation &+= 1
      start = Int(ms)*16
      end = start
      running = true
    }
  }
  func stop() {
    lock.withLock {
      running = false
      ring.withUnsafeMutableBufferPointer { $0.initialize(repeating:0) }
    }
  }
  var active: Bool { lock.withLock { running } }
  var latest: Int { lock.withLock { end } }

  func append(_ pcm:UnsafeBufferPointer<Float>) {
    lock.withLock {
      guard running else { return }
      for sample in pcm {
        ring[end % ring.count] = sample
        end += 1
      }
      start = max(start,end-ring.count)
    }
  }

  func read(at position:Int, into frame:inout [Float]) -> Int? {
    lock.withLock {
      guard running, position >= start, position + frame.count <= end else { return nil }
      for i in frame.indices { frame[i] = ring[(position+i) % ring.count] }
      return generation
    }
  }
}

// All mutable DSP state is private to one capture worker. Feed playback
// 30 ms ahead of the matching mic clock so AEC3 can learn a positive
// acoustic delay. A bounded 80 ms queue absorbs callback skew. On gaps
// pass the original mic samples through rather than discarding speech.
final class MicEchoStage {
  private let playback:PlaybackReference
  private var cursor:Int
  private var queued = [Float]()
  private var generation:Int?
  // Output and input devices have independent crystal clocks. Use a slow
  // correction only for sustained skew, never on an individual late callback.
  private var skew = 0
  private var adjustment = 0
  private var processor:OpaquePointer?
  private var render = [Float](repeating:0,count:160)
  private var cleaned = [Float](repeating:0,count:160)
  init(_ reference:PlaybackReference, origin:UInt64) {
    playback = reference
    cursor = Int(origin)*16
  }
  deinit { st_echo_free(processor) }

  private func reset() {
    st_echo_free(processor)
    processor = nil
    generation = nil
  }
  func accept(_ input:UnsafeBufferPointer<Float>, final:Bool) -> [Float] {
    queued.append(contentsOf:input)
    guard playback.active else {
      if processor != nil { reset() }
      skew = 0
      adjustment = 0
      cursor += queued.count
      let raw = queued
      queued = []
      return raw
    }
    var result = [Float]()
    result.reserveCapacity(queued.count)
    let difference = playback.latest - (cursor + adjustment + queued.count)
    if abs(difference) > 560 && abs(difference) < 8000 {
      if skew.signum() != difference.signum() { skew = 0 }
      skew += difference.signum()*input.count
      if abs(skew) >= 16_000 {
        adjustment += difference
        skew = 0
        reset()
      }
    } else { skew = 0 }
    var consumed = 0
    let hold = final ? 0 : 1280
    while queued.count-consumed >= 160+hold {
      let token = playback.read(at:cursor+adjustment+480,into:&render)
      if token != generation {
        reset()
        generation = token
        if token != nil { processor = st_echo_new() }
      }
      let range = consumed..<(consumed+160)
      if let processor, queued.withUnsafeBufferPointer({ mic in
        st_echo_process(processor,render,mic.baseAddress!.advanced(by:consumed),&cleaned)
      }) {
        result.append(contentsOf:cleaned)
      } else {
        if processor != nil { reset() }
        result.append(contentsOf:queued[range])
      }
      cursor += 160
      consumed += 160
    }
    queued.removeFirst(consumed)
    if final {
      result.append(contentsOf:queued)
      queued = []
      reset()
    }
    return result
  }
}
