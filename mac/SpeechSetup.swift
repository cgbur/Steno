import SwiftUI

@MainActor final class SpeechSetup: ObservableObject {
  enum Phase: Equatable {
    case checking, fetching(Double), failed(String), deferred, ready
  }
  #if STENO_UI_CHECK
  @Published var phase: Phase = .ready
  #else
  @Published private(set) var phase: Phase = .checking
  #endif
  private var work: Task<Void,Never>?
  private var generation = UUID()

  var ready: Bool { phase == .ready }

  func prepare() {
    guard work == nil, !ready else { return }
    phase = .checking
    let token = UUID()
    generation = token
    work = Task { [weak self] in
      do {
        _ = try await ModelStore.prepare { [weak self] value in
          Task { @MainActor [weak self] in
            guard let self, generation == token, work != nil else { return }
            if case .fetching(let previous) = phase, previous >= value { return }
            phase = .fetching(min(1,max(0,value)))
          }
        }
        guard let self, generation == token else { return }
        work = nil
        phase = .ready
      } catch {
        guard let self, generation == token else { return }
        work = nil
        if error is CancellationError { phase = .deferred }
        else if let reason = error as? AudioFailure {
          phase = .failed(reason.localizedDescription)
        } else if (error as NSError).code == NSFileWriteOutOfSpaceError {
          phase = .failed("Free some disk space and try again.")
        } else if error is URLError {
          phase = .failed("Check your internet connection and try again.")
        } else {
          phase = .failed("Steno couldn’t save the download. Check disk space and folder access.")
        }
      }
    }
  }

  func cancel() {
    guard let work else { return }
    generation = UUID()
    work.cancel()
    self.work = nil
    phase = .deferred
  }
}

struct SpeechSetupView: View {
  @ObservedObject var setup: SpeechSetup

  private var model: (name:String, bytes:Int64, fraction:Double) {
    guard case .fetching(let progress) = setup.phase else { return ("",0,0) }
    let boundary = ModelStore.detectorShare
    if progress < boundary {
      return ("Silero VAD",ModelStore.silero.bytes,progress / boundary)
    }
    return ("Cohere Transcribe Nano",ModelStore.nano.bytes,(progress-boundary)/(1-boundary))
  }
  private var verifying:Bool { model.fraction >= ModelStore.checkingFile - 1e-10 }
  private var detail: String {
    let size = ByteCountFormatter.string(fromByteCount:model.bytes,countStyle:.file)
    if verifying { return "\(model.name) · Checking file integrity" }
    let current = ByteCountFormatter.string(fromByteCount:Int64(Double(model.bytes)*model.fraction),countStyle:.file)
    return "\(model.name) · \(current) of \(size)"
  }

  private var status: String {
    switch setup.phase {
    case .checking: "Checking speech models…"
    case .fetching: verifying ? "Verifying download…" : model.fraction == 0 ? "Connecting to Hugging Face…" : "Downloading speech models"
    case .failed: "Speech setup interrupted"
    case .deferred: "Download to transcribe offline"
    case .ready: ""
    }
  }

  var body: some View {
    HStack(alignment:.center,spacing:15) {
      Image(systemName:"arrow.down.circle").font(.system(size:26,weight:.light))
        .foregroundStyle(StageInk.accent).accessibilityHidden(true)
      VStack(alignment:.leading,spacing:6) {
        HStack {
          Text(status).font(.system(size:14,weight:.semibold))
          Spacer()
          if case .fetching(let value) = setup.phase, !verifying {
            Text(value > 0 && value < 0.01 ? "<1%" : value.formatted(.percent.precision(.fractionLength(0))))
              .monospacedDigit().foregroundStyle(.secondary)
          }
        }
        if case .fetching(let value) = setup.phase {
          Capsule().fill(.primary.opacity(0.08)).frame(height:5)
            .overlay(alignment:.leading) {
              GeometryReader { geo in
                Capsule().fill(StageInk.accent)
                  .frame(width:value > 0 ? max(5,geo.size.width * value) : 0)
              }
            }.accessibilityElement().accessibilityLabel("Overall download")
            .accessibilityValue(Text(value,format:.percent))
          Text(detail).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            .fixedSize(horizontal:false,vertical:true)
          Text("529 MB from Hugging Face · Transcribes offline")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        } else if case .failed(let reason) = setup.phase {
          Text(reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        } else if setup.phase == .deferred {
          Text("529 MB · Your library is available now.").font(.callout).foregroundStyle(.secondary)
        }
      }
      switch setup.phase {
      case .fetching:
        Button("Cancel") { setup.cancel() }.buttonStyle(.plain)
      case .failed, .deferred:
        Button(setup.phase == .deferred ? "Download" : "Retry") { setup.prepare() }
          .buttonStyle(InkAction())
      case .checking: ProgressView().controlSize(.small)
      case .ready: EmptyView()
      }
    }
    .padding(.horizontal,18).padding(.vertical,15)
    .background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:15))
    .frame(maxWidth:700).padding(.horizontal,24).padding(.bottom,12)
  }
}
