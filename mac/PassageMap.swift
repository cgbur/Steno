import SwiftUI

// Match only literal cues on visible destinations. No speaker inference or NLP.
enum PassageCue: String {
  case question = "Question", number = "Number"

  static func detect(_ text:String) -> PassageCue? {
    if text.rangeOfCharacter(from:questionMarks) != nil { return .question }
    return text.rangeOfCharacter(from:.decimalDigits) == nil ? nil : .number
  }
  private static let questionMarks = CharacterSet(charactersIn:"?？؟")
}

// Miniature paragraphs follow the same breaks as the open transcript.
// Offset gaps are onset-to-onset, not measured durations of silence.
struct PassageMap {
  struct Block {
    let first: Message
    let left: CGFloat
    let width: CGFloat
    let lines: [CGFloat]
    let targets: [Message]
    var center: CGFloat { left + width/2 }
  }
  let blocks: [Block]
  let vertical: Bool
  init(_ rows: [Message], width: CGFloat, fromStart: Bool = false) {
    vertical = fromStart
    let passages = Moment.group(rows.filter { $0.fixture == nil && !$0.entry.pending && $0.entry.speech })
    guard !passages.isEmpty, width > 0 else { blocks = []; return }
    // Leave space to distinguish paragraphs and still hit them with a pointer.
    let limit = max(1, Int(width / (fromStart ? 17 : 9)))
    let n = min(limit,passages.count)
    var marks = [(Message,CGFloat,[CGFloat],[Message],CGFloat)]()
    var offset: CGFloat = 0
    for i in 0..<n {
      let start = i * passages.count / n
      let end = (i+1) * passages.count / n
      let first = passages[start].first
      if start > 0, let prior = passages[start-1].speech.last {
        let gap = first.date.timeIntervalSince(prior.date)
        offset += min(0.95,max(0,(gap-16)/26)) * (fromStart ? 15 : 1)
      }
      // Each stroke represents one phrase. Long meetings combine adjacent
      // phrases as the map gets denser without scrolling away the beginning.
      let phrases = passages[start..<end].flatMap(\.speech)
      let capacity = fromStart ? max(2,Int(width/CGFloat(n)/4)-1) : 8
      let count = min(8,capacity,phrases.count)
      let lines = (0..<count).map { j -> CGFloat in
        let span = phrases[(j*phrases.count/count)..<((j+1)*phrases.count/count)]
        let letters = span.reduce(0) { $0 + $1.entry.text.utf16.count }
        let mean = CGFloat(letters)/CGFloat(span.count)
        return min(1,0.19 + sqrt(mean/145))
      }
      // Keep both ends of the recording. In between, sample at most three
      // candidates per visible line, even on a very long transcript.
      let targets = (0..<count).map { j -> Message in
        let lo = j*phrases.count/count
        let hi = (j+1)*phrases.count/count - 1
        let index = min(hi,max(lo,j*(phrases.count-1)/max(1,count-1)))
        guard fromStart, lo < hi else { return phrases[index] }
        if i == 0 && j == 0 { return phrases[0] }
        if i == n-1 && j == count-1 { return phrases[hi] }
        for k in [lo,(lo+hi)/2,hi] {
          if PassageCue.detect(phrases[k].entry.text) != nil { return phrases[k] }
        }
        return phrases[index]
      }
      let height = fromStart ? 8 + CGFloat(count) * 5.6 : 1
      marks.append((first,offset,lines,targets,height))
      offset += height
    }
    let step = min(fromStart ? 1 : 37, width/offset)
    let left = fromStart ? 0 : (width-step*offset)/2
    blocks = marks.map { first,origin,lines,targets,height in
      let inset: CGFloat = fromStart ? 3.5 : 0.12
      return Block(first:first,left:left+step*(origin+inset),width:step*(height-2*inset),
                   lines:lines,targets:targets)
    }
  }

  func nearest(_ x: CGFloat) -> Message? {
    guard let start = blocks.first, let end = blocks.last,
      x >= start.left-6, x <= end.left+end.width+6 else { return nil }
    if !vertical { return blocks.min { abs($0.center-x) < abs($1.center-x) }?.first }
    // Split inter-paragraph gaps at their midpoint. The target never moves
    // back to a paragraph's first line while scrubbing down the page.
    for (i,block) in blocks.enumerated() {
      let edge = block.left + block.width
      if i+1 < blocks.count && x > (edge + blocks[i+1].left)/2 { continue }
      let f = min(1,max(0,(x-block.left)/block.width))
      return block.targets[min(Int(f*CGFloat(block.targets.count)),block.targets.count-1)]
    }
    return nil
  }
}

private struct PassageExcerpt: View {
  let row: Message
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    VStack(alignment:.leading,spacing:6) {
      HStack {
        Text(clock(row.entry.ms)).monospacedDigit().foregroundStyle(StageInk.accent)
        if let cue = PassageCue.detect(row.entry.text) { Text(cue.rawValue).foregroundStyle(.secondary) }
      }.font(.caption)
      Text(verbatim:row.entry.text).font(.system(size:15,design:.serif))
        .lineSpacing(2).lineLimit(3).truncationMode(.tail)
    }
    .frame(maxWidth:.infinity,alignment:.leading)
    .padding(.horizontal,15).padding(.vertical,12)
    .background(Color(white:scheme == .dark ? 0.16 : 1),in:RoundedRectangle(cornerRadius:13))
    .overlay(RoundedRectangle(cornerRadius:13).strokeBorder(.primary.opacity(0.09)))
    .shadow(color:.black.opacity(0.08),radius:12,y:4)
  }
}

