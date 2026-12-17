import AVFoundation

func checkAudio(_ paths: [String]) throws {
  precondition(paths.count == 2 || paths.count == 3)
  let budget = AudioBudget(seconds: 6, bytes: 24 * 1024 * 1024)
  for _ in 0..<3000 { precondition(budget.reserve(duration: 64.0 / 48000, size: 1536)) }
  precondition(!budget.reserve(duration: 3, size: 1))
  precondition(!budget.reserve(duration: 0.1, size: 24 * 1024 * 1024))
  // Force continuous speech independently of Silero to exercise the hard cap.
  var lengths: [Int] = []
  var continuous = Phrases(score: { _ in 1 }, activity: { _, _ in }) { pcm, _ in
    lengths.append(pcm.count)
  }
  try [Float](repeating: 0.25, count: 320000).withUnsafeBufferPointer { try continuous.push($0) }
  try continuous.finish()
  precondition(lengths.count == 2 && lengths.max()! <= 240512 && lengths.reduce(0, +) == 320000)

  // Simulate a detector stuck high after the hard cut, with a partial
  // buffer left on Stop. Neither pre-roll nor silence should become a phrase.
  var saved: [UInt64] = []
  var detected: [UInt64] = []
  var tail = Phrases(score: { _ in 1 }, activity: { phase, ms in
    if phase == .speech { detected.append(ms) }
  }) { _, ms in saved.append(ms) }
  let chunk = 469 * 512
  try [Float](repeating: 0.03, count: chunk * 12).withUnsafeBufferPointer { try tail.push($0) }
  try [Float](repeating: 0, count: 6 * 512).withUnsafeBufferPointer { try tail.push($0) }
  try [Float](repeating: 0.000001, count: 8 * 512 + 133).withUnsafeBufferPointer { try tail.push($0) }
  try tail.finish()
  try tail.finish()
  precondition(saved.count == 12 && detected == saved)
  precondition(saved == (0..<12).map { UInt64($0 * 469 * 32) })
  print("Twelve forced chunks, silent tail, partial frame and repeated stop passed")

  let decoder = try DecoderSession()
  let files = try paths.prefix(2).map { try AVAudioFile(forReading: URL(fileURLWithPath: $0)) }
  let format = files[0].processingFormat
  var results: [String] = []
  var start = Date()
  let mic = Microphone()
  let origin = st_ms()
  if paths.count == 3 { try checkEcho(paths) }
  let stress = format.sampleRate == 48000
  let queue = PhraseQueue { error in fatalError(error) }
  let gate = DispatchSemaphore(value: 0)
  var completed: [(String, UInt64)] = []
  if stress {
    try queue.submit([0]) { precondition(gate.wait(timeout: .now() + 30) == .success) }
  }
  let stream = try AudioPipeline(format, decoder: decoder, inference: stress ? queue : nil, activity: { state, offset in
    mic.update(state, origin + offset)
    if state == .speech {
      precondition(Entry.read().last?.pending == true)
      if Entry.read().count == 1 { st_add("Typed while speaking", false, 0) }
    }
    if state == .processing { start = Date() }
  }) { text, offset in
    if stress { completed.append((text, offset)); return }
    let label = results.isEmpty ? "Maya (Samantha)" : "Leo (Eddy)"
    print("Synthetic \(label), onset \(offset) ms, decode \(Int(-start.timeIntervalSinceNow * 1000)) ms: \(text)")
    results.append(text.lowercased())
    mic.commit(text, origin + offset)
  }
  func replay(_ buffer: AVAudioPCMBuffer) throws {
    let format = buffer.format
    let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(format.sampleRate)),
      presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    let sample = try CMSampleBuffer(dataBuffer: nil, formatDescription: format.formatDescription,
      numSamples: Int(buffer.frameLength), sampleTimings: [timing],
      sampleSizes: [Int(format.streamDescription.pointee.mBytesPerFrame)])
    try sample.setDataBuffer(fromAudioBufferList: buffer.audioBufferList)
    try stream.push(microphonePCM(sample))
  }
  let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate))!
  silence.frameLength = silence.frameCapacity
  for channel in 0..<Int(format.channelCount) {
    silence.floatChannelData![channel].initialize(repeating: 0, count: Int(silence.frameLength))
  }
  for _ in 0..<3 { try replay(silence) }
  precondition(results.isEmpty && Entry.read().isEmpty)
  func read(_ file: AVAudioFile, until end: AVAudioFramePosition) throws {
    while file.framePosition < end {
      let format = file.processingFormat
      let capacity = AVAudioFrameCount(min(stress ? 64 : 1024, end - file.framePosition))
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)!
      try file.read(into: buffer)
      precondition(buffer.frameLength > 0)
      try replay(buffer)
    }
  }
  for (index, file) in files.enumerated() {
    precondition(file.length > 0 && file.processingFormat == format)
    if index == 0 && paths.count == 3 {
      // Same utterance. Change from headset-like mono to interleaved
      // stereo at exactly one second, then back during the pause.
      try read(file, until: AVAudioFramePosition(format.sampleRate))
      let other = try AVAudioFile(forReading: URL(fileURLWithPath: paths[2]),
                                  commonFormat: .pcmFormatInt16, interleaved: true)
      other.framePosition = AVAudioFramePosition(other.processingFormat.sampleRate)
      try read(other, until: other.length)
    } else {
      try read(file, until: file.length)
    }
    if index == 0 {
      try replay(silence)
      precondition(results.count == (stress ? 0 : 1))
    }
  }
  precondition(results.count == (stress ? 0 : 1))
  try stream.finish()
  if stress {
    precondition(Entry.read().filter(\.pending).count == 2)
    gate.signal()
    queue.drain()
    for (text, offset) in completed {
      results.append(text.lowercased())
      mic.commit(text, origin + offset)
    }
    precondition(completed.count == 2 && completed[0].1 < completed[1].1)
    print("64-frame delayed decode, two pending, interleaving, drain passed. Peak ms:", queue.budget.highWaterMS)
  }
  precondition(results == ["the quick brown fox jumps over the lazy dog.", "the train leaves tomorrow morning."])
  let rows = Entry.read()
  precondition(rows.map(\.speech) == [true, false, true] && !rows.contains(where: \.pending))
  precondition(rows.filter(\.speech).map { $0.text.lowercased() } == results)
  precondition(stream.formatChanges == (paths.count == 3 ? 2 : 0))
  print("Format changes: \(stream.formatChanges). Silence, pause split, stop flush and Rust timeline passed")
  if stress { try checkThreeChannel(files, decoder: decoder) }
}

