import SwiftUI

private struct ReadingSizeKey: EnvironmentKey {
  static let defaultValue: CGFloat = 15.5
}

private struct LiveNames: EnvironmentKey { static let defaultValue: [String] = [] }

extension EnvironmentValues {
  var liveNames: [String] {
    get { self[LiveNames.self] }
    set { self[LiveNames.self] = newValue }
  }
  var readingSize: CGFloat {
    get { self[ReadingSizeKey.self] }
    set { self[ReadingSizeKey.self] = newValue }
  }
}

// A display group never changes entry IDs, audio offsets or redaction scope.
// Display hint only. A repeated phrase on a different input may be acoustic
// bleed, or two people may have said it. Neither recording is authoritative.
enum PossibleEcho {
  private static func words(_ message: Message) -> [Substring] {
    guard message.entry.speech, !message.entry.pending, message.fixture == nil,
          message.entry.text.utf8.count <= 2048 else { return [] }
    let tokens = message.entry.text.lowercased().split { !$0.isLetter && !$0.isNumber }
    return (9...96).contains(tokens.count) ? tokens : []
  }

  static func matches(_ item: Message, after earlier: ArraySlice<Message>) -> Bool {
    // Use a bounded lookback even if many entries have identical timestamps.
    var sample: [Substring]?
    for other in earlier.suffix(12).reversed() {
      guard (item.sourceID ?? item.author) != (other.sourceID ?? other.author), abs(item.date.timeIntervalSince(other.date)) <= 2.5 else { continue }
      if sample == nil { sample = words(item) }
      guard let a = sample, !a.isEmpty else { return false }
      let b = words(other)
      // At least nine consecutive words covering 80% of the longer phrase.
      let run = max(9, (max(a.count,b.count)*4 + 4)/5)
      guard min(a.count,b.count) >= run else { continue }
      for start in 0...(a.count-run) {
        if b.firstRange(of:a[start..<(start+run)]) != nil { return true }
      }
    }
    return false
  }

  static func flags(_ rows: [Message]) -> Set<UInt64> {
    var result = Set<UInt64>()
    for index in rows.indices where matches(rows[index],after:rows[..<index]) {
      result.insert(rows[index].id)
    }
    return result
  }

  static func check() {
    let quote = "We can take the trail by the river before breakfast."
    func line(_ id:UInt64, _ author:String, _ text:String, _ pending:Bool = false) -> Message {
      Message(entry:Entry(id:id,ms:id,unixMS:id,pending:pending,text:text,speech:true),author:author)
    }
    let first = line(1,"A",quote)
    let rows = [first, line(10,"B","Yeah."),line(20,"A","Yeah!"),line(30,"B",quote,true),
                line(42,"B",quote.uppercased()+" Okay."),line(4000,"B",quote)]
    precondition(flags(rows) == [42] && flags([first,line(100,"A",quote)]).isEmpty)
    var second = line(100,"A",quote)
    second.sourceID = "other-input"
    precondition(flags([first,second]) == [100])
    precondition(flags([first.erased,rows[4]]).isEmpty)
    precondition(flags([first,line(100,"B","We can take the train by the river before breakfast.")]).isEmpty)
    precondition(TranscriptCopy.text(rows).contains("Okay."))
  }
}

// A display group never changes entry IDs, audio offsets or redaction scope.
struct Moment: Identifiable {
  var speech: [Message] = []
  var notes: [Message] = []
  var notice: Message?
  var showName = true
  var first: Message { notice ?? speech.first ?? notes[0] }
  var id: UInt64 { first.id }

  func contains(_ target: UInt64?) -> Bool {
    guard let target else { return false }
    return notice?.id == target || speech.contains { $0.id == target } || notes.contains { $0.id == target }
  }

  static func anchor(for id: UInt64, in blocks: [Moment]) -> UInt64 {
    blocks.first { $0.speech.contains(where: { $0.id == id }) }?.speech.first?.id ?? id
  }

