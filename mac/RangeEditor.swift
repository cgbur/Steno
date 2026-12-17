import SwiftUI

// Indices belong to one immutable review snapshot. Tied timestamps on two
// inputs must never cause a cut to extend to the other input by accident.
struct RangeReview {
  let rows: [Message]
  let duration: UInt64
  private(set) var selected = Set<Int>()
  private(set) var anchor: Int?

  init(rows:[Message],duration:UInt64,from:UInt64? = nil) {
    self.rows = rows
    self.duration = max(duration,rows.last?.entry.ms ?? 0)
    if let from, let start = rows.firstIndex(where:{ $0.id == from }) {
      selectTail(start)
    }
  }

  mutating func clear() { selected.removeAll(); anchor = nil }

  mutating func toggle(_ index:Int, extending:Bool = false) {
    if extending, let anchor {
      selected.formUnion(min(anchor,index)...max(anchor,index))
    } else if !selected.insert(index).inserted {
      selected.remove(index)
      anchor = nil
      return
    }
    anchor = index
  }

  mutating func selectTail(_ start:Int) {
    selected.formUnion(start..<rows.count)
    anchor = start
  }

  func tail(minutes:Int) -> Int? {
    let span = UInt64(minutes)*60_000
    let threshold = duration > span ? duration - span : 0
    return rows.firstIndex { $0.entry.ms >= threshold }
  }

  func matching(_ query:String, whole:Bool = false) -> [Int] {
    let ignored = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
    let term = query.trimmingCharacters(in:ignored)
    if whole && !term.isEmpty {
      return rows.indices.filter {
        rows[$0].entry.text.trimmingCharacters(in:ignored).localizedCaseInsensitiveCompare(term) == .orderedSame
      }
    }
    return rows.indices.filter { query.isEmpty || rows[$0].entry.text.localizedStandardContains(query) }
  }

  mutating func addMatches(_ matches:[Int]) {
    selected.formUnion(matches)
    anchor = nil
  }

  var phrases:[Message] { selected.sorted().map { rows[$0] } }
}

struct RangeEditor: View {
  @ViewState var review: RangeReview
  let cancel: ()->Void
  let commit: ([Message]) throws -> Void
  @ViewState private var query = ""
  @ViewState private var reviewing = false
  @ViewState private var whole = false
  @ViewState private var confirming = false
  @ViewState private var stale = false
  private var count: String {
    let n = review.selected.count
    return "\(n) " + (n == 1 ? "phrase" : "phrases")
  }

  var body:some View {
    let filtered = !query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    let indices = reviewing ? review.selected.sorted() : review.matching(filtered ? query : "",whole:whole)
    VStack(spacing:0) {
      HStack {
        StageButton(label:"Back to transcript",icon:"chevron.left",iconOnly:true,perform:cancel)
        Text("Redact").font(.system(size:23,weight:.medium,design:.serif)).fixedSize()
        Spacer()
        if !reviewing {
          HStack(spacing:6) {
            Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
            TextField("Find phrases",text:$query).textFieldStyle(.plain)
            if !query.isEmpty {
              Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }
                .buttonStyle(.plain).help("Clear search")
            }
          }.padding(8).frame(maxWidth:200).background(.primary.opacity(0.05),in:RoundedRectangle(cornerRadius:8))
        }
      }.padding(.horizontal,22).padding(.top,20)
      ScrollViewReader { reader in
        HStack {
          if reviewing {
            Text("Selected phrases").font(.headline)
          } else if filtered {
            Toggle("Whole phrase",isOn:$whole).toggleStyle(.checkbox).tint(StageInk.accent)
            Text("\(indices.count) matches").foregroundStyle(.secondary)
            Spacer()
            Button("Select matches") { review.addMatches(indices) }.disabled(indices.isEmpty)
          } else {
            ViewThatFits(in:.horizontal) {
              Text("Click a phrase, then Shift-click to extend.")
              Text("Shift-click to extend")
            }.foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength:4)
            if let start = review.anchor {
              Button("To end") { review.selectTail(start) }
            }
            Menu("Select last…") {
              ForEach([1,2,5,10],id:\.self) { minutes in
                let start = review.tail(minutes:minutes)
                Button(minutes == 1 ? "Last minute" : "Last \(minutes) minutes") {
                  if let start {
                    review.selectTail(start)
                    reader.scrollTo(start,anchor:.top)
                  }
                }.disabled(start == nil)
              }
            }.fixedSize()
          }
        }.font(.callout).frame(height:40).padding(.horizontal,30)
        if !reviewing && !filtered && review.rows.count > 5 {
          PhraseMap(rows:review.rows,selected:review.selected,jump:{ reader.scrollTo($0,anchor:.center) },
                    mark:{ review.addMatches(Array($0)) })
        }
        Divider()
        ScrollView {
          LazyVStack(spacing:3) {
            if indices.isEmpty { Text("No matching phrases").foregroundStyle(.secondary).padding() }
            ForEach(indices,id:\.self) { i in
              RangePhrase(row:review.rows[i],checked:review.selected.contains(i),
                          extend:!reviewing && !filtered && review.anchor != nil && i != review.anchor) { extend in
                review.toggle(i,extending:!filtered && !reviewing && extend)
                if review.selected.isEmpty { reviewing = false }
              }.id(i)
            }
          }.padding(.vertical,12).padding(.horizontal,20).frame(maxWidth:830).frame(maxWidth:.infinity)
        }
        .onAppear { if let i = review.anchor { reader.scrollTo(i,anchor:.top) } }
        .onChange(of:whole) { _,_ in if let i = indices.first { reader.scrollTo(i,anchor:.top) } }
        .onChange(of:query) { _,_ in if let i = indices.first { reader.scrollTo(i,anchor:.top) } }
        .onChange(of:reviewing) { _,value in
          if let i = value ? indices.first : indices.first(where:review.selected.contains) { reader.scrollTo(i,anchor:.top) }
        }
      }
      Divider()
      HStack(spacing:8) {
        if review.selected.isEmpty {
          Label("Only on this Mac",systemImage:"lock").foregroundStyle(.secondary)
        } else {
          Text(count).monospacedDigit().fixedSize()
          Button("Clear") { review.clear(); reviewing = false }.buttonStyle(.plain).foregroundStyle(StageInk.accent)
          StageButton(label:reviewing ? "Show all" : "Review",icon:reviewing ? "list.bullet" : "checklist",
                      iconOnly:false,selected:reviewing) { reviewing.toggle() }
        }
        Spacer(minLength:0)
        Button("Cancel",action:cancel).buttonStyle(.plain).padding(.horizontal,6)
        StageButton(label:"Redact…",icon:"scissors",destructive:true) { confirming = true }
          .disabled(review.selected.isEmpty)
      }.padding(.horizontal,24).padding(.vertical,14)
    }
    .alert("Redact \(count) on this Mac?",isPresented:$confirming) {
      Button("Redact",role:.destructive) {
        do { try commit(review.phrases); cancel() }
        catch { stale = true }
      }
      Button("Cancel",role:.cancel) {}
    } message: {
      Text("Selected text will be permanently removed from this Mac’s transcript. Shared copies, exports and original media stay unchanged.")
    }
    .alert("Couldn’t apply this selection",isPresented:$stale) {
      Button("Return to transcript",action:cancel)
    } message: { Text("Check the latest text and select the phrases again.") }
  }
}

