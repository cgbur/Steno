import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

// Decode only audio, mixing the tracks of a movie into the same mono PCM
// consumed by the live detector. Never copy the original into the library.
enum MediaImport {
  struct Result {
    let duration: UInt64
    let lines: [(String,UInt64)]

    func save(title:String) throws -> UInt64 {
      let now = UInt64(Date().timeIntervalSince1970 * 1000)
      let values: [[String:Any]] = lines.map { ["text":$0.0,"ms":$0.1] }
      guard duration < now, let id = try HistoryDB.call("import",text:String(title.prefix(96)),
        ms:duration,wall:now-duration,lines:values).id else { throw HistoryError.invalid }
      return id
    }
  }

  static func read(_ url:URL, progress:(Double) -> Void) async throws -> Result {
    guard url.isFileURL else { throw AudioFailure("Choose a file on this Mac.") }
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let activity = CaptureActivity()
    defer { withExtendedLifetime(activity) {} }
    let asset = AVURLAsset(url:url)
    let tracks = try await asset.loadTracks(withMediaType:.audio)
    guard !tracks.isEmpty else { throw AudioFailure("This file has no readable audio track.") }
    let seconds = try await asset.load(.duration).seconds
    guard seconds.isFinite, seconds > 0 else { throw AudioFailure("This recording has no duration.") }
    guard seconds < Double(Int.max / 16000) else { throw AudioFailure("This recording is too long.") }
    let reader = try AVAssetReader(asset:asset)
    let audio = AVAssetReaderAudioMixOutput(audioTracks:tracks,audioSettings:[
      AVFormatIDKey:kAudioFormatLinearPCM, AVSampleRateKey:16000, AVNumberOfChannelsKey:1,
      AVLinearPCMBitDepthKey:32, AVLinearPCMIsFloatKey:true, AVLinearPCMIsBigEndianKey:false,
      AVLinearPCMIsNonInterleaved:false
    ])
    guard reader.canAdd(audio) else { throw AudioFailure("Unsupported audio format.") }
    reader.add(audio)
    guard reader.startReading() else { throw AudioFailure("Couldn’t open the audio track.") }
    defer { if reader.status == .reading { reader.cancelReading() } }
    try Task.checkCancellation()
    let decoder = try DecoderSession()
    var lines: [(String,UInt64)] = []
    var base: UInt64 = 0
    func detector() throws -> Phrases {
      Phrases(score:try VoiceDetector().probability,activity:{ _,_ in }) { samples,ms in
        try Task.checkCancellation()
        let text = try decoder.decode(samples)
        if !text.isEmpty { lines.append((text,base+ms)) }
      }
    }
    var stream = try detector()
    var frames = 0
    var last = -1
    while true {
      try Task.checkCancellation()
      let more = try autoreleasepool { () throws -> Bool in
        guard let sample = audio.copyNextSampleBuffer() else { return false }
        let count = CMSampleBufferGetNumSamples(sample)
        if count == 0 { return true }
        guard let buffer = CMSampleBufferGetDataBuffer(sample),
          CMBlockBufferGetDataLength(buffer) == count * MemoryLayout<Float>.stride
        else { throw AudioFailure("Couldn’t decode this audio track.") }
        // Preserve gaps in edited recordings without synthesizing minutes of silence.
        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        if pts.isFinite, pts > Double(frames)/16000 + 0.05, pts <= seconds {
          try stream.finish()
          frames = Int(pts*16000)
          base = UInt64(frames/16)
          stream = try detector()
        }
        var pcm = [Float](repeating:0,count:count)
        try pcm.withUnsafeMutableBytes { ptr in
          guard CMBlockBufferCopyDataBytes(buffer,atOffset:0,dataLength:ptr.count,destination:ptr.baseAddress!) == noErr
            else { throw AudioFailure("Couldn’t read the audio samples.") }
        }
        try pcm.withUnsafeBufferPointer { try stream.push($0) }
        frames += count
        return true
      }
      if !more { break }
      let percent = Int(min(99,Double(frames)/16000/seconds*100))
      if percent != last { progress(Double(percent)/100); last = percent }
    }
    try Task.checkCancellation()
    guard reader.status == .completed else { throw AudioFailure("Decoding stopped before the end of the recording.") }
    try stream.finish()
    guard !lines.isEmpty else { throw AudioFailure("No speech found.") }
    return Result(duration:UInt64(max(seconds*1000,Double(frames)/16).rounded()),lines:lines)
  }
}