  static func group(_ messages: [Message]) -> [Moment] {
    var groups: [Moment] = []
    var previous: Message?
    for message in messages {
      if message.fixture == .join || message.fixture == .removed {
        groups.append(Moment(notice: message))
        previous = nil
        continue
      }
      if !message.entry.speech {
        if let last = groups.last, last.notice == nil && last.notes.count < 3
          && message.date.timeIntervalSince(last.first.date) < 40 {
          groups[groups.count - 1].notes.append(message)
        } else { groups.append(Moment(notes: [message])) }
        continue
      }
      let gap = previous.map { message.date.timeIntervalSince($0.date) } ?? 0
      let startsTurn = previous?.author != message.author || gap >= 20
      var join = false
      var mixed = false
      if let last = groups.last, last.notice == nil {
        mixed = last.speech.contains { $0.author != last.first.author }
        let length = last.speech.reduce(0) { $0 + $1.entry.text.count }
        let available = last.speech.count < 8 && length < 360 && length + message.entry.text.count <= 480
        // Timestamps describe onsets. An uninterrupted phrase can itself take 15s.
        // Keep a short exchange together, with an explicit inline speaker change.
        // Keep notices, notes and unfinished speech out of multi-speaker exchanges.
        let replyWindow: TimeInterval = (previous?.entry.text.count ?? 0) >= 90 ? 12 : 6
        let quickReply = gap <= replyWindow && !message.entry.pending && last.notes.isEmpty
          && last.speech.last?.entry.pending == false && message.entry.text.count <= 30
          && message.entry.text.split(whereSeparator: { $0.isWhitespace }).count <= 5
        let continuing = !startsTurn && !mixed && gap < 18
        join = last.speech.isEmpty || (available && (continuing || quickReply))
      }
      if join {
        let index = groups.count - 1
        if groups[index].speech.isEmpty { groups[index].showName = startsTurn }
        groups[index].speech.append(message)
      } else {
        groups.append(Moment(speech: [message], showName: startsTurn || mixed))
      }
      previous = message
    }
    return groups
  }

  static func fixtures() -> [Message] {
    let lines = [
      "The first stretch follows the river past the old mill.",
      "We’ll meet just before sunrise so we can catch the early light.",
      "There’s a footbridge on the left after the bend.",
      "If we reach the boat launch we’ve gone too far.",
      "I marked the trailhead on the paper map.",
      "We should leave an hour for the climb to the ridge.",
      "The last mile is steep, but the view opens up near the top."
    ]
    return (0..<65).map { i in
      let ms = UInt64(i * 4500 + (i >= 30 ? 24000 : 0))
      return Message(entry: Entry(id: UInt64(i + 1), ms: ms,
        unixMS: UInt64(Library.today.timeIntervalSince1970 * 1000) + ms, pending: false,
        text: i == 7 ? "Bring the printed trail map." : lines[i % lines.count], speech: i != 7),
        author: i == 39 ? "Maya" : "You")
    }
  }

  static func check() {
    PossibleEcho.check()
    TranscriptCopy.check()
    let rows = fixtures()
    let groups = group(rows)
    precondition(rows[0].corrected("Change")?.entry.ms == rows[0].entry.ms)
    precondition(rows[0].erased.corrected("Change") == nil && rows[39].corrected("Change") == nil)
    precondition(groups.count < 22 && groups.flatMap(\.speech).count == 64)
    precondition(groups.filter(\.showName).count == 4)
    precondition(groups.first { $0.contains(8) }!.speech.count > 0)
    precondition(groups.flatMap(\.notes).map(\.id) == [8])
    let erased = rows.map { $0.id == 8 ? $0.erased : $0 }
    precondition(group(erased).flatMap(\.notes).isEmpty)
  }
}

// Only explicit Copy Transcript actions use these preferences. A native
// selection copies exactly the text the reader highlighted.
enum TranscriptCopy {
  static let timestampsKey = "copyTranscript.includeTimestamps"

  static func text(_ messages: [Message], timestamps: Bool = false) -> String {
    func earlier(_ lhs: Message, _ rhs: Message) -> Bool {
      (lhs.entry.unixMS, lhs.id) < (rhs.entry.unixMS, rhs.id)
    }
    let ordered = messages.filter { !$0.entry.pending }.sorted(by:earlier)
    var paragraphs: [String] = []
    for block in Moment.group(ordered) {
      // Preserve reading breaks, including at a redaction. The screen can
      // place notes beside speech, whereas the clipboard needs a single order.
      var previous: Message?
      for row in (block.speech + block.notes).sorted(by:earlier) {
        let words = row.entry.text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !words.isEmpty else { continue }
        if let prior = previous, prior.entry.speech, row.entry.speech,
           prior.author == row.author, prior.sourceID == row.sourceID {
          paragraphs[paragraphs.count-1] += " " + words
        } else {
          var prefix = ""
          if timestamps { prefix += "[\(clock(row.entry.ms))] " }
          paragraphs.append(prefix + words)
        }
        previous = row
      }
    }
    return paragraphs.joined(separator:"\n\n")
  }

