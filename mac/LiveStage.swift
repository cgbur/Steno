import SwiftUI

let inkColors = [
  Color(red:0.39,green:0.88,blue:1), Color(red:0.73,green:0.61,blue:1),
  Color(red:1,green:0.62,blue:0.71), Color(red:0.54,green:0.93,blue:0.75),
  Color(red:1,green:0.79,blue:0.52), Color(red:0.53,green:0.69,blue:1),
  Color(red:0.87,green:0.61,blue:0.91), Color(red:0.88,green:0.94,blue:0.65)
]

private struct Silk: View {
  let active: Int?
  @Environment(\.accessibilityReduceMotion) var reduced

  // Slowly lift one fold when speech arrives. Silence never drives the display.
  private func draw(_ ctx: inout GraphicsContext, _ size: CGSize, _ phase: Double) {
    let stops: [[Color]] = [
      [.cyan, inkColors[0], .indigo, inkColors[1], .purple],
      [.indigo, Color(red:0.50,green:0.42,blue:1), inkColors[1], inkColors[2], .orange],
      [.blue, .indigo, inkColors[2], .purple, .indigo]
    ]
    let height = min(size.height * 0.38, size.width * 0.26)
    func point(_ x: Double,_ y: Double) -> CGPoint {
      CGPoint(x:x * size.width, y:size.height * 0.43 + height * y)
    }
    for i in 0..<3 {
      let shade = GraphicsContext.Shading.linearGradient(Gradient(colors: stops[i]),
        startPoint:point(0,0),endPoint:point(1,0))
      let move = active.map { $0 % 3 == i } == true ? 0.055 * sin(phase) : 0
      func fold(_ t: Double) -> Path {
        var p = Path()
        switch i {
        case 0:
          p.move(to:point(-0.05,0.11+t*0.08))
          p.addCurve(to:point(0.51,0.04-t*0.10),control1:point(0.16,-0.75+t*0.72-move),control2:point(0.25,0.53-t*0.17))
          p.addCurve(to:point(1.05,0.05+t*0.09),control1:point(0.73,-0.4+t*0.6),control2:point(0.84,-0.14))
        case 1:
          p.move(to:point(-0.05,-0.12+t*0.06))
          p.addCurve(to:point(0.51,0.06-t*0.04),control1:point(0.14,0.64-t*0.45),control2:point(0.30,-0.65+t*0.73+move))
          p.addCurve(to:point(1.05,-0.16+t*0.34),control1:point(0.76,0.62-t*0.63),control2:point(0.83,-0.46+t*0.18))
        default:
          p.move(to:point(-0.04,0.19-t*0.26))
          p.addCurve(to:point(0.56,0.045+t*0.02),control1:point(0.25,-0.21+t*0.36),control2:point(0.33,0.18-t*0.33))
          p.addCurve(to:point(1.05,-0.05+t*0.09),control1:point(0.79,-0.13+t*0.38),control2:point(0.8,-0.61+t*0.68-move))
        }
        return p
      }
      ctx.blendMode = .plusLighter
      ctx.drawLayer { layer in
        layer.addFilter(.blur(radius:24))
        layer.opacity = 0.18
        layer.stroke(fold(0.17),with:shade,lineWidth:33)
      }
      for n in 0...48 {
        let t = Double(n)/48
        ctx.opacity = (n == 0 ? 0.77 : 0.32 * pow(1-t,1.35) + 0.012)
        ctx.stroke(fold(t),with:shade,lineWidth:n == 0 ? 1.05 : 0.65)
      }
    }
  }

