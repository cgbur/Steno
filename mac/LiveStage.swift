import SwiftUI

// Use the same ink for an attribution, its place in the history, and the full text.
enum StageInk {
  // Resolve the same accent in SwiftUI shapes and native attributed text.
  static let accent = Color(nsColor:NSColor(name:nil) { appearance in
    NSColor(color(0,dark:appearance.bestMatch(from:[.aqua,.darkAqua]) == .darkAqua))
  })

  static func color(_ index: Int, dark: Bool) -> Color {
    let colors = dark
      ? [0xff9858,0xe3a3ff,0x84c2ff,0xff8fae,0xf9cf69,0xb4adff,0xe7b392,0x9dd7ed]
      : [0xc23e0c,0x873da4,0x245fa6,0xb42659,0x83620a,0x5845b0,0x85482b,0x146584]
    let rgb = colors[index % colors.count]
    return Color(red:Double(rgb >> 16)/255, green:Double((rgb >> 8) & 255)/255, blue:Double(rgb & 255)/255)
  }
}

struct StageButton: View {
  let label: String
  let icon: String
  var destructive = false
  var primary = false
  var iconOnly = false
  var selected = false
  let perform: () -> Void
  @ViewState private var hover = false
  @Environment(\.isEnabled) private var enabled
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    let tone = StageInk.color(0,dark:scheme == .dark)
    let accent = primary ? (scheme == .dark ? Color.black : Color.white) : destructive ? (scheme == .dark ? Color(red:1,green:0.52,blue:0.58)
      : Color(red:0.72,green:0.085,blue:0.19)) : (scheme == .dark ? Color(white:0.95) : Color(white:0.14))
    Button(action:perform) {
      HStack(spacing:7) {
        Image(systemName:icon).frame(width:16)
        if !iconOnly { Text(label).fixedSize() }
      }.font(.system(size:13,weight:.medium))
        .padding(.horizontal,iconOnly ? 10 : 13).frame(height:36)
        .foregroundStyle(accent)
        .background(primary ? tone.opacity(hover ? 0.86 : 1) : accent.opacity(hover && enabled ? 0.14 : selected || destructive ? 0.095 : 0),in:Capsule())
        .opacity(enabled ? 1 : 0.5).contentShape(Capsule())
    }.buttonStyle(.plain).onHover { hover = $0 }.help(label).accessibilityLabel(label)
  }
}

// Use the same fractional layout for drawing and hit testing during the reveal.
struct StripLayout {
  let count: Int
  let length: CGFloat
  let step: CGFloat
  let left: CGFloat
  init(count:Int, progress:CGFloat, width:CGFloat) {
    self.count = count
    length = min(CGFloat(count),max(0,progress))
    step = min(43,width/max(1,length))
    left = (width - step*length)/2
  }
  func index(at x:CGFloat) -> Int? {
    guard step > 0, length > 0, x >= left, x <= left + length*step else { return nil }
    return min(count-1,Int(ceil(length))-1,Int((x-left)/step))
  }
  func fraction(_ i:Int) -> CGFloat { min(1,max(0,length-CGFloat(i))) }
}

private struct ConversationStrip: View, Animatable {
  let rows:[Message]
  let tint:(String)->Color
  @Binding var preview: UInt64?
  let read:(Message)->Void
  let local: Bool
  var progress: CGFloat
  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  var body: some View {
    GeometryReader { geo in
      let map = StripLayout(count:rows.count,progress:progress,width:geo.size.width)
      Canvas { context,size in
        let shown = Int(ceil(map.length))
        let samples = min(shown, max(1,Int(size.width)))
        guard samples > 0 else { return }
        let gap = min(4,map.step * 0.13)
        for i in 0..<samples {
          let n = i == samples-1 ? shown-1 : i * shown / samples
          let item = rows[n]
          let weight = map.fraction(n)
          let emphasis = preview.map { $0 == item.id ? CGFloat(1) : 0 } ?? (weight-map.fraction(n+1))
          // Each mark represents a phrase. Its height hints at the length
          // of the text, independent of the input and the microphone level.
          let scale = local ? CGFloat(min(160,item.entry.text.utf16.count)) / 160 : 0
          let h = 2.5 + scale * 5 + 1.5 * emphasis
          let x = map.left + map.step * CGFloat(n)
          let width = max(1,map.step-gap) * weight
          let rect = CGRect(x:x,y:12-h/2,width:width,height:h)
          let alpha = Double(weight * (0.42 + emphasis * 0.56))
          context.fill(Path(roundedRect:rect,cornerRadius:min(h/2,width/2)),
                       with:.color(tint(item.author).opacity(alpha)))
        }
      }.contentShape(Rectangle())
        .onContinuousHover { phase in
          if case .active(let p) = phase, let i = map.index(at:p.x) {
            if preview != rows[i].id { preview = rows[i].id }
          } else { preview = nil }
        }
        .onTapGesture { p in
          if let i = map.index(at:p.x) { preview = nil; read(rows[i]) }
        }
    }.frame(height:24)
      .accessibilityLabel("Conversation history").accessibilityHint("Open Transcript to read all phrases.")
  }
}

