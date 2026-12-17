import SwiftUI

// Miniature paragraphs follow the same breaks as the open transcript.
// Offset gaps are onset-to-onset, not measured durations of silence.
struct PassageMap {
  struct Block {
    let first: Message
    let left: CGFloat
    let width: CGFloat
    let lines: [CGFloat]
    var center: CGFloat { left + width/2 }
  }
  let blocks: [Block]
  init(_ rows: [Message], width: CGFloat, fromStart: Bool = false) {
    let passages = Moment.group(rows.filter { $0.fixture == nil && !$0.entry.pending && $0.entry.speech })
    guard !passages.isEmpty, width > 0 else { blocks = []; return }
    let limit = max(1, Int(width / 9))
    let n = min(limit,passages.count)
    var marks = [(Message,CGFloat,[CGFloat])]()
    var offset: CGFloat = 0
    for i in 0..<n {
      let start = i * passages.count / n
      let end = (i+1) * passages.count / n
      let first = passages[start].first
      if start > 0, let prior = passages[start-1].speech.last {
        let gap = first.date.timeIntervalSince(prior.date)
        offset += min(0.95,max(0,(gap-16)/26))
      }
      // Each stroke represents one phrase. Long meetings combine adjacent
      // phrases as the map gets denser without scrolling away the beginning.
      let phrases = passages[start..<end].flatMap(\.speech)
      let count = min(8,phrases.count)
      let lines = (0..<count).map { j -> CGFloat in
        let span = phrases[(j*phrases.count/count)..<((j+1)*phrases.count/count)]
        let letters = span.reduce(0) { $0 + $1.entry.text.utf16.count }
        let mean = CGFloat(letters)/CGFloat(span.count)
        return min(1,0.19 + sqrt(mean/145))
      }
      marks.append((first,offset,lines))
      offset += 1
    }
    let step = min(37, width/offset)
    let left = fromStart ? 0 : (width-step*offset)/2
    blocks = marks.map { Block(first:$0.0,left:left+step*($0.1+0.12),width:step*0.76,lines:$0.2) }
  }

  func nearest(_ x: CGFloat) -> Message? {
    guard let start = blocks.first, let end = blocks.last,
      x >= start.left-6, x <= end.left+end.width+6 else { return nil }
    return blocks.min { abs($0.center-x) < abs($1.center-x) }?.first
  }
}

struct PassageStrip: View {
  let rows: [Message]
  @Binding var preview: UInt64?
  let read: (Message) -> Void
  var vertical = false
  @Environment(\.accessibilityReduceMotion) private var reduced
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    GeometryReader { geo in
      let map = PassageMap(rows,width:vertical ? geo.size.height : geo.size.width,fromStart:vertical)
      ZStack {
        Canvas { context,size in
          for block in map.blocks {
            let selected = block.first.id == (preview ?? map.blocks.last?.first.id)
            let ink = selected ? StageInk.accent : Color.primary
            let opacity = selected ? 0.95 : contrast == .increased ? 0.68 : 0.34
            let height: CGFloat = vertical ? min(2.65,block.width / 10) : 2.8
            let leading: CGFloat = vertical ? min(4.9,block.width / CGFloat(block.lines.count)) : 5.25
            let mid = vertical ? block.center : size.height/2
            let firstY = mid - (CGFloat(block.lines.count-1)*leading + height)/2
            for (j,fraction) in block.lines.enumerated() {
              let w = (vertical ? size.width-8 : block.width) * min(1,max(0.26,fraction))
              let r = CGRect(x:vertical ? 4 : block.left,y:firstY + CGFloat(j)*leading,width:w,height:height)
              let fade = 0.68 + 0.32 * Double(j+1)/Double(block.lines.count)
              context.fill(Path(roundedRect:r,cornerRadius:height/2),with:.color(ink.opacity(opacity*fade)))
            }
          }
        }.id(rows.last?.id).transition(.opacity)
      }
      .animation(reduced ? nil : .easeInOut(duration:1.15),value:rows.last?.id)
      .contentShape(Rectangle())
      .onContinuousHover { phase in
        if case .active(let point) = phase { preview = map.nearest(vertical ? point.y : point.x)?.id }
        else { preview = nil }
      }
      .onTapGesture { point in
        if let item = map.nearest(vertical ? point.y : point.x) { preview = nil; read(item) }
      }
    }.frame(width:vertical ? 42 : nil, height:vertical ? nil : 50)
      .accessibilityAction { if let item = rows.last { read(item) } }
      .accessibilityLabel("Transcript outline")
      .accessibilityHint("Hover to preview a passage or select it to read.")
  }
}
