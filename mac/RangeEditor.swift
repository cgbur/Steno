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

  private var prior: [(Set<Int>,Int?)] = []
  var canUndo:Bool { !prior.isEmpty }
  private mutating func remember() {
    if prior.count >= 24 { prior.removeFirst() }
    prior.append((selected,anchor))
  }

  mutating func undo() {
    guard let state = prior.popLast() else { return }
    selected = state.0
    anchor = state.1
  }

  mutating func clear() { remember(); selected.removeAll(); anchor = nil }

  mutating func stroke(from start:Int,to end:Int,extending:Bool = false) {
    guard rows.indices.contains(start), rows.indices.contains(end) else { return }
    if start == end { toggle(start,extending:extending); return }
    remember()
    let range = min(start,end)...max(start,end)
    if selected.contains(start) { selected.subtract(range); anchor = nil }
    else { selected.formUnion(range); anchor = end }
  }

  mutating func toggle(_ index:Int, extending:Bool = false) {
    remember()
    if extending, let anchor {
      selected.formUnion(min(anchor,index)...max(anchor,index))
    } else if !selected.insert(index).inserted {
      selected.remove(index)
      anchor = nil
      return
    }
    anchor = index
  }

  mutating func selectTail(_ start:Int,replace:Bool = false) {
    remember()
    if replace { selected.removeAll() }
    selected.formUnion(start..<rows.count)
    anchor = start
  }

  func tail(minutes:Int) -> Int? {
    let span = UInt64(minutes)*60_000
    let threshold = duration > span ? duration - span : 0
    return rows.firstIndex { $0.entry.ms >= threshold }
  }

  func matching(_ query:String, whole:Bool = false) -> [Int] {
    if query.isEmpty { return Array(rows.indices) }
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
    remember()
    selected.formUnion(matches)
    anchor = nil
  }

  var phrases:[Message] { selected.sorted().map { rows[$0] } }
}

struct RangeEditor: View {
  @ViewState var review: RangeReview
  @Binding var zoom:Int
  let cancel: ()->Void
  let commit: ([Message]) throws -> Void
  @ViewState private var query = ""
  @ViewState private var reviewing = false
  @ViewState private var whole = false
  @ViewState private var confirming = false
  @ViewState private var stale = false
  @ViewState private var visible = Set<Int>()
  private var count: String {
    let n = review.selected.count
    return "\(n) " + (n == 1 ? "phrase" : "phrases")
  }