// A head-truncated multiline Text can drop words in the middle of a sentence.
// Keep a continuous excerpt from the end. The full transcript always uses the original.
enum ReadingExcerpt {
  static func ending(_ text:String, width:CGFloat, size:CGFloat, lines:Int) -> String {
    let base = NSFont.systemFont(ofSize:size)
    let font = base.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor:$0,size:size) } ?? base
    let attributes: [NSAttributedString.Key:Any] = [.font:font]
    let line = ("Ag" as NSString).boundingRect(with:NSSize(width:width,height:1000),
      options:.usesLineFragmentOrigin,attributes:attributes).height
    func fits(_ value:String) -> Bool {
      (value as NSString).boundingRect(with:NSSize(width:width * 0.97,height:.greatestFiniteMagnitude),
        options:.usesLineFragmentOrigin,attributes:attributes).height <= line * CGFloat(lines) + 1
    }
    if fits(text) { return text }
    let words = text.split(whereSeparator: { $0.isWhitespace })
    guard words.count > 1 else { return text }
    func suffix(_ n:Int) -> String { "… " + words.suffix(n).joined(separator:" ") }
    var low = 1, high = words.count-1
    while low < high {
      let mid = (low+high+1)/2
      if fits(suffix(mid)) { low = mid } else { high = mid-1 }
    }
    return suffix(low)
  }
}

// Lay out the finished text once. A soft leading edge follows the reading
// order through wrapped lines, without moving the words as the ink darkens.
private struct SettingInk: TextRenderer {
  var progress: Double
  var animatableData: Double {
    get { progress }
    set { progress = newValue }
  }
  func draw(layout: Text.Layout, in context: inout GraphicsContext) {
    if progress >= 1 {
      for line in layout { context.draw(line) }
      return
    }
    let length = layout.reduce(0) { $0 + $1.typographicBounds.width }
    var offset: CGFloat = 0
    for line in layout {
      for run in line {
        for glyph in run {
          var copy = context
          let position = offset / max(1,length)
          let t = min(1,max(0,progress * 2 - position))
          copy.opacity = 0.24 + 0.76 * t * t * (3 - 2*t)
          copy.draw(glyph)
          offset += glyph.typographicBounds.width
        }
      }
    }
  }
}

private struct SettlingText: View {
  let text:String
  let size:CGFloat
  let animate:Bool
  let lines:Int
  @ViewState private var progress = 0.0
  var body: some View {
    Text(verbatim:text)
      .font(.system(size:size,design:.serif)).lineSpacing(size*0.16)
      .multilineTextAlignment(.leading).lineLimit(lines).truncationMode(.head)
      .minimumScaleFactor(0.75)
      .textRenderer(SettingInk(progress:animate ? progress : 1))
      .onChange(of:animate,initial:true) {
        guard animate else { return }
        withAnimation(.easeOut(duration:min(2.3,1.1+Double(text.count)*0.012))) { progress = 1 }
      }
  }
}

// Weight recent speech, never a preview or a raw microphone level.
// No timer runs during silence. A change settles over several seconds.
struct SpeakerWash: Equatable {
  let weights: [Double]
  init(_ rows:[Message] = [], names:[String] = []) {
    var totals = Array(repeating:0.0,count:min(8,names.count))
    var weight = 1.0
    for row in rows.suffix(12).reversed() {
      if let i = names.firstIndex(of:row.author), i < totals.count {
        totals[i] += weight
      }
      weight *= 0.82
    }
    let sum = max(1,totals.reduce(0,+))
    weights = totals.map { $0/sum }
  }
}

