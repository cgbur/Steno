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
