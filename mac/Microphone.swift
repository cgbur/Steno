import AVFoundation

// Device start/stop may block. Keep them off both the UI and the serial
// sample queue. Stop drains already delivered audio before ending the session.
private final class Capture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
  private let deviceQueue = DispatchQueue(label: "steno.device", qos: .userInitiated)
  private let delivery = DispatchQueue(label: "steno.delivery", qos: .userInitiated)
  private let capacity = AudioBudget(seconds: 6, bytes: 24 * 1024 * 1024)
  private var gap = false
  private lazy var inference = PhraseQueue { [weak self] message in
    DispatchQueue.main.async { self?.owner?.stop(message) }
  }
  private let stateLock = NSLock()
  private var closing = false
  private var lastAudio = ProcessInfo.processInfo.systemUptime
  private let worker = DispatchQueue(label: "steno.audio", qos: .userInitiated)
  private let session = AVCaptureSession()
  private var pipeline: AudioPipeline?
  private var decoder: DecoderSession?
  private var failed = false
  private var origin: UInt64 = 0
  private var observers: [NSObjectProtocol] = []
  weak var owner: Microphone?
  var playback: PlaybackReference?

  func start(_ selected: MicInput) {
    deviceQueue.async { [self] in
      do {
        decoder = try DecoderSession()
        guard let device = AVCaptureDevice(uniqueID: selected.id), device.isConnected,
          device.hasMediaType(.audio) else {
          throw AudioFailure("\(selected.name) is unavailable. Reconnect it or choose another input.")
        }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input) else { throw AudioFailure("Microphone unavailable.") }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw AudioFailure("Audio output unavailable.") }
        output.setSampleBufferDelegate(self, queue: delivery)
        session.addOutput(output)
        observers.append(NotificationCenter.default.addObserver(
          forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: .main
        ) { [weak self] _ in
          self?.owner?.stop("\(selected.name) disconnected. Reconnect it or choose an input, then retry.")
        })
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.didStopRunningNotification] {
          observers.append(NotificationCenter.default.addObserver(
            forName: name, object: session, queue: .main
          ) { [weak self] _ in
            guard let self, !self.stateLock.withLock({ self.closing }) else { return }
            self.owner?.stop("\(selected.name) was interrupted. Check the selected input and retry.")
          })
        }
        guard !stateLock.withLock({ closing }) else { return }
        session.startRunning()
        guard session.isRunning else { throw AudioFailure("Couldn’t start the microphone.") }
        DispatchQueue.main.async { self.owner?.started() }
        stateLock.withLock { lastAudio = ProcessInfo.processInfo.systemUptime }
        watchInput(selected)
      } catch {
        DispatchQueue.main.async { self.owner?.stop(error.localizedDescription) }
      }
    }
  }

  private func watchInput(_ selected: MicInput) {
    deviceQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let self else { return }
      let (closed, last) = self.stateLock.withLock { (self.closing, self.lastAudio) }
      guard !closed else { return }
      if ProcessInfo.processInfo.systemUptime - last > 4 {
        DispatchQueue.main.async { self.owner?.stop("No audio from \(selected.name). Check input and retry.") }
      } else {
        self.watchInput(selected)
      }
    }
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                     from connection: AVCaptureConnection) {
    guard !gap else { return }
    stateLock.withLock { lastAudio = ProcessInfo.processInfo.systemUptime }
    let received = st_ms()
    do {
      let buffer = try microphonePCM(sample)
      let duration = Double(buffer.frameLength) / buffer.format.sampleRate
      let size = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        .reduce(1024) { $0 + Int($1.mDataByteSize) }
      guard capacity.reserve(duration: duration, size: size) else {
        throw AudioFailure("Audio input overrun. Capture stopped at a gap. Please repeat the last phrase.")
      }
      worker.async { [self] in
        defer { capacity.release(duration: duration, size: size) }
        process(buffer, received)
      }
    } catch {
      gap = true
      DispatchQueue.main.async { self.owner?.stop(error.localizedDescription) }
    }
  }

  private func process(_ buffer: AVAudioPCMBuffer, _ received: UInt64) {
    guard !failed else { return }
    do {
      let format = buffer.format
      if pipeline == nil, let decoder {
        let base = received
        origin = base - min(base, UInt64(1000 * Double(buffer.frameLength) / format.sampleRate))
        pipeline = try AudioPipeline(format, decoder: decoder, inference: inference, activity: { [weak self] state, ms in
          DispatchQueue.main.async {
            guard let self else { return }
            self.owner?.update(state, self.origin + ms)
          }
        }) { [weak self] text, ms in
          DispatchQueue.main.async {
            guard let self else { return }
            self.owner?.commit(text, self.origin + ms)
          }
        }
        if let playback {
          let stage = MicEchoStage(playback,origin:origin)
          pipeline?.cleanMicrophone = stage.accept
        }
      }
      try pipeline?.push(buffer)
    } catch {
      failed = true
      DispatchQueue.main.async { self.owner?.stop(error.localizedDescription) }
    }
  }

  func close(_ done: @escaping (String?) -> Void) {
    stateLock.withLock { closing = true }
    deviceQueue.async { [self] in
      observers.forEach { NotificationCenter.default.removeObserver($0) }
      session.stopRunning()
      delivery.sync {}
      worker.async { [self] in
        let message: String?
        do { try pipeline?.finish(); message = nil }
        catch { message = error.localizedDescription }
        inference.drain()
        NSLog("Steno audio peak ms: input %ld, decoder %ld, format changes %ld, gap %d",
              capacity.highWaterMS, inference.budget.highWaterMS, pipeline?.formatChanges ?? 0, gap || failed ? 1 : 0)
        DispatchQueue.main.async { done(message) }
      }
    }
  }
}