// Simulate raw capture on a three-channel laptop with no channel-layout
// metadata. Only channel three carries speech, so silently dropping it fails.
private func checkThreeChannel(_ files: [AVAudioFile], decoder: DecoderSession) throws {
  let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3)!
  let planar = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                             interleaved: false, channelLayout: layout)
  let packed = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000,
                             interleaved: true, channelLayout: layout)
  var stream: AudioPipeline?
  var results: [String] = []
  func inject(_ pcm: AVAudioPCMBuffer) throws {
    var asbd = pcm.format.streamDescription.pointee
    var description: CMAudioFormatDescription?
    guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
        magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description) == noErr,
        let description else { throw AudioFailure("Couldn’t simulate microphone format.") }
    let sample = try CMSampleBuffer(dataBuffer: nil, formatDescription: description,
      numSamples: Int(pcm.frameLength), sampleTimings: [CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)],
      sampleSizes: [Int(asbd.mBytesPerFrame)])
    try sample.setDataBuffer(fromAudioBufferList: pcm.audioBufferList)
    let input = try microphonePCM(sample)
    if stream == nil {
      stream = try AudioPipeline(input.format, decoder: decoder) { text, _ in results.append(text.lowercased()) }
    }
    try stream?.push(input)
  }
  for (i, file) in files.enumerated() {
    file.framePosition = 0
    let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 512)!
    let pcm = AVAudioPCMBuffer(pcmFormat: i == 0 ? planar : packed, frameCapacity: 512)!
    while file.framePosition < file.length {
      try file.read(into: src)
      pcm.frameLength = src.frameLength
      for n in 0..<Int(src.frameLength) {
        let value = src.floatChannelData![0][n]
        if let dst = pcm.floatChannelData {
          dst[0][n] = 0
          dst[1][n] = 0
          dst[2][n] = value
        } else if let dst = pcm.int16ChannelData {
          dst[0][3*n] = 0
          dst[0][3*n+1] = 0
          dst[0][3*n+2] = Int16(clamping: Int(value * 32768))
        }
      }
      try inject(pcm)
    }
    // Change input layout while the decoder still owes the final phrase.
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: i == 0 ? 1 : 2)!
    let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
    silence.frameLength = silence.frameCapacity
    for c in 0..<Int(format.channelCount) {
      silence.floatChannelData![c].initialize(repeating: 0, count: Int(silence.frameLength))
    }
    for _ in 0..<10 { try inject(silence) }
  }
  try stream?.finish()
  precondition(results == ["the quick brown fox jumps over the lazy dog.", "the train leaves tomorrow morning."])
  print("48 kHz capture passed: three-channel planar Float32 → mono → three-channel interleaved Int16 → stereo")
}

// Keep a genuine short closing phrase. Never filter words by their spelling.
func checkClosingPhrase(_ path: String) throws {
  let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
  let format = file.processingFormat
  let decoder = try DecoderSession()
  var results: [String] = []
  // Even if stale streaming state passes four noisy frames through the
  // first gate, a fresh detector should stop them before recognition.
  var seed:UInt32 = 15
  let noise:[Float] = (0..<(4*512)).map { _ in
    seed = seed &* 1664525 &+ 1013904223
    return (Float(seed)/2147483648-1)*0.003
  }
  var dropped = 0
  var falseStart = Phrases(score:{ _ in 1 },activity:{ _,_ in }) { samples,_ in
    let text = try decoder.decode(samples)
    precondition(text.isEmpty)
    dropped += 1
  }
  for _ in 0..<3 {
    try noise.withUnsafeBufferPointer { try falseStart.push($0) }
    try [Float](repeating:0,count:18*512).withUnsafeBufferPointer { try falseStart.push($0) }
  }
  try falseStart.finish()
  precondition(dropped == 3)
  print("Rejected three short noise clips after a simulated false speech trigger")
  let audio = try AudioPipeline(format, decoder: decoder) { text, _ in results.append(text) }
  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))!
  try file.read(into: pcm)
  try audio.push(pcm)
  let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4093)!
  silence.frameLength = silence.frameCapacity
  for channel in 0..<Int(format.channelCount) {
    silence.floatChannelData![channel].initialize(repeating: 0, count: Int(silence.frameLength))
  }
  for _ in 0..<20 { try audio.push(silence) }
  try audio.finish()
  let words = results.map { $0.lowercased().filter { $0.isLetter } }
  guard words == ["thankyou"] else { throw AudioFailure("Expected one spoken closing phrase, got \(results)") }
  print("One spoken thank you survived trailing silence and stop")
}