private struct RangePhrase: View {
  let row:Message
  let checked:Bool
  let extend:Bool
  let toggle:(Bool)->Void
  @ViewState private var hover = false
  var body:some View {
    HStack(spacing:4) {
      Button { toggle(NSEvent.modifierFlags.contains(.shift)) } label: {
        HStack(alignment:.firstTextBaseline,spacing:12) {
          Image(systemName:checked ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(checked ? StageInk.accent : Color.secondary.opacity(hover ? 1 : 0.45))
          Text(clock(row.entry.ms)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          Text(verbatim:row.entry.text).font(.system(size:17,design:.serif)).lineSpacing(3)
            .multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
            .frame(maxWidth:.infinity,alignment:.leading)
        }.padding(.vertical,12).padding(.leading,12).contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityAddTraits(checked ? .isSelected : [])
      if extend {
        Button { toggle(true) } label: {
          Image(systemName:"arrow.up.and.down").frame(width:30,height:32).contentShape(Rectangle())
        }.buttonStyle(TranscriptRowStyle()).opacity(hover ? 1 : 0.3)
          .help("Select through here").accessibilityLabel("Select through here")
      } else { Color.clear.frame(width:30,height:1) }
    }.padding(.trailing,6)
      .background(checked ? StageInk.accent.opacity(hover ? 0.18 : 0.105) : .primary.opacity(hover ? 0.05 : 0),
                  in:RoundedRectangle(cornerRadius:9))
      .onHover { hover = $0 }
  }
}

// One slot per phrase. The strip is a map of transcript order, so a long
// silence doesn't make short, adjacent phrases impossible to reach.
private struct PhraseMap: View {
  let rows:[Message]
  let selected:Set<Int>
  let jump:(Int)->Void
  let mark:(ClosedRange<Int>)->Void
  @ViewState private var hovered:Int?
  @ViewState private var drag:ClosedRange<Int>?

  var body:some View {
    GeometryReader { geo in
      let width = max(1,geo.size.width)
      let step = width / CGFloat(rows.count)
      let index:(CGFloat)->Int = { min(rows.count-1,max(0,Int($0 / step))) }
      Canvas { context,size in
        for i in rows.indices {
          let height = min(22,6 + CGFloat(rows[i].entry.text.utf8.count)/7)
          let rect = CGRect(x:CGFloat(i)*step,y:(size.height-height)/2,width:max(1,step*0.70),height:height)
          let color = drag?.contains(i) == true || selected.contains(i) ? StageInk.accent : Color.secondary.opacity(0.38)
          context.fill(Path(roundedRect:rect,cornerRadius:min(2,step/3)),with:.color(color))
        }
        if let hovered {
          context.fill(Path(CGRect(x:(CGFloat(hovered)+0.35)*step,y:0,width:2,height:size.height)),with:.color(.primary))
        }
      }.contentShape(Rectangle())
        .onContinuousHover { phase in
          if case .active(let point) = phase { hovered = index(point.x) }
          else { hovered = nil }
        }
        .gesture(DragGesture(minimumDistance:0).onChanged { value in
          let a = index(value.startLocation.x), b = index(value.location.x)
          hovered = b
          drag = min(a,b)...max(a,b)
        }.onEnded { value in
          let a = index(value.startLocation.x), b = index(value.location.x)
          if abs(value.translation.width) > 4 && a != b { mark(min(a,b)...max(a,b)) }
          drag = nil
          jump(b)
        })
        .overlay(alignment:.topLeading) {
          if let hovered, rows.indices.contains(hovered) {
            let phrase = rows[hovered]
            HStack(spacing:10) {
              Text(clock(phrase.entry.ms)).monospacedDigit().foregroundStyle(StageInk.accent)
              Text(verbatim:phrase.entry.text).lineLimit(1)
            }.font(.callout).padding(9).background(.regularMaterial,in:RoundedRectangle(cornerRadius:9))
              .allowsHitTesting(false).offset(y:32)
          }
        }
        .accessibilityLabel("Phrase map. Click to jump, drag to select.")
    }.frame(height:26).padding(.horizontal,30).padding(.bottom,9).zIndex(2)
  }
}