final class Microphone: ObservableObject {
  @Published private(set) var active = false
  @Published private(set) var finishing = false
  @Published private(set) var status = ""
  @Published private(set) var problem = ""
  @Published private(set) var denied = false
  @Published private(set) var inputs = InputList(devices: [], defaultID: nil)
  @Published private(set) var selection = UserDefaults.standard.string(forKey: "micID") ?? ""
  @Published private(set) var current: MicInput?
  var savedName: String { UserDefaults.standard.string(forKey: "micName") ?? "Microphone" }
  var selected: MicInput? { inputs.resolve(selection) }
  var deviceLabel: String {
    if let current { return current.name }
    if let selected { return selection.isEmpty ? "Default · " + selected.name : selected.name }
    return selection.isEmpty ? "No input available" : savedName + " · Disconnected"
  }

  private var waitingForInput = false

  private func updateInputs(_ list: InputList) {
    inputs = list
    if waitingForInput, selected != nil { clearError() }
  }

  private func noInput() {
    waitingForInput = true
    stop("Microphone unavailable. Reconnect it or choose another input.")
  }

  private func permissionDenied() {
    denied = true
    stop("Allow microphone access to start Steno.")
  }

  #if STENO_UI_CHECK
  enum TestStart { case missing, denied, waiting }
  var testStart: TestStart?
  func refreshInputs() {}
  func simulateDevices(_ list: InputList, selection id:String) {
    selection = id
    updateInputs(list)
  }
  func simulateInput() {
    current = MicInput(id: "fixture", name: "Simulated input")
    active = true
    started()
  }
  #else
  func refreshInputs() {
    // Personal and shared capture have separate engines but a single device preference.
    if !active && !finishing { selection = UserDefaults.standard.string(forKey:"micID") ?? "" }
    updateInputs(.read())
    if denied && AVCaptureDevice.authorizationStatus(for:.audio) == .authorized { clearError() }
  }
  #endif

  func select(_ id: String) {
    guard !active && !finishing else { return }
    selection = id
    #if !STENO_UI_CHECK
    UserDefaults.standard.set(id, forKey: "micID")
    UserDefaults.standard.set(selected?.name, forKey: "micName")
    #endif
    clearError()
  }

  private var token = UUID()
  var playback: PlaybackReference?
  private var capture: Capture?
  private var activity: CaptureActivity?
  // Capture onset → phrase ID. Use the same onset for pending and final rows.
  private(set) var pending: [UInt64: UInt64] = [:]
  private var decoding: Set<UInt64> = []
  var didBegin: () -> Void = {}
  var didFinish: () -> Void = {}
  var finalized: ((String, UInt64) -> Void)?
  private var completion: (() -> Void)?
  var changed: () -> Void = {}

