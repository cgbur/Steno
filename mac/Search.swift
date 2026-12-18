import SwiftUI

// Search results, the reader, and the map share one set of matching
// phrase IDs. Never store excerpts or a second copy of the transcript.
struct ReaderFind:Equatable {
  let query:String
  let ids:[UInt64]
  let matches:Set<UInt64>
  var request = UUID()

  init?(query:String,selected:Record,hits:[Hit],records:[Record]) {
    let query = query.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !query.isEmpty, let parent = selected.parent else { return nil }
    let found = Set(hits.filter { $0.room == .solo && $0.document == nil }.map(\.message.id))
    let local = records.filter { $0.parent == parent && !$0.removed && found.contains($0.id) }
      .sorted { ($0.ms,$0.unixMS,$0.id) < ($1.ms,$1.unixMS,$1.id) }
    guard local.contains(where:{ $0.id == selected.id }) else { return nil }
    self.query = query
    ids = local.map(\.id)
    matches = Set(ids)
  }

  func step(from id:UInt64,by distance:Int) -> UInt64 {
    let i = ids.firstIndex(of:id) ?? 0
    return ids[(i + distance + ids.count) % ids.count]
  }

  static func excerpt(_ text:String,query:String) -> AttributedString {
    let match = ReaderFind.ranges(query,in:text).map(\.lowerBound).min()
    let start = match.flatMap { text.index($0, offsetBy: -36, limitedBy: text.startIndex) } ?? text.startIndex
    let snippet = (start == text.startIndex ? "" : "…") + String(text[start...].prefix(240))
    var line = AttributedString(snippet)
    for part in ReaderFind.ranges(query,in:snippet) {
      if let range = Range(part,in:line) { line[range].font = .body.bold() }
    }
    return line
  }

  static func ranges(_ query:String,in text:String) -> [Range<String.Index>] {
    var ranges:[Range<String.Index>] = []
    for part in Set(query.split(whereSeparator:\.isWhitespace).prefix(8)) {
      let previous = ranges.count
      var start = text.startIndex
      while start < text.endIndex,
            let r = text.range(of:part,options:[.caseInsensitive,.diacriticInsensitive],range:start..<text.endIndex),
            r.upperBound > start {
        ranges.append(r)
        start = r.upperBound
      }
      // Reuse the matcher's typo tolerance when there is no literal span.
      // Highlight the original word without changing what the reader copies.
      if ranges.count == previous, part.count >= 3 {
        let term = Fuzzy.fold(String(part))[...]
        for word in text.split(whereSeparator:{ !$0.isLetter && !$0.isNumber }) {
          let candidate = Fuzzy.fold(String(word))[...]
          if (term.count >= 4 && Fuzzy.near(term,candidate,term.count >= 6 ? 2 : 1)) ||
              Fuzzy.abbreviation(term,in:candidate) {
            ranges.append(word.startIndex..<word.endIndex)
          }
        }
      }
    }
    return ranges
  }
}

enum Fuzzy {
  static func fold(_ value: String) -> String {
    value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
  }

  static func score(_ query:String,in text:String)->Int? {
    var matcher = Matcher(query)
    return matcher.score(fold(text))
  }

  // One cache per search. Repeated words across a meeting only pay the
  // edit-distance cost once per query term.
  struct Matcher {
    let terms:[Substring]
    let passage:Bool
    private var cache:[[Substring:Int]]
    init(_ query:String, passage:Bool = false) {
      self.passage = passage
      terms = Fuzzy.fold(query).split(whereSeparator:\.isWhitespace)
      cache = Array(repeating:[:],count:terms.count)
    }
    mutating func score(_ haystack:String)->Int? {
      var total = 0
      for (i,term) in terms.enumerated() {
        if haystack.contains(term) { continue }
        let edits = term.count >= 6 ? 2 : term.count >= 4 ? 1 : 0
        var best = 0
        if edits > 0 || (passage && term.count >= 3) {
          for word in haystack.split(whereSeparator:{ !$0.isLetter && !$0.isNumber }) {
            let rank:Int
            if let saved = cache[i][word] { rank = saved }
            else {
              if edits > 0 && Fuzzy.near(term,word,edits) { rank = 1 }
              else if passage && Fuzzy.abbreviation(term,in:word) { rank = terms.count + 1 }
              else { rank = 0 }
              cache[i][word] = rank
            }
            if rank == 1 { best = 1; break }
            if rank > 0 { best = rank }
          }
        }
        if best > 0 { total += best; continue }
        // Initials can span names in Quick Open. In prose that would
        // light up unrelated sentences, so keep abbreviations inside a word.
        guard !passage, Fuzzy.abbreviation(term,in:haystack[...]) else { return nil }
        total += 2
      }
      return total
    }
  }

