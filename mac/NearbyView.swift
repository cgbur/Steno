import SwiftUI

struct NearbyView: View {
  @StateObject var model = NearbyModel()
  @ViewState private var ip = "127.0.0.1"
  @ViewState private var interfaces: [String] = []
  @ViewState private var invite = ""
  @FocusState private var focusInvite: Bool
  @ViewState private var joining = CommandLine.arguments.contains("--join-view")
  @ViewState private var expanded = false
  @ViewState private var correction: Correction?
  @ViewState private var removing: Message?
  @ViewState private var marks = Set<UInt64>()
  @ViewState private var highlighted: UInt64?
  @ViewState private var sampleSent = false
  @ViewState private var leaving = false
  @ViewState private var threadLink = false
  @StateObject var access = AgentAccess()

  private var state: NearbySnapshot { model.state }
  private var live: Bool { model.connected }
  private var reviewing: Bool { live || state.phase == "ended" || (state.phase == "closed" && !model.messages.isEmpty) }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Ink(width: 40, height: 32)
        Text("Steno").font(.title3.weight(.semibold))
        Text("Nearby").font(.title3).foregroundStyle(.secondary)
        Spacer()
        AccessIndicator(access: access)
        if reviewing && !model.messages.isEmpty {
          Button { TranscriptCopy.copy(model.messages) } label: {
            Label("Copy transcript", systemImage: "doc.on.doc")
          }.help("Copies the current words to the clipboard")
        }
        if state.phase != "idle" {
          Button(live ? "Leave" : reviewing ? "Done" : "Cancel") {
            if live { leaving = true } else { reset() }
          }.keyboardShortcut(.cancelAction)
        }
      }.padding(.vertical, 17)
      Divider()
      if reviewing {
        transcript
      } else {
        Spacer()
        setup.frame(maxWidth: 450)
        Spacer()
        Text("Temporary transcript  ·  Microphones start off")
          .font(.callout).foregroundStyle(.secondary).padding(.bottom, 22)
      }
    }
    .padding(.horizontal, 27)
    .frame(minWidth: 620, minHeight: 520)
    .onAppear { model.prepare(); interfaces = NearbyBridge.interfaces() }
    .onDisappear { reset() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in reset() }
    .task {
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 180_000_000)
        if !Task.isCancelled { model.poll() }
      }
    }
    .onChange(of: state.phase) { _, phase in
      if phase != "ready" && phase != "idle" { invite = "" }
      if !live {
        correction = nil; removing = nil; leaving = false
        threadLink = false
        if access.live { access.revoke() }
      }
      if reviewing && !live { expanded = true }
    }
    .confirmationDialog("Leave this transcript?", isPresented: $leaving, titleVisibility: .visible) {
      Button("Leave now", role: .destructive) { access.revoke(); model.leave(keepCopy: true) }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Sharing stops immediately. Unfinished speech and pending changes may be lost. You can copy the transcript until you close this window.")
    }
    .sheet(isPresented: $threadLink) {
      ThreadLinkConsent(source: .nearby, access: access) { threadLink = false }
    }
    .sheet(item: $correction) { item in
      CorrectionSheet(correction: item, maxBytes: 1024) { text in
        if live { model.send("edit", ["id": item.id, "text": text]) }
      }
    }
    .alert("Redact this phrase?", isPresented: Binding(get: { removing != nil },
      set: { if !$0 { removing = nil } }), presenting: removing) { item in
      Button("Cancel", role: .cancel) {}
      Button("Redact", role: .destructive) {
        if live { model.send("redact", ["id": item.id]) }
      }
    } message: { _ in Text("Steno will request removal from the other copy. Wait for a receipt before leaving. Already copied text can’t be recalled.") }
  }

  private func reset() {
    if access.live { access.revoke() }
    model.leave(keepCopy: false)
    ip = "127.0.0.1"
    invite = ""
    marks = []
    highlighted = nil
    sampleSent = false
    expanded = false
  }

  private func title(_ heading: String, _ detail: String) -> some View {
    VStack(spacing: 9) {
      Text(heading).font(.system(size: 26, weight: .semibold))
      Text(detail).font(.body).foregroundStyle(.secondary).lineSpacing(3)
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }
  }

  private var setup: some View {
    VStack(spacing: 22) {
      Ink(width: 104, height: 65)
      switch state.phase {
      case "idle":
        title("Share a live transcript", "Stay on your usual call. Each person can share speech from their own microphone. Copy what you want to keep before closing.")
        Picker("How to connect", selection: $joining) {
          Text("Create an invite").tag(false)
          Text("Join with an invite").tag(true)
        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 350)
        if joining {
          SecureField("Paste invitation", text: $invite).textFieldStyle(.roundedBorder)
            .focused($focusInvite).onAppear { DispatchQueue.main.async { focusInvite = true } }
            .onSubmit { if !invite.isEmpty && !model.busy { model.send("inspect", ["invite": invite]) } }
          Button("Review invitation") { model.send("inspect", ["invite": invite]) }
            .disabled(invite.isEmpty).buttonStyle(.borderedProminent)
        } else {
          Picker("Connect via", selection: $ip) {
            Text("This Mac only").tag("127.0.0.1")
            ForEach(interfaces, id: \.self) { address in Text("Private network · " + address).tag(address) }
          }.frame(maxWidth: 350)
          Button("Create invitation") { model.send("host", ["ip": ip]) }.buttonStyle(.borderedProminent)
        }
      case "waiting":
        title("Waiting for one person", ip == "127.0.0.1" ?
          "Paste the invitation in the second window, then compare both codes. The invitation expires in five minutes." :
          "Send the invitation privately to one person on your network. It includes the connection secret and expires in five minutes.")
        if ip == "127.0.0.1" {
          Button("Copy and open second window") {
            model.copyInvite()
            if model.copied { NearbyBridge.newWindow(joining: true) }
          }.buttonStyle(.borderedProminent)
          Button(model.copied ? "Copy again" : "Copy invitation only") { model.copyInvite() }
        } else {
          Button(model.copied ? "Invitation copied" : "Copy invitation") { model.copyInvite() }
            .buttonStyle(.borderedProminent)
        }
        if let address = state.address { Text(address).font(.callout.monospaced()).foregroundStyle(.secondary) }
      case "ready":
        title("Connect to this Mac?", "Confirm the address with the person inviting you. Your microphone stays off.")
        Text(state.address ?? "").font(.title3.monospaced())
        Button("Connect") { model.send("join", ["invite": invite]) }.buttonStyle(.borderedProminent)
      case "verify":
        title("Compare this code", "Confirm the four groups with the other person on your call. If any group differs, cancel.")
        Text(state.code ?? "").font(.system(size: 25, weight: .medium, design: .monospaced))
          .foregroundStyle(Color.accentColor).textSelection(.enabled)
        if state.approved == true {
          Label("Waiting for their approval", systemImage: "checkmark.circle")
        } else {
          Button("The codes match") { model.send("approve", ["code": state.code ?? ""]) }
            .buttonStyle(.borderedProminent)
          if state.remoteApproved == true { Text("The other person approved.").foregroundStyle(.secondary) }
        }
      default:
        title("Couldn’t stay connected", model.problem)
        Button("Start over") { reset() }.buttonStyle(.borderedProminent)
      }
    }.controlSize(.large).disabled(model.busy || model.mic.finishing)
  }

  private func toggle(_ message: Message) {
    if !marks.insert(message.id).inserted { marks.remove(message.id) }
  }

  private var transcript: some View {
    let messages = model.messages
    let saved = messages.filter { marks.contains($0.id) && $0.fixture == nil }
    let blocks = Moment.group(messages)
    return VStack(spacing: 14) {
      if live && !expanded && saved.isEmpty { Spacer() }
      if let start = state.started, live {
        NearbyEntry(mic: model.mic, start: start, messages: messages, expanded: $expanded)
      }
      HStack {
        Label(live ? (state.pending == true ? "Waiting for receipt" : "Encrypted connection") :
          (state.pending == true ? "Ended · Changes unconfirmed" : "Transcript ended"),
              systemImage: live ? "lock.fill" : "checkmark.circle")
          .foregroundStyle(.secondary)
        Spacer()
        if live { ThreadLinkButton { threadLink = true }.padding(.horizontal, 8) }
        if let last = messages.last(where: { $0.fixture == nil }) {
          Button { toggle(last) } label: {
            Label(marks.contains(last.id) ? "Marked" : "Mark moment",
                  systemImage: marks.contains(last.id) ? "bookmark.fill" : "bookmark")
          }.keyboardShortcut("b", modifiers: .command).buttonStyle(.plain)
        }
      }
      if !live {
        Text(model.problem.isEmpty ? "Copy any words you want to keep before closing." : model.problem)
          .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
      }
      if !expanded && saved.isEmpty {
        Spacer()
      } else {
        ScrollViewReader { reader in
          ScrollView {
            VStack(spacing: 12) {
              MarkedMoments(phrases: saved) { item in
                expanded = true
                highlighted = item.id
                DispatchQueue.main.async { reader.scrollTo(Moment.anchor(for: item.id, in: blocks), anchor: .center) }
              } remove: { toggle($0) }
              if expanded {
                TranscriptPage(blocks: blocks, wide: false, highlight: highlighted,
                  allowEdits: live, edit: { correction = Correction(room: .night, message: $0, parent: nil) },
                  redact: { removing = $0 }, marks: marks, mark: toggle)
              }
            }.padding(.trailing, 14)
          }
        }
      }
      if live {
        NearbyControls(model: model, mic: model.mic, sampleSent: $sampleSent)
      }
    }.padding(.vertical, 18)
  }
}

