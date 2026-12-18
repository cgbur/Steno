import SwiftUI

// Map the reader by laid-out paragraph positions. Time alone is misleading
// where there is silence or the text wraps differently at another width.
struct ReadingWindow:Equatable {
  let top:CGFloat
  let height:CGFloat
  let length:CGFloat

  var travel:CGFloat { max(0,length-height) }
  var fraction:CGFloat { travel > 0 ? min(1,max(0,top/travel)) : 0 }
  var isLong:Bool { height > 0 && length > 4*height }
  func thumb(_ track:CGFloat)->CGFloat { min(track,max(22,track*height/max(1,length))) }
  func target(_ y:CGFloat,track:CGFloat)->CGFloat {
    let size = thumb(track)
    return min(1,max(0,(y-size/2)/max(1,track-size))) * travel
  }
}

private final class ReadingMetrics:ObservableObject {
  @Published var window = ReadingWindow(top:0,height:0,length:0)
  @Published var tops:[UInt64:CGFloat] = [:]
}

// Keep scroll observations out of the SwiftUI view that constructs TextKit.
struct SavedReader:View {
  let page:TranscriptPage
  let revision:UUID
  let selectHit:(UInt64)->Void
  @ViewState private var metrics = ReadingMetrics()
  @ViewState private var position = ScrollPosition()
  @ViewState private var showMap = false

  var body:some View {
    HStack(spacing:0) {
      ScrollViewReader { proxy in
        ScrollView {
          page.environment(\.liveNames,["You"])
            .onPreferenceChange(ReaderTops.self) { metrics.tops = $0 }
            .frame(maxWidth:790).padding(.leading,32).padding(.trailing,showMap ? 6 : 32).padding(.vertical,30)
            .frame(maxWidth:.infinity)
        }
        .scrollPosition($position)
        .scrollIndicators(showMap ? .hidden : .automatic)
        .onScrollGeometryChange(for:ReadingWindow.self) { geo in
          ReadingWindow(top:geo.visibleRect.minY,height:geo.containerSize.height,length:geo.contentSize.height)
        } action:{ _,next in
          metrics.window = next
          if next.isLong != showMap { showMap = next.isLong }
        }
        .onChange(of:page.find?.request) { _,_ in
          if let id = page.highlight { proxy.scrollTo(Moment.anchor(for:id,in:page.blocks),anchor:.center) }
        }
        .onChange(of:page.highlight,initial:true) { _,id in
          if let id { DispatchQueue.main.async { proxy.scrollTo(Moment.anchor(for:id,in:page.blocks),anchor:.center) } }
        }
      }
      if showMap {
        ReaderMap(metrics:metrics,blocks:page.blocks,revision:revision,find:page.find,focus:page.highlight,selectHit:selectHit) { y in position.scrollTo(y:y) }
          .frame(width:66).padding(.trailing,12).padding(.vertical,16)
      }
    }
  }
}

struct ReaderTops:PreferenceKey {
  static var defaultValue:[UInt64:CGFloat] { [:] }
  static func reduce(value:inout [UInt64:CGFloat],nextValue:()->[UInt64:CGFloat]) {
    value.merge(nextValue(),uniquingKeysWith:{ _,b in b })
  }
}

private struct ReaderMap:View {
  @ObservedObject var metrics:ReadingMetrics
  let blocks:[Moment]
  let revision:UUID
  let find:ReaderFind?
  let focus:UInt64?
  let selectHit:(UInt64)->Void
  let seek:(CGFloat)->Void
  @ViewState private var hover:CGFloat?
  @ViewState private var preview:CGFloat?

  // This list is in reading order, including ties at the same timestamp.
  private func at(_ y:CGFloat)->Int {
    let tops = metrics.tops
    var lo = 0, hi = blocks.count
    while lo < hi {
      let mid = (lo+hi)/2
      if (tops[blocks[mid].id] ?? 0)+52 <= y { lo = mid+1 } else { hi = mid }
    }
    return max(0,lo-1)
  }

  private struct Pin {
    let y:CGFloat
    let message:Message
  }

