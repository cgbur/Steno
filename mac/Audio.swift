import AVFoundation
import Accelerate

struct AudioFailure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

// Confined to one serial queue. A session owns the model and is reused across phrases.
final class DecoderSession {
  private var session: OpaquePointer?
  convenience init() throws {
    try self.init(model: ModelStore.decoderURL())
  }

  static func checkDownloadedModel(_ url: URL) throws {
    _ = try DecoderSession(model: url)
  }

  private init(model: URL) throws {
    var params = transcribe_model_load_params()
    transcribe_model_load_params_init(&params)
    params.backend = TRANSCRIBE_BACKEND_CPU
    try check(transcribe_open(model.path, &params, nil, &session))
  }

  deinit { transcribe_session_free(session) }

  private func check(_ status: transcribe_status) throws {
    if status != TRANSCRIBE_OK {
      let reason = String(cString: transcribe_status_string(Int32(status.rawValue)))
      throw AudioFailure("Offline transcription failed (\(reason)).")
    }
  }

  // The streaming detector can carry speech confidence over a chunk boundary.
  // Recheck short candidates in isolation on the decoder queue. A rejected
  // phrase still completes its pending slot, just like an empty ASR result.
  private var verifier: VoiceDetector?

  func decode(_ samples: [Float]) throws -> String {
    if samples.count <= 32_000 {
      if verifier == nil { verifier = try VoiceDetector() }
      guard try verifier?.confirmsSpeech(samples) == true else { return "" }
    }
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

  convenience init() throws {
    try self.init(model: ModelStore.detectorURL())
  }

  static func checkDownloadedModel(_ url: URL) throws {
    _ = try VoiceDetector(model: url)
  }

  private init(model url: URL) throws {
    var params = transcribe_model_load_params()
    transcribe_model_load_params_init(&params)
    params.backend = TRANSCRIBE_BACKEND_CPU
    guard transcribe_model_load_file(url.path, &params, &model) == TRANSCRIBE_OK,
          transcribe_vad_session_init(model, nil, &vad) == TRANSCRIBE_OK
    else { throw AudioFailure("Couldn’t load the voice detector.") }
  }

  deinit {
    transcribe_vad_session_free(vad)
    transcribe_model_free(model)
  }

  func confirmsSpeech(_ samples: [Float]) throws -> Bool {
    transcribe_vad_stream_reset(vad)
    var confident = 0
    for start in stride(from:0,to:samples.count,by:512) where start + 512 <= samples.count {
      let frame = samples[start..<(start+512)]
      if try probability(frame) >= 0.5 && frame.contains(where:{ abs($0) >= 1.0 / 32768 }) {
        confident += 1
        if confident == 3 { return true }
      }
    }
    return false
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

// Arrays with three or more channels are discrete mic feeds. Let Core Audio
// unpack samples without a channel mix, then pick one feed before resampling.
// Averaging an array can cancel speech if its elements are out of phase.
private struct MicChannels {
  let input: AVAudioFormat
  let output: AVAudioFormat
  private let unpack: AVAudioConverter?
  private var power: [Float] = []
  private var selected = 0

  init(_ format: AVAudioFormat) throws {
    input = format
    guard format.channelCount > 2 else {
      output = format
      unpack = nil
      return
    }
    guard let layout = format.channelLayout,
          let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1)
    else { throw AudioFailure("Invalid microphone channel layout.") }
    let planar = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channelLayout: layout)
    if format.isEqual(planar) { unpack = nil }
    else if let converter = AVAudioConverter(from: format, to: planar) { unpack = converter }
    else { throw AudioFailure("Unsupported multichannel microphone format.") }
    power = Array(repeating: 0, count: Int(format.channelCount))
    output = mono
  }

  mutating func prepare(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
    guard !power.isEmpty else { return buffer }
    let pcm: AVAudioPCMBuffer
    if let unpack {
      guard let scratch = AVAudioPCMBuffer(pcmFormat: unpack.outputFormat, frameCapacity: buffer.frameLength)
      else { throw AudioFailure("Couldn’t allocate microphone conversion memory.") }
      try unpack.convert(to: scratch, from: buffer)
      pcm = scratch
    } else { pcm = buffer }
    guard let samples = pcm.floatChannelData, pcm.frameLength == buffer.frameLength,
          let mono = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: pcm.frameLength),
          let destination = mono.floatChannelData?[0]
    else { throw AudioFailure("Couldn’t read microphone channels.") }
    // Smooth over 80 ms and require a 6 dB lead to avoid switching between
    // similarly loud elements on every packet. Silence decays the old choice.
    let weight = Float(1 - exp(-Double(pcm.frameLength) / (input.sampleRate * 0.08)))
    var best = selected
    for i in power.indices {
      var energy: Float = 0
      vDSP_measqv(samples[i], 1, &energy, vDSP_Length(pcm.frameLength))
      power[i] += weight * ((energy.isFinite ? energy : 0) - power[i])
      if power[i] > power[best] { best = i }
    }
    if power[best] > power[selected] * 4 { selected = best }
    mono.frameLength = pcm.frameLength
    destination.update(from: samples[selected], count: Int(pcm.frameLength))
    return mono
  }
}

final class AudioPipeline {
  private var converter: AVAudioConverter
  private var channels: MicChannels
  private(set) var formatChanges = 0
  private let mono = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
  private var phrases: Phrases
  // Both hooks run on the respective serial workers after resampling,
  // before any VAD chunking or recognition.
  var observePlayback: ((UnsafeBufferPointer<Float>) -> Void)?
  var cleanMicrophone: ((UnsafeBufferPointer<Float>, Bool) -> [Float])?

  init(_ format: AVAudioFormat, decoder: DecoderSession,
       inference: PhraseQueue? = nil,
       activity: @escaping (Activity, UInt64) -> Void = { _, _ in },
       result: @escaping (String, UInt64) -> Void) throws {
    let channels = try MicChannels(format)
    guard let converter = AVAudioConverter(from: channels.output, to: mono) else {
      throw AudioFailure("Unsupported input format. Select another microphone.")
    }
    self.channels = channels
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
    if !channels.input.isEqual(buffer.format) {
      let next = try MicChannels(buffer.format)
      guard let replacement = AVAudioConverter(from: next.output, to: mono) else {
        throw AudioFailure("Unsupported audio input. Choose a different mic in Settings.")
      }
      try convert(nil)
      converter = replacement
      channels = next
      formatChanges += 1
    }
    try convert(channels.prepare(buffer))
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
      let pcm = UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))
      observePlayback?(pcm)
      if let cleanMicrophone {
        try cleanMicrophone(pcm,false).withUnsafeBufferPointer { try phrases.push($0) }
      } else { try phrases.push(pcm) }
      if status != .haveData || out.frameLength == 0 { break }
    }
  }

  func finish() throws {
    var failure: Error?
    do { try convert(nil) } catch { failure = error }
    if let cleanMicrophone {
      let tail = cleanMicrophone(UnsafeBufferPointer(start:nil,count:0),true)
      try tail.withUnsafeBufferPointer { try phrases.push($0) }
    }
    try phrases.finish()
    if let failure { throw failure }
  }
}
