import SwiftUI

struct PairSnapshot: Decodable {
  struct Phrase: Decodable {
    let author, number, revision: Int
    let wall: UInt64
    let text: String?
  }
  struct Copy: Decodable {
    let code: String
    let approved, pending, more: Bool
    let rows: [Phrase]
  }
  let copies: [Copy]
  let online: Bool
  let started: UInt64
  var paired: Bool { started > 0 }

  func messages(for side: Int) -> [Message] {
    copies[side].rows.map { phrase in
      let id = UInt64(2 * phrase.number + phrase.author)
      let entry = Entry(id: id, ms: max(started, phrase.wall) - started,
                        unixMS: phrase.wall, pending: false,
                        text: phrase.text ?? "Phrase redacted", speech: true)
      let speaker = phrase.author == 0 ? "Maya" : "Leo"
      return Message(entry: entry, author: phrase.author == side ? "You" : speaker,
                     fixture: phrase.text == nil ? .removed : nil, displayName: speaker)
    }
  }
}

enum PairBridge {
  static func run(_ command: String) -> PairSnapshot? {
    guard let result = st_pair_demo(command) else { return nil }
    defer { st_free(result) }
    let data = Data(bytes: result, count: strlen(result))
    guard let state = try? JSONDecoder().decode(PairSnapshot.self, from: data),
          state.copies.count == 2 else { return nil }
    return state
  }

