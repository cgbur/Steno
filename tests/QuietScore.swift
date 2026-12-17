import SwiftUI

// Phrases as small groups of pen strokes. The spacing comes from onsets;
// stroke weight and length come from words, never from invented audio levels.
struct QuietScore: View {
  let rows: [Message]
  @Binding var preview: UInt64?
  let read: (Message) -> Void

  var body: some View {
    ScoreSurface(rows:rows, preview:$preview, read:read)
      .frame(height:50)
  }
}

private struct ScorePhrase {
  let row: Message
  let voice: Int
  let lengths: [Int]
  let width, gap: CGFloat

  static func arrange(_ rows: [Message]) -> [Self] {
    var voices = [String:Int]()
    var last: UInt64?
    var preceding: CGFloat = 0
    return rows.compactMap { row in
      guard row.fixture == nil, !row.entry.pending, row.entry.speech else { return nil }
      let lengths = row.entry.text.split(whereSeparator:\.isWhitespace).map { min(11,$0.count) }
      guard !lengths.isEmpty else { return nil }
      let lane = voices[row.author] ?? voices.count
      voices[row.author] = lane
      // Onsets don't include a measured end. Leave more paper when the
      // next onset falls well beyond the preceding phrase's reading length.
      let delta = CGFloat(row.entry.ms - min(row.entry.ms,last ?? row.entry.ms))
      let pause = max(0,delta - preceding)
      let gap: CGFloat = last == nil ? 0 : 10 + min(37,0.34 * pause.squareRoot())
      preceding = CGFloat(lengths.count) * 390
      last = row.entry.ms
      return Self(row:row,voice:lane,lengths:lengths,
                  width:13 + min(110,CGFloat(lengths.count)*6),gap:gap)
    }
  }
}

private struct ScoreSurface: View {
  let rows: [Message]
  @Binding var preview: UInt64?
  let read: (Message) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduced
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let phrases = ScorePhrase.arrange(rows)
    ScoreInk(phrases:phrases,preview:$preview,read:read,dark:scheme == .dark,
             increased:contrast == .increased,progress:CGFloat(phrases.count))
      .animation(reduced || preview != nil ? nil : .easeInOut(duration:1.25),value:phrases.count)
  }
}

private struct ScoreInk: View, Animatable {
  let phrases: [ScorePhrase]
  @Binding var preview: UInt64?
  let read: (Message) -> Void
  let dark, increased: Bool
  var progress: CGFloat
  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  private struct Span {
    let phrase: ScorePhrase
    let start, width, amount, accent: CGFloat
  }

  private func layout(_ width: CGFloat) -> [Span] {
    let count = min(phrases.count,max(0,Int(ceil(progress))))
    guard count > 0, width > 0 else { return [] }
    let arrival = min(1,max(0,progress - CGFloat(count-1)))
    let last = phrases[count-1]
    let natural = phrases.prefix(count-1).reduce(CGFloat.zero) { $0 + $1.width + $1.gap }
                  + arrival * (last.width + last.gap)
    let scale = min(1,width * 0.92 / max(1,natural))
    var x = (width-natural*scale)/2
    var spans = [Span]()
    for i in 0..<count {
      let p = phrases[i]
      let amount: CGFloat = i == count-1 ? arrival : 1
      let focus: CGFloat = i == count-1 ? arrival : i == count-2 ? 1-arrival : 0
      x += p.gap * scale * amount
      let width = p.width * scale * amount
      let selected = preview.map { $0 == p.row.id ? CGFloat(1) : 0 } ?? focus
      spans.append(Span(phrase:p,start:x,width:width,amount:amount,accent:selected))
      x += width
    }
    return spans
  }

  private func phrase(at x: CGFloat, in spans: [Span]) -> Message? {
    guard let first = spans.first, let last = spans.last,
          x >= first.start - 10, x <= last.start + last.width + 10 else { return nil }
    // Split the space between groups, never the ink of a longer phrase.
    var lo = 0, hi = spans.count - 1
    while lo < hi {
      let mid = (lo + hi) / 2
      let split = (spans[mid].start + spans[mid].width + spans[mid+1].start) * 0.5
      if x < split { hi = mid } else { lo = mid+1 }
    }
    return spans[lo].phrase.row
  }

  var body: some View {
    GeometryReader { geo in
      let spans = layout(geo.size.width)
      Canvas { context, size in
        var edge: CGFloat = -2
        for s in spans {
          // At library length, keep the texture airy rather than drawing
          // hundreds of overlapping stitches. Hit testing still uses all rows.
          guard s.start-edge > 2.8 || s.accent > 0 else { continue }
          let p = s.phrase
          let n = min(p.lengths.count,max(1,Int(s.width/5)))
          let step = s.width / CGFloat(n)
          let lane: CGFloat = [0,-5,5,-2,2][p.voice % 5]
          let base = size.height/2 + lane
          let ink = StageInk.color([6,5,1,2][p.voice % 4],dark:dark)
          let ember = StageInk.color(0,dark:dark)
          for j in 0..<n {
            let lo = j*p.lengths.count/n
            let hi = (j+1)*p.lengths.count/n
            let length = CGFloat(p.lengths[lo..<hi].max() ?? 1)
            let u = (CGFloat(j)+0.5)/CGFloat(n)
            let bow = 4 * u * (1-u)
            let h = (4+length*1.12+bow*5+s.accent*2) * s.amount
            let x = s.start + (CGFloat(j)+0.5)*step
            let y = base + 2 - bow*3
            let slant = min(2.7,h*0.13,step*0.38)
            let w = min(2.1,max(1.1,step*0.32)) + s.accent*0.55
            // A calligraphic lozenge, thin at each end and broad in the middle.
            var nib = Path()
            nib.move(to:CGPoint(x:x-slant,y:y+h/2))
            nib.addQuadCurve(to:CGPoint(x:x+slant,y:y-h/2),control:CGPoint(x:x-w*1.32,y:y))
            nib.addQuadCurve(to:CGPoint(x:x-slant,y:y+h/2),control:CGPoint(x:x+w*1.32,y:y))
            nib.closeSubpath()
            let alpha = (increased ? 0.92 : 0.46+Double(length)*0.025) * Double(s.amount)
            context.fill(nib,with:.color(ink.opacity(alpha)))
            if s.accent > 0 {
              context.fill(nib,with:.color(ember.opacity(Double(s.accent*s.amount))))
            }
            edge = x
          }
        }
      }
      .contentShape(Rectangle())
      .onContinuousHover { phase in
        if case let .active(point) = phase {
          let id = phrase(at:point.x,in:spans)?.id
          if preview != id { preview = id }
        } else { preview = nil }
      }
      .onTapGesture { point in
        if let item = phrase(at:point.x,in:spans) { preview = nil; read(item) }
      }
      .accessibilityLabel("Transcript history")
      .accessibilityAction { if let row = spans.last?.phrase.row { read(row) } }
    }
  }
}
