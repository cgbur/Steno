import AppKit
import AVFoundation
import CoreAudio

struct MeetingSource: Identifiable, Hashable {
  let id: pid_t
  let name: String
  let bundle: URL
  let launched: Date?
  let bundleID: String?

  // The running instance is still matched by the full MeetingSource at tap
  // creation. This only identifies the same installation across relaunches.
  var installation: String? {
    guard let bundleID, !bundleID.isEmpty, bundle.isFileURL else { return nil }
    return fingerprint(bundleID + "\0" + bundle.path)
  }
}

private enum MeetingHAL {
  static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
  }

  static func read<T: FixedWidthInteger>(_ object: AudioObjectID, _ key: AudioObjectPropertySelector) -> T? {
    var property = address(key)
    var size = UInt32(MemoryLayout<T>.size)
    var value: T = 0
    guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr,
          size == MemoryLayout<T>.size else { return nil }
    return value
  }

  static func processes() -> [AudioObjectID] {
    var key = address(kAudioHardwarePropertyProcessObjectList)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &key, 0, nil, &size) == noErr,
          size > 0, Int(size).isMultiple(of: MemoryLayout<AudioObjectID>.stride) else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
    let status = ids.withUnsafeMutableBytes { AudioObjectGetPropertyData(system, &key, 0, nil, &size, $0.baseAddress!) }
    return status == noErr ? Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride)) : []
  }

  // Browser and call apps often render audio in a helper inside their bundle.
  // Avoid prefix-matching a bundle ID or guessing based on the process name.
  @MainActor static func available() -> [MeetingSource: [AudioObjectID]] {
    let apps = NSWorkspace.shared.runningApplications.compactMap { app -> MeetingSource? in
      guard app.activationPolicy == .regular, !app.isTerminated, app.processIdentifier != getpid(),
            let bundle = app.bundleURL, let name = app.localizedName else { return nil }
      return MeetingSource(id: app.processIdentifier, name: name,
                           bundle: bundle.resolvingSymlinksInPath(), launched: app.launchDate, bundleID: app.bundleIdentifier)
    }
    var result: [MeetingSource: [AudioObjectID]] = [:]
    for object in processes() {
      guard let pid: pid_t = read(object, kAudioProcessPropertyPID), pid > 0, pid != getpid(),
            let playing: UInt32 = read(object, kAudioProcessPropertyIsRunningOutput), playing == 1 else { continue }
      if let exact = apps.first(where: { $0.id == pid }) {
        result[exact, default: []].append(object)
        continue
      }
      var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
      guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
      let executable = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath().path
      let owners = apps.filter { executable.hasPrefix($0.bundle.path + "/Contents/") }
      if owners.count == 1 { result[owners[0], default: []].append(object) }
    }
    return result
  }

  static func format(_ tap: AudioObjectID) throws -> AVAudioFormat {
    var key = address(kAudioTapPropertyFormat)
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var stream = AudioStreamBasicDescription()
    guard AudioObjectGetPropertyData(tap, &key, 0, nil, &size, &stream) == noErr,
          stream.mFormatID == kAudioFormatLinearPCM, stream.mChannelsPerFrame == 1,
          stream.mBytesPerFrame > 0, stream.mSampleRate > 0,
          let format = AVAudioFormat(streamDescription: &stream)
    else { throw AudioFailure("Couldn’t read the meeting app’s audio format.") }
    return format
  }
}

// The HAL callback only copies mono frames into preallocated slots. A serial
// consumer returns slots in FIFO order. Stop joins the callback before draining.
private final class MeetingFrames {
  private let worker = DispatchQueue(label: "steno.meeting.audio", qos: .userInitiated)
  private let inference: PhraseQueue
  private let pipeline: AudioPipeline
  private let buffers: [AVAudioPCMBuffer]
  private let free: DispatchSemaphore
  private let stride: UInt32
  private let failure: (String) -> Void
  private var next = 0
  private var overrun = false
  private var first = true
  private var failed = false
  private(set) var lastFrame = ProcessInfo.processInfo.systemUptime

