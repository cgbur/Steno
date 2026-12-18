import SwiftUI

// Indices belong to one immutable review snapshot. Tied timestamps on two
// inputs must never cause a cut to extend to the other input by accident.
struct RangeReview {
  let rows: [Message]
  private(set) var selected = Set<Int>()
  private(set) var anchor: Int?

  init(rows:[Message],from:UInt64? = nil) {
    self.rows = rows
    if let from, let start = rows.firstIndex(where:{ $0.id == from }) {
      selected = Set(start..<rows.count)
      anchor = start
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

  // Always derive a preview from the selection at mouse-down, even on
  // reversal. Only the final mouse-up creates an undo entry.
  func preview(from start:Int,to end:Int,extending:Bool = false,within matches:[Int]? = nil) -> Set<Int> {
    guard rows.indices.contains(start), rows.indices.contains(end) else { return selected }
    let origin = extending ? anchor ?? start : start
    let span = min(origin,end)...max(origin,end)
    let subtract = !(extending && anchor != nil) && selected.contains(start)
    if let matches {
      let shown = matches.filter(span.contains)
      return subtract ? selected.subtracting(shown) : selected.union(shown)
    }
    return subtract ? selected.subtracting(span) : selected.union(span)
  }

  mutating func stroke(from start:Int,to end:Int,extending:Bool = false,within matches:[Int]? = nil) {
    guard rows.indices.contains(start), rows.indices.contains(end) else { return }
    remember()
    selected = preview(from:start,to:end,extending:extending,within:matches)
    anchor = selected.contains(end) ? end : nil
  }

  mutating func toggle(_ index:Int, extending:Bool = false) {
    stroke(from:index,to:index,extending:extending)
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

private struct PhraseBounds: PreferenceKey {
  static let defaultValue:[Int:CGRect] = [:]
  static func reduce(value:inout [Int:CGRect],nextValue:()->[Int:CGRect]) {
    value.merge(nextValue(),uniquingKeysWith:{ _,new in new })
  }
}

private struct PhraseStroke: Equatable {
  let first:Int
  var last:Int
  let extend:Bool
}

// Both columns use the rendered row bounds, including wrapped phrases.
// The gesture belongs to the whole list so recycling a row cannot end a drag.
private struct PhraseColumn<Content:View>:View {
  let update:(PhraseStroke?)->Void
  let commit:(PhraseStroke)->Void
  @ViewBuilder let content:()->Content
  @ViewState private var frames:[Int:CGRect] = [:]
  @ViewState private var stroke:PhraseStroke?
  @ViewState private var pointer:CGFloat = 0
  @ViewState private var viewport = CGRect.zero
  @ViewState private var position = ScrollPosition()
  @GestureState private var tracking = false

  private func hit(_ y:CGFloat)->Int? {
    frames.min { lhs,rhs in
      func distance(_ r:CGRect)->CGFloat { max(0,r.minY-y,y-r.maxY) }
      return distance(lhs.value) < distance(rhs.value)
    }?.key
  }

  private func move(_ y:CGFloat) {
    guard var next = stroke, let index = hit(y), index != next.last else { return }
    next.last = index
    stroke = next
    update(next)
  }

  private var edge:Int {
    guard stroke != nil, viewport.height > 60 else { return 0 }
    return pointer < 18 ? -1 : pointer > viewport.height-18 ? 1 : 0
  }

  var body:some View {
    ScrollView {
      content().contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance:0,coordinateSpace:.named("phrase-column"))
          .updating($tracking) { _,active,_ in active = true }
          .onChanged { value in
            pointer = value.location.y
            if stroke == nil, let first = hit(value.startLocation.y) {
              let next = PhraseStroke(first:first,last:first,extend:NSEvent.modifierFlags.contains(.shift))
              stroke = next
              update(next)
            }
            if abs(value.translation.height) >= 3 { move(pointer) }
          }.onEnded { value in
            if abs(value.translation.height) >= 3 { move(value.location.y) }
            if let stroke { commit(stroke) }
            stroke = nil
            update(nil)
          })
    }
    .coordinateSpace(name:"phrase-column")
    .scrollPosition($position)
    .onScrollGeometryChange(for:CGRect.self) { $0.visibleRect } action:{ _,rect in viewport = rect }
    .onPreferenceChange(PhraseBounds.self) { bounds in
      frames = bounds
      if stroke != nil { move(pointer) }
    }
    .onChange(of:tracking) { _,active in
      if !active && stroke != nil { stroke = nil; update(nil) }
    }
    .task(id:edge) {
      let direction = edge
      guard direction != 0 else { return }
      do {
        try await Task.sleep(for:.milliseconds(320))
        while !Task.isCancelled && stroke != nil && direction == edge {
          position.scrollTo(y:max(0,viewport.minY + CGFloat(direction)*16))
          try await Task.sleep(for:.milliseconds(65))
        }
      } catch {}
    }
  }
}

private struct MeasurePhrase: ViewModifier {
  let index:Int
  func body(content:Content)->some View {
    content.background {
      GeometryReader { proxy in
        Color.clear.preference(key:PhraseBounds.self,value:[index:proxy.frame(in:.named("phrase-column"))])
      }
    }
  }
}

struct RangeEditor: View {
  @ViewState var review: RangeReview
  @Binding var zoom:Int
  let cancel: ()->Void
  let commit: ([Message]) throws -> Void
  @ViewState private var query = ""
  @ViewState private var whole = false
  @ViewState private var confirming = false
  @ViewState private var stale = false
  @ViewState private var visible = Set<Int>()
  @ViewState private var pending:Set<Int>?
  private var selection:Set<Int> { pending ?? review.selected }
  private var count: String {
    let n = selection.count
    return "\(n) " + (n == 1 ? "phrase" : "phrases")
  }

  var body:some View {
    let filtered = !query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    let indices = review.matching(filtered ? query : "",whole:whole)
    let hidden = filtered ? selection.subtracting(indices).count : 0
    VStack(spacing:0) {
      HStack {
        StageButton(label:"Back to transcript",icon:"chevron.left",iconOnly:true,perform:cancel)
        Text("Redact").font(.system(size:23,weight:.medium,design:.serif)).fixedSize()
        Spacer()
        HStack(spacing:6) {
          Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
          TextField("Find phrases",text:$query).textFieldStyle(.plain)
          if !query.isEmpty {
            Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }
              .buttonStyle(.plain).help("Clear search")
          }
        }.padding(8).frame(maxWidth:200).background(.primary.opacity(0.05),in:RoundedRectangle(cornerRadius:8))
      }.padding(.horizontal,22).padding(.top,20).padding(.bottom,12)
      ScrollViewReader { reader in
        if filtered {
          HStack {
            Toggle("Whole phrase",isOn:$whole).toggleStyle(.checkbox).tint(StageInk.accent)
            Spacer()
            if hidden > 0 {
              Button("Show \(hidden) hidden") { query = "" }
                .help("Show all selected phrases before redacting")
            } else {
              Text("\(indices.count) matches").foregroundStyle(.secondary)
            }
            Button("Select matches") { review.addMatches(indices) }.disabled(indices.isEmpty)
          }.font(.callout).padding(.horizontal,24).padding(.bottom,12)
        }
        Divider()
        HStack(spacing:0) {
          PhraseColumn(update:{ stroke in
            pending = stroke.map { review.preview(from:$0.first,to:$0.last,extending:!filtered && $0.extend,
                                                   within:filtered ? indices : nil) }
          },commit:{ stroke in
            review.stroke(from:stroke.first,to:stroke.last,extending:!filtered && stroke.extend,
                          within:filtered ? indices : nil)
          }) {
            LazyVStack(spacing:3) {
              if indices.isEmpty { Text("No matching phrases").foregroundStyle(.secondary).padding() }
              ForEach(indices,id:\.self) { i in
                RangePhrase(row:review.rows[i],checked:selection.contains(i)) { extend in
                  review.toggle(i,extending:!filtered && extend)
                }.modifier(MeasurePhrase(index:i)).id(i)
              }
            }.scrollTargetLayout().padding(.vertical,12).padding(.horizontal,14).frame(maxWidth:830).frame(maxWidth:.infinity)
          }
          .onScrollTargetVisibilityChange(idType:Int.self,threshold:0.2) { ids in if !filtered { visible = Set(ids) } }
          .onAppear { if let i = review.anchor { reader.scrollTo(i,anchor:.top) } }
          .onChange(of:whole) { _,_ in if let i = indices.first { reader.scrollTo(i,anchor:.top) } }
          .onChange(of:query) { _,_ in
            if let i = filtered ? indices.first : (review.selected.min() ?? indices.first) {
              reader.scrollTo(i,anchor:.top)
            }
          }
          if !filtered && review.rows.count > 1 {
            Divider()
            PhraseMap(rows:review.rows,selected:selection,visible:visible,zoom:$zoom,update:{ stroke in
              pending = stroke.map { review.preview(from:$0.first,to:$0.last,extending:$0.extend) }
              if let stroke { reader.scrollTo(stroke.last,anchor:.center) }
            }) { stroke in
              review.stroke(from:stroke.first,to:stroke.last,extending:stroke.extend)
              reader.scrollTo(stroke.last,anchor:.center)
            }
          }
        }
      }
      Divider()
      HStack(spacing:8) {
        if review.canUndo {
          Button {
            review.undo()
          } label: { Image(systemName:"arrow.uturn.backward").frame(width:28,height:30) }
            .buttonStyle(TranscriptRowStyle())
            .help("Undo selection").accessibilityLabel("Undo selection")
        }
        if selection.isEmpty {
          Text("Only on this Mac").foregroundStyle(.secondary).lineLimit(1)
        } else {
          Text(count).monospacedDigit().fixedSize()
          DeselectAllButton { review.clear() }
        }
        Spacer(minLength:0)
        Button("Cancel",action:cancel).buttonStyle(.plain).padding(.horizontal,6)
        StageButton(label:"Redact…",icon:"scissors",destructive:true) { confirming = true }
          .disabled(review.selected.isEmpty || hidden > 0)
      }.padding(.horizontal,24).padding(.vertical,14).disabled(pending != nil)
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
  let toggle:(Bool)->Void
  @ViewState private var hover = false
  var body:some View {
    HStack(alignment:.firstTextBaseline,spacing:12) {
      Image(systemName:checked ? "checkmark.circle.fill" : "circle")
        .foregroundStyle(checked ? StageInk.accent : Color.secondary.opacity(hover ? 1 : 0.45))
      Text(clock(row.entry.ms)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      Text(verbatim:row.entry.text).font(.system(size:17,design:.serif)).lineSpacing(3)
        .multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
    }.padding(12).contentShape(Rectangle())
      .background(checked ? StageInk.accent.opacity(hover ? 0.18 : 0.105) : .primary.opacity(hover ? 0.05 : 0),
                  in:RoundedRectangle(cornerRadius:9))
      .onHover { hover = $0 }
      .focusable()
      .onKeyPress(.space) { toggle(NSEvent.modifierFlags.contains(.shift)); return .handled }
      .accessibilityElement(children:.combine)
      .accessibilityAddTraits(checked ? [.isButton,.isSelected] : .isButton)
      .accessibilityAction { toggle(false) }
      .accessibilityAction(named:"Select through here") { toggle(true) }
  }
}

// A fixed hit area for every phrase, even if there are thousands. Keep the
// rail scrollable independently, and align it when the text viewport changes.
private struct PhraseMap: View {
  let rows:[Message]
  let selected:Set<Int>
  let visible:Set<Int>
  @Binding var zoom:Int
  let update:(PhraseStroke?)->Void
  let mark:(PhraseStroke)->Void
  @ViewState private var hovered:Int?
  @ViewState private var dragging = false
  @ViewState private var railCenter = 0
  @ViewState private var marks:[UInt64:[PassageHighlight]] = [:]
  @Environment(\.colorScheme) private var scheme
  private var pitch:CGFloat { [8,14,22,32][zoom] }
  private var center:Int { ((visible.min() ?? 0) + (visible.max() ?? 0))/2 }

  private func index(_ y:CGFloat)->Int {
    max(0,min(rows.count-1,Int(y/pitch)))
  }

  private func bar(_ i:Int)->some View {
    let active = selected.contains(i)
    let color:Color = active ? StageInk.accent : .secondary
    let fraction = min(1,0.22 + sqrt(Double(rows[i].entry.text.utf8.count)/240))
    return HStack(spacing:5) {
      Capsule().fill(visible.contains(i) ? StageInk.accent.opacity(0.7) : Color.clear).frame(width:2)
      Capsule().fill(color.opacity(active || hovered == i ? 1 : visible.contains(i) ? 0.62 : 0.28))
        .frame(width:CGFloat(fraction)*55,height:min(7,pitch*0.44))
        .overlay {
          if !active, let accents = marks[rows[i].id], !accents.isEmpty {
            Canvas { context,size in
              PassageHighlight.draw(accents,length:rows[i].entry.text.utf16.count,
                in:CGRect(origin:.zero,size:size),dark:scheme == .dark,opacity:0.8,context:&context)
            }
          }
        }
      Spacer(minLength:0)
    }.frame(width:68,height:pitch).contentShape(Rectangle())
      .accessibilityElement(children:.ignore)
      .accessibilityLabel(clock(rows[i].entry.ms) + " " + rows[i].entry.text)
      .accessibilityAddTraits(active ? [.isButton,.isSelected] : .isButton)
      .accessibilityAction { mark(PhraseStroke(first:i,last:i,extend:false)) }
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
        PhraseColumn(update:{ stroke in
          dragging = stroke != nil
          if let stroke { hovered = stroke.last }
          update(stroke)
        },commit:mark) {
          LazyVStack(spacing:0) {
            ForEach(rows.indices,id:\.self) { i in bar(i).modifier(MeasurePhrase(index:i)).id("rail-\(i)") }
          }.contentShape(Rectangle())
            .onContinuousHover { phase in
              if case .active(let point) = phase { hovered = index(point.y) }
              else { hovered = nil }
            }
        }.scrollBounceBehavior(.basedOnSize)
          .onScrollGeometryChange(for:Int.self) { index($0.visibleRect.midY) } action:{ _,i in railCenter = i }
          .onChange(of:center,initial:true) { _,i in
            if !dragging && hovered == nil { proxy.scrollTo("rail-\(i)",anchor:.center) }
          }
          .onChange(of:zoom) { _,_ in
            let focus = hovered ?? railCenter
            hovered = nil
            DispatchQueue.main.async { proxy.scrollTo("rail-\(focus)",anchor:.center) }
          }
      }.padding(.top,8).padding(.bottom,12).frame(width:92)
        .task {
          // A review stays on one immutable snapshot. Reuse the overview
          // highlights across scroll and drag events.
          let rows = rows
          let scan = Task.detached(priority:.utility) {
            var result:[UInt64:[PassageHighlight]] = [:]
            for group in Moment.group(rows) {
              if Task.isCancelled { break }
              let parts = group.speech
              let highlights = PassageHighlight.spans(in:parts.map { $0.entry.text })
              for (part,spans) in zip(parts,highlights) where !spans.isEmpty { result[part.id] = spans }
            }
            return result
          }
          marks = await withTaskCancellationHandler { await scan.value } onCancel:{ scan.cancel() }
        }
        .overlay(alignment:.topLeading) {
          if let hovered, !dragging {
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
