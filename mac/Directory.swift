import SwiftUI

// A private label can only narrow local search. Demo selections never use a label as an identity.
struct DirectoryPicker: View {
  typealias Reader = DemoAudience.Reader
  let demo: Bool
  let localNames: [String]
  @Binding var selection: Set<Reader>
  let find: (String) -> Void
  let privateItems: [Record]
  let label: (Record) -> Void
  let start: () -> Void
  let close: () -> Void
  @ViewState private var query = ""
  @ViewState private var index = 0
  @FocusState private var focused: Bool

  private var selected: [Reader] { Reader.allCases.filter(selection.contains) }
  private var matches: [String] {
    let names = demo ? Reader.allCases.map(\.rawValue) : localNames
    if query.trimmingCharacters(in: .whitespaces).isEmpty { return names }
    return names.filter { PeopleIndex.score(query, names: [$0]) != nil }
  }

  private func choose(_ name: String) {
    guard demo else { find(name); return }
    guard let person = Reader(rawValue: name) else { return }
    if !selection.insert(person).inserted { selection.remove(person) }
    query = ""
    focused = true
  }

  private func row(_ name: String, highlighted: Bool) -> some View {
    let checked = demo && selected.contains { $0.rawValue == name }
    return Button { choose(name) } label: {
      HStack(spacing: 12) {
        Avatar(name: name, size: 32)
        Text(verbatim: name).font(.body.weight(.medium)).lineLimit(1)
        Spacer()
        Image(systemName: demo ? (checked ? "checkmark.circle.fill" : "circle") : "chevron.right")
          .font(.title3).foregroundStyle(checked ? Color.accentColor : Color.secondary.opacity(0.5))
      }.padding(.horizontal, 12).frame(height: 46)
        .background(highlighted ? Color.accentColor.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle())
    }.buttonStyle(.plain).focusable(false).accessibilityAddTraits(checked ? .isSelected : [])
  }

  var body: some View {
    let names = matches
    let count = max(1, names.count)
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text(demo ? "New transcript" : "People").font(.title2.weight(.semibold))
        Spacer()
        Label(demo ? "Demo" : "Private labels", systemImage: demo ? "person.2" : "tag")
          .font(.callout).foregroundStyle(.secondary)
        Button(action: close) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
          .buttonStyle(.plain).help("Close (Esc)")
      }
      if demo || !localNames.isEmpty {
        HStack(spacing: 9) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField(demo ? "Choose readers…" : "Find a name in your transcripts…", text: $query)
            .textFieldStyle(.plain).focused($focused)
            .onKeyPress(.downArrow) { index = (index + 1) % count; return .handled }
            .onKeyPress(.upArrow) { index = (index + count - 1) % count; return .handled }
            .onSubmit { if names.indices.contains(index) { choose(names[index]) } }
        }.padding(10).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
              if names.isEmpty { Text("No matching people").foregroundStyle(.secondary).padding(12) }
              ForEach(Array(names.enumerated()), id: \.element) { i, name in
                row(name, highlighted: i == index).id(i)
              }
            }
          }.frame(height: 194)
            .onChange(of: index) { _, i in proxy.scrollTo(i) }
            .onChange(of: query) { _, _ in index = 0; proxy.scrollTo(0) }
        }
      } else {
        Text(privateItems.isEmpty ? "Once you record a transcript, you can add names here." : "Choose a transcript to add names. Only you see these labels.")
          .fixedSize(horizontal: false, vertical: true)
          .foregroundStyle(.secondary)
      }
      Divider()
      if demo {
        Text(selected.isEmpty ? "Choose who can read from the start." :
          "Can read from the start · " + selected.map(\.first).formatted(.list(type: .and)))
          .fontWeight(.medium)
        HStack {
          Text("Scripted speech. No invites or mic access.").font(.callout).foregroundStyle(.secondary)
          Spacer()
          Button("Start demo transcript", action: start).buttonStyle(InkAction())
            .keyboardShortcut(.return, modifiers: .command).disabled(selection.isEmpty)
        }
      } else {
        if !privateItems.isEmpty {
          if !localNames.isEmpty { Text("Edit names on a transcript").font(.headline) }
          ScrollView {
            VStack(spacing:4) {
              ForEach(privateItems) { item in
                Button { label(item) } label: {
                  HStack(spacing:10) {
                    Image(systemName:"tag").foregroundStyle(.secondary)
                    Text(item.text.isEmpty ? item.preview ?? item.title : item.title).lineLimit(1)
                    Spacer()
                    Text(item.date,format:.dateTime.month().day().hour().minute()).font(.callout).foregroundStyle(.secondary)
                    Image(systemName:"chevron.right").font(.caption).foregroundStyle(.tertiary)
                  }.padding(10).contentShape(Rectangle())
                }.buttonStyle(.plain)
              }
            }
          }.frame(height:min(150,CGFloat(privateItems.count)*42))
        } else { Button("Done",action:close).buttonStyle(InkAction()) }
      }
    }.padding(22).frame(width: 492)
      .onAppear { focused = true }
  }
}