  init(_ format: AVAudioFormat, decoder: DecoderSession, reference:PlaybackReference, phrase: @escaping (String, UInt64) -> Void,
       failure: @escaping (String) -> Void) throws {
    self.failure = failure
    stride = format.streamDescription.pointee.mBytesPerFrame
    let slots = 128
    free = DispatchSemaphore(value: slots)
    buffers = try (0..<slots).map { _ in
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)
      else { throw AudioFailure("Couldn’t allocate meeting audio buffers.") }
      return buffer
    }
    let queue = PhraseQueue(failure: failure)
    inference = queue
    var origin: UInt64 = 0
    pipeline = try AudioPipeline(format, decoder: decoder, inference: queue) { text, ms in
      let timestamp = origin + ms
      if !text.isEmpty { DispatchQueue.main.async { phrase(text, timestamp) } }
    }
    pipeline.observePlayback = reference.append
    setOrigin = { origin = $0; reference.begin(at:$0) }
  }
  private let setOrigin: (UInt64) -> Void

  func receive(_ input: UnsafePointer<AudioBufferList>) {
    guard !overrun else { return }
    let buffer = buffers[next]
    let audio = input.pointee.mBuffers
    guard input.pointee.mNumberBuffers == 1, audio.mNumberChannels == 1,
          let source = audio.mData, audio.mDataByteSize > 0,
          audio.mDataByteSize % stride == 0, audio.mDataByteSize / stride <= buffer.frameCapacity,
          free.wait(timeout: .now()) == .success else {
      overrun = true
      failure("Meeting audio was interrupted. Restart the transcript.")
      return
    }
    lastFrame = ProcessInfo.processInfo.systemUptime
    next = (next + 1) % buffers.count
    buffer.frameLength = audio.mDataByteSize / stride
    memcpy(buffer.mutableAudioBufferList.pointee.mBuffers.mData!, source, Int(audio.mDataByteSize))
    let received = st_ms()
    worker.async { [self] in
      defer { free.signal() }
      guard !failed else { return }
      if first {
        let duration = UInt64(Double(buffer.frameLength) * 1000 / buffer.format.sampleRate)
        setOrigin(received - min(received, duration))
        first = false
      }
      do { try pipeline.push(buffer) }
      catch { failed = true; failure(error.localizedDescription) }
    }
  }

  func finish() {
    worker.sync {
      do { try pipeline.finish() } catch { failure(error.localizedDescription) }
      inference.drain()
    }
  }
}

