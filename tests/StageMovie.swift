import AppKit
import AVFoundation

// Render only the scripted NSHostingView. Never read the desktop, microphone or user library.
extension SessionView {
  @MainActor func stageMovie() async throws {
    let window = SessionCheck.window
    let host = window.contentView!
    window.setContentSize(NSSize(width:1180,height:780))
    select(.library)
    let channel = ProcessInfo.processInfo.environment["STENO_RENDER_CHANNEL"] == "1"
    if !channel {
      joinDemo(preview:true)
      precondition(!mic.active && practicing && messages.count == Room.opening.count)
    }
    let file = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
      .appendingPathComponent("target/ui/Steno-live-\(UUID().uuidString).mp4")
    let movie = try AVAssetWriter(outputURL:file,fileType:.mp4)
    let w = 1180, h = 780
    let input = AVAssetWriterInput(mediaType:.video,outputSettings:[
      AVVideoCodecKey:AVVideoCodecType.h264, AVVideoWidthKey:w, AVVideoHeightKey:h,
      AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:4_000_000]
    ])
    let format = kCVPixelFormatType_32BGRA
    let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,
      sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:format,
                                  kCVPixelBufferWidthKey as String:w,kCVPixelBufferHeightKey as String:h])
    movie.add(input)
    precondition(movie.startWriting())
    movie.startSession(atSourceTime:.zero)
    try await Task.sleep(nanoseconds:600_000_000)
    let rep = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:w,pixelsHigh:h,bitsPerSample:8,
      samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
    rep.size = host.bounds.size
    let start = ProcessInfo.processInfo.systemUptime
    var step = 0
    while true {
      let elapsed = ProcessInfo.processInfo.systemUptime - start
      if elapsed > 16 { break }
      if step == 0 && elapsed >= 1.2 {
        if channel {
          joinDemo(live[.group])
          precondition(practicing && demoMic.isEmpty && !mic.active)
        } else { advanceExample() }
        step += 1
      }
      if step == 1 && elapsed >= (channel ? 8.6 : 6.7) {
        if channel {
          precondition(messages.last?.author == "Maya")
          toggleDemoMic()
          precondition(!mic.active && messages.last?.author == "You")
        } else { advanceExample() }
        step += 1
      }
      if step == 2 && elapsed >= 12.2 { perform(.showLive);step += 1 }
      if input.isReadyForMoreMediaData {
        autoreleasepool {
          host.layoutSubtreeIfNeeded()
          host.cacheDisplay(in:host.bounds,to:rep)
          var pixel:CVPixelBuffer?
          precondition(CVPixelBufferPoolCreatePixelBuffer(nil,adapter.pixelBufferPool!,&pixel) == kCVReturnSuccess)
          let buffer = pixel!
          CVPixelBufferLockBaseAddress(buffer,[])
          let context = CGContext(data:CVPixelBufferGetBaseAddress(buffer),width:w,height:h,bitsPerComponent:8,
              bytesPerRow:CVPixelBufferGetBytesPerRow(buffer),space:CGColorSpaceCreateDeviceRGB(),
              bitmapInfo:CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)!
          context.interpolationQuality = .none
          context.draw(rep.cgImage!,in:CGRect(x:0,y:0,width:w,height:h))
          CVPixelBufferUnlockBaseAddress(buffer,[])
          precondition(adapter.append(buffer,withPresentationTime:CMTime(seconds:elapsed,preferredTimescale:600)))
        }
      }
      try await Task.sleep(nanoseconds:8_000_000)
    }
    input.markAsFinished()
    await movie.finishWriting()
    precondition(movie.status == .completed && step == 3 && readingPractice.contains(room))
    let asset = AVURLAsset(url:file)
    let tracks = try await asset.loadTracks(withMediaType:.video)
    let duration = try await asset.load(.duration)
    let audio = try await asset.loadTracks(withMediaType:.audio)
    precondition(tracks.count == 1 && audio.isEmpty && duration.seconds > 15)
    let generator = AVAssetImageGenerator(asset:asset)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    print("Frame rate",try await tracks[0].load(.nominalFrameRate))
    generator.maximumSize = CGSize(width:750,height:500)
    for second in [1,1.3,1.45,1.7,2.1,5,7.1,10,14] {
      let (image,_) = try await generator.image(at:CMTime(seconds:Double(second),preferredTimescale:600))
      let data = NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])!
      try data.write(to:file.deletingLastPathComponent().appendingPathComponent("sample-\(Int((second*100).rounded())).png"))
    }
    print("Verified silent demo",file.lastPathComponent)
  }
}