  private func markers(_ height:CGFloat)->[Pin] {
    guard let find, metrics.window.length > 0 else { return [] }
    return blocks.compactMap { block in
      guard let top = metrics.tops[block.id] else { return nil }
      let lines = block.speech + block.notes
      guard let hit = lines.first(where:{ $0.id == focus }) ?? lines.first(where:{ find.matches.contains($0.id) })
      else { return nil }
      return Pin(y:(top+52)*height/metrics.window.length,message:hit)
    }
  }

  private func nearest(_ y:CGFloat,_ pins:[Pin])->Message? {
    guard let pin = pins.min(by:{ abs($0.y-y) < abs($1.y-y) }), abs(pin.y-y) <= 4 else { return nil }
    return pin.message
  }

  var body:some View {
    let window = metrics.window
    let current = blocks[at(window.top+54)].first
    VStack(spacing:8) {
      Text(clock(current.entry.ms)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      GeometryReader { geo in
        let track = geo.size.height
        let pins = markers(track)
        let size = window.thumb(track)
        let origin = (track-size)*window.fraction
        ZStack(alignment:.topLeading) {
          ReaderStrokes(blocks:blocks,tops:metrics.tops,length:window.length,revision:revision)
            .equatable().padding(.horizontal,6)
          RoundedRectangle(cornerRadius:5)
            .fill(StageInk.accent.opacity(0.14))
            .overlay(RoundedRectangle(cornerRadius:5).strokeBorder(StageInk.accent.opacity(0.78),lineWidth:1))
            .frame(height:size).offset(y:origin)
          if !pins.isEmpty {
            Canvas { context,size in
              for pin in pins {
                let active = pin.message.id == focus
                let rect = CGRect(x:0,y:pin.y-1.5,width:active ? 10 : 5,height:active ? 5 : 3)
                context.fill(Path(roundedRect:rect,cornerRadius:1.5),with:.color(StageInk.accent))
              }
            }
          }
          if let hover {
            Rectangle().fill(.primary.opacity(0.48)).frame(height:1).offset(y:hover)
          }
        }
        .frame(width:geo.size.width,height:track,alignment:.topLeading)
        .contentShape(Rectangle())
        // A preview cannot participate in measuring the miniature or its
        // viewport. Even a wide excerpt leaves every stroke in place.
        .overlay(alignment:.topLeading) {
          if let preview, preview == hover {
            let top = window.target(preview,track:track)
            let pin = nearest(preview,pins)
            let sample = pin ?? blocks[at(top+54)].first
            PassageExcerpt(row:sample,highlights:PassageHighlight.spans(sample.entry.text),query:pin == nil ? nil : find?.query)
              .frame(width:244).offset(x:-256,y:min(max(0,preview-51),max(0,track-115)))
              .allowsHitTesting(false)
          }
        }
        .task(id:hover) {
          preview = nil
          guard let hover else { return }
          do {
            try await Task.sleep(for:.milliseconds(280))
            preview = hover
          } catch {}
        }
        .overlay {
          MapPointer(window:window,hover:{ hover = $0 },seek:seek,pin:{ nearest($0,pins)?.id },selectHit:selectHit)
        }
      }
      if let end = blocks.last?.speech.last {
        Text(clock(end.entry.ms)).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
      }
    }
    .accessibilityElement(children:.ignore).accessibilityLabel("Transcript position")
    .accessibilityValue(clock(current.entry.ms))
    .accessibilityAdjustableAction { direction in
      let delta = direction == .increment ? window.height : -window.height
      seek(min(window.travel,max(0,window.top+delta)))
    }
  }
}

// Sample only as many lines as fit. Rebuild on layout or content changes,
// never for a hover event or a new thumb position.
private struct ReaderStrokes:View,Equatable {
  let blocks:[Moment]
  let tops:[UInt64:CGFloat]
  let length:CGFloat
  let revision:UUID
  @Environment(\.colorScheme) private var scheme
  static func ==(a:Self,b:Self)->Bool {
    a.revision == b.revision && a.length == b.length && a.tops == b.tops
  }
  var body:some View {
    Canvas { context,size in
      guard length > 0 else { return }
      var next:CGFloat = 0
      for (index,block) in blocks.enumerated() {
        guard let start = tops[block.id] else { continue }
        let end = index+1 < blocks.count ? (tops[blocks[index+1].id] ?? length) : length
        let y = (start+52)*size.height/length
        guard y >= next else { continue }
        let lines = block.speech.isEmpty ? [block.first] : block.speech
        let count = min(lines.count,max(1,Int((end-start)*size.height/length/4)-1))
        for j in 0..<count {
          let text = lines[j*lines.count/count].entry.text
          let width = size.width*min(1,0.22+sqrt(CGFloat(text.utf16.count)/210))
          let r = CGRect(x:0,y:y+4*CGFloat(j),width:width,height:2.2)
          context.fill(Path(roundedRect:r,cornerRadius:1.1),with:.color(.primary.opacity(0.22)))
          PassageHighlight.draw(PassageHighlight.spans(text),length:text.utf16.count,in:r,
            dark:scheme == .dark,opacity:0.82,context:&context)
          next = r.minY+4
        }
      }
    }
  }
}


// Keep a stable hit area while the document underneath is reflowing.
// Grab the existing thumb at the pressed point, or jump on a track click.
private struct MapPointer:NSViewRepresentable {
  let window:ReadingWindow
  let hover:(CGFloat?)->Void
  let seek:(CGFloat)->Void

