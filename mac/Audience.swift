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

  enum Access { case future, historyWithApproval }

  // Keep phrase identifiers rather than copies of speech or wall clock cutoffs.
  // A redaction will apply to every preview, including after removal.
  private var reading: Set<Reader> = [.nora]
  private var delivered: [Reader: Set<UInt64>] = [:]
  var selected = Reader.nora

  let custom: Bool
  var choices: [Reader] { custom ? Reader.allCases : [.nora, .kit] }
  var readers: [Reader] { choices.filter(includes) }
  var recipients: [Reader] { choices.filter { delivered[$0]?.isEmpty == false } }

  init(readers: Set<Reader>) {
    custom = true
    reading = readers
    selected = Reader.allCases.first(where: readers.contains) ?? .maya
  }

  init(_ messages: [Message]) {
    custom = false
    delivered[.nora] = Set(messages.map(\.id))
  }

  func includes(_ reader: Reader) -> Bool { reading.contains(reader) }
  func visible(_ messages: [Message], to reader: Reader) -> [Message] {
    messages.filter {
      delivered[reader]?.contains($0.id) == true && !$0.entry.pending &&
      $0.entry.speech && $0.fixture != .removed
    }
  }

  mutating func add(_ reader: Reader, access: Access, messages: [Message]) {
    guard reading.insert(reader).inserted else { return }
    if access == .historyWithApproval {
      delivered[reader, default: []].formUnion(messages.map(\.id))
    }
  }

  mutating func remove(_ reader: Reader) { reading.remove(reader) }

  mutating func deliver(_ phrase: Message) {
    guard !phrase.entry.pending else { return }
    for reader in reading { delivered[reader, default: []].insert(phrase.id) }
  }

  static func check() {
    precondition(Reader.suggestions("lr mc") == [.maya, .leo])
    precondition(Reader.suggestions("maya chen") == [.maya])
    precondition(Reader.suggestions("zzzz123").isEmpty)
    var rows = Room.practice(Date())
    var viewer = DemoAudience(Array(rows.prefix(2)))
    viewer.add(.kit, access: .future, messages: Array(rows.prefix(2)))
    viewer.deliver(rows[2])
    viewer.remove(.kit)
    viewer.deliver(rows[3])
    viewer.add(.kit, access: .future, messages: Array(rows.prefix(4)))
    viewer.deliver(rows[4])
    precondition(viewer.visible(rows, to: .kit).map(\.id) == [rows[2].id, rows[4].id])
    precondition(viewer.visible(rows, to: .nora).count == 5)
    viewer.remove(.kit)
    rows[2] = rows[2].erased
    precondition(viewer.visible(rows, to: .kit).map(\.id) == [rows[4].id])
    viewer.add(.kit, access: .historyWithApproval, messages: rows)
    precondition(viewer.visible(rows, to: .kit).count == rows.count - 1)
    precondition(viewer.visible(rows, to: .nora).count == 4)
  }
}

struct AudiencePreview: View {
  @Binding var audience: DemoAudience
  let messages: [Message]
  let live: Bool
  let canAdvance: Bool
  let advance: () -> Void
  let close: () -> Void
  @ViewState private var showApproval = false

  private var reader: DemoAudience.Reader { audience.selected }
  private var included: Bool { audience.includes(reader) }
  private var firstName: String { reader.first }

  @ViewBuilder private var controls: some View {
    if included {
      Button("Remove") { audience.remove(reader) }
        .help("Stop sharing future speech with " + firstName)
    } else {
      Menu("Add reader") {
        if canAdvance {
          Button("From now on") { audience.add(reader, access: .future, messages: messages) }
        }
        Button("Entire thread…") { showApproval = true }
      }.fixedSize()
    }
  }

  var body: some View {
    let visible = audience.visible(messages, to: reader)
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Who can read this?").font(.title2.weight(.semibold))
        Text("Demo").font(.caption.weight(.medium)).foregroundStyle(.secondary)
          .padding(.horizontal, 8).padding(.vertical, 3).background(.quaternary, in: Capsule())
        Spacer()
        Button("Done", action: close)
      }
      Text(audience.custom
        ? (audience.readers.isEmpty ? "Only you" : "Readers · " + audience.readers.map(\.first).formatted(.list(type: .and)))
        : "Only Nora had access when the transcript began.")
        .foregroundStyle(.secondary)
      HStack(spacing: 9) {
        ForEach(audience.choices, id: \.self) { person in
          Button {
            audience.selected = person
          } label: {
            HStack {
              Avatar(name: person.rawValue, size: 27)
              Text(person.first).fontWeight(.medium)
            }.padding(.leading, 4).padding(.trailing, 13).padding(.vertical, 4)
              .background(reader == person ? Color.accentColor.opacity(0.11) : Color.secondary.opacity(0.06), in: Capsule())
              .overlay(Capsule().stroke(reader == person ? Color.accentColor : .clear))
          }.buttonStyle(.plain).accessibilityAddTraits(reader == person ? .isSelected : [])
        }
        Spacer()
      }
      HStack(spacing: 7) {
        Image(systemName: included ? "eye" : "lock")
        Text((!live || !canAdvance) ? firstName + "’s final copy" : included ? firstName + " receives new speech" :
              visible.isEmpty ? firstName + " has no access" : firstName + " keeps earlier phrases only")
        Spacer()
        if live { controls }
      }.font(.callout).foregroundStyle(.secondary)
      Group {
        if visible.isEmpty {
          VStack(spacing: 8) {
            Image(systemName: included ? "waveform" : "lock").font(.title2)
            Text(included && live && canAdvance ? "Waiting for the next phrase" : "No shared speech")
              .fontWeight(.medium)
            if live && canAdvance {
              Text(included ? "Select Next phrase to see what arrives." : "Choose Add reader to set when access starts.")
                .font(.callout).foregroundStyle(.secondary)
            }
          }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollViewReader { proxy in
            ScrollView {
              VStack(alignment: .leading, spacing: 14) {
                ForEach(visible) { phrase in
                  HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(clock(phrase.entry.ms)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                      Text(phrase.display).font(.callout.weight(.semibold))
                      Text(verbatim: phrase.entry.text).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                  }.id(phrase.id)
                }
              }.padding(15)
            }
            .onChange(of: visible.last?.id) { _, last in
              if let last { proxy.scrollTo(last, anchor: .bottom) }
            }
          }.id(reader)
        }
      }.frame(height: 202).background(Color.secondary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
      if live {
        HStack {
          Text("Fictional readers only. No invites are sent.").font(.callout).foregroundStyle(.secondary)
          Spacer()
          if canAdvance {
            Button("Next phrase", action: advance)
          } else {
            Text("End of sample").font(.callout).foregroundStyle(.secondary)
          }
        }
      }
    }.padding(22).frame(width: 492)
      .alert("Include earlier speech?", isPresented: $showApproval) {
        Button("Cancel", role: .cancel) {}
        Button("Simulate approval") { audience.add(reader, access: .historyWithApproval, messages: messages) }
      } message: {
        Text("This simulates all contributors agreeing to share the full transcript with " + firstName + ", including any gaps in access.")
      }
  }
}