  var body: some View {
    ZStack {
      LinearGradient(colors:[Color(red:0.055,green:0.056,blue:0.14),
        Color(red:0.115,green:0.105,blue:0.235), Color(red:0.045,green:0.046,blue:0.11)],
        startPoint:.top,endPoint:.bottom)
      GeometryReader { geo in
        let w = geo.size.width
        RadialGradient(colors:[.cyan.opacity(0.2),.clear],center:UnitPoint(x:0.04,y:0.4),startRadius:0,endRadius:w*0.48)
        RadialGradient(colors:[.pink.opacity(0.15),.clear],center:UnitPoint(x:0.92,y:0.45),startRadius:0,endRadius:w*0.46)
        RadialGradient(colors:[.indigo.opacity(0.28),.clear],center:UnitPoint(x:0.5,y:0.31),startRadius:0,endRadius:w*0.42)
      }
      TimelineView(.animation(minimumInterval:1.0/20,paused:reduced || active == nil)) { tick in
        Canvas { ctx,size in draw(&ctx,size,reduced ? 0 : tick.date.timeIntervalSinceReferenceDate * 1.25) }
      }
    }.ignoresSafeArea().accessibilityHidden(true)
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
  var body: some View {
    Button(action:perform) {
      HStack(spacing:8) {
        Image(systemName:icon).frame(width:16)
        if !iconOnly { Text(label).fixedSize() }
      }.font(.system(size:13,weight:.medium))
        .padding(.horizontal,iconOnly ? 12 : 17).frame(height:40)
        .foregroundStyle(selected ? Color.black : Color.white)
        .background(destructive ? Color(red:0.79,green:0.22,blue:0.3) :
          selected ? .white : .white.opacity(hover ? 0.19 : 0.095),in:Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.10)))
        .brightness(hover ? 0.05 : 0).opacity(enabled ? 1 : 0.5)
        .clipShape(Capsule()).contentShape(Capsule())
    }.buttonStyle(.plain).onHover { hover = $0 }.help(label).accessibilityLabel(label)
  }
}

