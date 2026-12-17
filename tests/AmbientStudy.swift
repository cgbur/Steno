import SwiftUI

// A study in layered paper. The picture can stay still for the entire pause
// between phrases. A single line underneath is enough to glance at the result.
struct AmbientStudy: View {
  let rows: [Message]
  @Environment(\.colorScheme) private var scheme
  private var dark: Bool { scheme == .dark }
  private var ink: Color { Color(white: dark ? 0.95 : 0.105) }
  private var ember: Color { StageInk.color(0,dark:dark) }

  var body: some View {
    VStack(spacing:0) {
      HStack(spacing:14) {
        Image(systemName:"chevron.left").font(.system(size:14,weight:.medium))
          .foregroundStyle(ink.opacity(0.60)).frame(width:28,height:32)
        VStack(alignment:.leading,spacing:6) {
          Text("The riverside trail").font(.system(size:23,weight:.semibold,design:.serif))
          HStack(spacing:6) {
            Circle().fill(ember).frame(width:6,height:6)
            Text("Transcribing").font(.system(size:12,weight:.medium)).foregroundStyle(ink.opacity(0.68))
          }
        }
        Spacer()
        Label("Transcript",systemImage:"text.alignleft")
          .font(.system(size:13,weight:.medium)).padding(.horizontal,16).frame(height:36)
          .background(ink.opacity(0.05),in:Capsule())
      }.padding(.leading,28).padding(.trailing,40).padding(.top,34)
      Spacer()
      VStack(spacing:32) {
        PaperLandscape(rows:rows,dark:dark)
          .aspectRatio(2.43,contentMode:.fit).frame(maxWidth:736)
        Text(verbatim:rows.last?.entry.text ?? "")
          .font(.system(size:19,design:.serif)).foregroundStyle(ink.opacity(0.68))
          .lineLimit(1).truncationMode(.head).frame(maxWidth:656)
      }.padding(.horizontal,58)
      Spacer()
      HStack(spacing:4) {
        HStack(spacing:9) {
          Image(systemName:"mic.fill").font(.system(size:16,weight:.medium))
          Image(systemName:"chevron.down").font(.system(size:10,weight:.semibold))
        }.padding(.horizontal,17)
        Divider().frame(height:18)
        Label("Pause",systemImage:"pause.fill").padding(.horizontal,16)
        Label("Stop",systemImage:"stop.fill").foregroundStyle(ember)
          .padding(.horizontal,16).frame(height:38).background(ember.opacity(0.10),in:Capsule())
      }.font(.system(size:14,weight:.medium))
        .padding(7)
        .background(Color(white:dark ? 0.155 : 1),in:Capsule(style:.circular))
        .overlay(Capsule(style:.circular).strokeBorder(ink.opacity(0.08),lineWidth:1))
        .shadow(color:.black.opacity(dark ? 0.24 : 0.09),radius:16,y:6)
        .padding(.bottom,40)
    }.foregroundStyle(ink)
      .frame(maxWidth:.infinity,maxHeight:.infinity)
      .background(Color(white:dark ? 0.085 : 0.997))
  }
}

private struct PaperLandscape: View {
  let rows: [Message]
  let dark: Bool

  // Length and onset build a low-resolution density field. A quiet stretch
  // lets the paper thin out and a cluster of thoughts lifts its folded edge.
  private var density: [CGFloat] {
    var field = Array(repeating:CGFloat.zero,count:145)
    let start = CGFloat(rows.first?.entry.ms ?? 0)
    let duration = CGFloat(rows.last?.entry.ms ?? 0) - start
    for (index, phrase) in rows.enumerated() {
      let time = duration > 0 ? (CGFloat(phrase.entry.ms)-start)/duration :
        CGFloat(index+1)/CGFloat(rows.count+1)
      let position = min(1,max(0,time)) * 144
      let pressure = 0.2 + CGFloat(min(160,phrase.entry.text.utf16.count)) / 100
      for i in max(0,Int(position)-21)...min(144,Int(position)+21) {
        let distance = (position - CGFloat(i)) / 21
        field[i] += pressure * exp(-distance * distance * 4)
      }
    }
    let peak = max(1,field.max() ?? 0)
    return field.map { $0/peak }
  }

  private func strand(_ t:CGFloat, layer:Int, values:[CGFloat], size:CGSize) -> [CGPoint] {
    var points: [CGPoint] = []
    for i in values.indices {
      let x = CGFloat(i) / 144
      let taper = sin(x * .pi)
      let y: CGFloat
      switch layer {
      case 0:
        let ridge = exp(-pow((x-0.34)/0.23,2))
        y = 0.61 - 0.12*x - taper*(ridge*(0.07 + 0.25*t) + values[i]*0.083*t)
      case 1:
        let ridge = exp(-pow((x-0.66)/0.24,2))
        let fold = sin(x*2.1 * .pi - 1.1*t)
        y = 0.74 - 0.32*x + taper*(0.14*fold - ridge*(0.17*t + 0.108*values[i]))
      default:
        let fold = sin(x * 2.35 * .pi - 0.9*t)
        y = 0.68 - 0.29*x + taper*(0.12 - 0.18*fold + 0.088*values[i]*t)
      }
      let point = CGPoint(x:size.width*x,y:size.height*y)
      points.append(point)
    }
    return points
  }

  var body: some View {
    let values = density
    Canvas { context, size in
      let plum = dark ? Color(red:0.71,green:0.63,blue:0.91) : Color(red:0.36,green:0.26,blue:0.51)
      let clay = dark ? Color(red:1,green:0.55,blue:0.49) : Color(red:0.84,green:0.24,blue:0.15)
      let gold = dark ? Color(red:1,green:0.77,blue:0.49) : Color(red:1,green:0.58,blue:0.20)
      let ember = dark ? Color(red:1,green:0.49,blue:0.24) : Color(red:0.91,green:0.22,blue:0.035)
      let end = CGPoint(x:size.width,y:0)
      let count = min(78,16 + rows.count)
      // Fine strands fan out above and below a common, tapering spine.
      // Different folds cross each other, like transparent sheets of ink.
      for layer in 0..<3 {
        let colors: [Color] = [[plum,plum,clay,gold], [plum,clay,gold,ember], [plum,plum,clay,ember]][layer]
        let shading = GraphicsContext.Shading.linearGradient(Gradient(colors:colors),startPoint:.zero,endPoint:end)
        var sheet = Path()
        let front = strand(0,layer:layer,values:values,size:size)
        let back = strand(1,layer:layer,values:values,size:size)
        sheet.addLines(front + back.reversed())
        sheet.closeSubpath()
        var wash = context
        wash.opacity = [0.10,0.21,0.14][layer]
        wash.fill(sheet,with:shading,style:FillStyle(eoFill:true))
        for index in 0...count {
          var strand = context
          let t = CGFloat(index) / CGFloat(count)
          strand.opacity = (index == count ? 0.66 : (layer == 1 ? 0.40 : 0.29))
          var line = Path()
          line.addLines(self.strand(t,layer:layer,values:values,size:size))
          strand.stroke(line,with:shading,lineWidth:index == count ? 0.95 : 0.48)
        }
      }
    }.accessibilityHidden(true)
  }
}
