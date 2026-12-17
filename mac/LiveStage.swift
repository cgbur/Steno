import SwiftUI

// Use the same ink for an attribution, its place in the history, and the full text.
enum StageInk {
  static func color(_ index: Int, dark: Bool) -> Color {
    let colors = dark
      ? [0x88c6be,0xbdb2f0,0xe6a589,0x99bcdf,0xc8c18e,0xdba4bf,0xadd29b,0x9cccd7]
      : [0x246b65,0x665395,0x9a482d,0x39618e,0x786325,0x914062,0x436937,0x236b81]
    let rgb = colors[index % colors.count]
    return Color(red:Double(rgb >> 16)/255, green:Double((rgb >> 8) & 255)/255, blue:Double(rgb & 255)/255)
  }
}

struct StageButton: View {
  let label: String
  let icon: String
  var destructive = false
  var iconOnly = false
  var selected = false
  let perform: () -> Void
  @ViewState private var hover = false
  @Environment(\.isEnabled) private var enabled
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    let accent = destructive ? (scheme == .dark ? Color(red:1,green:0.62,blue:0.57)
      : Color(red:0.69,green:0.19,blue:0.14)) : Color.primary
    Button(action:perform) {
      HStack(spacing:7) {
        Image(systemName:icon).frame(width:16)
        if !iconOnly { Text(label).fixedSize() }
      }.font(.system(size:13,weight:.medium))
        .padding(.horizontal,iconOnly ? 10 : 13).frame(height:36)
        .foregroundStyle(accent)
        .background(accent.opacity(hover && enabled ? 0.14 : selected || destructive ? 0.085 : 0),in:Capsule())
        .opacity(enabled ? 1 : 0.5).contentShape(Capsule())
    }.buttonStyle(.plain).onHover { hover = $0 }.help(label).accessibilityLabel(label)
  }
}

// A phrase index, independent of clock skew and silent intervals. Each phrase
// gets the same hit area. The strip never advances on a timer.
struct PhraseIndex {
  let count: Int
  func index(at x: CGFloat, width: CGFloat) -> Int? {
    guard count > 0, width > 0 else { return nil }
    return min(count-1, Int(min(1, max(0,x/width)) * CGFloat(count)))
  }
}