struct ReadingPaper: View {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceTransparency) private var opaque
  @Environment(\.accessibilityReduceMotion) private var reduced
  var reading = false
  var speakers = SpeakerWash()
  private var dark:Bool { scheme == .dark }

  var body: some View {
    GeometryReader { geo in
      ZStack {
        Color(white:dark ? 0.092 : 0.993)
        // Only the lower edge of a live page reflects recent speakers.
        if !reading && !reduced && contrast != .increased && !opaque {
          let radius = min(geo.size.width,geo.size.height) * 0.43
          ForEach(speakers.weights.indices,id:\.self) { i in
            let x = speakers.weights.count == 1 ? 0.5 : [0.18,0.56,0.84,0.35,0.72,0.24,0.65,0.47][i]
            let color = StageInk.color(i,dark:dark)
            RadialGradient(colors:[color,color.opacity(0)],center:UnitPoint(x:x,y:1.06),
                           startRadius:0,endRadius:radius)
              .opacity(speakers.weights[i] * (dark ? 0.13 : 0.09))
              .animation(.easeInOut(duration:5.5),value:speakers)
          }
        }
      }
    }.allowsHitTesting(false).accessibilityHidden(true)
  }
}

private struct CallBar: ViewModifier {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceTransparency) private var opaque
  @Environment(\.colorSchemeContrast) private var contrast

  @ViewBuilder func body(content:Content) -> some View {
    if #available(macOS 26.0, *), !opaque, contrast != .increased {
      content.background {
        // Keep the foreground independent of the system glass's adaptive tint.
        Capsule(style:.circular).fill(scheme == .dark ? Color(white:0.17).opacity(0.63) : Color.white.opacity(0.65))
          .glassEffect(.regular, in: Capsule(style:.circular))
          .shadow(color:.black.opacity(0.065),radius:12,y:5)
      }
    } else {
      content.background(Color(nsColor:.controlBackgroundColor),in:Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(contrast == .increased ? 0.55 : 0.15)))
    }
  }
}

