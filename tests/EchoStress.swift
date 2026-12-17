import Foundation

@main struct EchoStress {
  static func main() {
    // Ten minutes of 10 ms packets. Simulate two different crystal clocks,
    // alternating callback order, a tap reopening, and switching to mic only.
    let reference = PlaybackReference()
    let filter = MicEchoStage(reference,origin:0)
    var generator:UInt32 = 34
    var history = [Float](repeating:0,count:3200)
    var read = 0
    var sent = 0, received = 0
    var before:Float = 0, after:Float = 0
    var sound = [Float](repeating:0,count:161)
    var mic = [Float](repeating:0,count:160)
    for tick in 0..<60000 {
      if tick == 0 || tick == 27000 { reference.begin(at:UInt64(tick*10)) }
      if tick == 26500 { reference.stop() }
      let count = tick%63 == 0 ? 161 : 160
      for j in 0..<count {
        generator = generator &* 1664525 &+ 1013904223
        sound[j] = Float(Int32(bitPattern:generator))*0.1/Float(Int32.max)
        history[read%history.count] = sound[j]
        read += 1
      }
      for j in mic.indices {
        mic[j] = history[(read-160+j-640+history.count)%history.count]*0.4
      }
      func send() {
        sound.withUnsafeBufferPointer { reference.append(UnsafeBufferPointer(rebasing:$0[..<count])) }
      }
      if tick%3 != 0 { send() }
      let result = mic.withUnsafeBufferPointer { filter.accept($0,final:false) }
      if tick%3 == 0 { send() }
      if tick > 57000 {
        before += mic.reduce(0) { $0+$1*$1 }
        after += result.reduce(0) { $0+$1*$1 }
      }
      if tick == 26800 { precondition(result == mic) }
      sent += mic.count
      received += result.count
    }
    received += filter.accept(UnsafeBufferPointer(start:nil,count:0),final:true).count
    reference.stop()
    print("Ten-minute replay",sent,received,"final echo reduction",10*log10(before/after),"dB")
    precondition(sent == received && after < before*0.15)
  }
}
