import SwiftUI

// A projection of a fictional thread only. No sharing, transport or grant API.
struct DemoAudience {
  enum Reader: String, CaseIterable {
    case maya = "Maya Chen"
    case leo = "Leo Rivera"
    case nora = "Nora Patel"
    case kit = "Kit Ellis"
    var first: String { String(rawValue.prefix { $0 != " " }) }

    // This fixture has four names. Prefer the smallest group that explains the query.
    static func suggestions(_ query: String) -> [Reader] {
      let matches = (1..<(1 << allCases.count)).compactMap { mask -> ([Reader], Int)? in
        let group = allCases.enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element }
        guard let score = PeopleIndex.score(query, names: group.map(\.rawValue)) else { return nil }
        return (group, score)
      }
      guard let best = matches.map(\.1).min() else { return [] }
      let candidates = matches.filter { $0.1 == best }
      return candidates.count == 1 ? candidates[0].0 : []
    }
  }

  let readers: [Reader]
  let custom: Bool

  init(readers: Set<Reader>, custom: Bool = true) {
    self.readers = Reader.allCases.filter(readers.contains)
    self.custom = custom
  }

  static func check() {
    let pair = DemoAudience(readers: [.leo, .maya])
    precondition(pair.readers == [.maya, .leo])
    precondition(Set(Reader.suggestions("mc lr")) == Set(pair.readers))
    precondition(!pair.readers.contains(.kit))
  }
}
