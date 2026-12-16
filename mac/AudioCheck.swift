import AVFoundation

func checkAudio(_ paths: [String]) throws {
  precondition(paths.count == 2)
  // Force continuous speech independently of Silero to exercise the hard cap.
  var lengths: [Int] = []
  var continuous = Phrases(score: { _ in 1 }, activity: { _, _ in }) { pcm, _ in
    lengths.append(pcm.count)
  }
  try [Float](repeating: 0.25, count: 320000).withUnsafeBufferPointer { try continuous.push($0) }
  try continuous.finish()
  precondition(lengths.count == 2 && lengths.max()! <= 240512 && lengths.reduce(0, +) == 320000)

  let decoder = try DecoderSession()
  let files = try paths.map { try AVAudioFile(forReading: URL(fileURLWithPath: $0)) }
  let format = files[0].processingFormat
  var results: [String] = []
  var start = Date()
  let mic = Microphone()
  let origin = st_ms()
  let stream = try AudioPipeline(format, decoder: decoder, activity: { state, offset in
    mic.update(state, origin + offset)
    if state == .speech {
      precondition(Entry.read().last?.pending == true)
      if results.isEmpty { st_add("Typed while speaking", false, 0) }
    }
    if state == .processing { start = Date() }
  }) { text, offset in
    let label = results.isEmpty ? "Maya (Samantha)" : "Leo (Eddy)"
    print("Synthetic \(label), onset \(offset) ms, decode \(Int(-start.timeIntervalSinceNow * 1000)) ms: \(text)")
    results.append(text.lowercased())
    mic.commit(text)
  }
  func replay(_ buffer: AVAudioPCMBuffer) throws {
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
  for (index, file) in files.enumerated() {
    precondition(file.length > 0 && file.processingFormat == format)
    while file.framePosition < file.length {
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
      try file.read(into: buffer)
      try replay(buffer)
    }
    if index == 0 {
      try replay(silence)
      precondition(results.count == 1)
    }
  }
  precondition(results.count == 1)
  try stream.finish()
  precondition(results == ["the quick brown fox jumps over the lazy dog.", "the train leaves tomorrow morning."])
  let rows = Entry.read()
  precondition(rows.map(\.speech) == [true, false, true] && !rows.contains(where: \.pending))
  precondition(rows.filter(\.speech).map { $0.text.lowercased() } == results)
  print("Silence, pause split, stop flush and Rust timeline passed")
}
