import AVFoundation
import SwiftUI

struct MicInput: Identifiable, Equatable {
  let id: String
  let name: String
}

struct InputList {
  let devices: [MicInput]
  let defaultID: String?

  func resolve(_ selection: String) -> MicInput? {
    let id = selection.isEmpty ? defaultID : selection
    return devices.first { $0.id == id }
  }

  static func read() -> InputList {
    let discovery = AVCaptureDevice.DiscoverySession(
      deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
    let system = AVCaptureDevice.default(for: .audio)
    var connected = discovery.devices.filter { $0.isConnected && $0.hasMediaType(.audio) }
    if let system, system.isConnected, !connected.contains(where: { $0.uniqueID == system.uniqueID }) {
      connected.insert(system, at: 0)
    }
    return InputList(devices: connected.map { MicInput(id: $0.uniqueID, name: $0.localizedName) },
                     defaultID: system?.uniqueID)
  }

  static func check() {
    let buds = MicInput(id: "bt", name: "Headset")
    let laptop = MicInput(id: "built-in", name: "Computer")
    let before = InputList(devices: [buds, laptop], defaultID: buds.id)
    let after = InputList(devices: [laptop], defaultID: laptop.id)
    precondition(before.resolve("") == buds && before.resolve(laptop.id) == laptop)
    precondition(after.resolve("") == laptop && after.resolve(buds.id) == nil)
    precondition(InputList(devices: [], defaultID: nil).resolve("") == nil)
  }
}

struct InputPicker: View {
  @ObservedObject var mic: Microphone

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      Picker("Microphone", selection: Binding(get: { mic.selection }, set: mic.select)) {
        Text("System default").tag("")
        if !mic.selection.isEmpty && mic.selected == nil {
          Text(mic.savedName + " (disconnected)").tag(mic.selection)
        }
        ForEach(mic.inputs.devices) { input in
          Text(input.name).tag(input.id)
        }
      }.disabled(mic.active || mic.finishing)
      if mic.active || mic.finishing {
        Text("Stop the mic before changing input.").foregroundStyle(.secondary)
      } else if let input = mic.selected {
        Text(mic.selection.isEmpty
          ? "Currently \(input.name). The default is resolved each time you start."
          : "Only \(input.name) will be used. Disconnecting stops capture.")
          .foregroundStyle(.secondary)
      } else {
        Text("Input unavailable. Reconnect it or choose another microphone.").foregroundStyle(.orange)
      }
    }.fixedSize(horizontal: false, vertical: true)
      .onAppear { mic.refreshInputs() }
  }
}