  static func copy(_ messages: [Message]) {
    let prefs = UserDefaults.standard
    let value = text(messages,timestamps:prefs.bool(forKey:timestampsKey))
    guard !value.isEmpty else { NSSound.beep(); return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
  }

  static func check() {
    func line(_ seconds:UInt64, _ body:String, _ input:String? = nil,
              speech:Bool = true, pending:Bool = false) -> Message {
      let entry = Entry(id:seconds,ms:seconds*1000,unixMS:seconds*1000,pending:pending,text:body,speech:speech)
      return Message(entry:entry,author:input ?? "You",sourceID:input.map { "local-meeting:" + $0 })
    }
    let one = line(1,"  First.")
    let two = line(4,"Next. ")
    let other = line(6,"Yes.","Meeting audio")
    let sample = [other,two,one]
    precondition(text(sample) == "First. Next.\n\nYes.")
    precondition(text(sample,timestamps:true) == "[00:00:01] First. Next.\n\n[00:00:06] Yes.")
    let note = line(2,"Remember this.",speech:false)
    precondition(text([two,note,one]) == "First.\n\nRemember this.\n\nNext.")
    precondition(text([two,one,line(26,"After a pause.")]) == "First. Next.\n\nAfter a pause.")
    precondition(text([one,note.erased,two]) == "First.\n\nNext.")
    var notice = note
    notice.fixture = .join
    precondition(text([one.erased,notice,line(3,"Unfinished",pending:true)]).isEmpty)
  }
}

struct Passage: Identifiable {
  let messages: [Message]
  let named: Bool
  var first: Message { messages[0] }
  var id: UInt64 { first.id }

  static func rows(_ blocks: [Moment], wide: Bool) -> [Passage] {
    blocks.flatMap { block -> [Passage] in
      if let notice = block.notice { return [Passage(messages: [notice], named: false)] }
      var rows: [Passage] = []
      if !block.speech.isEmpty { rows.append(Passage(messages: block.speech, named: block.showName)) }
      if !wide { rows += block.notes.map { Passage(messages: [$0], named: true) } }
      return rows
    }
  }
}

struct TranscriptCut {
  let lines:[[String:Any]]
  let excerpt:String
}

// Keep timestamps outside the selection. One text storage spans all the loaded
// paragraphs, so standard macOS selection works across line and speaker breaks.
struct TranscriptDocument {
  let text = NSMutableAttributedString()
  var offsets: [UInt64: Int] = [:]
  let margin: Bool
  let echoes: Set<UInt64>
  private var spans:[(phrase:Message,range:NSRange)] = []

  // TextKit uses UTF-16. Persist only ranges that land on grapheme
  // boundaries in the original phrases, in the store's UTF-8 coordinates.
  func cut(_ selection:NSRange) -> TranscriptCut? {
    guard selection.length > 0, selection.location != NSNotFound,
          NSMaxRange(selection) <= text.length else { return nil }
    var lines:[[String:Any]] = []
    for (phrase,range) in spans {
      if range.location >= NSMaxRange(selection) { break }
      let hit = NSIntersectionRange(selection,range)
      guard hit.length > 0 else { continue }
      let original = phrase.entry.text
      guard phrase.canRedact, phrase.entry.speech, phrase.sourceID == "recorded",
            let part = Range(NSRange(location:hit.location-range.location,length:hit.length),in:original)
      else { return nil }
      let start = original[..<part.lowerBound].utf8.count
      lines.append(["id":phrase.id,"ms":phrase.entry.ms,"text":original,
                    "start":start,"end":start + original[part].utf8.count])
    }
    guard !lines.isEmpty else { return nil }
    let excerpt = (text.string as NSString).substring(with:selection).trimmingCharacters(in:.whitespacesAndNewlines)
    guard !excerpt.isEmpty else { return nil }
    return TranscriptCut(lines:lines,excerpt:String(excerpt.prefix(150)) + (excerpt.count > 150 ? "…" : ""))
  }

