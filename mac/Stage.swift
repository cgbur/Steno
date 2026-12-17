import SwiftUI

// The invitation view gets presence only. Never pass it speech, activity or an excerpt.
struct OpenThread: View {
  let title: String
  let names: [String]
  let joined: Bool
  var demo = false
  var disabled = false
  var withMic: (() -> Void)?
  let open: () -> Void
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let accent = StageInk.color(0,dark:scheme == .dark)
    HStack(spacing:12) {
      Button(action:open) {
        VStack(alignment:.leading,spacing:10) {
          HStack(spacing:7) {
            Circle().fill(accent).frame(width:7,height:7)
            Text(joined ? "JOINED" : "LIVE").tracking(1.3).font(.caption.weight(.bold))
            if demo { Text("·  Demo").foregroundStyle(.secondary) }
          }.foregroundStyle(accent)
          Text(title).font(.system(size:24,weight:.medium,design:.serif)).lineLimit(1)
          HStack(spacing:10) {
            FaceStack(names:names,size:25)
            Text(names.isEmpty ? "Waiting for people" : names.formatted(.list(type:.and)))
              .font(.callout.weight(.medium)).lineLimit(1).foregroundStyle(.secondary)
          }
        }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
      }.accessibilityHint(joined ? "Return to transcript" : "View with microphone off")
      Button(action:open) {
        Text(joined ? "Return" : "View").font(.body.weight(.semibold)).fixedSize()
          .padding(.horizontal,23).frame(height:38).foregroundStyle(Color(nsColor:.windowBackgroundColor))
          .background(Color.primary,in:Capsule())
      }.help(joined ? "Return to transcript" : "Join with microphone off")
      if !joined, let withMic {
        let label = demo ? "Try demo mic" : "Join with mic"
        Button(action:withMic) {
          Image(systemName:"mic.fill").font(.system(size:16))
            .foregroundStyle(accent).frame(width:38,height:38)
            .background(accent.opacity(0.12),in:Circle()).contentShape(Circle())
        }.accessibilityLabel(label)
          .help(demo ? "Add a sample phrase without using your microphone" : "Join and review who can read your speech")
      }
    }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.65 : 1)
      .padding(.horizontal,22).padding(.vertical,19)
      .background {
        RoundedRectangle(cornerRadius:20).fill(LinearGradient(colors:[accent.opacity(0.16),Color.indigo.opacity(0.09),Color.orange.opacity(0.08)],
                                 startPoint:.topLeading,endPoint:.bottomTrailing))
      }
  }
}

struct FaceStack: View {
  let names: [String]
  var size: CGFloat = 32
  var body: some View {
    HStack(spacing: -size * 0.19) {
      ForEach(Array(names.prefix(4).enumerated()), id: \.offset) { _, name in
        Avatar(name: name, size: size)
          .background(.background, in: Circle()).overlay(Circle().stroke(.background, lineWidth: 2))
      }
    }.fixedSize()
  }
}

struct StartAgain: View {
  let groups: [[String]]
  let review: ([String]) -> Void

  static func ranked(_ history: [[String]]) -> [[String]] {
    var counts: [[String]:Int] = [:]
    var order: [[String]] = []
    for members in history {
      let group = Set(members).sorted()
      guard !group.isEmpty else { continue }
      if counts[group] == nil { order.append(group) }
      counts[group, default: 0] += 1
    }
    return Array(order.sorted { counts[$0]! > counts[$1]! }.prefix(4))
  }

  var body: some View {
    if !groups.isEmpty {
      VStack(alignment: .leading, spacing: 12) {
        Text("People & groups").font(.title3.weight(.semibold))
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 152), spacing: 10)], spacing: 10) {
          ForEach(groups, id: \.self) { people in
            Button { review(people) } label: {
              VStack(alignment: .leading, spacing: 11) {
                HStack {
                  FaceStack(names: people, size: 31)
                  Spacer()
                  Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                }
                Text(people.joined(separator: ", ")).font(.body.weight(.medium)).lineLimit(1)
              }.padding(13).background(.primary.opacity(0.042), in: RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
            }.buttonStyle(.plain).help("Transcripts with " + people.joined(separator: ", "))
          }
        }
      }.padding(.vertical, 9)
    }
  }
}

// A compact primary action for both light and dark paper.
struct InkAction: ButtonStyle {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration:Configuration) -> some View {
    configuration.label.font(.system(size:13,weight:.semibold))
      .foregroundStyle(scheme == .dark ? Color.black : Color.white)
      .padding(.horizontal,16).frame(height:35)
      .background(StageInk.color(0,dark:scheme == .dark),in:Capsule())
      .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
      .contentShape(Capsule())
  }
}
