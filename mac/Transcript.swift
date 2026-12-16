import SwiftUI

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

  static func group(_ messages: [Message]) -> [Moment] {
    var groups: [Moment] = []
    var previous: Message?
    for message in messages {
      if message.fixture == .join || message.fixture == .removed {
        groups.append(Moment(notice: message))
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
      let newSpeaker = previous?.author != message.author || gap >= 20
      if let last = groups.last, last.notice == nil,
         (last.speech.isEmpty || (!newSpeaker && gap < 12 && last.speech.count < 5
          && last.speech.reduce(0, { $0 + $1.entry.text.count }) < 480)) {
        if last.speech.isEmpty { groups[groups.count - 1].showName = newSpeaker }
        groups[groups.count - 1].speech.append(message)
      } else {
        groups.append(Moment(speech: [message], showName: newSpeaker))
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
    let rows = fixtures()
    let groups = group(rows)
    let speakers = SpeakerIndex.speakers(rows)
    precondition(speakers.flatMap { $0 }.count == 64)
    precondition(SpeakerIndex.speakers([rows[0].erased]).isEmpty)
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

struct TranscriptBlock: View {
  let moment: Moment
  let wide: Bool
  let highlight: UInt64?
  let edit: (Message) -> Void
  let redact: (Message) -> Void
  var visibility: (UInt64, Bool) -> Void = { _, _ in }

  private var text: AttributedString {
    var line = AttributedString()
    for phrase in moment.speech where !phrase.entry.pending {
      if !line.characters.isEmpty { line += AttributedString(" ") }
      var part = AttributedString(phrase.entry.text)
      if phrase.id == highlight { part.backgroundColor = .accentColor.opacity(0.25) }
      line += part
    }
    return line
  }

  @ViewBuilder private var paragraph: some View {
    if let first = moment.speech.first {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Menu {
          ForEach(moment.speech) { phrase in
            Section(phrase.date.formatted(date: .abbreviated, time: .standard)) {
              Text(clock(phrase.entry.ms) + "  " + String(phrase.entry.text.prefix(50)))
              if phrase.canRedact {
                Button("Edit phrase…") { edit(phrase) }
                Button("Redact this phrase", role: .destructive) { redact(phrase) }
              }
            }
          }
        } label: {
          Text(clock(first.entry.ms)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .help("Phrase times, edit and redaction")
        VStack(alignment: .leading, spacing: 5) {
          if moment.showName {
            HStack(spacing: 8) {
              Text(first.display).fontWeight(.semibold)
              Text(first.date, format: .dateTime.month().day().hour().minute().second())
                .foregroundStyle(.secondary)
            }.font(.callout)
          }
          if !text.characters.isEmpty {
            Text(text).font(.system(size: 16)).lineSpacing(4).textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
          if moment.speech.contains(where: { $0.entry.pending }) { PendingMark() }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  private var notes: some View {
    VStack(spacing: 8) {
      ForEach(moment.notes) { note in
        MessageRow(message: note, wide: false, highlighted: note.id == highlight,
                   edit: { edit(note) }, redact: { redact(note) }).card
          .id(note.id)
          .onScrollVisibilityChange(threshold: 0.001) { visibility(note.id, $0) }
      }
    }
  }

  var body: some View {
    if let notice = moment.notice {
      MessageRow(message: notice, wide: wide, highlighted: false, redact: {})
    } else if wide {
      HStack(alignment: .top, spacing: 18) {
        VStack(alignment: .leading) { paragraph }.frame(maxWidth: .infinity)
        notes.frame(width: 295)
      }.padding(.top, moment.showName ? 8 : 0)
    } else {
      VStack(alignment: .leading, spacing: 8) { paragraph; notes }
    }
  }
}

// Only actual phrase onsets are known. Never infer duration or speaker volume.
struct SpeakerIndex: View {
  let messages: [Message]
  let jump: (UInt64) -> Void
  @ViewState private var expanded = false

  static func speakers(_ messages: [Message]) -> [[Message]] {
    let spoken = messages.filter { $0.entry.speech && !$0.entry.pending && $0.fixture == nil }
    return Dictionary(grouping: spoken, by: \.author).values.sorted {
      $0[0].entry.ms < $1[0].entry.ms
    }
  }

  var body: some View {
    let groups = Self.speakers(messages)
    if !groups.isEmpty {
      DisclosureGroup("Speaker activity", isExpanded: $expanded) {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(groups, id: \.first!.author) { group in
            HStack {
              Text(group[0].display).fontWeight(.medium).frame(width: 110, alignment: .leading)
              ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                  ForEach(group) { message in
                    Button(clock(message.entry.ms)) { jump(message.id) }
                      .monospacedDigit().help(message.entry.text)
                  }
                }
              }.frame(height: 30)
            }
          }
        }
      }.font(.callout).padding(.vertical, 4)
    }
  }
}