  static func abbreviation(_ term:Substring,in word:Substring) -> Bool {
    var rest = word
    for letter in term {
      guard let hit = rest.firstIndex(of:letter) else { return false }
      rest = rest[rest.index(after:hit)...]
    }
    return true
  }

  // Levenshtein distance with two rows and an early exit on impossible matches.
  static func near(_ a: Substring, _ b: Substring, _ limit: Int) -> Bool {
    guard abs(a.count - b.count) <= limit else { return false }
    var previous = Array(0...b.count)
    for (i, x) in a.enumerated() {
      var next = [i + 1]
      for (j, y) in b.enumerated() {
        next.append(min(next[j] + 1, previous[j + 1] + 1, previous[j] + (x == y ? 0 : 1)))
      }
      if next.min()! > limit { return false }
      previous = next
    }
    return previous.last! <= limit
  }
}

struct Hit: Identifiable {
  let room: Room
  let message: Message
  let score: Int
  var document: String?
  var documentTitle: String?
  struct Key: Hashable { let room: Room; let id: UInt64; var document: String? = nil }
  var id: Key { Key(room: room, id: message.id,document:document) }

  static func ranksBefore(_ a:Hit,_ b:Hit)->Bool {
    if a.score != b.score { return a.score < b.score }
    return (a.message.entry.unixMS,a.message.id) > (b.message.entry.unixMS,b.message.id)
  }

  static func authors(_ rooms: [Room], _ library: [Room: [Message]]) -> [String] {
    let names = rooms.flatMap { library[$0] ?? [] }.filter {
      !$0.entry.pending && $0.fixture != .removed && $0.fixture != .join
    }.map(\.author)
    return Set(names).sorted()
  }

  static func find(_ query: String, rooms: [Room], library: [Room: [Message]],
                   person: String = "Everyone") -> [Hit] {
    let matches = rooms.flatMap { room in
      (library[room] ?? []).compactMap { message -> Hit? in
        let row = message.entry
        guard !row.pending, message.fixture != .removed, message.fixture != .join,
          person == "Everyone" || person == message.author,
          let score = Fuzzy.score(query, in: room == .solo ? row.text : message.display + " " + row.text)
        else { return nil }
        return Hit(room: room, message: message, score: score)
      }
    }.sorted { $0.score < $1.score }
    // A scattered-letter fallback is useful for abbreviations, but floods
    // literal searches with unrelated results. Retain close spelling matches.
    return matches.first?.score == 0 ? matches.filter { $0.score < 2 } : matches
  }

  static func check() {
    let data = Dictionary(uniqueKeysWithValues: Room.all.map { ($0, Library.seed($0)) })
    precondition(data[.night]!.filter(\.canRedact).map(\.id) == [18])
    precondition(Room.night.label.contains(" – "))
    for query in ["timet", "tmtbl", "timetablx", "timxtablx"] {
      precondition(find(query, rooms: [.night], library: data).first?.message.id == 6)
    }
    precondition(find("redacted", rooms: Room.all, library: data).isEmpty)
    precondition(data.values.joined().allSatisfy { $0.entry.speech || $0.fixture == .removed || $0.fixture == .join })
    precondition(find("tickets", rooms: [.night], library: data, person: "Leo").isEmpty)
    precondition(find("camping", rooms: [.night], library: data).isEmpty)
    precondition(find("camping", rooms: Room.all, library: data).first?.room.day == 4)
    let pair = Room.list(.maya)[0]
    precondition(authors([pair], data) == ["Maya", "You"])
    for name in authors(Room.all, data) {
      let matches = find("", rooms: Room.all, library: data, person: name)
      precondition(!matches.isEmpty && matches.allSatisfy { $0.message.author == name })
    }
    let erased = data[pair]!.first(where: { $0.canRedact })!.erased
    precondition(!erased.canRedact && find("", rooms: [pair], library: [pair: [erased]]).isEmpty)
    precondition(Fuzzy.score("cafe", in: "CAFÉ") == 0)
    let paths = ["There’s a footbridge on the left.", "Trail map"].enumerated().map { i, text in
      Message(entry: Entry(id: UInt64(i), ms: 0, unixMS: 1, pending: false,
        text: text, speech: true), author: "You")
    }
    precondition(find("trail", rooms: [.solo], library: [.solo: paths]).map(\.message.id) == [1])
  }
}