  let pin:(CGFloat)->UInt64?
  let selectHit:(UInt64)->Void

  func makeNSView(context:Context)->Track { Track() }
  func updateNSView(_ view:Track,context:Context) { view.input = self }

  final class Track:NSView {
    var input:MapPointer?
    private var area:NSTrackingArea?
    private var grab:CGFloat?
    private var pressed:(y:CGFloat,id:UInt64)?
    override var isFlipped:Bool { true }
    override func acceptsFirstMouse(for event:NSEvent?)->Bool { true }
    override func resetCursorRects() { addCursorRect(bounds,cursor:.pointingHand) }
    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let area { removeTrackingArea(area) }
      let next = NSTrackingArea(rect:.zero,options:[.inVisibleRect,.activeInKeyWindow,.mouseEnteredAndExited,.mouseMoved],owner:self)
      area = next
      addTrackingArea(next)
    }
    private func y(_ event:NSEvent)->CGFloat { convert(event.locationInWindow,from:nil).y }
    override func mouseEntered(with event:NSEvent) { mouseMoved(with:event) }
    override func mouseExited(with event:NSEvent) { input?.hover(nil) }
    override func mouseMoved(with event:NSEvent) {
      if grab == nil { input?.hover(y(event)) }
    }
    override func mouseDown(with event:NSEvent) {
      guard let input else { return }
      input.hover(nil)
      let size = input.window.thumb(bounds.height)
      let distance = y(event) - ((bounds.height-size)*input.window.fraction + size/2)
      pressed = input.pin(y(event)).map { (y(event),$0) }
      grab = abs(distance) <= size/2 ? distance : 0
      mouseDragged(with:event)
    }
    override func mouseDragged(with event:NSEvent) {
      guard let input, let grab else { return }
      if let pressed, abs(pressed.y-y(event)) < 3 { return }
      pressed = nil
      input.seek(input.window.target(y(event)-grab,track:bounds.height))
    }
    override func mouseUp(with event:NSEvent) {
      mouseDragged(with:event)
      if let pressed { input?.selectHit(pressed.id) }
      pressed = nil
      grab = nil
    }
  }
}

#if STENO_UI_CHECK
extension SavedReader {
  @MainActor static func preview(in parent:NSView, fraction:CGFloat?) -> CGRect? {
    if let track = parent as? MapPointer.Track {
      track.input?.hover(fraction.map { $0*track.bounds.height })
      return track.convert(track.bounds,to:nil)
    }
    for child in parent.subviews {
      if let frame = preview(in:child,fraction:fraction) { return frame }
    }
    return nil
  }
}
#endif
