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

enum Media: String, CaseIterable { case any = "All", speech = "Speech", text = "Text" }

struct Hit: Identifiable {
  let room: Room
  let message: Message
  let score: Int
  var id: String { "\(room.name)/\(room.label)/\(message.id)" }

  static func find(_ query: String, rooms: [Room], library: [Room: [Message]],
                   person: String = "Everyone", media: Media = .any) -> [Hit] {
    rooms.flatMap { room in
      (library[room] ?? []).compactMap { message -> Hit? in
        let row = message.entry
        guard !row.pending, message.fixture != .removed, message.fixture != .join,
          person == "Everyone" || person == message.author,
          media == .any || row.speech == (media == .speech),
          let score = Fuzzy.score(query, in: message.author + " " + row.text)
        else { return nil }
        return Hit(room: room, message: message, score: score)
      }
    }.sorted { $0.score < $1.score }
  }

  static func check() {
    let data = Dictionary(uniqueKeysWithValues: Room.all.map { ($0, Library.seed($0)) })
    precondition(data[.night]!.filter(\.canRedact).map(\.id) == [18])
    precondition(Room.night.label.contains(" – "))
    for query in ["timet", "tmtbl", "timetablx", "timxtablx"] {
      precondition(find(query, rooms: [.night], library: data).first?.message.id == 6)
    }
    precondition(find("redacted", rooms: Room.all, library: data).isEmpty)
    precondition(find("timetable", rooms: [.night], library: data, media: .speech).isEmpty)
    precondition(find("tickets", rooms: [.night], library: data, person: "Leo").isEmpty)
    precondition(find("camping", rooms: [.night], library: data).isEmpty)
    precondition(find("camping", rooms: Room.all, library: data).first?.room.day == 4)
    precondition(Fuzzy.score("cafe", in: "CAFÉ") == 0)
  }
}

struct SearchPane: View {
  let room: Room
  let library: [Room: [Message]]
  let canSwitch: Bool
  let jump: (Hit) -> Void
  let close: () -> Void
  @ViewState private var query = ""
  @ViewState private var all = false
  @ViewState private var media = Media.any
  @ViewState private var person = "Everyone"
  @ViewState private var index = 0
  @FocusState private var focused: Bool

  var body: some View {
    let rooms = all && canSwitch ? [room] + Room.all.filter { $0 != room } : [room]
    let hits = Hit.find(query, rooms: rooms, library: library, person: person, media: media)
    return VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Search").font(.title2.bold())
        Spacer()
        Button(action: close) { Image(systemName: "xmark.circle.fill") }
          .buttonStyle(.plain).help("Close (Esc)")
      }
      TextField("Find words or fragments…", text: $query)
        .textFieldStyle(.roundedBorder).controlSize(.large).focused($focused)
        .onKeyPress(.downArrow) { index = (index + 1) % max(1, hits.count); return .handled }
        .onKeyPress(.upArrow) { index = (index + hits.count - 1) % max(1, hits.count); return .handled }
        .onSubmit { if hits.indices.contains(index) { jump(hits[index]) } }
      Picker("Scope", selection: $all) {
        Text("Here").tag(false)
        Text("All conversations").tag(true)
      }.labelsHidden().pickerStyle(.segmented).disabled(!canSwitch)
      HStack {
        Picker("People", selection: $person) {
          ForEach(["Everyone", "You", "Maya", "Leo", "Nora"], id: \.self) { Text($0) }
        }.labelsHidden().frame(width: 115)
        Picker("Type", selection: $media) {
          ForEach(Media.allCases, id: \.self) { Text($0.rawValue) }
        }.labelsHidden().pickerStyle(.segmented)
      }
      Text("\(hits.count) \(hits.count == 1 ? "result" : "results") · ↑ ↓ Navigate · ↩ Jump").font(.caption).foregroundStyle(.secondary)
      Divider()
      ScrollViewReader { reader in
        ScrollView {
          LazyVStack(spacing: 6) {
            if hits.isEmpty { Text("No matches. Try fewer letters or widen the scope.").padding() }
            ForEach(Array(hits.enumerated()), id: \.element.id) { i, hit in
              Button { jump(hit) } label: {
                VStack(alignment: .leading, spacing: 6) {
                  HStack {
                    Text(hit.room.name + " · " + hit.room.label).fontWeight(.medium)
                    Spacer()
                    Text(clock(hit.message.entry.ms)).monospacedDigit()
                  }.font(.caption).foregroundStyle(.secondary)
                  Label(hit.message.author, systemImage: hit.message.entry.speech ? "waveform" : "keyboard")
                    .font(.callout.bold())
                  Text(verbatim: hit.message.entry.text).lineLimit(3).multilineTextAlignment(.leading)
                }.padding(11).frame(maxWidth: .infinity, alignment: .leading)
                  .background(i == index ? Color.accentColor.opacity(0.14) : .clear,
                    in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
              }.buttonStyle(.plain).focusable(false).id(hit.id)
                .accessibilityAddTraits(i == index ? .isSelected : [])
            }
          }
        }.onChange(of: index) { _, i in
          if hits.indices.contains(i) { reader.scrollTo(hits[i].id) }
        }.onChange(of: hits.map(\.id)) { _, ids in
          index = 0
          if let first = ids.first { reader.scrollTo(first, anchor: .top) }
        }
      }
    }.padding(20).frame(width: 400).background(Color(nsColor: .windowBackgroundColor))
      .shadow(color: .black.opacity(0.10), radius: 12, x: -4)
      .onAppear { DispatchQueue.main.async { focused = true } }
      .onChange(of: all) { _, _ in focused = true }
      .onChange(of: person) { _, _ in focused = true }
      .onChange(of: media) { _, _ in focused = true }
  }
}
