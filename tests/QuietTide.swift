import SwiftUI

// The complete transcript, drawn as two overlapping washes of ink. Short
// and long spans use the same word density, at different drawing scales.
struct QuietTide: View {
  let rows: [Message]
  @Binding var preview: UInt64?
  let read: (Message) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduced
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    GeometryReader { geometry in
      let tide = InkTide(rows:rows,width:geometry.size.width)
      ZStack {
        Canvas { context, size in
          tide.draw(in:&context, height:size.height, dark:scheme == .dark, hover:preview)
        }
        .id(rows.last?.id)
        .transition(.opacity)
      }
      .animation(reduced ? nil : .easeInOut(duration:1.15), value:rows.last?.id)
      .contentShape(Rectangle())
      .onContinuousHover { phase in
        if case .active(let point) = phase { preview = tide.nearest(point.x)?.id }
        else { preview = nil }
      }
      .onTapGesture { point in
        if let phrase = tide.nearest(point.x) { preview = nil; read(phrase) }
      }
    }
    .frame(height:50)
    .accessibilityLabel("Transcript history")
    .accessibilityHint("Open the transcript to read each phrase.")
  }
}

private struct InkTide {
  let points: [(x:CGFloat, phrase:Message)]
  let span: CGFloat
  let width: CGFloat

  init(rows:[Message], width:CGFloat) {
    self.width = width
    let count = CGFloat(max(0,rows.count-1))
    let spread = min(width * 0.84, count * 54)
    span = spread
    let first = CGFloat(rows.first?.entry.ms ?? 0)
    let elapsed = CGFloat(rows.last?.entry.ms ?? 0) - first
    points = rows.enumerated().map { index, row in
      let order = CGFloat(index) / max(1,count)
      let time = elapsed > 0 ? (CGFloat(row.entry.ms) - first) / elapsed : order
      // Preserve an addressable sliver for overlapping inputs.
      let position = 0.92 * min(1,max(0,time)) + 0.08 * order
      return ((width-spread)/2 + spread*position,row)
    }
  }

  func nearest(_ x: CGFloat) -> Message? {
    guard let point = points.min(by:{ abs($0.x-x) < abs($1.x-x) }),
          abs(point.x-x) < 40 else { return nil }
    return point.phrase
  }

  // Bin first, then soften locally. Cost stays bounded by the number of
  // phrases plus display width, even for a long recording.
  private func ridge(_ bins: [CGFloat], radius: Int, drift: Int) -> [CGFloat] {
    var result = Array(repeating:CGFloat.zero,count:bins.count)
    let kernel = (-radius...radius).map { n in
      let t = CGFloat(n) / CGFloat(radius)
      return pow(1-t*t,3)
    }
    for i in bins.indices where bins[i] > 0 {
      let center = i + drift
      for x in max(0,center-radius)..<min(bins.count,center+radius+1) {
        result[x] += bins[i] * kernel[x-center+radius]
      }
    }
    return result
  }

  func draw(in context:inout GraphicsContext, height:CGFloat, dark:Bool, hover:UInt64?) {
    guard let newest = points.last, width > 8 else { return }
    var bins = Array(repeating:CGFloat.zero,count:Int(width)+1)
    for point in points {
      let length = min(180,point.phrase.entry.text.utf16.count)
      bins[Int(point.x)] += 0.45 + CGFloat(length)/100
    }

    let base = height * 0.73
    let edge = StageInk.color(0,dark:dark)
    let violet = dark ? Color(red:0.72,green:0.64,blue:0.92) : Color(red:0.38,green:0.34,blue:0.60)
    let rose = dark ? Color(red:0.98,green:0.67,blue:0.67) : Color(red:0.76,green:0.36,blue:0.45)
    let start = CGPoint(x:newest.x-max(70,span),y:base)
    let end = CGPoint(x:newest.x,y:base)
    let full = CGFloat(points.count) / max(80,span)
    for far in [true,false] {
      let samples = ridge(bins,radius:far ? 83 : 40,drift:far ? -12 : 0)
      let scale = 1 + full * (far ? 44 : 24)
      var line = Path()
      var fill = Path()
      let rest = CGPoint(x:0,y:base)
      fill.move(to:rest)
      for x in samples.indices {
        let density = samples[x] / (samples[x]+scale)
        let y = base - density * height * (far ? 0.71 : 0.58)
        let point = CGPoint(x:CGFloat(x),y:y)
        if x == 0 { line.move(to:point) } else { line.addLine(to:point) }
        fill.addLine(to:point)
      }
      fill.addLine(to:CGPoint(x:width,y:base))
      fill.closeSubpath()
      let colors = far ? [violet,rose,edge] : [violet,rose,rose,edge]
      let strength = far ? 0.19 : 0.39
      context.fill(fill,with:.linearGradient(Gradient(colors:colors.map { $0.opacity(strength) }),
                                             startPoint:start,endPoint:end))
      // Fade out the contour at silence so there is never a baseline.
      context.drawLayer { layer in
        layer.clip(to:fill)
        layer.stroke(line,with:.linearGradient(Gradient(colors:colors.map { $0.opacity(far ? 0.36 : 0.84) }),
                                              startPoint:start,endPoint:end),lineWidth:2)
      }
      if !far {
        let mark = points.first { $0.phrase.id == hover } ?? newest
        let level = samples[Int(mark.x)]
        let y = base - level / (level + scale) * height * 0.58
        let r: CGFloat = hover == nil ? 2.6 : 3.6
        context.fill(Path(ellipseIn:CGRect(x:mark.x-r,y:y-r,width:r*2,height:r*2)),with:.color(edge))
      }
    }
  }
}