  func start() {
    guard !active && !finishing else { return }
    active = true
    clearError()
    status = "Checking microphone access…"
    #if STENO_UI_CHECK
    switch testStart {
    case .missing: noInput()
    case .denied: permissionDenied()
    case .waiting: break
    case nil: simulateInput()
    }
    #else
    let key = token
    AVCaptureDevice.requestAccess(for: .audio) { allowed in
      DispatchQueue.main.async {
        guard self.token == key else { return }
        guard allowed else {
          self.permissionDenied()
          return
        }
        self.refreshInputs()
        guard let selected = self.selected else {
          self.noInput()
          return
        }
        self.current = selected
        self.status = "Starting offline transcription…"
        let capture = Capture()
        capture.owner = self
        capture.playback = self.playback
        self.capture = capture
        capture.start(selected)
      }
    }
    #endif
  }

  func clearError() {
    waitingForInput = false
    problem = ""
    denied = false
  }

  fileprivate func started() {
    if active {
      if activity == nil { activity = CaptureActivity() }
      didBegin()
    }
    if active && pending.isEmpty { status = Activity.listening.rawValue }
  }

  func update(_ state: Activity, _ ms: UInt64) {
    switch state {
    case .speech:
      pending[ms] = st_begin(ms)
      changed()
    case .processing:
      decoding.insert(ms)
    case .listening:
      if !decoding.contains(ms) { commit("", ms) }
    }
    updateStatus()
  }

  private func updateStatus() {
    guard active else { return }
    if pending.count > decoding.count { status = Activity.speech.rawValue }
    else if !decoding.isEmpty { status = "Listening · Transcribing \(decoding.count)" }
    else { status = Activity.listening.rawValue }
  }

  func commit(_ text: String, _ ms: UInt64) {
    guard let id = pending.removeValue(forKey: ms) else { return }
    decoding.remove(ms)
    if let finalized {
      st_finish(id, "")
      if !text.isEmpty { finalized(text, ms) }
    } else { st_finish(id, text) }
    updateStatus()
    changed()
  }

  func stop(_ message: String = "", then: (() -> Void)? = nil) {
    if let then { completion = then }
    if !message.isEmpty { problem = message }
    guard !finishing else { return }
    token = UUID()
    active = false
    guard let capture else { complete(nil); return }
    finishing = true
    status = "Finishing last phrase…"
    capture.close { self.complete($0) }
  }

  private func complete(_ error: String?) {
    if let error { problem = error }
    for ms in Array(pending.keys) { commit("", ms) }
    capture?.owner = nil
    capture = nil
    activity = nil
    current = nil
    refreshInputs()
    finishing = false
    status = ""
    didFinish()
    let done = completion
    completion = nil
    done?()
  }
}

func microphonePCM(_ sample: CMSampleBuffer) throws -> AVAudioPCMBuffer {
  guard let description = sample.formatDescription,
    let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
    asbd.pointee.mFormatID == kAudioFormatLinearPCM,
    asbd.pointee.mSampleRate.isFinite, asbd.pointee.mSampleRate > 0,
    (1...65535).contains(asbd.pointee.mChannelsPerFrame),
    sample.numSamples > 0, sample.numSamples <= Int(Int32.max)
  else { throw AudioFailure("Invalid microphone format. Check Sound → Input.") }
  // The ASBD-only initializer rejects >2 channels. Some built-in arrays
  // supply no layout, so keep the device's channels in their original order.
  let count = asbd.pointee.mChannelsPerFrame
  let layout = count > 2 ? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | count) : nil
  guard let format = AVAudioFormat(streamDescription: asbd, channelLayout: layout),
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples))
  else { throw AudioFailure("Invalid microphone format. Check Sound → Input.") }
  buffer.frameLength = buffer.frameCapacity
  guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
    frameCount: Int32(sample.numSamples), into: buffer.mutableAudioBufferList) == noErr
  else { throw AudioFailure("Couldn’t read microphone audio.") }
  return buffer
}