enum ContentScope: Hashable {
  case all, personal, transcript(UInt64), shared, document(String), example, examples

  var localID: UInt64? {
    if case .transcript(let id) = self { return id }
    return nil
  }

  var includesLocal: Bool { self == .all || self == .personal || localID != nil }

  func sharedHits(_ query:String, lines:[PilotLine], roster:PilotRoster) -> [Hit] {
    let selected: String?
    switch self {
    case .all, .shared: selected = nil
    case .document(let id): selected = id
    default: return []
    }
    // Scope to the viewer's authorized rows *before* deriving titles,
    // offsets, or excerpts. Reuse exactly the reader's deduplication.
    let allowed = lines.filter {
      (selected == nil || $0.room == selected) && $0.readers.contains(roster.me) && $0.readers.contains($0.sender)
    }
    var hits: [Hit] = []
    var matcher = Fuzzy.Matcher(query,passage:true)
    for (id, group) in Dictionary(grouping:allowed,by:\.room) {
      let rows = SharedSpeech(lines:group,room:id,roster:roster).rows
      let title = group.first { $0.title?.isEmpty == false }?.title ?? "Shared transcript"
      for row in rows {
        guard let score = matcher.score(Fuzzy.fold(row.entry.text)) else { continue }
        hits.append(Hit(room:.solo,message:row,score:score,document:id,documentTitle:title))
      }
    }
    return hits
  }
}

struct SharedSearchTarget: Equatable {
  let room: String
  let phrase: UInt64
  let token = UUID()
}

// Scoped search sees the entire open transcript, including old misspellings
// that a prefix index cannot find. Keep its folded text only while searching.
struct LocalQuery:Equatable {
  let scope:ContentScope
  let query:String
  let person:String?
  let revision:Int

  struct Results {
    let key:LocalQuery
    let records:[Record]
    let folded:[String]
    let hits:[Hit]
  }

  func run(reusing previous:Results?) throws -> Results {
    let records:[Record], folded:[String]
    if let id = scope.localID {
      if let previous, previous.key.scope == scope, previous.key.revision == revision {
        records = previous.records
        folded = previous.folded
      } else {
        records = try (HistoryDB.call("snapshot",id:id).rows ?? []).filter { !$0.removed && $0.parent == id }
        folded = records.map { Fuzzy.fold($0.text) }
      }
    } else {
      records = try (HistoryDB.call("search",text:query,withPerson:person).rows ?? []).filter { !$0.removed }
      folded = records.map { Fuzzy.fold($0.text) }
    }
    var matcher = Fuzzy.Matcher(query,passage:true)
    var hits:[Hit] = []
    for (i,text) in folded.enumerated() {
      try Task.checkCancellation()
      if let score = matcher.score(text) {
        hits.append(Hit(room:.solo,message:records[i].message,score:score))
      }
    }
    hits.sort(by:Hit.ranksBefore)
    return Results(key:self,records:records,folded:folded,hits:hits)
  }
}

struct SearchPane: View {
  @Binding var panel: Panel?
  let room: Room
  let workspaceName: String?
  let roster: PilotRoster?
  let sharedLines: [PilotLine]
  let sharedFirst: Bool
  let openShared: (ReaderGroup?) -> Void
  let openDocument: (String,UInt64?) -> Void
  let currentTranscript: UInt64?
  let currentDocument: String?
  let select: (Room) -> Void
  let library: [Room: [Message]]
  let audiences: [Room:DemoAudience]
  @ObservedObject var notes: Notebook
  let openMatch:(Record,ReaderFind?)->Void
  let initialQuery:String
  let link: (Record) -> Void
  let directory: (Set<DemoAudience.Reader>) -> Void
  let jump: (Hit) -> Void
  let close: () -> Void
  @ViewState private var query = ""
  @ViewState private var local:LocalQuery.Results?
  private var localKey:LocalQuery? {
    guard panel == .search, room == .solo, notes.ready, scope.includesLocal else { return nil }
    return LocalQuery(scope:scope,query:query,person:withPerson,revision:notes.revision)
  }
  private var records:[Record] { local?.records ?? [] }

