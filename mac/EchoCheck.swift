import AVFoundation

// Two different synthesized voices. One arrives twice, first digitally and
// again through delayed, attenuated speaker reflections in the microphone.
func checkEcho(_ paths:[String]) throws {
  let format = AVAudioFormat(standardFormatWithSampleRate:16000,channels:1)!
  func read(_ path:String) throws -> [Float] {
    let file = try AVAudioFile(forReading:URL(fileURLWithPath:path))
    let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(file.length))!
    try file.read(into:pcm)
    return Array(UnsafeBufferPointer(start:pcm.floatChannelData![0],count:Int(pcm.frameLength)))
  }
  let remote = try read(paths[0]), local = try read(paths[1])
  let stride = 64000
  var playback = [Float](repeating:0,count:stride*4+127)
  for i in 0..<4 { playback.replaceSubrange((i*stride)..<(i*stride+remote.count),with:remote) }
  var mic = playback.map { _ in Float(0) }
  for i in 1100..<mic.count { mic[i] = playback[i-640]*0.45 + playback[i-1067]*0.12 }
  for i in local.indices { mic[3*stride+i] += local[i]*0.8 }
  let reference = PlaybackReference()
  let filter = MicEchoStage(reference,origin:0)
  let direct = local.withUnsafeBufferPointer { filter.accept($0,final:false) }
  precondition(direct == local)
  var appText = [String](), micText = [String](), clean = [Float]()
  let decoder = try DecoderSession()
  let app = try AudioPipeline(format,decoder:decoder) { text,_ in appText.append(text.lowercased()) }
  let voice = try AudioPipeline(format,decoder:decoder) { text,ms in
    print("Mic at \(ms)ms:",text)
    micText.append(text.lowercased())
  }
  app.observePlayback = reference.append
  voice.cleanMicrophone = { input, final in
    let output = filter.accept(input,final:final)
    clean += output
    return output
  }
  func feed(_ array:[Float], _ range: Range<Int>, _ pipeline:AudioPipeline) throws {
    let pcm = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(range.count))!
    pcm.frameLength = pcm.frameCapacity
    array.withUnsafeBufferPointer { pcm.floatChannelData![0].update(from:$0.baseAddress!+range.lowerBound,count:range.count) }
    try pipeline.push(pcm)
  }
  reference.begin(at:UInt64(local.count/16))
  var start = 0
  while start < playback.count {
    let end = min(start+317,playback.count)
    if start % 2 == 0 { try feed(mic,start..<end,voice) }
    try feed(playback,start..<end,app)
    if start % 2 != 0 { try feed(mic,start..<end,voice) }
    start = end
  }
  try app.finish()
  try voice.finish()
  reference.stop()
  precondition(mic.count == clean.count)
  let middle = stride..<(stride*3)
  let energy = { (signal:[Float]) in signal[middle].reduce(Float(0)) { $0 + $1*$1 } }
  let reduction = 10*log10(energy(mic)/energy(clean))
  print("Steady speech echo reduction: \(reduction) dB. App:",appText)
  guard reduction > 12, appText.filter({ $0.contains("fox") }).count == 4,
        micText.joined().contains("train"), !micText.joined().contains("fox") else {
    throw AudioFailure("Echo or overlapping speech check failed.")
  }
  print("App phrases intact, local interruption recognized, partial tail preserved")
}