private struct NearbyEntry: View {
  @ObservedObject var mic: Microphone
  let start: UInt64
  let messages: [Message]
  @Binding var expanded: Bool

  var body: some View {
    VoiceEntry(title: "Shared transcript", date: Date(timeIntervalSince1970: Double(start)/1000),
               expanded: expanded, speech: messages,
               speaking: mic.active && mic.status == Activity.speech.rawValue, shared: true) {
      expanded.toggle()
    }
  }
}

private struct NearbyControls: View {
  @ObservedObject var model: NearbyModel
  @ObservedObject var mic: Microphone
  @Binding var sampleSent: Bool
  @ViewState private var picking = false

  var body: some View {
    VStack(spacing: 11) {
      if !mic.problem.isEmpty { Text(mic.problem).foregroundStyle(.orange) }
      Divider()
      HStack {
        Button { picking.toggle() } label: {
          Label(mic.active ? "Mic on" : "Mic off", systemImage: mic.active ? "mic.fill" : "mic.slash")
            .foregroundStyle(mic.active ? Color.red : Color.secondary)
        }.buttonStyle(.plain).popover(isPresented: $picking) { InputPicker(mic: mic).frame(width: 345).padding(18) }
        Spacer()
        if !sampleSent && !mic.active {
          Button("Send sample phrase") {
            sampleSent = true
            model.share(model.host ? "Sample · Let’s meet at the ferry terminal." : "Sample · The boat leaves at nine.")
          }.disabled(mic.finishing)
        }
        Button(mic.finishing ? "Finishing…" : mic.active ? "Stop sharing" : "Share my speech") {
          if mic.active { mic.stop() } else { model.startMic() }
        }.disabled(mic.finishing).controlSize(.large).buttonStyle(.borderedProminent)
      }
      Text("Only finished phrases are sent. This transcript disappears when you close it.")
        .font(.callout).foregroundStyle(.secondary)
    }
  }
}
