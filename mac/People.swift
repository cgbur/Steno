import SwiftUI

// Names are private lookup labels, independent of the speakers and recipients.
struct PeopleIndex {
  let threads: [UInt64: [String]]
  let names: [String]

  init(_ labels: [String: [String]] = [:]) {
    threads = Dictionary(uniqueKeysWithValues: labels.compactMap { key, value in
      UInt64(key).map { ($0, value) }
    })
    let counts = threads.values.flatMap { $0 }.reduce(into: [String:Int]()) { $0[$1, default: 0] += 1 }
    names = counts.keys.sorted {
      counts[$0] == counts[$1] ? $0.localizedStandardCompare($1) == .orderedAscending : counts[$0]! > counts[$1]!
    }
  }

  static func load() throws -> Self {
    Self(try HistoryDB.call("people").labels ?? [:])
  }

  // Each part must match a separate name component. "mc lr" can match two
  // initials, and "chen maya" can match one full name in either order.
  static func score(_ query: String, names: [String]) -> Int? {
    let terms = Fuzzy.fold(query).split { $0.isWhitespace || $0 == "," }.map(String.init)
    guard !terms.isEmpty, terms.count <= 12, !names.isEmpty else { return nil }
    let parts = names.flatMap { name -> [[String]] in
      let words = Fuzzy.fold(name).split(whereSeparator: { $0.isWhitespace }).map(String.init)
      let initials = String(words.compactMap(\.first))
      return words.enumerated().map { index, word in
        index == 0 && initials.count > 1 ? [word, initials] : [word]
      }
    }
    guard terms.count <= parts.count else { return nil }
    var choices = [[(Int, Int)]]()
    for term in terms {
      var hits = [(Int, Int)]()
      for (i, alternatives) in parts.enumerated() {
        let scores = alternatives.compactMap { word -> Int? in
          if word == term { return 0 }
          if word.hasPrefix(term) { return 1 }
          return Fuzzy.score(term, in: word).map { 2 + $0 }
        }
        if let best = scores.min() { hits.append((i,best)) }
      }
      if hits.isEmpty { return nil }
      choices.append(hits.sorted { $0.1 < $1.1 })
    }
    // Match the most constrained terms first and reassign ambiguous ones
    // instead of greedily dropping a valid group.
    var owners = [Int:Int]()
    func match(_ term: Int, _ seen: inout Set<Int>) -> Bool {
      for (part, _) in choices[term] where seen.insert(part).inserted {
        if let prior = owners[part], !match(prior, &seen) { continue }
        owners[part] = term
        return true
      }
      return false
    }
    for i in choices.indices.sorted(by: { choices[$0].count < choices[$1].count }) {
      var seen = Set<Int>()
      if !match(i, &seen) { return nil }
    }
    let cost = owners.reduce(0) { total, pair in
      total + (choices[pair.value].first { $0.0 == pair.key }?.1 ?? 0)
    }
    return cost * 40 + names.count
  }

  func ranked(_ query: String) -> [UInt64] {
    var cached = [[String]:Int]()
    var hits = [(UInt64,Int)]()
    for (id, group) in threads {
      let rank = cached[group] ?? Self.score(query, names: group) ?? Int.max
      cached[group] = rank
      if rank != Int.max { hits.append((id,rank)) }
    }
    return hits.sorted { $0.1 == $1.1 ? $0.0 > $1.0 : $0.1 < $1.1 }.prefix(160).map(\.0)
  }

  static func check() {
    let names = ["Maya Chen", "Leo Rivera"]
    for query in ["my lo", "leo, ma", "mc lr", "Chén maya", "riverx chn", "m c"] {
      precondition(score(query, names: names) != nil, "Name matching failed for \(query)")
    }
    precondition(score("an ann", names: ["Ann", "Andre"]) != nil)
    precondition(score("ma ma", names: names) == nil)
    precondition(score("mn", names: names) == nil)
    precondition(score("ma no", names: names) == nil)
    let lookup = Self(["1":names,"3":names,"2":names + ["Nora Patel"]])
    precondition(lookup.ranked("mc lr") == [3,1,2])
  }
}

struct PeopleEditor: View {
  let record: Record
  @ObservedObject var book: Notebook
  let dismiss: () -> Void
  @ViewState private var selected: [String] = []
  @ViewState private var known: [String] = []
  @ViewState private var draft = ""
  @ViewState private var error = ""
  @FocusState private var focused: Bool

  private var suggestions: [String] {
    let available = known.filter { !selected.contains($0) }
    if draft.isEmpty { return Array(available.prefix(3)) }
    return Array(available.lazy.filter { PeopleIndex.score(self.draft, names: [$0]) != nil }.prefix(3))
  }

  @discardableResult private func add(_ input: String) -> Bool {
    var next = selected
    for value in input.split(separator: ",") {
      let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { continue }
      if next.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { continue }
      guard name.utf8.count <= 160 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { error = "Use a shorter name on one line."; return false }
      guard next.count < 32 else { error = "A transcript can have up to 32 names."; return false }
      next.append(name)
    }
    selected = next
    draft = ""
    error = ""
    focused = true
    return true
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label("People in this transcript", systemImage: "person.2").font(.title2.weight(.semibold))
      Text("Find this conversation by name with ⌘K. Names stay on this Mac. Nobody gets invited.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        TextField("Add names, separated by commas", text: $draft)
          .textFieldStyle(.plain).focused($focused).onSubmit { add(draft) }
        Button { add(draft) } label: { Image(systemName: "plus.circle.fill").font(.title3) }
          .buttonStyle(.plain).disabled(draft.isEmpty).help("Add to list")
      }.padding(11).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
      if !suggestions.isEmpty {
        HStack {
          ForEach(suggestions, id: \.self) { name in
            Button { add(name) } label: { Text(verbatim: name).lineLimit(1) }
          }
        }.controlSize(.small)
      }
      if !selected.isEmpty {
        ScrollView {
          VStack(spacing: 8) {
            ForEach(selected, id: \.self) { name in
              HStack(spacing: 10) {
                Avatar(name: name, size: 28)
                Text(verbatim: name).lineLimit(1)
                Spacer()
                Button { selected.removeAll { $0 == name }; error = "" } label: {
                  Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).help("Remove name")
              }
            }
          }.padding(.trailing, 12)
        }.frame(height: min(144, CGFloat(selected.count * 36)))
      }
      if !error.isEmpty { Text(error).foregroundStyle(.orange).font(.callout) }
      HStack {
        Spacer()
        Button("Cancel", action: dismiss)
        Button("Save") {
          guard add(draft) else { return }
          do { try book.setPeople(selected, for: record.id); dismiss() }
          catch { self.error = "Couldn’t save names. Your transcript is unchanged." }
        }.buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
      }
    }.frame(width: 378).padding(24)
      .onAppear {
        selected = record.people ?? []
        known = (try? PeopleIndex.load().names) ?? []
        focused = true
      }
  }
}