  private func refresh(_ key:LocalQuery?) async {
    guard let key else { local = nil; return }
    let prior = local
    let work = Task.detached(priority:.userInitiated) {
      if prior?.key.query != key.query { try await Task.sleep(for:.milliseconds(35)) }
      return try key.run(reusing:prior)
    }
    do {
      let result = try await withTaskCancellationHandler { try await work.value } onCancel:{ work.cancel() }
      guard !Task.isCancelled, key == localKey else { return }
      local = result
      searchError = false
    } catch {
      guard !Task.isCancelled, key == localKey else { return }
      local = nil
      searchError = true
    }
  }
  @ViewState private var submitWhenReady:LocalQuery?
  @ViewState private var searchError = false
  @ViewState private var selection: ContentScope?
  @ViewState private var indexed: [Record] = []
  @ViewState private var lookupNames = PeopleIndex()
  @ViewState private var withPerson: String?
  @ViewState private var person = "Everyone"
  @ViewState private var index = 0
  @FocusState private var focused: Bool

  struct ResultItem: Identifiable {
    let room: Room
    let local: Record?
    let title: String
    let detail: String
    var names: [String] = []
    var readers: Set<DemoAudience.Reader>?
    struct Key: Hashable { let room: Room; let record: UInt64?; let readers: Set<DemoAudience.Reader>?; let group:ReaderGroup?; let document:String? }
    var group: ReaderGroup?
    var document: String?
    var excerpt: String?
    var id: Key { Key(room: room, record: local?.id, readers: readers, group:group,document:document) }
  }