  init(rows: [Passage], highlight: UInt64?, size: CGFloat, solo: Bool, liveNames: [String] = [], dark:Bool = false, find:ReaderFind? = nil) {
    echoes = solo ? [] : PossibleEcho.flags(rows.flatMap(\.messages))
    let style = NSMutableParagraphStyle()
    style.lineSpacing = size * 0.26
    let labelFont = NSFont.systemFont(ofSize:14,weight:.semibold)
    let gutter: CGFloat = 136
    // Keep the byline in the text system for selection. A hanging indent
    // aligns wrapped lines. Fall back to inline names if any label won't fit.
    margin = !solo && !liveNames.isEmpty && rows.allSatisfy { row in
      !row.first.entry.speech || (row.first.display as NSString).size(withAttributes:[.font:labelFont]).width < gutter - 16
    }
    style.paragraphSpacing = margin ? 23 : 15
    if margin {
      style.tabStops = [NSTextTab(textAlignment:.left,location:gutter)]
      style.headIndent = gutter
    }
    var font = NSFont.systemFont(ofSize: size)
    if !liveNames.isEmpty, let face = font.fontDescriptor.withDesign(.serif) {
      font = NSFont(descriptor:face,size:size) ?? font
    }
    func append(_ string: String, _ color: NSColor, _ face: NSFont, selected: Bool = false) {
      var attributes: [NSAttributedString.Key: Any] = [
        .font: face, .foregroundColor: color, .paragraphStyle: style
      ]
      if selected { attributes[.backgroundColor] = NSColor(StageInk.accent).withAlphaComponent(0.15) }
      text.append(NSAttributedString(string: string, attributes: attributes))
    }
    for row in rows {
      if text.length > 0 { append("\n", .labelColor, font) }
      offsets[row.id] = text.length
      let note = !row.first.entry.speech
      func byline(_ phrase: Message, leading: Bool = false) {
        let label = (solo ? "" : phrase.display) + (note ? (solo ? "Note" : " · Note") : "")
        let index = liveNames.firstIndex(of:phrase.author)
        let tint = index.map { NSColor(StageInk.color($0,dark:dark)) } ?? NSColor.labelColor
        let suffix = leading && margin && !note ? "\t" : "\u{00a0}\u{00a0}"
        let name = leading ? label : label.replacingOccurrences(of:" ",with:"\u{00a0}")
        append(name + suffix, note ? NSColor(StageInk.accent) : tint,
               leading ? labelFont : .systemFont(ofSize:13,weight:.medium))
      }
      if margin && (!row.named || note) { append("\t", .labelColor, font) }
      if row.named && (!solo || note) { byline(row.first,leading:true) }
      var written = false
      var pending = false
      var speaker = row.first.author
      var replies = false
      for message in row.messages {
        if message.entry.pending { pending = true; continue }
        let change = !solo && message.author != speaker
        if change {
          if written { append(margin && !replies ? "\u{2028}" : "\u{2003}", .labelColor, font) }
          byline(message)
          replies = true
        } else if written {
          append(" ", .labelColor, font)
        }
        speaker = message.author
        let muted = message.fixture == .removed || message.fixture == .join
        let reply = replies && margin
        let face = reply ? NSFont(descriptor:font.fontDescriptor,size:size * 0.87) ?? font : font
        let ink = liveNames.isEmpty ? NSColor.labelColor :
          NSColor(srgbRed:dark ? 0.95 : 0.145, green:dark ? 0.932 : 0.139,
                  blue:dark ? 0.89 : 0.124, alpha:reply ? 0.84 : 1)
        let echo = echoes.contains(message.id)
        let base = text.length
        if solo { spans.append((message,NSRange(location:text.length,length:message.entry.text.utf16.count))) }
        append(message.entry.text, muted ? .secondaryLabelColor : echo ? ink.withAlphaComponent(0.68) : ink,
               muted ? .systemFont(ofSize:13) : face, selected: find == nil && message.id == highlight)
        if let find, find.matches.contains(message.id) {
          let focused = message.id == highlight
          let words = message.entry.text
          let ranges = ReaderFind.ranges(find.query,in:words)
          // A fuzzy hit may have no literal substring. Highlight the phrase
          // in that case without changing any selectable text.
          let marks = ranges.isEmpty ? [words.startIndex..<words.endIndex] : ranges
          for mark in marks {
            var range = NSRange(mark,in:words)
            range.location += base
            text.addAttribute(.backgroundColor,value:NSColor(StageInk.accent).withAlphaComponent(focused ? 0.38 : 0.14),range:range)
          }
        }
        written = true
      }
      if pending {
        append((written ? "\u{00a0}" : "") + "…", .secondaryLabelColor, font)
      }
    }
  }
}

final class TranscriptTextView: NSTextView {
  var offsets: [UInt64: Int] = [:]
  var positions: [UInt64: CGFloat] = [:]
  var report: (([UInt64: CGFloat]) -> Void)?
  var selecting: (() -> Void)?
  var cutDocument:TranscriptDocument?
  var requestCut:((TranscriptCut)->Void)?
  private var scissors:NSButton?
  private var selectingWithMouse = false
  private var selectionOrigin = NSNotFound