@MainActor final class ImportQueue: ObservableObject {
  @Published private(set) var running = false
  private var current = UUID()
  @Published private(set) var label = ""
  @Published private(set) var fraction:Double = 0
  @Published var issue = ""
  private var work: Task<Void,Never>?

  func cancel() { work?.cancel() }

  func start(_ urls:[URL],book:Notebook) {
    guard !running, !urls.isEmpty, book.ready, book.active == nil else { return }
    running = true
    work = Task {
      defer { running = false; work = nil }
      var failures:[String] = []
      for (i,url) in urls.enumerated() {
        guard !Task.isCancelled, book.ready else { break }
        let order = urls.count == 1 ? "" : "\(i+1) of \(urls.count)  ·  "
        let title = url.deletingPathExtension().lastPathComponent
        let token = UUID()
        current = token
        label = order + title
        fraction = 0
        do {
          // Decode on the cooperative pool. Once committing, a cancellation
          // only affects the remaining files.
          let result = try await MediaImport.read(url) { [weak self] value in
            Task { @MainActor in
              guard let self, self.current == token, self.fraction < value else { return }
              self.fraction = value
            }
          }
          try Task.checkCancellation()
          guard book.ready else { throw HistoryError.unavailable }
          fraction = 1
          let id = try await Task.detached(priority:.userInitiated) {
            try result.save(title:title)
          }.value
          book.reload(refreshAll:true)
          if let row = book.items.first(where:{ $0.id == id }) { book.reveal(row) }
        } catch is CancellationError { break }
        catch {
          if Task.isCancelled { break }
          let message = (error as? AudioFailure)?.errorDescription ??
            (error is HistoryError ? "Couldn’t save to your library." : "Couldn’t read the recording. Try another format.")
          failures.append(url.lastPathComponent + " — " + message)
        }
      }
      issue = failures.joined(separator:"\n")
    }
  }
}

struct ImportStatus: View {
  @ObservedObject var queue:ImportQueue
  var body: some View {
    HStack(spacing:12) {
      Image(systemName:"waveform").foregroundStyle(StageInk.accent)
      VStack(alignment:.leading,spacing:7) {
        Text("Transcribing · \(queue.label)").lineLimit(1).truncationMode(.middle)
        ProgressView(value:queue.fraction).progressViewStyle(.linear)
      }
      Text(queue.fraction,format:.percent.precision(.fractionLength(0))).foregroundStyle(.secondary).monospacedDigit()
      Button("Cancel") { queue.cancel() }.buttonStyle(.plain).help("Cancel remaining imports")
    }.padding(14).background(StageInk.accent.opacity(0.065),in:RoundedRectangle(cornerRadius:12))
      .padding(.trailing,16).padding(.vertical,10)
  }
}


extension Notification.Name {
  static let importRecording = Notification.Name("Steno.importRecording")
}

struct RecordingDrop: ViewModifier {
  let enabled: Bool
  @ObservedObject var queue: ImportQueue
  let choose: () -> Void
  let receive: ([URL]) -> Bool
  @ViewState private var targeted = false

  func body(content:Content) -> some View {
    content
      .dropDestination(for:URL.self) { urls,_ in receive(urls) } isTargeted: { targeted = $0 }
      .overlay {
        if targeted {
          ZStack {
            RoundedRectangle(cornerRadius:20).fill(.regularMaterial)
            RoundedRectangle(cornerRadius:20).strokeBorder(StageInk.accent.opacity(0.7),
              style:StrokeStyle(lineWidth:2,dash:[7,5]))
            Label(enabled ? "Drop to transcribe" : "Open My transcripts when recording and imports are finished",
                  systemImage:"square.and.arrow.down").font(.title2)
          }.padding(18).allowsHitTesting(false)
        }
      }
      .onReceive(NotificationCenter.default.publisher(for:.importRecording)) { _ in choose() }
      .alert("Couldn’t import recording",isPresented:Binding(get:{ !queue.issue.isEmpty },set:{ if !$0 { queue.issue = "" } })) {
        Button("OK") {}
      } message: { Text(queue.issue) }
  }
}
