import SwiftUI

// A static page ornament. It never samples the microphone or represents a level.
private struct Ink: View {
  var body: some View {
    Canvas { context, size in
      let brush = GraphicsContext.Shading.linearGradient(
        Gradient(colors: [.indigo, .blue, .cyan]), startPoint: .zero,
        endPoint: CGPoint(x: size.width, y: size.height * 0.4))
      for i in 0...10 {
        let u = CGFloat(i) / 10
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
          CGPoint(x: x * size.width, y: y * size.height)
        }
        var line = Path()
        line.move(to: point(0.02, 0.55))
        line.addCurve(to: point(0.48, 0.48), control1: point(0.23, 0.56 + u * 0.12),
                      control2: point(0.28 + u * 0.06, -0.48 + u * 1.07))
        line.addCurve(to: point(0.98, 0.44), control1: point(0.62, 1.58 - u * 1.35),
                      control2: point(0.76 + u * 0.1, 0.48 - u * 0.16))
        context.stroke(line, with: brush, style: StrokeStyle(lineWidth: 0.95, lineCap: .round))
      }
    }.frame(width: 62, height: 44).accessibilityHidden(true)
  }
}

// Live speech has a fixed footprint until the reader asks to see the words.
struct VoiceEntry: View {
  let title: String
  let date: Date
  let open: () -> Void

  var body: some View {
    Button(action: open) {
      HStack(spacing: 16) {
        Ink()
        VStack(alignment: .leading, spacing: 4) {
          Text(title).font(.system(size: 16, weight: .medium)).lineLimit(1)
          Text("Started \(date.formatted(date: .omitted, time: .shortened))")
            .font(.callout).foregroundStyle(.secondary)
        }
        Spacer(minLength: 5)
        HStack(spacing: 7) {
          Text("View transcript")
          Image(systemName: "chevron.right").font(.caption.weight(.semibold))
        }.font(.callout.weight(.medium)).foregroundStyle(.secondary)
      }.padding(.horizontal, 20).frame(height: 84)
        .background(LinearGradient(colors: [.indigo.opacity(0.09), .blue.opacity(0.05), .cyan.opacity(0.04)],
                                   startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 16))
        .contentShape(RoundedRectangle(cornerRadius: 16))
    }.buttonStyle(.plain).accessibilityHint("Show the words without interrupting capture")
  }
}

struct WrittenNote: View {
  let message: Message
  var personal = true
  let edit: () -> Void
  var delete: Bool = false
  let remove: () -> Void

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 16) {
      Text(message.date, format: .dateTime.hour().minute()).font(.callout.monospacedDigit())
        .frame(width: 68, alignment: .trailing).foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 4) {
        if !personal { Text(message.display).font(.callout.weight(.semibold)) }
        Text(verbatim: message.entry.text).font(.system(size: 15.5)).lineSpacing(4)
          .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if message.canRedact {
        MessageOptions(edit: edit, remove: remove, standalone: delete).foregroundStyle(.secondary)
      }
    }.padding(.vertical, 7).padding(.horizontal, 8)
  }
}