  func observeSelection() {
    NotificationCenter.default.addObserver(self,selector:#selector(refreshSelection),
        name:NSTextView.didChangeSelectionNotification,object:self)
  }

  @objc func refreshSelection() {
    scissors?.isHidden = true
    let range = selectedRange()
    guard !selectingWithMouse, requestCut != nil, selectedRanges.count == 1, range.length > 0,
          let document = cutDocument, let manager = layoutManager, let container = textContainer,
          document.cut(range) != nil else { return }
    // Keep the action in the margin at the moving end, even when
    // dragging up through a long transcript.
    let backwards = selectionOrigin != NSNotFound && selectionOrigin >= NSMaxRange(range)
    let last = NSRange(location:backwards ? range.location : NSMaxRange(range)-1,length:1)
    let glyph = manager.glyphRange(forCharacterRange:last,actualCharacterRange:nil)
    let rect = manager.boundingRect(forGlyphRange:glyph,in:container)
      .offsetBy(dx:textContainerOrigin.x,dy:textContainerOrigin.y)
    let button:NSButton
    if let scissors { button = scissors } else {
      button = NSButton(image:NSImage(systemSymbolName:"scissors",accessibilityDescription:"Redact selection")!,
                        target:self,action:#selector(redactSelectedText))
      button.toolTip = "Redact selection…"
      button.isBordered = false
      button.contentTintColor = .labelColor
      button.wantsLayer = true
      button.layer?.cornerRadius = 15
      button.layer?.borderWidth = 1
      button.layer?.borderColor = NSColor.separatorColor.cgColor
      addSubview(button)
      scissors = button
    }
    button.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    let x = max(0,bounds.width-30)
    let y = min(rect.midY-15,bounds.height-30)
    button.frame = CGRect(x:x,y:max(0,y),width:30,height:30).integral
    button.isHidden = false
  }

  @objc private func redactSelectedText() {
    guard selectedRanges.count == 1, let cut = cutDocument?.cut(selectedRange()) else { return }
    requestCut?(cut)
  }

  override func mouseDown(with event: NSEvent) {
    selecting?()
    selectionOrigin = characterIndexForInsertion(at:convert(event.locationInWindow,from:nil))
    selectingWithMouse = true
    scissors?.isHidden = true
    super.mouseDown(with: event)
    selectingWithMouse = false
    refreshSelection()
  }

  override func keyDown(with event:NSEvent) {
    selectionOrigin = NSNotFound
    super.keyDown(with:event)
  }

  override func menu(for event:NSEvent) -> NSMenu? {
    let base = super.menu(for:event)
    guard let menu = base?.copy() as? NSMenu, requestCut != nil, selectedRanges.count == 1,
          cutDocument?.cut(selectedRange()) != nil else { return base }
    let item = NSMenuItem(title:"Redact selection…",action:#selector(redactSelectedText),keyEquivalent:"")
    item.target = self
    menu.addItem(.separator())
    menu.addItem(item)
    return menu
  }

  func display(_ document: TranscriptDocument) {
    offsets = document.offsets
    guard let storage = textStorage, !storage.isEqual(to: document.text) else { return }
    let selection = selectedRange()
    let old = storage.string as NSString
    let new = document.text.string as NSString
    // Keep only a selection whose entire prefix is unchanged after an edit.
    let end = NSMaxRange(selection)
    let keep = selection.length > 0 && end <= min(old.length, new.length)
      && old.substring(to: end) == new.substring(to: end)
    storage.setAttributedString(document.text)
    setSelectedRange(keep ? selection : NSRange(location: 0, length: 0))
  }

  func measuredHeight(width: CGFloat) -> CGFloat {
    guard let container = textContainer, let manager = layoutManager else { return 0 }
    let width = requestCut == nil ? width : max(1,width-38)
    if container.containerSize.width != width {
      container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
      if scissors?.isHidden == false { DispatchQueue.main.async { [weak self] in self?.refreshSelection() } }
    }
    manager.ensureLayout(for: container)
    var next: [UInt64: CGFloat] = [:]
    let length = textStorage?.length ?? 0
    for (id, start) in offsets where start < length {
      let glyph = manager.glyphIndexForCharacter(at: start)
      next[id] = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
    }
    if positions != next {
      positions = next
      DispatchQueue.main.async { [weak self] in
        if let self, self.positions == next { self.report?(next) }
      }
    }
    return max(requestCut == nil ? 0 : 30,ceil(manager.usedRect(for: container).height) + 4)
  }
}

struct SelectableTranscript: NSViewRepresentable {
  let document: TranscriptDocument
  let columnWidth: CGFloat?
  @Binding var positions: [UInt64: CGFloat]
  var selecting: () -> Void
  let cutSelection:((TranscriptCut)->Void)?

  func makeNSView(context: Context) -> TranscriptTextView {
    let view = TranscriptTextView(frame: .zero)
    view.observeSelection()
    view.isEditable = false
    view.isSelectable = true
    view.drawsBackground = false
    view.isRichText = false
    view.isVerticallyResizable = false
    view.isHorizontallyResizable = false
    view.textContainer?.widthTracksTextView = false
    view.textContainer?.lineFragmentPadding = 0
    view.textContainerInset = .zero
    view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return view
  }

  func updateNSView(_ view: TranscriptTextView, context: Context) {
    view.report = { if positions != $0 { positions = $0 } }
    view.selecting = selecting
    view.requestCut = cutSelection
    view.cutDocument = cutSelection == nil ? nil : document
    view.display(document)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: TranscriptTextView, context: Context) -> CGSize? {
    guard let width = columnWidth ?? proposal.width, width.isFinite else { return nil }
    // Never use the previous NSTextView width as the minimum when narrowing
    // an expanded transcript. A zero-width layout probe needs no glyphs.
    guard width > 0 else { return .zero }
    return CGSize(width: width, height: nsView.measuredHeight(width: width))
  }
}

// Align typed notes with their paragraph without forcing the speech column
// to break into separate text controls. Tall notes push only later notes down.
struct AlignedColumn: Layout {
  let tops: [CGFloat]
  let width: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    CGSize(width: width, height: arrange(subviews, origin: nil))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    _ = arrange(subviews, origin: bounds.origin)
  }

  private func arrange(_ subviews: Subviews, origin: CGPoint?) -> CGFloat {
    var bottom: CGFloat = 0
    let proposal = ProposedViewSize(width: width, height: nil)
    for (index, view) in subviews.enumerated() {
      let top = max(tops.indices.contains(index) ? tops[index] : 0, bottom == 0 ? 0 : bottom + 10)
      if let origin { view.place(at: CGPoint(x: origin.x, y: origin.y + top), proposal: proposal) }
      bottom = top + view.sizeThatFits(proposal).height
    }
    return bottom
  }
}

struct TranscriptPage: View {
  let blocks: [Moment]
  let wide: Bool
  let highlight: UInt64?
  var solo = false
  var emphasizeEdits = false
  var allowEdits = true
  let edit: (Message) -> Void
  let redact: (Message) -> Void
  var cutFrom: ((Message)->Void)? = nil
  var cutSelection:((TranscriptCut)->Void)? = nil
  var find:ReaderFind? = nil
  var visibility: (UInt64, Bool) -> Void = { _, _ in }
  var selecting: () -> Void = {}
  @Environment(\.readingSize) private var readingSize
  @Environment(\.colorScheme) private var scheme
  @Environment(\.liveNames) private var liveNames
  @ViewState private var positions: [UInt64: CGFloat] = [:]
  @ViewState private var columnWidth: CGFloat?