struct PassageStrip: View {
  let rows: [Message]
  @Binding var preview: UInt64?
  let read: (Message) -> Void
  var vertical = false
  var excerptWidth: CGFloat? = nil
  var columnWidth: CGFloat = 42
  var speaking = false
  @Environment(\.accessibilityReduceMotion) private var reduced
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    GeometryReader { geo in
      let centered = vertical && columnWidth > 42
      let scale:CGFloat = centered ? 1.85 : 1
      let map = PassageMap(rows,width:vertical ? max(1,geo.size.height - (centered ? 22 : 0))/scale : geo.size.width,fromStart:vertical)
      let length = map.blocks.last.map { ($0.left + $0.width)*scale } ?? 0
      let topInset = centered ? max(0,(geo.size.height - length - 16)/2) : 0
      ZStack {
        Canvas { context,size in
          for block in map.blocks {
            let selected = preview.map { id in block.targets.contains { $0.id == id } }
              ?? (block.first.id == map.blocks.last?.first.id)
            let ink = selected ? StageInk.accent : Color.primary
            let opacity = selected ? 0.95 : contrast == .increased ? 0.68 : 0.34
            let leading: CGFloat = vertical ? scale * block.width / CGFloat(block.lines.count) : 5.25
            let height: CGFloat = vertical ? min(centered ? 4.8 : 2.4,leading * 0.51) : 2.8
            let mid = vertical ? topInset + scale*block.center : size.height/2
            let firstY = mid - (CGFloat(block.lines.count-1)*leading + height)/2
            for (j,fraction) in block.lines.enumerated() {
              let measure = centered ? min(1,0.18 + sqrt(CGFloat(block.targets[j].entry.text.utf16.count)/210)) : fraction
              let x:CGFloat = centered ? 16 : 4
              let w = (vertical ? size.width-x-4 : block.width) * min(1,max(0.26,measure))
              let r = CGRect(x:vertical ? x : block.left,y:firstY + CGFloat(j)*leading,width:w,height:height)
              let fade = preview == nil ? 0.68 + 0.32 * Double(j+1)/Double(block.lines.count)
                : block.targets[j].id == preview ? 1 : 0.62
              context.fill(Path(roundedRect:r,cornerRadius:height/2),with:.color(ink.opacity(opacity*fade)))
              if centered, let cue = PassageCue.detect(block.targets[j].entry.text) {
                let side = min(6,leading * 0.72)
                let bounds = CGRect(x:6-side/2,y:r.midY-side/2,width:side,height:side)
                let symbol = cue == .question ? Path(ellipseIn:bounds) : Path(roundedRect:bounds,cornerRadius:1)
                let color = cue == .question ? Color.indigo : StageInk.accent
                context.fill(symbol,with:.color(color.opacity(contrast == .increased ? 1 : 0.82)))
              }
            }
          }
        }.id(rows.last?.id).transition(.opacity)
        if centered {
          // The uncommitted stroke follows speech detection. It is never a seek target.
          Capsule().fill(StageInk.accent.opacity(speaking ? 0.84 : map.blocks.isEmpty ? 0.42 : 0))
            .frame(width:speaking ? columnWidth * 0.32 : 8,height:5)
            .frame(maxWidth:.infinity,alignment:map.blocks.isEmpty ? .center : .leading)
            .padding(.leading,map.blocks.isEmpty ? 0 : 16)
            .position(x:geo.size.width/2,y:topInset+length+8)
            .animation(reduced ? nil : .easeInOut(duration:0.65),value:speaking)
            .allowsHitTesting(false)
        }
      }
      .animation(reduced || preview != nil ? nil : .easeInOut(duration:1.15),value:rows.last?.id)
      // A resize cancels the crossfade drawn for the previous viewport.
      .id(geo.size)
      .contentShape(Rectangle())
      .overlay(alignment:.topTrailing) {
        if let preview, let excerptWidth,
           let block = map.blocks.first(where:{ $0.targets.contains { $0.id == preview } }),
           let item = block.targets.first(where:{ $0.id == preview }) {
          let top = min(max(0,geo.size.height-108),max(0,topInset + scale*block.center-54))
          PassageExcerpt(row:item)
            .frame(width:excerptWidth,height:108)
            .offset(x:centered ? excerptWidth+12 : -geo.size.width-11,y:top)
            .allowsHitTesting(false)
        }
      }
      .onContinuousHover { phase in
        if case .active(let point) = phase {
          let id = map.nearest(vertical ? (point.y-topInset)/scale : point.x)?.id
          if preview != id { preview = id }
        }
        else { preview = nil }
      }
      .onTapGesture { point in
        if let item = map.nearest(vertical ? (point.y-topInset)/scale : point.x) { preview = nil; read(item) }
      }
    }.frame(width:vertical ? columnWidth : nil, height:vertical ? nil : 50)
      .accessibilityElement(children:.ignore)
      .accessibilityAddTraits(.isButton)
      .accessibilityAction {
        if let item = rows.last(where:{ $0.entry.speech && !$0.entry.pending && $0.fixture == nil }) { read(item) }
      }
      .accessibilityLabel("Transcript outline")
      .accessibilityHint("Hover to preview a passage or select it to read.")
  }
}