  var destinations: [ResultItem] {
    var options = [ResultItem(room: .solo, local: nil, title: Room.solo.name, detail: "On this Mac")]
    var listed = Set<UInt64>()
    for record in notes.items + indexed where room == .solo && record.kind == "session" {
      guard listed.insert(record.id).inserted else { continue }
      options.append(ResultItem(room: .solo, local: record,
        title: record.text.isEmpty ? record.preview ?? record.title : record.title,
        detail: record.id == notes.active ? "In progress" : record.date.formatted(date: .abbreviated, time: .shortened),
        names: record.people ?? lookupNames.threads[record.id] ?? []))
    }
    if let workspaceName {
      var shared = [ResultItem(room:.solo,local:nil,title:"Shared transcripts",detail:workspaceName,
                               group:ReaderGroup([],excluding:""))]
      if let roster {
        let authorized = sharedLines.filter { $0.revision != nil && $0.readers.contains(roster.me) }
        let grouped = Dictionary(grouping:authorized,by:\.room)
        let live = roster.rooms.filter { $0.recorder != nil && $0.readers.contains(roster.me) }
        let latest = grouped.compactMapValues { $0.map(\.date).max() }
        let ids = live.map(\.id) + latest.keys.filter { id in !live.contains { $0.id == id } }.sorted { latest[$0]! > latest[$1]! }
        for id in ids {
          let rows = (grouped[id] ?? []).sorted { $0.date < $1.date }
          let active = live.first { $0.id == id }
          let names = (active?.readers ?? rows.first?.readers ?? []).filter { $0 != roster.me }.compactMap(roster.displayName)
          let title = rows.first?.title ?? ""
          let match = query.isEmpty ? nil : rows.first { $0.text.localizedStandardContains(query) }?.text
          shared.append(ResultItem(room:.solo,local:nil,title:title.isEmpty ? rows.first?.text ?? "Live Steno" : title,
            detail:active == nil ? "Shared" : "Live",names:names,document:id,excerpt:match))
        }
        let people = ReaderGroup.people(sharedLines,roster:roster).map { ReaderGroup([$0.id],excluding:roster.me) }
        for group in people + ReaderGroup.recent(sharedLines,roster:roster) {
          let names = group.names(roster)
          shared.append(ResultItem(room:.solo,local:nil,title:names.joined(separator:", "),
                                   detail:names.count == 1 ? "Person" : "Group",names:names,group:group))
        }
      }
      options = sharedFirst ? shared + options : options + shared
    }
    if BuildFeatures.examples { options.append(ResultItem(room: .library, local: nil, title: "Shared examples", detail: "Demo")) }
    let demoOrder = library.keys.sorted {
      let a = library[$0]?.last?.entry.unixMS ?? 0
      let b = library[$1]?.last?.entry.unixMS ?? 0
      return a == b ? $0.title < $1.title : a > b
    }
    for target in demoOrder where room != .solo {
      var names = (audiences[target]?.readers ?? []).map(\.rawValue)
      for name in Hit.authors([target], library) where name != "You" {
        let full = DemoAudience.Reader.allCases.first { $0.first == name }?.rawValue ?? name
        if !names.contains(full) { names.append(full) }
      }
      options.append(ResultItem(room: target, local: nil, title: target.title, detail: target.label + " · Demo", names: names))
    }
    let people = ResultItem(room: room, local: nil, title: "Start with people…",detail:"Demo directory",readers:[])
    guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return room == .solo ? options : [people] + options }
    let terms = query.split(whereSeparator: { $0.isWhitespace })
    let matches = options.compactMap { option -> (ResultItem, Int)? in
      let title = Fuzzy.score(query, in: option.title)
      let searchNames = option.group?.id.compactMap { roster?.member($0) }.flatMap(\.searchNames) ?? option.names
      let names = PeopleIndex.score(query, names: searchNames)
      if title == 0 || option.excerpt != nil { return (option, 0) }
      if let names { return (option, 1 + names) }
      // Allow a topic plus a person's name, without matching fragments
      // scattered across names, dates, and incidental UI labels.
      let mixed = terms.count > 1 && terms.allSatisfy { term in
        Fuzzy.score(String(term), in: option.title) == 0 ||
          PeopleIndex.score(String(term), names: option.names) != nil
      } && terms.contains { Fuzzy.score(String($0), in: option.title) == 0 }
      if mixed { return (option, 500) }
      return title.map { (option, 1000 + $0) }
    }.sorted { $0.1 < $1.1 }
    // A loose match across a title like "Platform change" should not
    // accompany a precise two-person match for "mc lr".
    let precise = terms.count > 1 && (matches.first?.1 ?? 1000) < 1000
    var results = matches.filter { !precise || $0.1 < 1000 }.map { $0.0 }
    if room != .solo {
      let readers = DemoAudience.Reader.suggestions(query)
      if !readers.isEmpty {
        results.insert(ResultItem(room: room, local: nil, title: "Start with " + readers.map(\.first).formatted(.list(type: .and)) + "…",
                                  detail: "Review · Demo", names: readers.map(\.rawValue), readers: Set(readers)), at: 0)
      }
    }
    if room != .solo && "people".hasPrefix(Fuzzy.fold(query)) { results.append(people) }
    return results
  }

  func choose(_ item: ResultItem) {
    if let id = item.document { openDocument(id,nil); close(); return }
    if let group = item.group { openShared(group.id.isEmpty ? nil : group); close(); return }
    if let readers = item.readers { directory(readers); return }
    if let record = item.local { openMatch(record,nil) } else { select(item.room) }
    close()
  }

  @ViewBuilder func transcripts(_ items: [ResultItem]) -> some View {
    if items.isEmpty {
      Text(searchError ? "History search unavailable" : "No matching transcripts").foregroundStyle(.secondary).padding()
    } else {
      ScrollViewReader { reader in
        ScrollView {
          LazyVStack(spacing: 3) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, target in
              Button { choose(target) } label: {
                HStack(spacing: 12) {
                  if target.names.isEmpty {
                    Image(systemName: target.room == .solo && target.readers == nil && target.group == nil ? "text.document" : "person.2")
                      .frame(width: 30).foregroundStyle(.secondary)
                  } else {
                    HStack(spacing: -7) {
                      ForEach(Array(target.names.prefix(3).enumerated()), id: \.offset) { _, name in
                        Avatar(name: name, size: 27)
                          .background(Color(nsColor: .controlBackgroundColor), in: Circle())
                          .overlay(Circle().stroke(Color(nsColor: .controlBackgroundColor), lineWidth: 1.5))
                      }
                    }
                  }
                  VStack(alignment: .leading, spacing: 3) {
                    Text(target.title).fontWeight(.medium).lineLimit(1)
                    if let excerpt = target.excerpt { Text(excerpt).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                    else if target.group == nil && !target.names.isEmpty {
                      Text(verbatim: target.names.joined(separator: ", ")).font(.callout)
                        .foregroundStyle(.secondary).lineLimit(1)
                    }
                  }
                  Spacer()
                  Text(target.detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
                }.padding(.horizontal, 10).frame(height: target.names.isEmpty ? 44 : 54)
                  .background(i == index ? Color.primary.opacity(0.075) : .clear,
                              in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
              }.buttonStyle(.plain).focusable(false).id(target.id)
                .accessibilityAddTraits(i == index ? .isSelected : [])
            }
          }
        }.onChange(of: index) { _, i in if items.indices.contains(i) { reader.scrollTo(items[i].id) } }
        .onChange(of: items.map(\.id)) { _, ids in
          index = 0
          if let first = ids.first { reader.scrollTo(first, anchor: .top) }
        }
      }
    }
  }

  func choose(_ hit: Hit, matches:[Hit]) {
    if let document = hit.document {
      openDocument(document,hit.message.id)
      close()
    } else if hit.room == .solo {
      if let record = records.first(where: { $0.id == hit.message.id }) {
        openMatch(record,ReaderFind(query:query,selected:record,hits:matches,records:records))
      }
    } else { jump(hit) }
  }

  func lookup() {
    searchError = false
    guard notes.ready, room == .solo, panel == .switcher,
          !query.trimmingCharacters(in:.whitespaces).isEmpty else { indexed = []; return }
    do {
      indexed = try HistoryDB.call("titles", text: query, threads: lookupNames.ranked(query)).rows ?? []
    } catch { indexed = []; searchError = true }
  }

  private func tab(_ title: String, _ target: Panel) -> some View {
    let selected = panel == target
    return Button { panel = target; focused = true } label: {
      Text(title).font(.callout.weight(.medium))
        .foregroundStyle(selected ? Color.primary : Color.secondary)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
          if selected { Capsule().fill(StageInk.accent).frame(height: 2) }
        }
    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
  }

  private var hasShared: Bool { workspaceName != nil && roster != nil }

  private var initialScope: ContentScope {
    if room != .solo { return room == .library ? .examples : .example }
    if let currentDocument { return .document(currentDocument) }
    if let currentTranscript { return .transcript(currentTranscript) }
    return .all
  }
  private var scope: ContentScope { selection ?? initialScope }

  private func title(_ record: Record) -> String {
    record.text.isEmpty ? record.preview ?? "Untitled transcript" : record.title
  }

  private var scopeLabel: String {
    switch scope {
    case .all: return "All transcripts"
    case .personal: return "My transcripts"
    case .shared: return "Shared transcripts"
    case .examples: return "All examples"
    case .transcript(let id) where id != currentTranscript:
      return notes.items.first(where: { $0.id == id }).map(title) ?? "Selected transcript"
    default: return "This transcript"
    }
  }

  private var scopeHelp: String {
    if let id = scope.localID, let record = notes.items.first(where: { $0.id == id }) {
      return title(record)
    }
    return scopeLabel
  }

  private var scopeMenu: some View {
    Menu {
      Picker("Search in",selection:Binding(get:{scope},set:{ selection = $0 })) {
        if room == .solo {
          if let currentTranscript { Text("This transcript").tag(ContentScope.transcript(currentTranscript)) }
          if let currentDocument { Text("This transcript").tag(ContentScope.document(currentDocument)) }
          Text("All transcripts").tag(ContentScope.all)
          if hasShared {
            Text("My transcripts").tag(ContentScope.personal)
            Text("Shared transcripts").tag(ContentScope.shared)
          }
        } else if room != .library {
          Text("This transcript").tag(ContentScope.example)
        }
        if BuildFeatures.examples && !library.isEmpty { Text("All examples").tag(ContentScope.examples) }
      }.pickerStyle(.inline)
      let recent = notes.items.filter { $0.kind == "session" && $0.id != currentTranscript }.prefix(8)
      if room == .solo && !recent.isEmpty {
        Divider()
        Menu("Recent transcripts") {
          ForEach(recent) { record in
            Button { selection = .transcript(record.id) } label: {
              Text(verbatim:String(title(record).prefix(48)))
            }
          }
        }
      }
    } label: {
      HStack(spacing:6) {
        Image(systemName:scope == .all ? "square.stack" : "doc.text")
        Text(verbatim:scopeLabel).lineLimit(1).frame(maxWidth:150)
        Image(systemName:"chevron.down").font(.system(size:9,weight:.semibold))
      }.font(.callout.weight(.medium)).fixedSize(horizontal:true,vertical:false)
        .foregroundStyle(StageInk.accent)
        .padding(.horizontal,9).padding(.vertical,4).background(StageInk.accent.opacity(0.075),in:Capsule())
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .help(scopeHelp).accessibilityLabel("Search in " + scopeLabel)
  }

  private var filters: [String] {
    [withPerson.map { "With " + $0 }, person == "Everyone" ? nil : person].compactMap { $0 }
  }

  private func filterMenu(_ people: [String]) -> some View {
    Menu {
      if people.count > 1 {
        Picker("From", selection: $person) {
          Text("Everyone").tag("Everyone")
          ForEach(people, id: \.self) { author in
            Text(Destination(rawValue: author)?.display ?? author).tag(author)
          }
        }.pickerStyle(.menu)
      }
      if scope == .all || scope == .personal {
        if !lookupNames.names.isEmpty {
          Picker("With", selection: $withPerson) {
            Text("Anyone").tag(nil as String?)
            ForEach(lookupNames.names, id: \.self) { name in Text(verbatim: name).tag(Optional(name)) }
          }.pickerStyle(.menu)
        }
      }
      if !filters.isEmpty {
        Divider()
        Button("Clear filters") { clearFilters() }
      }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: filters.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        if !filters.isEmpty { Text(verbatim:filters.joined(separator:" · ")).lineLimit(1).frame(maxWidth:110) }
      }.font(.callout).foregroundStyle(filters.isEmpty ? Color.secondary : StageInk.accent)
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("Search filters")
  }

  private func clearFilters() {
    withPerson = nil
    person = "Everyone"
    focused = true
  }

  private func result(_ hit: Hit, selected: Bool, matches:[Hit]) -> some View {
    let local = hit.room == .solo && hit.document == nil ? records.first { $0.id == hit.message.id } : nil
    let symbol = local?.kind == "session" ? "text.document" : hit.message.entry.speech ? "waveform" : "text.bubble"
    return Button { choose(hit,matches:matches) } label: {
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: symbol)
          .frame(width: 18).foregroundStyle(selected ? StageInk.accent : Color.secondary)
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            if let title = hit.documentTitle {
              if scope == .all || scope == .shared {
                Image(systemName:"person.2").accessibilityLabel("Shared")
                Text(verbatim:title).lineLimit(1)
              }
              Text(clock(hit.message.entry.ms)).monospacedDigit().foregroundStyle(.secondary)
            } else if let local {
              if local.parent != nil {
                if scope.localID == nil { Text(local.preview ?? "Transcript").lineLimit(1) }
                Text(clock(local.ms)).monospacedDigit().foregroundStyle(.secondary)
              } else {
                Text(local.kind == "session" ? "Transcript title" : "Note").foregroundStyle(.secondary)
              }
            } else { Text(hit.message.display).fontWeight(.medium) }
            if scope == .examples { Text(hit.room.name).foregroundStyle(.secondary).lineLimit(1) }
            if hit.room != .solo {
              Text(hit.room.title).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(hit.message.date, format: .dateTime.month().day().hour().minute())
              .foregroundStyle(.secondary).font(.caption)
          }.font(.callout)
          Text(ReaderFind.excerpt(hit.message.entry.text,query:query)).lineLimit(2).multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }.padding(11).background(selected ? Color.primary.opacity(0.075) : .clear,
        in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
    }.buttonStyle(.plain).focusable(false).id(hit.id)
      .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func passages(_ rooms:[Room]) -> [Hit] {
    if scope == .example || scope == .examples {
      return Hit.find(query,rooms:rooms,library:library,person:person)
    }
    var found: [Hit] = []
    if let key = localKey, local?.key == key { found = local?.hits ?? [] }
    if scope.localID != nil || scope == .personal || (!hasShared && currentDocument == nil) { return found }
    if let roster, withPerson == nil {
      found += scope.sharedHits(query,lines:sharedLines,roster:roster)
    }
    return found.sorted(by:Hit.ranksBefore)
  }

  // AppKit can retain the submit handler from the previous render.
  // Read the latest results at key time, including after a paste.
  private func submit(_ rooms:[Room]) {
    if panel == .switcher {
      let items = destinations
      if items.indices.contains(index) { choose(items[index]) }
    } else if panel == .search {
      if let key = localKey, local?.key != key, !searchError {
        submitWhenReady = key
        return
      }
      let hits = passages(rooms)
      if hits.indices.contains(index) { choose(hits[index],matches:hits) }
    }
  }

  var body: some View {
    let search = localKey
    let switching = panel == .switcher
    let rooms = library.keys.filter { candidate in
      candidate != .solo && (scope == .examples || (scope == .example && candidate == room))
    }.sorted { $0.name + $0.label < $1.name + $1.label }
    let people = Hit.authors(rooms, library)
    let hits = switching ? [] : passages(rooms)
    let items = switching ? destinations : []
    let count = max(1, switching ? items.count : hits.count)
    return VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 11) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField(switching ? "Find a transcript or person…" : "Find words or phrases…", text: $query)
          .textFieldStyle(.plain).font(.title3).focused($focused)
          .onKeyPress(.downArrow) { index = (index + 1) % count; return .handled }
          .onKeyPress(.upArrow) { index = (index + count - 1) % count; return .handled }
          .onSubmit { submit(rooms) }
        Button(action: close) { Image(systemName: "xmark.circle.fill") }
          .buttonStyle(.plain).help("Close (Esc)")
      }.padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 6)
      HStack(spacing: 18) {
        tab(workspaceName == nil ? "Transcripts" : "Quick open", .switcher).help("⌘K")
        tab("Content", .search).help("⌘F")
        Spacer(minLength:2)
        if !switching {
          scopeMenu
          if ((scope == .all || scope == .personal) && !lookupNames.names.isEmpty) || people.count > 1 { filterMenu(people) }
          if !filters.isEmpty {
            Button(action: clearFilters) { Image(systemName: "xmark") }
              .buttonStyle(.plain).foregroundStyle(.secondary).help("Clear filters")
          }
        }
      }.padding(.horizontal, 20)
      Divider()
      if switching {
        transcripts(items).padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      } else {
      ScrollViewReader { reader in
        ScrollView {
          LazyVStack(spacing: 2) {
            if hits.isEmpty && (search == local?.key || searchError) {
              Text(scope.includesLocal && searchError ? "History search unavailable" : "No matching passages")
                .foregroundStyle(.secondary).padding(.top, 50)
            }
            ForEach(Array(hits.enumerated()), id: \.element.id) { i, hit in
              result(hit, selected: i == index,matches:hits)
            }
          }.padding(10)
        }.onChange(of: index) { _, i in
          if hits.indices.contains(i) { reader.scrollTo(hits[i].id) }
        }.onChange(of: hits.map(\.id)) { _, ids in
          index = 0
          if let first = ids.first { reader.scrollTo(first, anchor: .top) }
        }
      }
      }
      Divider()
      HStack {
        Text("⇥  Switch tab")
        Spacer()
        if switching && items.indices.contains(index), let selected = items[index].local {
          Button { link(selected) } label: {
            Label("Copy thread link  ⌘↩", systemImage: "link")
          }.buttonStyle(.plain).foregroundStyle(StageInk.accent)
            .keyboardShortcut(.return, modifiers: .command)
            .help("Review access before copying")
          Divider().frame(height: 13)
        }
        if !items.isEmpty || !hits.isEmpty { Text("↑ ↓  Navigate     ↩  Open") }
      }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 36)
    }.frame(width: 560, height: 450)
      .task(id:search) {
        if submitWhenReady != search { submitWhenReady = nil }
        await refresh(search)
        guard !Task.isCancelled, let search, submitWhenReady == search, localKey == search else { return }
        submitWhenReady = nil
        if local?.key == search { submit(rooms) }
      }
      .onChange(of: panel) { _, _ in index = 0; focused = true; lookup() }
      .onChange(of: query) { _, _ in index = 0; lookup() }
      .onChange(of: notes.ready) { _, ready in
        lookupNames = ready && room == .solo ? (try? PeopleIndex.load()) ?? PeopleIndex() : PeopleIndex()
        lookup()
      }
      .onChange(of: notes.revision) { _, _ in lookup() }
      .onAppear {
        selection = initialScope
        if panel == .search { query = initialQuery }
        #if STENO_UI_CHECK
        query = SessionCheck.searchQuery
        withPerson = SessionCheck.person
        #endif
        if notes.ready && room == .solo { lookupNames = (try? PeopleIndex.load()) ?? PeopleIndex() }
        lookup()
        DispatchQueue.main.async { focused = true }
      }
      #if STENO_UI_CHECK
      .onChange(of: items.map(\.id), initial: true) { _, _ in
        SessionCheck.foundTitles = items.map(\.title)
      }
      .onChange(of: hits.map(\.id), initial: true) { _, ids in SessionCheck.visibleHits = ids }
      .onChange(of:scope,initial:true) { _, value in SessionCheck.contentScope = value }
      #endif
      .onChange(of: withPerson) { _, _ in focused = true; lookup() }
      .onChange(of: scope) { _, _ in
        index = 0
        clearFilters()
        lookup()
      }
      .onChange(of: people) { _, names in if !names.contains(person) { person = "Everyone" } }
      .onChange(of: person) { _, _ in focused = true }
  }
}