private struct StagePerson: View {
  let name: String
  let tint: Color
  let active: Bool
  let size: Double
  @Environment(\.accessibilityReduceMotion) var reduced
  var body: some View {
    VStack(spacing:11) {
      ZStack {
        Circle().fill(RadialGradient(colors:[tint.opacity(0.95),tint.opacity(0.48),tint.opacity(0.16)],
          center:UnitPoint(x:0.24,y:0.07),startRadius:0,endRadius:size))
        Circle().stroke(LinearGradient(colors:[.white.opacity(0.8),.clear,tint.opacity(0.8)],
                                       startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:1)
        Text(String(name.split(separator:" ").compactMap(\.first).prefix(2))).font(.system(size:size*0.39,weight:.medium,design:.rounded))
          .shadow(color:.black.opacity(0.18),radius:3,y:1)
      }.frame(width:size,height:size)
        .shadow(color:tint.opacity(active ? 0.65 : 0.1),radius:active ? 24 : 9)
        .overlay(Circle().stroke(tint.opacity(active ? 0.9 : 0),lineWidth:1.5).padding(-5))
      Text(name).font(.system(size:14,weight:.medium)).lineLimit(1).help(name)
    }.foregroundStyle(.white.opacity(active ? 1 : 0.82)).animation(reduced ? nil : .easeInOut(duration:0.8),value:active)
  }
}

// Marks represent time between phrase onsets. They never imply measured audio levels.
private struct ConversationStrip: View {
  let rows:[Message]
  let tint:(String)->Color
  @Binding var preview: UInt64?
  let read:(Message)->Void
  private struct Span { let start,end: Double; let row: Message }
  private var spans:[Span] {
    guard let first = rows.first, let last = rows.last else { return [] }
    let origin = Double(first.entry.unixMS)
    let duration = max(12000,Double(last.entry.unixMS) - origin + 4000)
    return rows.enumerated().map { i,row in
      let start = Double(row.entry.unixMS) - origin
      let next = i+1 < rows.count ? Double(rows[i+1].entry.unixMS) - origin : start+4000
      return Span(start:start/duration,end:min(start+12000,next)/duration,row:row)
    }
  }
  var body: some View {
    let points = spans
    GeometryReader { geo in
      let width = max(1, geo.size.width)
      Canvas { context,_ in
        context.fill(Path(roundedRect:CGRect(x:0,y:13,width:width,height:2),cornerRadius:1),with:.color(.white.opacity(0.1)))
        for span in points {
          let selected = preview == span.row.id
          let rect = CGRect(x:width*span.start,y:selected ? 9 : 11,width:max(1,width*(span.end-span.start)-3),height:selected ? 10 : 6)
          context.fill(Path(roundedRect:rect,cornerRadius:3),with:.color(tint(span.row.author).opacity(selected ? 1 : 0.74)))
        }
      }.contentShape(Rectangle())
        .onContinuousHover { phase in
          if case .active(let location) = phase {
            preview = points.last { $0.start <= location.x/width }?.row.id
          } else { preview = nil }
        }
        .onTapGesture { location in
          if let item = points.last(where:{ $0.start <= location.x/width }) { preview = nil; read(item.row) }
        }
    }.frame(height:28).help("Hover to preview a phrase. Click to read it in context.")
      .accessibilityLabel("Conversation timeline").accessibilityHint("Open Transcript to read all phrases.")
  }
}

// A completed phrase settles as one line of thought, never character-by-character.
// The first render (history, return or hover) is immediately readable.
private struct SettlingText: View {
  let text:String
  let small:Bool
  let animate:Bool
  @ViewState private var settled = false
  var body: some View {
    Text(verbatim:text)
      .font(.system(size:small ? 23 : 30,weight:.regular,design:.rounded)).lineSpacing(5)
      .multilineTextAlignment(.center).lineLimit(3).truncationMode(.head)
      .mask {
        GeometryReader { geo in
          LinearGradient(colors:[.white,.white,.white.opacity(0.45),.white.opacity(0.45)],
            startPoint:.leading,endPoint:.trailing)
            .frame(width:geo.size.width*3)
            .offset(x:!animate || settled ? 0 : -2*geo.size.width)
        }
      }
      .onAppear { withAnimation(.easeInOut(duration:1.9)) { settled = true } }
  }
}

struct LiveStage<Leading:View,Trailing:View,Controls:View,Reading:View>: View {
  let title:String
  let status:String
  let people:[String]
  let rows:[Message]
  var speaking:String?
  let expanded:Bool
  let toggle:()->Void
  let reveal:(Message)->Void
  @ViewBuilder let leading:()->Leading
  @ViewBuilder let trailing:()->Trailing
  @ViewBuilder let controls:()->Controls
  @ViewBuilder let reading:()->Reading
  @ViewState private var initialID:UInt64?
  @ViewState private var preview:UInt64?
  @ViewState private var lastVoice:String?
  @Environment(\.accessibilityReduceMotion) private var reduced

  private func color(_ name:String) -> Color {
    guard let i = people.firstIndex(of:name) else {return .gray}
    return inkColors[i % inkColors.count]
  }

  private func faces(_ small:Bool) -> some View {
    HStack(alignment:.top,spacing:small ? 6 : 16) {
      ForEach(Array(people.enumerated()),id:\.offset) { i,name in
        StagePerson(name:name,tint:color(name),active:(speaking ?? lastVoice) == name,
                    size:small ? 44 : 64).frame(maxWidth:small ? 84 : 118)
      }
    }.padding(.horizontal,22)
  }

  private func phrase(_ item:Message?,small:Bool) -> some View {
    VStack(spacing:12) {
      if let item {
        HStack(spacing:7) {
          Circle().fill(color(item.author)).frame(width:6,height:6)
          Text(item.author).fontWeight(.semibold)
          if preview != nil {
            Text(item.date,style:.time).foregroundStyle(.white.opacity(0.65))
          }
        }.font(.callout).foregroundStyle(color(item.author))
        SettlingText(text:item.entry.text,small:small,animate:!reduced && preview == nil && initialID != item.id)
          .frame(maxWidth:740).padding(.horizontal,42)
          .textSelection(.enabled)
      } else {
        Text("Ready for the first phrase").foregroundStyle(.white.opacity(0.7)).font(.title3)
      }
    }.id(item?.id).transition(.opacity)
  }

