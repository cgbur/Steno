import SwiftUI

// A compact syntax for the outline. Ranges use UTF-16 throughout so a
// stroke and its text preview always refer to the same part of a phrase.
struct PassageHighlight {
  enum Kind: Int { case question = 5, detail = 4, plan = 0 }
  let kind: Kind
  let range: NSRange

  func color(dark: Bool) -> Color { StageInk.color(kind.rawValue,dark:dark) }

  private static let candidates = CharacterSet.decimalDigits.union(CharacterSet(charactersIn:"'’"))
  private static let tokens = try! NSRegularExpression(
    pattern: #"[$£€]?\p{Nd}+(?:[.,:/–-]\p{Nd}+)*%?|[\p{L}\p{M}]+(?:['’][\p{L}\p{M}]+)*|[.!?。！？؟]"#)
  private static let units: Set<String> = ["am","pm","seconds","minutes","hours","days","weeks","months","years",
                                          "second","minute","hour","day","week","month","year","km","miles","percent"]
  private static let plans: Set<String> = ["i'll","we'll","let's","i’ll","we’ll","let’s"]

  private static let questionMarks = CharacterSet(charactersIn:"?？؟")
  // Treat a decimal point, an initialism before a question mark and a
  // common title before a name as part of the sentence.
  private static let boundaries = try! NSRegularExpression(
    pattern: #"(?i:\b(?:dr|mr|mrs|ms|prof)\.(?=\s+\p{L}))|(?:\p{L}\.){2,}(?=[?？؟]|\s+\p{Ll})|\d+\.\d+|([.!?。！？؟]+)"#)

  static func spans(_ text:String) -> [Self] { spans(in:[text])[0] }

  // A voice pause can split one sentence into several strokes. Locate the
  // question once in its paragraph and project it back onto each stroke.
  static func spans(in lines:[String]) -> [[Self]] {
    guard lines.contains(where:{ $0.rangeOfCharacter(from:questionMarks) != nil }) else {
      return lines.map { details($0,questions:[]) }
    }
    let paragraph = lines.joined(separator:" ")
    let source = paragraph as NSString
    var questions: [NSRange] = []
    var start = 0
    boundaries.enumerateMatches(in:paragraph,range:NSRange(location:0,length:source.length)) { match,_,_ in
      guard let end = match?.range(at:1), end.location != NSNotFound else { return }
      defer { start = NSMaxRange(end) }
      guard source.substring(with:end).rangeOfCharacter(from:questionMarks) != nil else { return }
      let prefix = NSRange(location:start,length:end.location-start)
      let first = source.rangeOfCharacter(from:.alphanumerics,options:[],range:prefix)
      guard first.location != NSNotFound else { return }
      let opening = source.rangeOfCharacter(from:CharacterSet(charactersIn:"¿$£€"),
        options:[],range:NSRange(location:start,length:first.location-start))
      questions.append(NSUnionRange(opening.location == NSNotFound ? first : opening,end))
    }
    var offset = 0
    return lines.map { line in
      let bounds = NSRange(location:offset,length:line.utf16.count)
      defer { offset = NSMaxRange(bounds)+1 }
      let local = questions.compactMap { range -> Self? in
        let overlap = NSIntersectionRange(range,bounds)
        guard overlap.length > 0 else { return nil }
        return Self(kind:.question,range:NSRange(location:overlap.location-offset,length:overlap.length))
      }
      return details(line,questions:local)
    }
  }

  private static func details(_ text:String,questions:[Self]) -> [Self] {
    guard questions.count < 3, text.rangeOfCharacter(from:candidates) != nil else { return questions }
    let source = text as NSString
    var result = questions
    var pendingPlan: NSRange?
    var pendingNumber: NSRange?
    func add(_ kind: Kind, _ range: NSRange) {
      guard result.count < 3, !result.contains(where:{ NSIntersectionRange($0.range,range).length > 0 }) else { return }
      result.append(Self(kind:kind,range:range))
    }
    tokens.enumerateMatches(in:text,range:NSRange(location:0,length:source.length)) { match,_,stop in
      guard let range = match?.range else { return }
      let word = source.substring(with:range).lowercased()
      let end = word.rangeOfCharacter(from:questionMarks) != nil || word == "." || word == "!" || word == "。" || word == "！"
      let numeric = word.rangeOfCharacter(from:.decimalDigits) != nil
      if let number = pendingNumber {
        add(.detail,units.contains(word) ? NSUnionRange(number,range) : number)
        pendingNumber = nil
      }
      if let plan = pendingPlan {
        if !end && !numeric { add(.plan,NSUnionRange(plan,range)) }
        pendingPlan = nil
      }
      if numeric { pendingNumber = range }
      else if plans.contains(word) { pendingPlan = range }
      if result.count == 3 { stop.pointee = true }
    }
    if let number = pendingNumber { add(.detail,number) }
    return result.sorted { $0.range.location < $1.range.location }
  }

  // Preserve a readable minimum length for a single digit. Clamp to the
  // stroke and keep adjacent colors separate.
  static func draw(_ spans:[Self], length:Int, in rect:CGRect, dark:Bool, opacity:Double,
                   context:inout GraphicsContext) {
    guard !spans.isEmpty, length > 0 else { return }
    var cursor = rect.minX
    let scale = rect.width / CGFloat(length)
    for span in spans {
      let width = max(2 * rect.height,CGFloat(span.range.length) * scale)
      let center = rect.minX + (CGFloat(span.range.location) + CGFloat(span.range.length)/2) * scale
      let left = max(cursor,min(rect.maxX-width,center-width/2))
      let right = min(rect.maxX,left+width)
      guard right-left >= rect.height else { continue }
      let segment = CGRect(x:left,y:rect.minY,width:right-left,height:rect.height)
      context.fill(Path(roundedRect:segment,cornerRadius:rect.height/2),with:.color(span.color(dark:dark).opacity(opacity)))
      cursor = right+1
    }
  }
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
    let highlights: [[PassageHighlight]]
    var center: CGFloat { left + width/2 }
  }
  let blocks: [Block]
  let vertical: Bool
  init(_ rows: [Message], width: CGFloat, fromStart: Bool = false, fullDetail: Bool = false) {
    vertical = fromStart
    let passages = Moment.group(rows.filter { $0.fixture == nil && !$0.entry.pending && $0.entry.speech })
    guard !passages.isEmpty, width > 0 else { blocks = []; return }
    // Leave space to distinguish paragraphs and still hit them with a pointer.
    let limit = max(1, Int(width / (fromStart ? 17 : 9)))
    let n = fullDetail ? passages.count : min(limit,passages.count)
    var marks = [(Message,CGFloat,[CGFloat],[Message],CGFloat)]()
    // Only sample visible lines and their candidate phrases. Cache within
    // this layout pass, never across edits or redactions.
    var cache: [UInt64:[PassageHighlight]] = [:]
    var paragraphByID: [UInt64:Int] = [:]
    if fromStart {
      for (i,passage) in passages.enumerated() {
        for row in passage.speech { paragraphByID[row.id] = i }
      }
    }
    func highlights(_ row:Message) -> [PassageHighlight] {
      guard fromStart else { return [] }
      if let hit = cache[row.id] { return hit }
      guard let index = paragraphByID[row.id] else { return [] }
      let lines = passages[index].speech
      let marks = PassageHighlight.spans(in:lines.map { $0.entry.text })
      for (line,spans) in zip(lines,marks) { cache[line.id] = spans }
      return cache[row.id] ?? []
    }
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
      let count = fullDetail ? phrases.count : min(8,capacity,phrases.count)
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
          if !highlights(phrases[k]).isEmpty { return phrases[k] }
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
                   lines:lines,targets:targets,highlights:targets.map(highlights))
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

struct PassageExcerpt: View {
  let row: Message
  @Environment(\.colorScheme) private var scheme
  let highlights:[PassageHighlight]
  var query:String? = nil

  private var excerpt: AttributedString {
    if let query { return ReaderFind.excerpt(row.entry.text,query:query) }
    var value = AttributedString(row.entry.text)
    for span in highlights {
      if let range = Range(span.range,in:row.entry.text), let slice = Range(range,in:value) {
        value[slice].foregroundColor = span.color(dark:scheme == .dark)
        value[slice].inlinePresentationIntent = .stronglyEmphasized
      }
    }
    return value
  }

  var body: some View {
    VStack(alignment:.leading,spacing:6) {
      Text(clock(row.entry.ms)).monospacedDigit().foregroundStyle(.secondary).font(.caption)
      Text(excerpt).font(.system(size:15,design:.serif))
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
  var fullDetail = false
  var latest = true
  @Environment(\.accessibilityReduceMotion) private var reduced
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    GeometryReader { geo in
      let centered = vertical && columnWidth > 42
      let scale:CGFloat = centered ? 1.85 : 1
      let map = PassageMap(rows,width:vertical ? max(1,geo.size.height - (centered ? 22 : 0))/scale : geo.size.width,fromStart:vertical,fullDetail:fullDetail)
      let length = map.blocks.last.map { ($0.left + $0.width)*scale } ?? 0
      let topInset = centered ? max(0,(geo.size.height - length - 16)/2) : 0
      ZStack {
        Canvas { context,size in
          for block in map.blocks {
            let selected = preview.map { id in block.targets.contains { $0.id == id } }
              ?? (latest && block.first.id == map.blocks.last?.first.id)
            let ink = selected && !centered ? StageInk.accent : Color.primary
            let opacity = selected ? (centered ? 0.63 : 0.95) : contrast == .increased ? 0.68 : 0.34
            let leading: CGFloat = vertical ? scale * block.width / CGFloat(block.lines.count) : 5.25
            let height: CGFloat = vertical ? min(centered ? 4.8 : 2.4,leading * 0.51) : 2.8
            let mid = vertical ? topInset + scale*block.center : size.height/2
            let firstY = mid - (CGFloat(block.lines.count-1)*leading + height)/2
            for (j,fraction) in block.lines.enumerated() {
              let measure = centered ? min(1,0.18 + sqrt(CGFloat(block.targets[j].entry.text.utf16.count)/210)) : fraction
              let w = (vertical ? size.width-8 : block.width) * min(1,max(0.26,measure))
              let r = CGRect(x:vertical ? 4 : block.left,y:firstY + CGFloat(j)*leading,width:w,height:height)
              let fade = preview == nil ? 0.68 + 0.32 * Double(j+1)/Double(block.lines.count)
                : block.targets[j].id == preview ? 1 : 0.62
              context.fill(Path(roundedRect:r,cornerRadius:height/2),with:.color(ink.opacity(opacity*fade)))
              if centered {
                PassageHighlight.draw(block.highlights[j],length:block.targets[j].entry.text.utf16.count,
                                      in:r,dark:scheme == .dark,opacity:contrast == .increased || selected ? 1 : 0.82*fade,
                                      context:&context)
              }
            }
          }
        }.id(rows.last?.id).transition(.opacity)
        if centered {
          // The uncommitted stroke follows speech detection. It is never a seek target.
          Capsule().fill(StageInk.accent.opacity(speaking ? 0.84 : map.blocks.isEmpty ? 0.42 : 0))
            .frame(width:speaking ? columnWidth * 0.32 : 8,height:5)
            .frame(maxWidth:.infinity,alignment:map.blocks.isEmpty ? .center : .leading)
            .padding(.leading,map.blocks.isEmpty ? 0 : 4)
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
           let line = block.targets.firstIndex(where:{ $0.id == preview }) {
          let top = min(max(0,geo.size.height-108),max(0,topInset + scale*block.center-54))
          PassageExcerpt(row:block.targets[line],highlights:block.highlights[line])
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

// Keep complete paragraphs together. Appending text only changes the last
// section, so earlier anchors stay put even as the document grows.
struct OutlineSection: Identifiable {
  let rows:[Message]
  let height:CGFloat
  var id:UInt64 { rows[0].id }
  var anchor:Message {
    rows.prefix(4).first { $0.entry.text.split(whereSeparator:\.isWhitespace).count >= 5 } ?? rows[0]
  }
  var excerpt:String {
    let text = anchor.entry.text
    let words = text.split(whereSeparator:\.isWhitespace)
    return words.prefix(7).joined(separator:" ") + (words.count > 7 ? "…" : "")
  }

  static func make(_ rows:[Message])->[Self] {
    let blocks = Moment.group(rows)
    return stride(from:0,to:blocks.count,by:6).compactMap { offset in
      let group = blocks[offset..<min(offset+6,blocks.count)]
      let lines = group.flatMap(\.speech)
      guard !lines.isEmpty else { return nil }
      // Reserve space for every stroke, including uneven paragraph lengths.
      let gap = zip(lines,lines.dropFirst()).reduce(CGFloat(0)) { total,pair in
        total + min(0.95,max(0,CGFloat(pair.1.date.timeIntervalSince(pair.0.date)-16)/26))*15
      }
      let units = 8*CGFloat(group.count) + 5.6*CGFloat(lines.count) + gap
      return Self(rows:lines,height:ceil(22 + 1.85*units))
    }
  }
}

private struct OutlineStrip:View {
  let section:OutlineSection
  let read:(Message)->Void
  let column:CGFloat
  let aside:CGFloat
  let speaking:Bool
  let latest:Bool
  @ViewState private var preview:UInt64?

  var body:some View {
    PassageStrip(rows:section.rows,preview:$preview,read:read,vertical:true,
                 excerptWidth:aside,columnWidth:column,speaking:speaking && latest,
                 fullDetail:true,latest:latest)
      .frame(height:section.height)
  }
}

struct ScrollingOutline:View {
  let rows:[Message]
  let read:(Message)->Void
  let column:CGFloat
  let aside:CGFloat
  var live = false
  var speaking = false
  @ViewState private var follow = true
  @ViewState private var away = false
  @Environment(\.accessibilityReduceMotion) private var reduced

  var body:some View {
    let sections = OutlineSection.make(rows)
    GeometryReader { geo in
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing:0) {
            if sections.isEmpty {
              PassageStrip(rows:[],preview:.constant(nil),read:read,vertical:true,columnWidth:column,speaking:speaking)
                .frame(height:38)
            }
            ForEach(sections) { section in
              VStack(spacing:0) {
                if sections.count > 1 {
                  Button { read(section.anchor) } label: {
                    HStack(spacing:10) {
                      Text(clock(section.anchor.entry.ms)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                      Text(verbatim:section.excerpt).font(.system(size:15,weight:.medium,design:.serif))
                        .lineLimit(1).foregroundStyle(.primary.opacity(0.78))
                    }.padding(.horizontal,10).frame(height:32).contentShape(Rectangle())
                  }.buttonStyle(TranscriptRowStyle()).padding(.top,14).help("Read from this phrase")
                }
                OutlineStrip(section:section,read:read,column:column,aside:aside,
                             speaking:speaking,latest:section.id == sections.last?.id)
              }.frame(maxWidth:.infinity)
            }
            Color.clear.frame(height:1).id("outline-end")
          }.frame(minHeight:geo.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onScrollPhaseChange { _,phase in
          if phase == .interacting || phase == .tracking { follow = false }
          if phase == .idle && !away { follow = true }
        }
        .onScrollGeometryChange(for:Bool.self) { $0.contentSize.height - $0.visibleRect.maxY > 28 } action:{ _,far in
          away = far
          if !far { follow = true }
        }
        .onChange(of:rows.last?.id,initial:true) { old,_ in
          guard live, follow else { return }
          DispatchQueue.main.async {
            guard follow else { return }
            withAnimation(reduced || old == nil ? nil : .easeOut(duration:0.35)) {
              proxy.scrollTo("outline-end",anchor:.bottom)
            }
          }
        }
        .overlay(alignment:.bottomTrailing) {
          if live && !follow && away {
            FollowLive { follow = true; proxy.scrollTo("outline-end",anchor:.bottom) }
          }
        }
      }
    }
  }
}
