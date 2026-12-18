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

  static func read(_ url:URL, progress:@MainActor (Double,String?) -> Void) async throws -> Result {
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
    // A long recording can take seconds to advance a whole percent.
    // Limit UI work by wall time, independently of file length.
    var nextUpdate: TimeInterval = 0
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
      let now = ProcessInfo.processInfo.systemUptime
      if now >= nextUpdate {
        nextUpdate = now + 0.25
        await progress(min(0.99,Double(frames)/16000/seconds),lines.last?.0)
      }
    }
    try Task.checkCancellation()
    guard reader.status == .completed else { throw AudioFailure("Decoding stopped before the end of the recording.") }
    try stream.finish()
    guard !lines.isEmpty else { throw AudioFailure("No speech found.") }
    return Result(duration:UInt64(max(seconds*1000,Double(frames)/16).rounded()),lines:lines)
  }
}

// Only the import card subscribes to these ticks. The library observes
// queue start and finish without redrawing the transcript for each buffer.
@MainActor final class ImportProgress: ObservableObject {
  enum Stage { case preparing, transcribing, saving, cancelling }
  let title: String
  let position: Int
  let total: Int
  @Published private(set) var stage = Stage.preparing
  @Published private(set) var fraction = 0.0
  @Published private(set) var excerpt = ""
  private var started: TimeInterval?
  private var nextExcerpt: TimeInterval = 0
  private(set) var estimate: Int?

  init(title:String,position:Int,total:Int) {
    self.title = title
    self.position = position
    self.total = total
  }

  func advance(_ value:Double, phrase:String?, now:TimeInterval = ProcessInfo.processInfo.systemUptime) {
    guard stage == .preparing || stage == .transcribing, value >= fraction else { return }
    if started == nil { started = now; stage = .transcribing }
    if let phrase, now >= nextExcerpt, phrase != excerpt {
      excerpt = String(phrase.prefix(180))
      nextExcerpt = now + 3
    }
    // Estimate just this file. Exclude model load and round to avoid a ticking countdown.
    let elapsed = now - (started ?? now)
    if elapsed >= 5 && value >= 0.03 {
      let remaining = elapsed * (1-value) / value
      let step = remaining > 60 ? 60.0 : 10.0
      estimate = remaining < 5 ? nil : Int((remaining / step).rounded() * step)
    }
    fraction = value
  }

  func saving() { stage = .saving }
  func cancelling() { stage = .cancelling }

  var status: String {
    switch stage {
    case .preparing: return "Preparing…"
    case .saving: return "Saving…"
    case .cancelling: return "Cancelling…"
    case .transcribing:
      guard let estimate else { return "Transcribing" }
      return estimate >= 60 ? "About \(estimate/60) min left" : "About \(estimate) sec left"
    }
  }
}

@MainActor final class ImportQueue: ObservableObject {
  @Published private(set) var running = false
  @Published private(set) var current:ImportProgress?
  @Published var issue = ""
  private var work: Task<Void,Never>?

  func cancel() {
    current?.cancelling()
    work?.cancel()
  }

  func start(_ urls:[URL],book:Notebook) {
    guard !running, !urls.isEmpty, book.ready, book.active == nil else { return }
    issue = ""
    running = true
    work = Task {
      defer { current = nil; running = false; work = nil }
      var failures:[String] = []
      for (i,url) in urls.enumerated() {
        guard !Task.isCancelled, book.ready else { break }
        let title = url.deletingPathExtension().lastPathComponent
        let item = ImportProgress(title:title,position:i+1,total:urls.count)
        current = item
        do {
          // Decode off the main actor. Awaiting each throttled update keeps
          // previews in order and prevents a backlog of stale progress tasks.
          let result = try await MediaImport.read(url) { value,phrase in
            item.advance(value,phrase:phrase)
          }
          try Task.checkCancellation()
          guard book.ready else { throw HistoryError.unavailable }
          // Once the save begins, cancellation only skips remaining files.
          item.saving()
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
  @ObservedObject var item:ImportProgress
  let cancel:()->Void
  @Environment(\.accessibilityReduceMotion) private var reduced
  @ViewState private var hovering = false

  var body: some View {
    let cancellable = item.stage != .cancelling && (item.stage != .saving || item.position < item.total)
    VStack(alignment:.leading,spacing:9) {
      HStack(spacing:9) {
        Image(systemName:"waveform").foregroundStyle(StageInk.accent).accessibilityHidden(true)
        Text(verbatim:item.title).font(.headline).lineLimit(1).truncationMode(.middle)
          .frame(maxWidth:.infinity,alignment:.leading)
        if item.total > 1 {
          Text("\(item.position) of \(item.total)").font(.callout).foregroundStyle(.secondary).fixedSize()
        }
        if item.stage == .transcribing {
          Text("\(Int(item.fraction*100))%").monospacedDigit().fontWeight(.medium).fixedSize()
        }
        Button(action:cancel) {
          Image(systemName:"xmark").font(.system(size:11,weight:.semibold))
            .frame(width:26,height:26).background(.primary.opacity(hovering ? 0.14 : 0.055),in:Circle())
            .contentShape(Circle())
        }.buttonStyle(.plain).onHover { hovering = $0 }.disabled(!cancellable)
          .opacity(cancellable ? 1 : 0)
          .help(item.total == 1 ? "Cancel import" : "Cancel remaining imports")
          .accessibilityLabel(item.total == 1 ? "Cancel import" : "Cancel remaining imports")
          .accessibilityHidden(!cancellable)
      }
      GeometryReader { size in
        ZStack(alignment:.leading) {
          Capsule().fill(.primary.opacity(0.08))
          Capsule().fill(StageInk.accent)
            .frame(width:size.size.width * item.fraction)
            .animation(reduced ? nil : .linear(duration:0.25),value:item.fraction)
        }
      }.frame(height:4)
        .accessibilityElement().accessibilityLabel("Import progress")
        .accessibilityValue(item.fraction.formatted(.percent.precision(.fractionLength(0))))
      HStack(spacing:12) {
        Text(verbatim:item.excerpt).font(.system(size:14,design:.serif)).lineLimit(1)
          .frame(maxWidth:.infinity,alignment:.leading)
          .contentTransition(.opacity).animation(reduced ? nil : .easeInOut(duration:0.4),value:item.excerpt)
        Text(item.status).font(.callout).monospacedDigit().fixedSize()
      }.foregroundStyle(.secondary).frame(height:20)
    }.padding(.horizontal,16).padding(.vertical,12)
      .background(.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:14))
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
