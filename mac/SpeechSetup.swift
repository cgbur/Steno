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

  private var status: String {
    switch setup.phase {
    case .checking: "Checking speech models…"
    case .fetching(let value): value >= 0.99 ? "Verifying download…" : "Downloading speech models"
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
          if case .fetching(let value) = setup.phase, value < 0.99 {
            Text(value,format:.percent.precision(.fractionLength(0))).monospacedDigit().foregroundStyle(.secondary)
          }
        }
        if case .fetching(let value) = setup.phase {
          ProgressView(value:value).progressViewStyle(.linear).tint(StageInk.accent)
          Text("529 MB from Hugging Face · Audio stays on this Mac")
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