// Never construct a global or exclusion tap. The aggregate has only the
// private tap as input, no hardware subdevices and no audio output.
// Session resources are confined to device. Closing may be requested while
// macOS prompts for permission, before the device starts.
private final class MeetingTap: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  private let device = DispatchQueue(label: "steno.meeting.device", qos: .userInitiated)
  private let io = DispatchQueue(label: "steno.meeting.delivery", qos: .userInteractive)
  private var tap: AudioObjectID = 0
  private var aggregate: AudioObjectID = 0
  private var proc: AudioDeviceIOProcID?
  private var frames: MeetingFrames?
  private var watchdog: DispatchSourceTimer?

  @MainActor func start(_ objects: [AudioObjectID], reference:PlaybackReference, phrase: @escaping (String, UInt64) -> Void,
             failure: @escaping (String) -> Void) async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      device.async { [self] in
        do {
          guard !lock.withLock({ cancelled }) else { throw CancellationError() }
          guard !objects.isEmpty, !objects.contains(0) else { throw AudioFailure("Choose an app playing audio.") }
          let desc = CATapDescription(monoMixdownOfProcesses: objects)
          desc.name = "Steno meeting audio"
          desc.uuid = UUID()
          desc.isPrivate = true
          desc.muteBehavior = .unmuted
          if #available(macOS 26, *) { desc.isProcessRestoreEnabled = false }
          guard !desc.isExclusive, Set(desc.processes) == Set(objects),
                AudioHardwareCreateProcessTap(desc, &tap) == noErr, tap != 0 else {
            throw AudioFailure("Allow Steno in Privacy & Security → Screen & System Audio Recording, then retry.")
          }
          let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Steno meeting audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                                kAudioSubTapDriftCompensationKey: true]]
          ]
          guard AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate) == noErr,
                aggregate != 0 else { throw AudioFailure("Couldn’t set up meeting audio.") }
          let format = try MeetingHAL.format(tap)
          let sink = try MeetingFrames(format, decoder: DecoderSession(), reference:reference, phrase: phrase, failure: failure)
          frames = sink
          let result = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, io) { _, input, _, _, _ in
            sink.receive(input)
          }
          guard !lock.withLock({ cancelled }) else { throw CancellationError() }
          guard result == noErr, let proc, AudioDeviceStart(aggregate, proc) == noErr else {
            throw AudioFailure("Couldn’t start meeting audio. Check System Audio Recording permission.")
          }
          let monitor = DispatchSource.makeTimerSource(queue: device)
          monitor.schedule(deadline: .now() + 2, repeating: 2)
          monitor.setEventHandler { [weak self] in
            guard let self, self.watchdog != nil else { return }
            let last = self.io.sync { sink.lastFrame }
            if ProcessInfo.processInfo.systemUptime - last > 6 ||
                (try? MeetingHAL.format(self.tap)) != format ||
                !objects.contains(where: { (MeetingHAL.read($0,kAudioProcessPropertyPID) as pid_t?) != nil }) {
              self.watchdog?.cancel()
              failure("Meeting audio stopped or changed. Check the app and System Audio Recording permission.")
            }
          }
          watchdog = monitor
          monitor.resume()
          done.resume()
        } catch {
          cleanup()
          done.resume(throwing: error)
        }
      }
    }
  }

  private func cleanup() {
    watchdog?.cancel()
    watchdog = nil
    if let proc {
      AudioDeviceStop(aggregate, proc)
      AudioDeviceDestroyIOProcID(aggregate, proc)
      self.proc = nil
    }
    io.sync {}
    if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
    if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    frames?.finish()
    frames = nil
  }

  func close(_ done: @escaping () -> Void) {
    lock.withLock { cancelled = true }
    device.async { [self] in
      cleanup()
      // Final inferences have already dispatched their callbacks to main.
      DispatchQueue.main.async { done() }
    }
  }
}

@MainActor final class MeetingAudio: ObservableObject {
  static func choices() -> [MeetingSource] {
    MeetingHAL.available().keys.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  private var session: MeetingTap?
  private var activity: CaptureActivity?
  private var closing: Task<Void,Never>?
  deinit { if closing == nil { session?.close {} } }

  func start(_ source: MeetingSource, reference:PlaybackReference, onPhrase: @escaping (String, UInt64) -> Void,
             onFailure: @escaping (String) -> Void) async throws {
    #if STENO_UI_CHECK
    // UI tests exercise the real lifecycle with synthetic process IDs only.
    guard source.id < 0 else { throw AudioFailure("Expected a simulated app.") }
    #else
    guard session == nil, closing == nil else { throw AudioFailure("Meeting audio is already in use.") }
    guard let objects = MeetingHAL.available()[source], !objects.isEmpty else {
      throw AudioFailure("Start audio in \(source.name), then reselect the app.")
    }
    try Task.checkCancellation()
    let run = MeetingTap()
    session = run
    var reported = false
    do {
      try await run.start(objects, reference:reference, phrase: onPhrase) { [weak self, weak run] message in
        DispatchQueue.main.async {
          guard let self, let run, self.session === run, !reported else { return }
          reported = true
          onFailure(message)
          Task { if self.session === run { await self.stop() } }
        }
      }
      guard session === run, closing == nil else { throw CancellationError() }
      if Task.isCancelled { await stop(); throw CancellationError() }
      activity = CaptureActivity()
    } catch {
      if session === run && closing == nil { session = nil }
      throw error
    }
    #endif
  }

  func stop() async {
    if let closing { await closing.value; return }
    guard let session else { return }
    let task = Task { () -> Void in
      await withCheckedContinuation { done in session.close { done.resume() } }
      self.session = nil
      activity = nil
      closing = nil
    }
    closing = task
    await task.value
  }
}
