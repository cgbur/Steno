import SwiftUI

// State changes only. No audio samples, timer or continuous animation.
struct Ink: View {
  var width: CGFloat = 62
  var height: CGFloat = 44
  var strands: Int = 11
  var body: some View {
    Canvas { context, size in
      let brush = GraphicsContext.Shading.linearGradient(
        Gradient(colors: [.indigo, .blue, .cyan]), startPoint: .zero,
        endPoint: CGPoint(x: size.width, y: size.height * 0.4))
      for i in 0..<strands {
        let u = CGFloat(i) / CGFloat(max(1, strands - 1))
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
    }.frame(width: width, height: height).accessibilityHidden(true)
  }
}

// Live speech has a fixed footprint until the reader asks to see the words.
struct VoiceEntry: View {
  let title: String
  let date: Date
  var expanded = false
  var speech: [Message] = []
  var speaking = false
  var shared = false
  var action: String? = nil
  var subtitle: String? = nil
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let open: () -> Void

  private var committed: [Message] {
    speech.filter { $0.entry.speech && !$0.entry.pending && $0.fixture != .removed }
  }

  private var caption: String {
    if let subtitle { return subtitle }
    let time = date.formatted(date: .omitted, time: .shortened)
    let words = committed.reduce(0) { $0 + $1.entry.text.split(whereSeparator: \.isWhitespace).count }
    guard words > 0 else { return "Started " + time }
    return time + "  ·  " + words.formatted() + (words == 1 ? " word" : " words")
  }

  private var preview: String {
    guard let last = committed.last else { return subtitle ?? title }
    return last.display + " · " + String(last.entry.text.prefix(180))
  }

  var body: some View {
    Button(action: open) {
      HStack(spacing: 16) {
        Ink(width: 78, height: 48, strands: min(17, 7 + Int(log2(Double(committed.count + 1)))))
          .opacity(speaking ? 1 : 0.62)
          .scaleEffect(y: speaking && !reduceMotion ? 1.14 : 1)
          .animation(reduceMotion ? nil : .easeInOut(duration: 0.65), value: speaking)
        VStack(alignment: .leading, spacing: 4) {
          Text(title).font(.system(size: 16, weight: .medium)).lineLimit(1)
          Text(caption).lineLimit(1).monospacedDigit()
            .font(.callout).foregroundStyle(.secondary)
        }
        Spacer(minLength: 5)
        if shared, let last = committed.last {
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
              Avatar(name: last.author, size: 27)
              Text(last.display).font(.callout.weight(.medium)).foregroundStyle(.secondary)
            }.fixedSize()
            Avatar(name: last.author, size: 27)
          }.help("Latest phrase · " + last.display)
        }
        HStack(spacing: 7) {
          Text(action ?? (expanded ? "Hide transcript" : "View transcript"))
          Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold))
        }.font(.callout.weight(.medium)).foregroundStyle(Color.accentColor).fixedSize()
      }.padding(.horizontal, 20).frame(height: 84)
        .background(LinearGradient(colors: [.indigo.opacity(0.09), .blue.opacity(0.05), .cyan.opacity(0.04)],
                                   startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 16))
        .contentShape(RoundedRectangle(cornerRadius: 16))
    }.buttonStyle(.plain).help(preview)
  }
}

struct WrittenNote: View {
  @Environment(\.readingSize) private var readingSize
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
        Text(verbatim: message.entry.text).font(.system(size: readingSize)).lineSpacing(4)
          .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if message.canRedact {
        MessageOptions(edit: edit, remove: remove, standalone: delete).foregroundStyle(.secondary)
      }
    }.padding(.vertical, 7).padding(.horizontal, 8)
  }
}


struct MarkedMoments: View {
  let phrases: [Message]
  let reveal: (Message) -> Void
  let remove: (Message) -> Void

  var body: some View {
    if !phrases.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        Text("Marked moments").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
        ForEach(phrases) { phrase in
          HStack(spacing: 10) {
            Button { reveal(phrase) } label: {
              HStack(spacing: 12) {
                Image(systemName: "bookmark.fill").foregroundStyle(Color.accentColor)
                Text(clock(phrase.entry.ms)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text(verbatim: phrase.entry.text).font(.system(size: 14)).lineLimit(1)
                Spacer(minLength: 0)
              }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("Show this passage")
            Button { remove(phrase) } label: { Image(systemName: "xmark").font(.caption) }
              .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove bookmark")
          }.padding(.vertical, 6)
        }
      }.padding(14).background(Color.accentColor.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }
  }
}
