import SwiftUI

struct OfflineCopy: Decodable {
  enum Stage: String, Decodable { case writing, waiting, received }
  struct Line: Decodable, Identifiable {
    let id, elapsed: UInt64
    let speaker: String
    let text: String?
    let edited: Bool
  }
  let stage: Stage
  let rows: [Line]
}

@MainActor final class OfflineModel: ObservableObject {
  @Published private(set) var copy: OfflineCopy?
  @Published private(set) var busy = false
  @Published private(set) var failed = false
  private static let queue = DispatchQueue(label: "steno.offline.preview", qos: .userInitiated)
  private var generation = UUID()

  nonisolated static func read(_ op: String) -> Data? {
    guard let reply = st_mail_demo(op) else { return nil }
    defer { st_free(reply) }
    return Data(bytes: reply, count: strlen(reply))
  }

  func send(_ op: String) {
    guard !busy else { return }
    let token = generation
    busy = true
    failed = false
    if op == "start" { copy = nil }
    Self.queue.async { [weak self] in
      let result = Self.read(op).flatMap { try? JSONDecoder().decode(OfflineCopy.self, from: $0) }
      DispatchQueue.main.async { [weak self] in
        guard let self, token == self.generation else { return }
        self.copy = result
        self.failed = result == nil
        self.busy = false
      }
    }
  }

  func close() {
    generation = UUID()
    copy = nil
    busy = false
    failed = false
    Self.queue.async { _ = Self.read("end") }
  }

  func shutdown() { Self.queue.sync { _ = Self.read("end") } }
}

struct OfflinePreview: View {
  @ObservedObject var model: OfflineModel
  @ObservedObject var access: AgentAccess
  let close: () -> Void
  @ViewState private var consent = false

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Ink(width: 44, height: 30)
        VStack(alignment: .leading, spacing: 2) {
          Text("The morning ferry").font(.title2.weight(.semibold))
          Text("Offline delivery  ·  Local demo").font(.callout).foregroundStyle(.secondary)
        }
        Spacer()
        Button("Done", action: close)
      }
      if let copy = model.copy {
        content(copy).disabled(model.busy)
      } else {
        VStack(spacing: 14) {
          if model.failed {
            Text("Couldn’t open the sample devices.")
            Button("Try again") { model.send("start") }
          } else {
            ProgressView("Preparing three encrypted copies…")
          }
        }.frame(maxWidth: .infinity, minHeight: 240)
      }
    }.padding(22).frame(width: 570)
      .onAppear { model.send("start") }
      .onDisappear {
        if access.transcript == UInt64.max { access.revoke() }
        model.close()
      }
      .sheet(isPresented: $consent) {
        ThreadLinkConsent(source: .offline, access: access) { consent = false }
      }
  }

  @ViewBuilder private func content(_ copy: OfflineCopy) -> some View {
    let writing = copy.stage == .writing
    let received = copy.stage == .received
    HStack(spacing: 20) {
      ForEach(["Maya", "Leo", "Nora"], id: \.self) { name in
        let online = name == "Nora" ? received : writing
        HStack(spacing: 8) {
          Avatar(name: name, size: 32).opacity(online ? 1 : 0.6)
          VStack(alignment: .leading, spacing: 2) {
            Text(name).fontWeight(.medium)
            Text(online ? (received ? "Received" : "Synced") : "Offline")
              .font(.callout).foregroundStyle(.secondary)
          }
          Spacer(minLength: 0)
        }
      }
    }.padding(12).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    if copy.stage == .waiting {
      VStack(spacing: 10) {
        Image(systemName: "lock.doc").font(.system(size: 31)).foregroundStyle(Color.accentColor)
        Text("Waiting for Nora").font(.title3.weight(.semibold))
        Text("Both speakers are offline. Nora’s encrypted updates are waiting in the mailbox.")
          .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(width: 335)
      }.frame(maxWidth: .infinity, minHeight: 205)
    } else {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          ForEach(copy.rows) { row in
            HStack(alignment: .firstTextBaseline, spacing: 14) {
              Text(clock(row.elapsed)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
              VStack(alignment: .leading, spacing: 2) {
                HStack {
                  Text(row.speaker).font(.callout.weight(.semibold))
                  if row.edited && row.text != nil { Text("Edited").font(.caption).foregroundStyle(.secondary) }
                }
                if let text = row.text { Text(verbatim: text).textSelection(.enabled) }
                else { Text("Phrase redacted").italic().foregroundStyle(.secondary) }
              }
              Spacer(minLength: 0)
              if writing && row.id == 2 && !row.edited {
                Button("Correct time") { model.send("correct") }.help("Change nine to nine thirty")
              } else if writing && row.id == 4 && row.text != nil {
                Button("Redact code") { model.send("redact") }
              }
            }
          }
        }.padding(.horizontal, 5).padding(.vertical, 2)
      }.frame(height: 205)
    }
    Divider()
    if writing {
      Text("Nora was included from the start. Try changing a phrase before she opens Steno.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    } else if received {
      Text("Nora’s copy is saved. Closing the demo deletes all three sample libraries.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    HStack {
      if received {
        if access.transcript == UInt64.max { AccessIndicator(access: access) }
        else {
          Button("Start over") { model.send("start") }
        }
      }
      Spacer()
      if model.busy { ProgressView().controlSize(.small) }
      switch copy.stage {
      case .writing:
        Button("Take both speakers offline") { model.send("close") }.buttonStyle(.borderedProminent)
      case .waiting:
        Button("Open Nora’s copy") { model.send("receive") }.buttonStyle(.borderedProminent)
      case .received:
        Button("Copy thread link…") { consent = true }.buttonStyle(.borderedProminent)
      }
    }
  }
}
