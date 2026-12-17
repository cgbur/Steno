import SwiftUI

enum AudioPreference: String, CaseIterable {
  case microphone = "Microphone only"
  case remember = "Remember last selection"
  case smart = "Smart suggestion"

  static let key = "steno.audio.preference"
  private static let remembered = "steno.audio.chosenApp"

  static func current(in defaults:UserDefaults = .standard) -> Self {
    defaults.string(forKey:key).flatMap(Self.init(rawValue:)) ?? .remember
  }

  // A digest binds the remembered choice to one installation.
  // App names, audio, process IDs and the actual bundle path stay out of defaults.
  static func save(_ source:MeetingSource?, in defaults:UserDefaults = .standard) {
    if let identity = source?.installation { defaults.set(identity,forKey:remembered) }
    else { defaults.removeObject(forKey:remembered) }
  }

  func match(_ apps:[MeetingSource], in defaults:UserDefaults = .standard) -> MeetingSource? {
    guard self != .microphone else { return nil }
    let matches: [MeetingSource]
    switch self {
    case .remember:
      guard let key = defaults.string(forKey:Self.remembered) else { return nil }
      matches = apps.filter { $0.installation == key }
    case .smart:
      // A browser can be playing any tab. Never infer a meeting from it.
      let conferencing = Set(["us.zoom.xos","com.microsoft.teams","com.microsoft.teams2",
                              "com.apple.FaceTime","com.tinyspeck.slackmacgap","com.cisco.webexmeetingsapp"])
      matches = apps.filter { $0.bundleID.map(conferencing.contains) == true }
    case .microphone: return nil
    }
    return matches.count == 1 ? matches.first : nil
  }
}

struct AudioPreferencePicker: View {
  @AppStorage(AudioPreference.key) private var preference = AudioPreference.remember
  var body: some View {
    Picker("New recordings",selection:$preference) {
      ForEach(AudioPreference.allCases,id:\.self) { Text($0.rawValue).tag($0) }
    }.pickerStyle(.menu)
  }
}
