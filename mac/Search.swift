import SwiftUI

enum Fuzzy {
  static func fold(_ value: String) -> String {
    value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
  }

  static func score(_ query: String, in text: String) -> Int? {
    let haystack = fold(text)
    var total = 0
    for term in fold(query).split(whereSeparator: { $0.isWhitespace }) {
      if haystack.contains(term) { continue }
      let edits = term.count >= 6 ? 2 : term.count >= 4 ? 1 : 0
      if edits > 0 && haystack.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        .contains(where: { near(term, $0, edits) }) {
        total += 1
        continue
      }
      var rest = haystack[...]
      for letter in term {
        guard let hit = rest.firstIndex(of: letter) else { return nil }
        rest = rest[rest.index(after: hit)...]
      }
      total += 2
    }
    return total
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
  struct Key: Hashable { let room: Room; let id: UInt64 }
  var id: Key { Key(room: room, id: message.id) }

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

struct SearchPane: View {
  @Binding var panel: Panel?
  let room: Room
  let workspaceName: String?
  let roster: PilotRoster?
  let sharedLines: [PilotLine]
  let sharedFirst: Bool
  let openShared: (ReaderGroup?) -> Void
  let openDocument: (String) -> Void
  let select: (Room) -> Void
  let library: [Room: [Message]]
  let audiences: [Room:DemoAudience]
  @ObservedObject var notes: Notebook
  let reveal: (Record) -> Void
  let link: (Record) -> Void
  let directory: (Set<DemoAudience.Reader>) -> Void
  let jump: (Hit) -> Void
  let close: () -> Void
  @ViewState private var query = ""
  @ViewState private var records: [Record] = []
  @ViewState private var searchError = false
  @ViewState private var all = false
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
    if let id = item.document { openDocument(id); close(); return }
    if let group = item.group { openShared(group.id.isEmpty ? nil : group); close(); return }
    if let readers = item.readers { directory(readers); return }
    if let record = item.local { reveal(record) } else { select(item.room) }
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

  func choose(_ hit: Hit) {
    if hit.room == .solo {
      if let record = records.first(where: { $0.id == hit.message.id }) { reveal(record) }
    } else { jump(hit) }
  }

  func lookup() {
    searchError = false
    guard notes.ready, room == .solo else { records = []; indexed = []; return }
    do {
      if panel == .switcher && !query.trimmingCharacters(in: .whitespaces).isEmpty {
        indexed = try HistoryDB.call("titles", text: query, threads: lookupNames.ranked(query)).rows ?? []
      } else { indexed = [] }
      if room == .solo && !all && panel == .search {
        records = try HistoryDB.call("search", text: query, withPerson: withPerson).rows ?? []
      } else { records = [] }
    } catch { records = []; indexed = []; searchError = true }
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

  private var filters: [String] {
    [withPerson.map { "With " + $0 }, all ? "All demos" : nil, person == "Everyone" ? nil : person].compactMap { $0 }
  }

  private func filterMenu(_ people: [String]) -> some View {
    Menu {
      if BuildFeatures.examples && room != .library {
        Picker("Search in", selection: $all) {
          Text(room == .solo ? "My transcripts" : "This transcript").tag(false)
          Text("All examples").tag(true)
        }.pickerStyle(.inline)
        Divider()
      }
      if people.count > 1 {
        Picker("From", selection: $person) {
          Text("Everyone").tag("Everyone")
          ForEach(people, id: \.self) { author in
            Text(Destination(rawValue: author)?.display ?? author).tag(author)
          }
        }.pickerStyle(.menu)
      }
      if room == .solo && !all {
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
        Text(filters.isEmpty ? "Filters" : filters.joined(separator: " · ")).lineLimit(1).frame(maxWidth: 225, alignment: .trailing)
      }.font(.callout).foregroundStyle(filters.isEmpty ? Color.secondary : StageInk.accent)
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("Search filters")
  }

  private func clearFilters() {
    all = false
    withPerson = nil
    person = "Everyone"
    focused = true
  }

  private func excerpt(_ text: String) -> AttributedString {
    let terms = query.split(whereSeparator: { $0.isWhitespace }).prefix(8).map(String.init)
    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    let match = terms.compactMap { text.range(of: $0, options: options)?.lowerBound }.min()
    let start = match.flatMap { text.index($0, offsetBy: -36, limitedBy: text.startIndex) } ?? text.startIndex
    var line = AttributedString((start == text.startIndex ? "" : "…") + text[start...].prefix(240))
    for term in terms {
      if let range = line.range(of: term, options: options) {
        line[range].font = .body.bold()
      }
    }
    return line
  }

  private func result(_ hit: Hit, selected: Bool) -> some View {
    let local = hit.room == .solo ? records.first { $0.id == hit.message.id } : nil
    let symbol = local?.kind == "session" ? "text.document" : hit.message.entry.speech ? "waveform" : "text.bubble"
    return Button { choose(hit) } label: {
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: symbol)
          .frame(width: 18).foregroundStyle(selected ? StageInk.accent : Color.secondary)
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            if let local {
              if local.parent != nil {
                Text(local.preview ?? "Transcript").lineLimit(1)
                Text(clock(local.ms)).monospacedDigit().foregroundStyle(.secondary)
              } else {
                Text(local.kind == "session" ? "Transcript title" : "Note").foregroundStyle(.secondary)
              }
            } else { Text(hit.message.display).fontWeight(.medium) }
            if all { Text(hit.room.name).foregroundStyle(.secondary).lineLimit(1) }
            if hit.room != .solo {
              Text(hit.room.title).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(hit.message.date, format: .dateTime.month().day().hour().minute())
              .foregroundStyle(.secondary).font(.caption)
          }.font(.callout)
          Text(excerpt(hit.message.entry.text)).lineLimit(2).multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }.padding(11).background(selected ? Color.primary.opacity(0.075) : .clear,
        in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
    }.buttonStyle(.plain).focusable(false).id(hit.id)
      .accessibilityAddTraits(selected ? .isSelected : [])
  }

  var body: some View {
    let switching = panel == .switcher
    let personal = room == .solo && !all
    let rooms: [Room] = personal ? [.solo] : library.keys.filter { candidate in
      candidate != .solo && (all || room == .library || candidate == room)
    }.sorted { $0.name + $0.label < $1.name + $1.label }
    let source = personal ? [.solo: records.map(\.message)] : library
    let people = personal ? ["You"] : Hit.authors(rooms, source)
    let hits = switching ? [] : Hit.find(query, rooms: rooms, library: source, person: person)
    let items = switching ? destinations : []
    let count = max(1, switching ? items.count : hits.count)
    return VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 11) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField(switching ? "Find a transcript or person…" : "Search " + (all ? "all examples" : room.name) + "…", text: $query)
          .textFieldStyle(.plain).font(.title3).focused($focused)
          .onKeyPress(.downArrow) { index = (index + 1) % count; return .handled }
          .onKeyPress(.upArrow) { index = (index + count - 1) % count; return .handled }
          .onSubmit {
            if switching && items.indices.contains(index) {
              choose(items[index])
            } else if hits.indices.contains(index) { choose(hits[index]) }
          }
        Button(action: close) { Image(systemName: "xmark.circle.fill") }
          .buttonStyle(.plain).help("Close (Esc)")
      }.padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 6)
      HStack(spacing: 18) {
        tab(workspaceName == nil ? "Transcripts" : "Quick open", .switcher).help("⌘K")
        tab(workspaceName == nil ? "Content" : "Private content", .search).help("⌘F")
        Spacer()
        if !switching {
          if BuildFeatures.examples || !lookupNames.names.isEmpty || people.count > 1 { filterMenu(people) }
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
            if hits.isEmpty {
              Text(personal && searchError ? "History search unavailable" : "No matching passages")
                .foregroundStyle(.secondary).padding(.top, 50)
            }
            ForEach(Array(hits.enumerated()), id: \.element.id) { i, hit in
              result(hit, selected: i == index)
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
      .onChange(of: panel) { _, _ in index = 0; focused = true; lookup() }
      .onChange(of: query) { _, _ in index = 0; lookup() }
      .onChange(of: notes.ready) { _, ready in
        lookupNames = ready && room == .solo ? (try? PeopleIndex.load()) ?? PeopleIndex() : PeopleIndex()
        lookup()
      }
      .onChange(of: notes.revision) { _, _ in lookup() }
      .onAppear {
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
      #endif
      .onChange(of: withPerson) { _, _ in focused = true; lookup() }
      .onChange(of: all) { _, _ in withPerson = nil; person = "Everyone"; focused = true; lookup() }
      .onChange(of: people) { _, names in if !names.contains(person) { person = "Everyone" } }
      .onChange(of: person) { _, _ in focused = true }
  }
}
