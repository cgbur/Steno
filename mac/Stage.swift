import SwiftUI

// The invitation view gets presence only. Never pass it speech, activity or an excerpt.
struct OpenThread: View {
  let title: String
  let names: [String]
  let joined: Bool
  let open: () -> Void

  var body: some View {
    Button(action: open) {
      HStack(spacing: 16) {
        VStack(alignment: .leading, spacing: 12) {
          HStack(spacing: 6) {
            Circle().fill(.teal).frame(width: 7, height: 7)
            Text(joined ? "YOU’RE IN" : "IN PROGRESS").tracking(1.2).font(.caption2.weight(.bold))
          }.foregroundStyle(.secondary)
          Text(title).font(.system(size: 23, weight: .semibold, design: .rounded)).lineLimit(1)
          HStack(spacing: 10) {
            FaceStack(names: names, size: 28)
            Text(names.isEmpty ? "Waiting for people" : names.formatted(.list(type: .and)))
              .font(.callout.weight(.medium)).lineLimit(1).foregroundStyle(.secondary)
          }
        }
        Spacer(minLength: 4)
        Text(joined ? "Return" : "Join").font(.body.weight(.semibold)).fixedSize()
          .padding(.horizontal, 24).padding(.vertical, 9).foregroundStyle(.white)
          .background(Color.indigo, in: Capsule())
      }.padding(.horizontal, 24).padding(.vertical, 21)
        .background(LinearGradient(colors: [.indigo.opacity(0.13),.purple.opacity(0.045),.cyan.opacity(0.09)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 22))
        .contentShape(RoundedRectangle(cornerRadius: 22))
    }.buttonStyle(.plain)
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

// Each strand belongs to a speaker. It lifts briefly for a finalized phrase, then settles.
// Geometry is independent of the microphone level and of elapsed time.
struct ThreadInk: View {
  let names: [String]
  let speech: [Message]
  let activeVoice: String?
  let compact: Bool
  @Environment(\.accessibilityReduceMotion) private var reduced
  @ViewState private var latest: String?
  private var speakers: [String] {
    var list = names
    for message in speech where !list.contains(message.author) { list.append(message.author) }
    return Array(list.prefix(8))
  }
  private let palette: [Color] = [
    Color(red: 0.45, green: 0.91, blue: 1), Color(red: 0.73, green: 0.61, blue: 1),
    Color(red: 1, green: 0.65, blue: 0.78), Color(red: 0.55, green: 0.94, blue: 0.78)
  ]

  private func draw(_ context: inout GraphicsContext, _ size: CGSize, phase: Double, list: [String], voice: String?) {
    for (i, name) in list.enumerated() {
      let color = palette[i % palette.count]
      let a = Double(i) * 2.25
      let movement = name == voice && !reduced ? 0.055 * sin(phase) : 0
      let offset = 0.12 * cos(a)
      for j in 0..<13 {
        let t = Double(j) / 12 - 0.5
        func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: size.width * x, y: size.height * y) }
        var path = Path()
        path.move(to: point(-0.02, 0.49 + offset + t * 0.07))
        path.addCurve(to: point(0.49, 0.49 - offset * 0.65),
                      control1: point(0.17, 0.52 + offset + t * 0.1),
                      control2: point(0.30, 0.48 + 0.68 * cos(a) + t * 0.49 + movement))
        path.addCurve(to: point(1.02, 0.5 - offset),
                      control1: point(0.68, 0.51 - 0.66 * cos(a) - t * 0.49 - movement),
                      control2: point(0.78, 0.5 - offset + t * 0.14))
        let shade = GraphicsContext.Shading.linearGradient(Gradient(colors: [
          color.opacity(0.035), color.opacity(0.65), color, color.opacity(0.5), color.opacity(0.025)
        ]), startPoint: .zero, endPoint: point(1, 0))
        context.opacity = voice == nil || voice == name ? 0.79 : 0.37
        context.stroke(path, with: shade, lineWidth: compact ? 0.65 : 1)
      }
    }
  }

  var body: some View {
    let list = speakers
    let voice = activeVoice ?? latest
    VStack(alignment: .leading, spacing: 0) {
      if !compact {
        HStack {
          Text("IN THE TRANSCRIPT").tracking(1.3).font(.caption2.weight(.semibold))
          Spacer()
          Image(systemName: "waveform")
        }.foregroundStyle(.white.opacity(0.68)).padding(.horizontal, 22).padding(.top, 19)
      }
      TimelineView(.animation(minimumInterval: 1.0 / 12, paused: voice == nil || reduced)) { tick in
        Canvas { context, size in
          draw(&context, size, phase: tick.date.timeIntervalSinceReferenceDate * 1.45, list: list, voice: voice)
        }
      }.frame(height: compact ? 55 : 179).accessibilityHidden(true)
      if !compact {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 23) {
            ForEach(Array(list.enumerated()), id: \.offset) { i, name in
              HStack(spacing: 7) {
                Circle().fill(palette[i % palette.count]).frame(width: 8, height: 8)
                Text(name).fontWeight(.medium)
              }.foregroundStyle(.white.opacity(voice == name ? 1 : 0.77))
                .animation(reduced ? nil : .easeInOut(duration: 0.6), value: voice)
            }
          }.padding(.horizontal, 22)
        }.padding(.bottom, 21)
      }
    }.background(LinearGradient(colors: [Color(red: 0.08, green: 0.095, blue: 0.22),
      Color(red: 0.17, green: 0.14, blue: 0.34), Color(red: 0.05, green: 0.14, blue: 0.24)],
      startPoint: .topLeading, endPoint: .bottomTrailing))
      .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : 22))
      .task(id: speech.last?.id) {
        guard let last = speech.last, !reduced else { latest = nil; return }
        latest = last.author
        try? await Task.sleep(nanoseconds: 3_800_000_000)
        if !Task.isCancelled { latest = nil }
      }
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
        Text("Start again").font(.title3.weight(.semibold))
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
            }.buttonStyle(.plain).help("Review readers · " + people.joined(separator: ", "))
          }
        }
      }.padding(.vertical, 9)
    }
  }
}