  static func check() {
    defer { _ = run(#"{"op":"end"}"#) }
    let initial = run(#"{"op":"start"}"#)!
    precondition(!initial.paired && initial.copies[0].code == initial.copies[1].code)
    for i in 0...1 {
      let state = run(#"{"op":"approve","side":\#(i),"code":"\#(initial.copies[i].code)"}"#)!
      precondition(state.online == (i == 1))
    }
    let shared = run(#"{"op":"advance","side":0}"#)!
    precondition(shared.messages(for: 0).first?.canRedact == true)
    precondition(shared.messages(for: 1).first?.canRedact == false)
    precondition(run(#"{"op":"disconnect"}"#)?.online == false)
    let queued = run(#"{"op":"redact","side":0,"number":1}"#)!
    precondition(queued.copies[0].pending && queued.copies[1].rows[0].text != nil)
    let synced = run(#"{"op":"reconnect"}"#)!
    precondition(synced.online && synced.copies.allSatisfy { !$0.pending && $0.rows[0].text == nil })
    print("Native paired preview passed approval, delivery, offline redaction and reconnect")
  }
}

@MainActor final class PairPreviewModel: ObservableObject {
  @Published private(set) var state: PairSnapshot?
  @Published private(set) var busy = false
  @Published private(set) var failure: String?
  private static let jobs = DispatchQueue(label: "steno.preview.commands", qos: .userInitiated)
  private var generation = UUID()

  func send(_ op: String, side: Int? = nil, phrase: UInt64? = nil, text: String? = nil) {
    guard !busy else { return }
    var action: [String: Any] = ["op": op]
    if let side {
      guard let state, state.copies.indices.contains(side) else { return }
      action["side"] = side
      if op == "approve" { action["code"] = state.copies[side].code }
      if let phrase {
        guard Int(phrase % 2) == side else { return }
        action["number"] = phrase / 2
      }
    }
    if let text { action["text"] = text }
    guard let json = try? JSONSerialization.data(withJSONObject: action) else { return }
    let token = generation
    busy = true
    failure = nil
    if op == "start" { state = nil }
    Self.jobs.async { [weak self] in
      let updated = PairBridge.run(String(decoding: json, as: UTF8.self))
      DispatchQueue.main.async { [weak self] in
        guard let self, self.generation == token else { return }
        self.busy = false
        if let updated { self.state = updated }
        else {
          self.failure = op == "approve" ? "Code unavailable or expired. Start over to compare new codes." :
            "Couldn’t complete this step. Start over to reset both copies."
        }
      }
    }
  }

  func shutdown() {
    Self.jobs.sync { _ = PairBridge.run(#"{"op":"end"}"#) }
  }

  func close() {
    generation = UUID()
    busy = false
    state = nil
    failure = nil
    Self.jobs.async { _ = PairBridge.run(#"{"op":"end"}"#) }
  }
}

struct PairPreview: View {
  @ObservedObject var model: PairPreviewModel
  let close: () -> Void
  @ViewState private var correction: Correction?
  @ViewState private var removing: Message?

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack(spacing: 12) {
        Ink(width: 48, height: 36)
        VStack(alignment: .leading, spacing: 3) {
          Text("Pairing demo").font(.title2.weight(.semibold))
          Text("Two local copies  ·  Sample speech  ·  No microphone").font(.callout).foregroundStyle(.secondary)
        }
        Spacer()
        if let pair = model.state, pair.paired {
          Button(pair.online ? "Disconnect" : "Reconnect") {
            model.send(pair.online ? "disconnect" : "reconnect")
          }.disabled(model.busy)
        }
        Button("Done", action: close)
      }
      Divider()
      if let pair = model.state {
        VStack(alignment: .leading, spacing: 6) {
          Text(pair.paired ? "Saturday on the island" : "Compare the two codes").font(.title.weight(.medium))
          Text(prompt(pair)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack(alignment: .top, spacing: 15) {
          ForEach(0..<2, id: \.self) { side in
            device(pair, side: side)
          }
        }.disabled(model.busy)
      } else {
        HStack { Spacer(); if model.busy { ProgressView("Preparing two encrypted copies…") }; Spacer() }
          .frame(maxHeight: .infinity)
      }
      HStack {
        if let failure = model.failure {
          Text(failure).foregroundStyle(.orange)
        } else {
          Text("Closing this demo removes both temporary copies.").foregroundStyle(.secondary)
        }
        Spacer()
        Button("Start over") { model.send("start") }.disabled(model.busy)
      }.font(.callout)
    }.padding(26).frame(maxWidth: 900, maxHeight: 565)
      .onAppear { model.send("start") }
      .onDisappear { model.close() }
      .sheet(item: $correction) { change in
        CorrectionSheet(correction: change, maxBytes: 1024) { text in
          model.send("edit", side: Int(change.id % 2), phrase: change.id, text: text)
        }
      }
      .alert("Redact this phrase?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
             presenting: removing) { message in
        Button("Cancel", role: .cancel) {}
        Button("Redact", role: .destructive) {
          model.send("redact", side: Int(message.id % 2), phrase: message.id)
        }
      } message: { _ in
        Text("The phrase disappears here immediately and from the other copy when it syncs.")
      }
  }

  private func prompt(_ pair: PairSnapshot) -> String {
    if !pair.paired {
      return "If the codes match, approve each side to open an encrypted connection on this Mac."
    }
    if !pair.online { return "Changes stay on each side until you reconnect. Try correcting or redacting a phrase." }
    return "Add a phrase on either side. Click a blue timestamp to edit or redact that speaker’s words."
  }

  private func device(_ pair: PairSnapshot, side: Int) -> some View {
    let copy = pair.copies[side]
    let name = side == 0 ? "Maya" : "Leo"
    let tint: Color = side == 0 ? .indigo : .purple
    return VStack(spacing: 15) {
      HStack(spacing: 9) {
        Avatar(name: name, size: 32)
        Text(name + "’s Mac").font(.headline)
        Spacer()
        if pair.paired {
          Label(copy.pending ? "Queued" : pair.online ? "Synced" : "Offline",
                systemImage: copy.pending ? "clock" : pair.online ? "lock.fill" : "wifi.slash")
            .font(.callout).foregroundStyle(copy.pending ? Color.orange : Color.secondary)
        }
      }
      Divider()
      if !pair.paired {
        Spacer()
        Text(copy.code).font(.system(size: 23, weight: .medium, design: .monospaced))
          .lineLimit(1).minimumScaleFactor(0.75).foregroundStyle(tint)
          .accessibilityLabel(copy.code.map(String.init).joined(separator: " "))
        Spacer()
        Button {
          model.send("approve", side: side)
        } label: {
          Label(copy.approved ? "Approved" : "Approve on " + name + "’s Mac",
                systemImage: copy.approved ? "checkmark.circle.fill" : "checkmark.shield")
        }.controlSize(.large).buttonStyle(.borderedProminent).tint(tint).disabled(copy.approved)
      } else {
        if copy.rows.isEmpty {
          Spacer()
          Text("No speech yet").foregroundStyle(.secondary)
          Spacer()
        } else {
          ScrollViewReader { reader in
            ScrollView {
              TranscriptPage(blocks: Moment.group(pair.messages(for: side)), wide: false, highlight: nil, emphasizeEdits: true,
                edit: { correction = Correction(room: .night, message: $0, parent: nil) },
                redact: { removing = $0 })
                .padding(.trailing, 8)
              Color.clear.frame(height: 1).id("end")
            }.onChange(of: copy.rows.count) { _, _ in reader.scrollTo("end", anchor: .bottom) }
          }
        }
        Button { model.send("advance", side: side) } label: {
          Label(copy.more ? "Next phrase from " + name : "All phrases added", systemImage: copy.more ? "waveform" : "checkmark")
        }.controlSize(.large).disabled(!copy.more)
      }
    }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(LinearGradient(colors: [tint.opacity(0.07), tint.opacity(0.018)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing),
                  in: RoundedRectangle(cornerRadius: 16))
      .overlay(RoundedRectangle(cornerRadius: 16).stroke(tint.opacity(0.11)))
  }
}