  private func timestamp(_ row: Passage, echoes:Set<UInt64>) -> some View {
    let echo = row.messages.contains { echoes.contains($0.id) }
    let editable = row.messages.contains(where: \.canRedact)
    let accented = emphasizeEdits && editable
    return ActionButton { menu in
      for phrase in row.messages where !phrase.entry.pending {
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        let prefix = solo ? "" : phrase.display + " · "
        menu.info(prefix + phrase.date.formatted(date:.abbreviated,time:.standard))
        if echoes.contains(phrase.id) { menu.info("Possible echo") }
        menu.info(clock(phrase.entry.ms) + "  " + String(phrase.entry.text.prefix(50)))
        if allowEdits && phrase.canRedact {
          menu.option("Edit…") { edit(phrase) }
          menu.option("Redact",destructive:true) { redact(phrase) }
          if let cutFrom, phrase.entry.speech {
            menu.option("Redact from Here to End…") { cutFrom(phrase) }
          }
        }
      }
    } label: {
      HStack(spacing:3) {
        Text(clock(row.first.entry.ms)).font(.caption.monospacedDigit())
        if echo { Image(systemName:"square.on.square").font(.caption2).accessibilityLabel("Possible echo") }
      }
        .foregroundStyle(accented ? StageInk.accent : Color.secondary)
    }.fixedSize().accessibilityLabel("Phrase options at " + clock(row.first.entry.ms))
      .disabled(row.messages.allSatisfy { $0.entry.pending } || (emphasizeEdits && !editable))
      .help(echo ? "Possible echo from another microphone. Both versions are kept." : emphasizeEdits ? (editable ? "Edit or redact this phrase" : "Only the speaker can make changes") : "Phrase times, edits and redaction")
  }