  var body: some View {
    let voice = speaking ?? lastVoice
    let shown = preview.flatMap { id in rows.first { $0.id == id } } ?? rows.last
    GeometryReader { geo in
      let short = geo.size.height < 645
      ZStack {
        Silk(active:expanded ? nil : people.firstIndex(of:voice ?? "")).opacity(expanded ? 0.08 : 1)
        if expanded {
          reading().environment(\.liveNames,people).frame(maxWidth:860).padding(.horizontal,40)
            .padding(.top,88).padding(.bottom,102)
        } else {
          faces(short || people.count > 5)
            .position(x:geo.size.width*0.5,y:geo.size.height*0.25)
          if !short, preview == nil, let prior = rows.dropLast().last {
            Text(verbatim:prior.entry.text).font(.system(size:16,design:.rounded))
              .foregroundStyle(.white.opacity(0.52)).lineLimit(1).truncationMode(.head)
              .frame(maxWidth:550).padding(.horizontal,44)
              .position(x:geo.size.width*0.5,y:geo.size.height*0.545)
              .id(prior.id).transition(.opacity)
              .accessibilityHidden(true)
          }
          phrase(shown,small:short)
            .position(x:geo.size.width*0.5,y:geo.size.height*(short ? 0.65 : 0.68))
            .animation(reduced || preview != nil ? nil : .easeInOut(duration:1.15),value:shown?.id)
        }
        VStack(spacing:0) {
          HStack(spacing:10) {
            leading()
            Spacer()
            trailing()
          }.overlay {
            VStack(spacing:4) {
              Text(title).font(.system(size:19,weight:.semibold)).lineLimit(1)
              HStack(spacing:6) {
                Circle().fill(Color.mint).frame(width:6,height:6)
                Text(status).font(.callout).foregroundStyle(.white.opacity(0.72)).lineLimit(1)
              }
            }.frame(maxWidth:geo.size.width * 0.39)
          }
          Spacer()
          if !expanded {
            ConversationStrip(rows:rows,tint:color,preview:$preview,read:reveal)
              .frame(maxWidth:630).padding(.horizontal,36).padding(.bottom,short ? 6 : 14)
          }
          HStack(spacing:10) {
            StageButton(label:expanded ? "Hide transcript" : "Transcript",icon:"text.alignleft",selected:expanded,perform:toggle)
            controls()
          }.padding(8).background(.ultraThinMaterial,in:Capsule()).overlay(Capsule().strokeBorder(.white.opacity(0.11))).clipShape(Capsule())
        }.padding(.horizontal,24).padding(.top,22).padding(.bottom,short ? 18 : 32)
      }.background(Color(red:0.045,green:0.046,blue:0.11).ignoresSafeArea())
       .foregroundStyle(.white).environment(\.colorScheme,.dark)
    }.onAppear { initialID = rows.last?.id }.task(id:rows.last?.id) {
      lastVoice = rows.last?.author
      try? await Task.sleep(nanoseconds:3_800_000_000)
      if !Task.isCancelled {lastVoice = nil}
    }
  }
}


// Runs only for the sample transcript. No microphone or network involved.
struct DemoTransport: View {
  let next: () -> Void
  @ViewState private var playing = false
  let step: Int

  var body: some View {
    StageButton(label:playing ? "Pause demo" : "Play demo",icon:playing ? "pause.fill" : "play.fill") {
      playing.toggle()
    }
      .task(id:playing ? step : -1) {
        guard playing else { return }
        do { try await Task.sleep(nanoseconds:5_500_000_000) } catch { return }
        if !Task.isCancelled { next() }
      }
    StageButton(label:"Next phrase",icon:"forward.end.fill",iconOnly:true,perform:next)
  }
}