struct LiveStage<Leading:View,Trailing:View,Controls:View,Reading:View>: View {
  let title:String
  var headline: AnyView? = nil
  let status:String
  let people:[String]
  let rows:[Message]
  var palette: [String]? = nil
  var speaking:String?
  var zoom:CGFloat = 0
  let expanded:Bool
  let toggle:()->Void
  let reveal:(Message)->Void
  @ViewBuilder let leading:()->Leading
  @ViewBuilder let trailing:()->Trailing
  @ViewBuilder let controls:()->Controls
  @ViewBuilder let reading:()->Reading
  @ViewState private var preview:UInt64?
  @ViewState private var visibleID:UInt64?
  @ViewState private var arriving:UInt64?
  @ViewState private var fading = false
  @Environment(\.accessibilityReduceMotion) private var reduced
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.colorScheme) private var scheme

  private var dark:Bool { scheme == .dark }
  private var ink:Color { Color(white:dark ? 0.94 : 0.135) }
  private func color(_ name:String) -> Color {
    guard let i = (palette ?? people).firstIndex(of:name) else {return ink}
    return StageInk.color(i,dark:dark)
  }

  private func byline(_ item:Message, earlier:Bool) -> some View {
    HStack(spacing:10) {
      if earlier {
        Capsule().fill(color(item.author)).frame(width:15,height:2)
      } else {
        Circle().fill(color(item.author).gradient).frame(width:9,height:9)
          .overlay(Circle().stroke(color(item.author).opacity(0.14),lineWidth:4).padding(-3)).padding(.horizontal,4)
      }
      Text(item.display).lineLimit(1).fontWeight(.semibold)
      if !earlier, let i = rows.lastIndex(where:{ $0.id == item.id }),
         PossibleEcho.matches(item,after:rows[..<i]) {
        Label("Possible echo",systemImage:"square.on.square").font(.caption)
          .foregroundStyle(.secondary).help("Another input picked up similar words. Both versions are kept.")
      }
      if !earlier && preview != nil {
        Text(item.date,style:.time).foregroundStyle(.secondary)
      }
    }.font(.system(size:earlier ? 13 : 15)).foregroundStyle(color(item.author))
  }

  private func page(_ size:CGSize) -> some View {
    let compact = size.height < 370
    let local = headline != nil
    let sizeLimit: CGFloat = compact ? 30 : local ? 44 : 49
    let fontSize = max(21, min(sizeLimit, size.width * (local ? 0.055 : 0.059)) + zoom * 2)
    let current = (preview ?? visibleID).flatMap { id in rows.lastIndex { $0.id == id } } ?? rows.indices.last
    let baseline = size.height * (compact ? 0.38 : 0.41)
    let motion = !reduced && contrast != .increased && preview == nil
      && (arriving == rows.last?.id || (visibleID == nil && rows.count == 1))
    return ZStack(alignment:.topLeading) {
      if let i = current {
        let item = rows[i]
        if i > 0 {
          let prior = rows[i-1]
          let priorText = ReadingExcerpt.ending(prior.entry.text,width:size.width,size:fontSize*0.72,lines:compact ? 1 : 2)
          VStack(alignment:.leading,spacing:8) {
            if !local && prior.author != item.author { byline(prior,earlier:true) }
            Text(verbatim:priorText).accessibilityLabel(prior.entry.text)
              .font(.system(size:fontSize * 0.72,design:.serif)).lineSpacing(4)
              .lineLimit(compact ? 1 : 2).truncationMode(.head)
          }.opacity(contrast == .increased ? 0.85 : 0.57)
            .frame(width:size.width,height:max(0,baseline-(compact ? 21 : 40)),alignment:.bottomLeading)
            .contentShape(Rectangle()).onTapGesture { reveal(prior) }
            .help("Read this part of the transcript")
        }
        let available = size.height-baseline-(local ? 0 : compact ? 28 : 34)
        let lines = max(1,min(compact ? 3 : 4,Int(available/(fontSize*1.35))))
        let excerpt = ReadingExcerpt.ending(item.entry.text,width:size.width,size:fontSize,lines:lines)
        VStack(alignment:.leading,spacing:compact ? 8 : 12) {
          if !local { byline(item,earlier:false) }
          SettlingText(text:excerpt,size:fontSize,animate:motion,lines:lines)
            .accessibilityLabel(item.entry.text)
        }.frame(width:size.width,height:size.height-baseline,alignment:.topLeading)
          .contentShape(Rectangle()).onTapGesture { reveal(item) }
          .help("Read this part of the transcript")
          .opacity(fading ? 0.16 : 1)
          .id(item.id).transition(.identity)
          .offset(y:baseline)
      } else {
        Ink(width:82,height:44,speaking:speaking != nil)
          .opacity(speaking != nil ? 0.78 : 0.32)
          .animation(reduced ? nil : .easeInOut(duration:0.7),value:speaking)
          .frame(width:size.width,height:size.height,alignment:.center)
      }
    }.frame(width:size.width,height:size.height,alignment:.topLeading)

  }

  private func audience(_ short:Bool) -> some View {
    HStack(spacing:short ? 14 : 20) {
      ForEach(Array(people.prefix(5).enumerated()),id:\.offset) { _,name in
        HStack(spacing:6) {
          Circle().fill(color(name)).frame(width:6,height:6)
            .overlay { Circle().stroke(color(name),lineWidth:1).padding(-3).opacity(speaking == name ? 1 : 0) }
          Text(name).lineLimit(1).help(name)
        }.foregroundStyle(speaking == name ? color(name) : ink.opacity(0.7))
          .fontWeight(.medium)
          .animation(reduced ? nil : .easeInOut(duration:0.45),value:speaking)
      }
      if people.count > 5 { Text("+\(people.count-5)").help(people.dropFirst(5).joined(separator:", ")) }
    }.font(.system(size:13))
  }

  var body: some View {
    GeometryReader { geo in
      let short = geo.size.height < 640
      let column = min(824,geo.size.width * (geo.size.width < 760 ? 0.86 : 0.79))
      VStack(spacing:0) {
        HStack(spacing:10) {
          leading()
          VStack(alignment:.leading,spacing:5) {
            if let headline { headline }
            else { Text(title).font(.system(size:19,weight:.medium,design:.serif)).lineLimit(1).help(title) }
            HStack(spacing:7) {
              Circle().fill(StageInk.color(0,dark:dark)).frame(width:6,height:6)
              Text(status).font(.system(size:12)).foregroundStyle(ink.opacity(0.72)).lineLimit(1).help(status)
            }
          }
          Spacer(minLength:6)
          HStack(spacing:0) { trailing() }.fixedSize()
        }.padding(.horizontal,geo.size.width < 650 ? 21 : 33)
          .padding(.top,short ? 14 : 23).padding(.bottom,short ? 5 : 12)
        if expanded {
          reading().environment(\.liveNames,palette ?? people).frame(maxWidth:840)
            .mask {
              VStack(spacing:0) {
                LinearGradient(colors:[.clear,.white],startPoint:.top,endPoint:.bottom).frame(height:22)
                Color.white
                LinearGradient(colors:[.white,.clear],startPoint:.top,endPoint:.bottom).frame(height:18)
              }
            }
            .padding(.horizontal,geo.size.width < 650 ? 16 : 36).padding(.bottom,6)
        } else {
          GeometryReader { sheet in page(sheet.size) }
            .frame(width:column)
          VStack(spacing:1) {
            if headline == nil && (people.count > 1 || people.first != "You") { audience(short) }
            ConversationStrip(rows:rows,tint:color,preview:$preview,read:reveal,local:headline != nil,progress:CGFloat(rows.count))
              .overlay(alignment:.top) {
                if headline != nil, let preview, let item = rows.last(where: { $0.id == preview }) {
                  Text(clock(item.entry.ms)).font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary).offset(y:-17).allowsHitTesting(false)
                }
              }
              .animation(reduced ? nil : .easeInOut(duration:1.8),value:rows.count)
          }.frame(width:column).padding(.bottom,short ? 9 : 22)
        }
        HStack(spacing:4) {
          StageButton(label:expanded ? "Back to live" : "Transcript",icon:expanded ? "arrow.left" : "text.alignleft",iconOnly:geo.size.width < 480,selected:expanded,perform:toggle)
          Divider().frame(height:18).padding(.horizontal,4)
          controls()
        }.padding(6).modifier(CallBar())
          .padding(.bottom,short ? 16 : 30)
      }.frame(maxWidth:.infinity,maxHeight:.infinity)
        .foregroundStyle(ink).background(ReadingPaper(reading:expanded,speakers:SpeakerWash(rows,names:palette ?? people)).ignoresSafeArea())
    }.onChange(of:expanded) {
      preview = nil
      showLatest()
    }.onChange(of:preview) { showLatest() }
      .task(id:rows.last?.id) {
        if visibleID == nil, let first = rows.last?.id, rows.count == 1, !expanded, !reduced, contrast != .increased {
          visibleID = first
          arriving = first
          return
        }
        guard !expanded, preview == nil, !reduced, contrast != .increased,
              let old = visibleID, old != rows.last?.id, rows.contains(where:{ $0.id == old }) else {
          showLatest()
          return
        }
        // Fade only the outgoing thought. Swap both positions together, without
        // interpolating between text layouts or leaving an empty frame.
        withAnimation(.easeInOut(duration:0.26)) { fading = true }
        do { try await Task.sleep(for:.milliseconds(270)) } catch { return }
        guard fading, !Task.isCancelled else { return }
        arriving = rows.last?.id
        visibleID = arriving
        fading = false
      }
  }

  private func showLatest() {
    visibleID = rows.last?.id
    arriving = nil
    fading = false
  }
}

// Runs only for the sample transcript. No microphone or network involved.
struct DemoTransport: View {
  let next: () -> Void
  @ViewState private var playing = false
  let step: Int
  let interval: TimeInterval
  var autoplay = false
  @ViewState private var started = false

  var body: some View {
    StageButton(label:playing ? "Pause demo" : "Play demo",icon:playing ? "pause.fill" : "play.fill",iconOnly:true) {
      playing.toggle()
    }
      .onAppear {
        guard !started else { return }
        started = true
        playing = autoplay
      }
      .task(id:playing ? step : -1) {
        guard playing else { return }
        do { try await Task.sleep(for:.seconds(interval)) } catch { return }
        if !Task.isCancelled { next() }
      }
    StageButton(label:"Next phrase",icon:"forward.end.fill",iconOnly:true,perform:next)
  }
}