private struct ConversationStrip: View {
  let rows:[Message]
  let tint:(String)->Color
  @Binding var preview: UInt64?
  let read:(Message)->Void
  var body: some View {
    let map = PhraseIndex(count:rows.count)
    GeometryReader { geo in
      let width = geo.size.width
      Canvas { context,_ in
        let step = width / CGFloat(max(1,rows.count))
        let gap = min(4,step * 0.12)
        // Sample once per pixel for a long conversation.
        let samples = min(rows.count, max(1,Int(width)))
        for i in 0..<samples {
          let x = CGFloat(i) * width / CGFloat(samples)
          let n = i == samples-1 ? rows.count-1 : i * rows.count / samples
          let item = rows[n]
          let selected = item.id == (preview ?? rows.last?.id)
          let h: CGFloat = selected ? 5 : 3
          let rect = CGRect(x:x,y:12-h/2,width:max(1,step-gap),height:h)
          context.fill(Path(roundedRect:rect,cornerRadius:min(h/2,step/4)),
                       with:.color(tint(item.author).opacity(selected ? 1 : 0.48)))
        }
      }.contentShape(Rectangle())
        .onContinuousHover { phase in
          if case .active(let p) = phase, let i = map.index(at:p.x,width:width) {
            if preview != rows[i].id { preview = rows[i].id }
          } else { preview = nil }
        }
        .onTapGesture { p in
          if let i = map.index(at:p.x,width:width) { preview = nil; read(rows[i]) }
        }
    }.frame(maxWidth:CGFloat(rows.count)*54).frame(height:24).help("Hover to preview a phrase. Click to read it in context.")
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

struct LiveStage<Leading:View,Trailing:View,Controls:View,Reading:View>: View {
  let title:String
  let status:String
  let people:[String]
  let rows:[Message]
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
  private var paper:Color { dark ? Color(red:0.097,green:0.099,blue:0.105) : Color(red:0.989,green:0.983,blue:0.963) }
  private var ink:Color { dark ? Color(red:0.95,green:0.932,blue:0.89) : Color(red:0.145,green:0.139,blue:0.124) }
  private func color(_ name:String) -> Color {
    guard let i = people.firstIndex(of:name) else {return ink}
    return StageInk.color(i,dark:dark)
  }

  private func byline(_ item:Message, earlier:Bool) -> some View {
    HStack(spacing:10) {
      Capsule().fill(color(item.author)).frame(width:earlier ? 15 : 24,height:2)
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
    let compact = size.height < 385
    let fontSize = min(compact ? 30 : 44, size.width * 0.057) + zoom * 2
    let current = (preview ?? visibleID).flatMap { id in rows.lastIndex { $0.id == id } } ?? rows.indices.last
    let baseline = size.height * (compact ? 0.38 : 0.41)
    let motion = !reduced && contrast != .increased && preview == nil && arriving == rows.last?.id
    return ZStack(alignment:.topLeading) {
      if let i = current {
        let item = rows[i]
        if i > 0 {
          let prior = rows[i-1]
          let priorText = ReadingExcerpt.ending(prior.entry.text,width:size.width,size:fontSize*0.72,lines:compact ? 1 : 2)
          VStack(alignment:.leading,spacing:8) {
            if prior.author != item.author { byline(prior,earlier:true) }
            Text(verbatim:priorText).accessibilityLabel(prior.entry.text)
              .font(.system(size:fontSize * 0.72,design:.serif)).lineSpacing(4)
              .lineLimit(compact ? 1 : 2).truncationMode(.head)
          }.opacity(contrast == .increased ? 0.85 : 0.57)
            .frame(width:size.width,height:baseline-(compact ? 21 : 40),alignment:.bottomLeading)
        }
        let available = size.height-baseline-(compact ? 28 : 34)
        let lines = max(1,min(compact ? 3 : 4,Int(available/(fontSize*1.35))))
        let excerpt = ReadingExcerpt.ending(item.entry.text,width:size.width,size:fontSize,lines:lines)
        VStack(alignment:.leading,spacing:compact ? 8 : 12) {
          byline(item,earlier:false)
          SettlingText(text:excerpt,size:fontSize,animate:motion,lines:lines)
            .accessibilityLabel(item.entry.text)
            .textSelection(.enabled)
        }.frame(width:size.width,height:size.height-baseline,alignment:.topLeading)
          .opacity(fading ? 0.16 : 1)
          .id(item.id).transition(.identity)
          .offset(y:baseline)
      } else {
        Text("Ready for the first phrase")
          .font(.system(size:fontSize*0.82,design:.serif)).foregroundStyle(.secondary)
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
      let column = min(760,geo.size.width * 0.77)
      VStack(spacing:0) {
        HStack(spacing:6) {
          leading()
          Spacer(minLength:8)
          trailing()
        }.overlay {
          VStack(spacing:4) {
            Text(title).font(.system(size:17,weight:.semibold)).lineLimit(1)
            HStack(spacing:6) {
              Circle().fill(StageInk.color(0,dark:dark)).frame(width:6,height:6)
              Text(status).font(.system(size:12)).foregroundStyle(ink.opacity(0.7)).lineLimit(1).help(status)
            }
          }.frame(maxWidth:geo.size.width * 0.35)
        }.padding(.horizontal,22).padding(.top,short ? 12 : 20).padding(.bottom,short ? 5 : 12)
        if expanded {
          reading().environment(\.liveNames,people).frame(maxWidth:840)
            .mask {
              VStack(spacing:0) {
                LinearGradient(colors:[.clear,.white],startPoint:.top,endPoint:.bottom).frame(height:22)
                Color.white
                LinearGradient(colors:[.white,.clear],startPoint:.top,endPoint:.bottom).frame(height:18)
              }
            }
            .padding(.horizontal,36).padding(.bottom,6)
        } else {
          GeometryReader { sheet in page(sheet.size) }
            .frame(width:column)
          VStack(spacing:1) {
            audience(short)
            if !rows.isEmpty {
              ConversationStrip(rows:rows,tint:color,preview:$preview,read:reveal)
            }
          }.frame(width:column).padding(.bottom,short ? 9 : 22)
        }
        HStack(spacing:4) {
          StageButton(label:expanded ? "Back to live" : "Transcript",icon:expanded ? "arrow.left" : "text.alignleft",selected:expanded,perform:toggle)
          Divider().frame(height:18).padding(.horizontal,4)
          controls()
        }.padding(6)
          .background {
            Capsule().fill(Color.white.opacity(dark ? 0.055 : 0.9))
              .shadow(color:.black.opacity(dark ? 0.12 : 0.055),radius:10,y:3)
          }.overlay(RoundedRectangle(cornerRadius:24,style:.circular).strokeBorder(ink.opacity(0.09)))
          .padding(.bottom,short ? 16 : 30)
      }.frame(maxWidth:.infinity,maxHeight:.infinity)
        .foregroundStyle(ink).background(paper.ignoresSafeArea())
    }.onChange(of:expanded) {
      preview = nil
      showLatest()
    }.onChange(of:preview) { showLatest() }
      .task(id:rows.last?.id) {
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
    StageButton(label:playing ? "Pause demo" : "Play demo",icon:playing ? "pause.fill" : "play.fill") {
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