  var body: some View {
    let rows = Passage.rows(blocks, wide: wide)
    let notes = blocks.flatMap(\.notes)
    let document = TranscriptDocument(rows:rows,highlight:highlight,size:readingSize,solo:solo,
                                      liveNames:liveNames,dark:scheme == .dark,find:find)
    HStack(alignment: .top, spacing: 18) {
      SelectableTranscript(document:document,columnWidth:columnWidth,
                           positions: $positions, selecting: selecting, cutSelection:cutSelection)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 25)
        // TextKit retains the last width it was measured at. SwiftUI may
        // probe other widths after layout, so use the actual column size.
        .onGeometryChange(for: CGFloat.self) { floor($0.size.width) } action: { width in
          if width > 0 { columnWidth = width }
        }
        .preference(key:ReaderTops.self,value:cutSelection == nil ? [:] : positions)
        .padding(.leading, document.margin ? 0 : 72)
        .overlay(alignment: .topLeading) {
          let tops = rows.map { row in
            let inset = document.margin && row.named && row.first.entry.speech ? readingSize + 5 : max(1, (readingSize - 11) / 2)
            return (positions[row.id] ?? 0) + inset
          }
          AlignedColumn(tops: tops, width: 58) {
            ForEach(rows) { row in
              timestamp(row,echoes:document.echoes).opacity(positions[row.id] == nil ? 0 : document.margin ? 0.74 : 1).id(row.id)
            }
          }
        }
      if wide && !notes.isEmpty {
        let tops = blocks.flatMap { block in
          block.notes.map { _ in positions[block.speech.first?.id ?? block.id] ?? 0 }
        }
        AlignedColumn(tops: tops, width: 276) {
          ForEach(notes) { note in
            MessageRow(message: note, wide: false, highlighted: note.id == highlight,
              edit: { edit(note) }, redact: { redact(note) }).card
              .id(note.id).onScrollVisibilityChange(threshold: 0.001) { visibility(note.id, $0) }
          }
        }
      }
    }.padding(.vertical, liveNames.isEmpty ? 6 : 22)
  }
}
