import AVFoundation
import Speech

// All state transitions happen on the main queue. Ignore late permission
// callbacks and recognition results from a previous capture.
final class Microphone: ObservableObject {
  @Published private(set) var active = false
  @Published private(set) var live = false
  @Published private(set) var partial = ""
  @Published var problem = ""
  private var token = UUID()
  private var engine: AVAudioEngine?
  private var recognition: SFSpeechRecognitionTask?
  private var offset: UInt64 = 0
  var changed: () -> Void = {}

  func start() {
    guard !active else { return }
    active = true
    problem = ""
    let key = token
    SFSpeechRecognizer.requestAuthorization { permission in
      DispatchQueue.main.async {
        guard self.token == key else { return }
        guard permission == .authorized else {
          self.stop("Allow Speech Recognition in Privacy & Security to use the mic.")
          return
        }
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
          DispatchQueue.main.async {
            guard self.token == key else { return }
            if allowed {
              self.capture(key)
            } else {
              self.stop("Allow microphone access in Privacy & Security.")
            }
          }
        }
      }
    }
  }

  private func capture(_ key: UUID) {
    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
      recognizer.supportsOnDeviceRecognition, recognizer.isAvailable
    else {
      stop(
        "On-device English (US) recognition unavailable. Check Dictation settings or type below.")
      return
    }
    let audio = AVAudioEngine()
    let input = audio.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      stop("No microphone available.")
      return
    }
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.requiresOnDeviceRecognition = true
    request.shouldReportPartialResults = true
    request.addsPunctuation = true
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      request.append(buffer)
    }
    engine = audio
    let origin = st_ms()
    do { try audio.start() } catch {
      stop("Couldn’t start the microphone.")
      return
    }
    live = true
    recognition = recognizer.recognitionTask(with: request) { result, error in
      DispatchQueue.main.async {
        guard self.token == key else { return }
        if let transcript = result?.bestTranscription, !transcript.formattedString.isEmpty {
          self.partial = transcript.formattedString
          self.offset = origin + UInt64(max(0, transcript.segments.first?.timestamp ?? 0) * 1000)
        }
        if error != nil {
          self.stop("Recognition stopped. Check local English (US) Dictation and try again.")
        } else if result?.isFinal == true {
          self.stop()
          self.active = true
          self.capture(self.token)
        }
      }
    }
  }

  func stop(_ message: String = "") {
    token = UUID()
    engine?.stop()
    engine?.inputNode.removeTap(onBus: 0)
    engine = nil
    recognition?.cancel()
    recognition = nil
    live = false
    active = false
    problem = message
    if !partial.isEmpty {
      st_add(partial, true, offset)
      partial = ""
      changed()
    }
  }
}