  var body:some View {
    let filtered = !query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    let indices = reviewing ? review.selected.sorted() : review.matching(filtered ? query : "",whole:whole)
    let hidden = filtered && !reviewing && !review.selected.isSubset(of:indices)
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
              Text("Click to toggle · Shift-click for a range")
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
                    review.selectTail(start,replace:true)
                    reader.scrollTo(start,anchor:.top)
                  }
                }.disabled(start == nil)
              }
            }.fixedSize()
          }
        }.font(.callout).frame(height:40).padding(.horizontal,30)
        Divider()
        HStack(spacing:0) {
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
            }.scrollTargetLayout().padding(.vertical,12).padding(.horizontal,14).frame(maxWidth:830).frame(maxWidth:.infinity)
          }
          .onScrollTargetVisibilityChange(idType:Int.self,threshold:0.2) { ids in if !filtered && !reviewing { visible = Set(ids) } }
          .onAppear { if let i = review.anchor { reader.scrollTo(i,anchor:.top) } }
          .onChange(of:whole) { _,_ in if let i = indices.first { reader.scrollTo(i,anchor:.top) } }
          .onChange(of:query) { _,_ in if let i = indices.first { reader.scrollTo(i,anchor:.top) } }
          .onChange(of:reviewing) { _,value in
            if let i = value ? indices.first : indices.first(where:review.selected.contains) { reader.scrollTo(i,anchor:.top) }
          }
          if !reviewing && !filtered && review.rows.count > 1 {
            Divider()
            PhraseMap(rows:review.rows,selected:review.selected,visible:visible,zoom:$zoom) { start,end,extend in
              review.stroke(from:start,to:end,extending:extend)
              reader.scrollTo(end,anchor:.center)
            }
          }
        }
      }
      Divider()
      HStack(spacing:8) {
        if review.canUndo {
          Button {
            review.undo()
            if review.selected.isEmpty { reviewing = false }
          } label: { Image(systemName:"arrow.uturn.backward").frame(width:28,height:30) }
            .buttonStyle(TranscriptRowStyle())
            .help("Undo selection").accessibilityLabel("Undo selection")
        }
        if review.selected.isEmpty {
          Text("Only on this Mac").foregroundStyle(.secondary).lineLimit(1)
        } else {
          Text(count).monospacedDigit().fixedSize()
          Button("Clear") { review.clear(); reviewing = false }.buttonStyle(.plain).foregroundStyle(StageInk.accent)
            .keyboardShortcut("a",modifiers:[.command,.shift]).help("Deselect all (⇧⌘A)")
          if !hidden {
            StageButton(label:reviewing ? "Show all" : "Review",icon:reviewing ? "list.bullet" : "checklist",
                        selected:reviewing) { reviewing.toggle() }
          }
        }
        Spacer(minLength:0)
        Button("Cancel",action:cancel).buttonStyle(.plain).padding(.horizontal,6)
        StageButton(label:hidden ? "Review all" : "Redact…",icon:hidden ? "checklist" : "scissors",destructive:!hidden) {
          if hidden { reviewing = true }
          else { confirming = true }
        }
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

// A fixed hit area for every phrase, even if there are thousands. Keep the
// rail scrollable independently, and align it when the text viewport changes.
private struct PhraseMap: View {
  let rows:[Message]
  let selected:Set<Int>
  let visible:Set<Int>
  @Binding var zoom:Int
  let mark:(Int,Int,Bool)->Void
  @ViewState private var hovered:Int?
  @ViewState private var drag:ClosedRange<Int>?
  @ViewState private var subtract = false
  @ViewState private var railCenter = 0
  private var pitch:CGFloat { [8,14,22,32][zoom] }
  private var center:Int { ((visible.min() ?? 0) + (visible.max() ?? 0))/2 }

  private func index(_ y:CGFloat)->Int {
    max(0,min(rows.count-1,Int(y/pitch)))
  }

  private func bar(_ i:Int)->some View {
    let active = drag?.contains(i) == true ? !subtract : selected.contains(i)
    let color:Color = active ? StageInk.accent : .secondary
    let fraction = min(1,0.22 + sqrt(Double(rows[i].entry.text.utf8.count)/240))
    return HStack(spacing:5) {
      Capsule().fill(visible.contains(i) ? StageInk.accent.opacity(0.7) : Color.clear).frame(width:2)
      Capsule().fill(color.opacity(active || hovered == i ? 1 : visible.contains(i) ? 0.62 : 0.28))
        .frame(width:CGFloat(fraction)*55,height:min(7,pitch*0.44))
      Spacer(minLength:0)
    }.frame(width:68,height:pitch).contentShape(Rectangle())
      .accessibilityElement(children:.ignore)
      .accessibilityLabel(clock(rows[i].entry.ms) + " " + rows[i].entry.text)
      .accessibilityAddTraits(active ? [.isButton,.isSelected] : .isButton)
      .accessibilityAction { mark(i,i,false) }
  }

  var body:some View {
    ScrollViewReader { proxy in
      VStack(spacing:4) {
        HStack(spacing:2) {
          Button { zoom -= 1 } label: { Image(systemName:"minus").frame(width:30,height:27) }
            .disabled(zoom == 0).help("Zoom out (⌘−)").accessibilityLabel("Zoom out")
          Button { zoom += 1 } label: { Image(systemName:"plus").frame(width:30,height:27) }
            .disabled(zoom == 3).help("Zoom in (⌘+)").accessibilityLabel("Zoom in")
        }.buttonStyle(TranscriptRowStyle())
        Text(clock(rows[hovered ?? railCenter].entry.ms))
          .font(.caption.monospacedDigit()).foregroundStyle(.secondary).padding(.bottom,5)
        ScrollView {
          LazyVStack(spacing:0) {
            ForEach(rows.indices,id:\.self) { i in bar(i).id("rail-\(i)") }
          }.contentShape(Rectangle())
            .onContinuousHover { phase in
              if case .active(let point) = phase { hovered = index(point.y) }
              else { hovered = nil }
            }
            .gesture(DragGesture(minimumDistance:0).onChanged { value in
              let a = index(value.startLocation.y), b = index(value.location.y)
              hovered = b
              subtract = selected.contains(a)
              drag = min(a,b)...max(a,b)
            }.onEnded { value in
              let a = index(value.startLocation.y), b = index(value.location.y)
              drag = nil
              let end = abs(value.translation.height) < 3 ? a : b
              mark(a,end,NSEvent.modifierFlags.contains(.shift))
            })
        }.scrollBounceBehavior(.basedOnSize)
          .onScrollGeometryChange(for:Int.self) { index($0.visibleRect.midY) } action:{ _,i in railCenter = i }
          .onChange(of:center,initial:true) { _,i in
            if drag == nil && hovered == nil { proxy.scrollTo("rail-\(i)",anchor:.center) }
          }
          .onChange(of:zoom) { _,_ in
            let focus = hovered ?? railCenter
            hovered = nil
            DispatchQueue.main.async { proxy.scrollTo("rail-\(focus)",anchor:.center) }
          }
      }.padding(.top,8).padding(.bottom,12).frame(width:92)
        .overlay(alignment:.topLeading) {
          if let hovered {
            Text(verbatim:rows[hovered].entry.text).font(.callout).lineLimit(4)
              .padding(12).frame(width:232,alignment:.leading)
              .background(.regularMaterial,in:RoundedRectangle(cornerRadius:12))
              .shadow(color:.black.opacity(0.09),radius:8,y:3)
              .offset(x:-240,y:10).allowsHitTesting(false)
          }
        }
    }
  }
}
