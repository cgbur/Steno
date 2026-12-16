import AVFoundation

struct AudioFailure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

// Confined to one serial queue. A session owns the model and is reused across phrases.
final class DecoderSession {
  private var session: OpaquePointer?
  init() throws {
    guard let path = Bundle.main.path(forResource: "cohere-transcribe-2.0-nano-Q8_0", ofType: "gguf")
    else { throw AudioFailure("Missing speech model. Rebuild Steno with ./build.sh.") }
    var params = transcribe_model_load_params()
    transcribe_model_load_params_init(&params)
    params.backend = TRANSCRIBE_BACKEND_CPU
    try check(transcribe_open(path, &params, nil, &session))
  }

  deinit { transcribe_session_free(session) }

  private func check(_ status: transcribe_status) throws {
    if status != TRANSCRIBE_OK {
      let reason = String(cString: transcribe_status_string(Int32(status.rawValue)))
      throw AudioFailure("Offline transcription failed (\(reason)).")
    }
  }

  func decode(_ samples: [Float]) throws -> String {
    var params = transcribe_run_params()
    transcribe_run_params_init(&params)
    try "en".withCString {
      params.language = $0
      try check(transcribe_run(session, samples, Int32(samples.count), &params))
    }
    guard let text = transcribe_full_text(session) else { throw AudioFailure("No decoder result.") }
    return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

final class VoiceDetector {
  private var model: OpaquePointer?
  private var vad: OpaquePointer?

  init() throws {
    var params = transcribe_model_load_params()
    transcribe_model_load_params_init(&params)
    params.backend = TRANSCRIBE_BACKEND_CPU
    guard let path = Bundle.main.path(forResource: "silero-vad-v6.2-F32", ofType: "gguf"),
      transcribe_model_load_file(path, &params, &model) == TRANSCRIBE_OK,
      transcribe_vad_session_init(model, nil, &vad) == TRANSCRIBE_OK
    else { throw AudioFailure("Couldn’t load the voice detector. Rebuild Steno.") }
  }

  deinit {
    transcribe_vad_session_free(vad)
    transcribe_model_free(model)
  }

  func probability(_ frame: ArraySlice<Float>) throws -> Float {
    let status = frame.withUnsafeBufferPointer {
      transcribe_vad_stream_feed(vad, $0.baseAddress, Int32($0.count))
    }
    guard status == TRANSCRIBE_OK, let score = transcribe_vad_probs(vad)
    else { throw AudioFailure("Voice detection failed.") }
    return score.pointee
  }
}

enum Activity: String {
  case listening = "Listening…"
  case speech = "Speech detected"
  case processing = "Transcribing…"
}

// Process 32 ms windows independently of tap size. Keep 256 ms of leading
// context, split at pauses, and bound uninterrupted speech to 15 seconds.
struct Phrases {
  private var pending: [Float] = []
  private var samples: [Float] = []
  private var voiced = 0
  private var quiet = 0
  private var cursor: UInt64 = 0
  private var onset: UInt64 = 0
  let score: (ArraySlice<Float>) throws -> Float
  let activity: (Activity, UInt64) -> Void
  let emit: ([Float], UInt64) throws -> Void

  mutating func push(_ input: UnsafeBufferPointer<Float>) throws {
    pending.append(contentsOf: input)
    var index = 0
    while index + 512 <= pending.count {
      let frame = pending[index..<(index + 512)]
      let probability = try score(frame)
      samples.append(contentsOf: frame)
      // A stateful detector can stay high into silence after a forced cut.
      // Count evidence only on the current frame, never on pre-roll or padding.
      let hasSpeech = probability >= (voiced == 0 ? 0.5 : 0.35)
        && frame.contains { abs($0) >= 1.0 / 32768 }
      if hasSpeech {
        if voiced == 0 { onset = cursor; activity(.speech, onset) }
        voiced += 1
        quiet = 0
      } else if voiced > 0 {
        quiet += 1
      } else if samples.count > 4096 {
        samples.removeFirst(512)
      }
      cursor += 32
      index += 512
      if quiet >= 18 || (samples.count >= 128000 && quiet >= 6) || samples.count >= 240000 {
        do { try flush() } catch { pending.removeAll(); throw error }
      }
    }
    pending.removeFirst(index)
  }

  mutating func finish() throws {
    samples += pending
    pending.removeAll()
    try flush()
  }

  private mutating func flush() throws {
    defer { samples = []; voiced = 0; quiet = 0 }
    guard voiced > 0 else { return }
    defer { activity(.listening, onset) }
    guard voiced >= 4 else { return }
    samples += repeatElement(0, count: max(0, 8000 - samples.count))
    activity(.processing, onset)
    try emit(samples, onset)
  }
}

final class AudioPipeline {
  private var converter: AVAudioConverter
  private var source: AVAudioFormat
  private(set) var formatChanges = 0
  private let mono = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
  private var phrases: Phrases

  init(_ format: AVAudioFormat, decoder: DecoderSession,
       inference: PhraseQueue? = nil,
       activity: @escaping (Activity, UInt64) -> Void = { _, _ in },
       result: @escaping (String, UInt64) -> Void) throws {
    guard let converter = AVAudioConverter(from: format, to: mono) else {
      throw AudioFailure("Unsupported input format. Select another microphone.")
    }
    source = format
    self.converter = converter
    phrases = Phrases(score: try VoiceDetector().probability, activity: activity) { samples, ms in
      let decode = { result(try decoder.decode(samples), ms) }
      if let inference { try inference.submit(samples, work: decode) }
      else { try decode() }
    }
  }

  func push(_ buffer: AVAudioPCMBuffer) throws {
    // Compare the original source formats, not AVAudioConverter's normalized
    // input description. Flush only the resampler, keeping VAD and phrase time.
    if !source.isEqual(buffer.format) {
      guard let replacement = AVAudioConverter(from: buffer.format, to: mono) else {
        throw AudioFailure("Unsupported audio input. Choose a different mic in Settings.")
      }
      try convert(nil)
      converter = replacement
      source = buffer.format
      formatChanges += 1
    }
    try convert(buffer)
  }

  private func convert(_ buffer: AVAudioPCMBuffer?) throws {
    guard let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 4096)
    else { throw AudioFailure("Couldn’t allocate audio conversion memory.") }
    var next = buffer
    while true {
      var error: NSError?
      let status = converter.convert(to: out, error: &error) { _, state in
        if let input = next {
          next = nil
          state.pointee = .haveData
          return input
        }
        state.pointee = buffer == nil ? .endOfStream : .noDataNow
        return nil
      }
      if let error { throw error }
      if status == .error { throw AudioFailure("Couldn’t convert microphone audio.") }
      try phrases.push(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
      if status != .haveData || out.frameLength == 0 { break }
    }
  }

  func finish() throws {
    do { try convert(nil) }
    catch {
      try phrases.finish()
      throw error
    }
    try phrases.finish()
  }
}
