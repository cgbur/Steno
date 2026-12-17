import SwiftUI

struct DirectoryPicker: View {
  typealias Reader = DemoAudience.Reader
  @Binding var selection: Set<Reader>
  let start: () -> Void
  let close: () -> Void
  @ViewState private var query = ""
  @ViewState private var index = 0
  @FocusState private var focused: Bool

  private var selected: [Reader] { Reader.allCases.filter(selection.contains) }
  private var matches: [String] {
    let names = Reader.allCases.map(\.rawValue)
    if query.trimmingCharacters(in: .whitespaces).isEmpty { return names }
    return names.filter { PeopleIndex.score(query, names: [$0]) != nil }
  }

  private func choose(_ name: String) {
    guard let person = Reader(rawValue: name) else { return }
    if !selection.insert(person).inserted { selection.remove(person) }
    query = ""
    focused = true
  }

  private func row(_ name: String, highlighted: Bool) -> some View {
    let checked = selected.contains { $0.rawValue == name }
    return Button { choose(name) } label: {
      HStack(spacing: 12) {
        Avatar(name: name, size: 32)
        Text(verbatim: name).font(.body.weight(.medium)).lineLimit(1)
        Spacer()
        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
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
        Text("New transcript").font(.system(size:22,weight:.medium,design:.serif))
        Spacer()
        Text("Demo")
          .font(.callout).foregroundStyle(.secondary)
        Button(action: close) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
          .buttonStyle(.plain).help("Close (Esc)")
      }
      HStack(spacing: 9) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("Find people", text: $query)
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
      Divider()
      HStack {
        Text(selected.map(\.first).formatted(.list(type:.and))).lineLimit(1)
        Spacer()
        Button("Start demo transcript", action:start).buttonStyle(InkAction())
          .keyboardShortcut(.return,modifiers:.command).disabled(selection.isEmpty)
      }
    }.padding(22).frame(width:492)
      .onAppear { focused = true }
  }
}
