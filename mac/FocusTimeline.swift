import SwiftUI

struct PendingMark: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ViewState private var sweep = false

  var body: some View {
    Capsule().fill(Color.secondary.opacity(0.18))
      .frame(width: 68, height: 7)
      .overlay {
        if !reduceMotion {
          LinearGradient(colors: [.clear, .secondary.opacity(0.13), .clear],
                         startPoint: .leading, endPoint: .trailing)
            .frame(width: 42).offset(x: sweep ? 58 : -58)
            .animation(.easeInOut(duration: 3.6).repeatForever(autoreverses: false), value: sweep)
            .onAppear { sweep = true }
        }
      }.clipShape(Capsule()).padding(.vertical, 6)
      .accessibilityElement().accessibilityLabel("Speech awaiting transcription")
  }
}

// Each mark represents an observed speech onset, never estimated amplitude.
// The scale expands only when an event crosses the current time range.
struct FocusTimeline: View {
  let messages: [Message]
  let jump: (UInt64) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static func lanes(_ messages: [Message]) -> [[Message]] {
    let rows = messages.filter { $0.entry.speech && $0.fixture == nil }
      .sorted { ($0.entry.ms, $0.id) < ($1.entry.ms, $1.id) }
    return Dictionary(grouping: rows, by: \.author).values.sorted {
      ($0[0].entry.ms, $0[0].author) < ($1[0].entry.ms, $1[0].author)
    }
  }

  private func lane(_ rows: [Message], span: UInt64, color: Color) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 7) {
        Circle().fill(color).frame(width: 7, height: 7)
        Text(rows.first?.display ?? "You").font(.callout.weight(.medium))
      }
      GeometryReader { proxy in
        let width = max(1, proxy.size.width - 16)
        ZStack(alignment: .leading) {
          Capsule().fill(.quaternary).frame(height: 2)
          ForEach(0...4, id: \.self) { i in
            Capsule().fill(.quaternary).frame(width: 1, height: 10)
              .offset(x: 8 + width * CGFloat(i) / 4)
          }
          ForEach(rows) { message in
            Button { jump(message.id) } label: {
              Capsule().fill(color.opacity(message.entry.pending ? 0.27 : 0.72))
                .frame(width: 5, height: 21).frame(width: 16, height: 32).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(message.entry.pending)
              .offset(x: width * CGFloat(message.entry.ms) / CGFloat(span))
              .accessibilityLabel(message.display + " " + clock(message.entry.ms))
              .help(clock(message.entry.ms) + "  " + String(message.entry.text.prefix(100)))
          }
        }.frame(height: 32)
          .animation(reduceMotion ? nil : .easeInOut(duration: 0.8), value: span)
      }.frame(height: 32)
    }
  }

  var body: some View {
    let lanes = Self.lanes(messages)
    let last = lanes.compactMap { $0.last?.entry.ms }.max() ?? 0
    let span = (last / 60000 + 1) * 60000
    VStack(alignment: .leading, spacing: 24) {
      HStack {
        Text("Speech activity").font(.headline)
        Spacer()
        Text("Phrase starts").foregroundStyle(.secondary).font(.caption)
      }
      if lanes.isEmpty { lane([], span: span, color: .secondary) }
      ForEach(Array(lanes.enumerated()), id: \.element.first!.author) { index, rows in
        lane(rows, span: span, color: [Color.accentColor, .purple, .orange, .indigo][index % 4])
      }
      HStack {
        Text(clock(0))
        Spacer()
        Text(clock(span / 2))
        Spacer()
        Text(clock(span))
      }.monospacedDigit().font(.caption).foregroundStyle(.secondary)
    }.padding(26).background(.background, in: RoundedRectangle(cornerRadius: 20))
      .overlay(RoundedRectangle(cornerRadius: 20).stroke(.quaternary))
      .frame(maxWidth: 700).padding(.horizontal, 12)
  }
}
