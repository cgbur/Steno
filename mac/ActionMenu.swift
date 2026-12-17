import SwiftUI

// An idle transcript has plain buttons. Build the native items, including
// accessibility labels, only for the one menu the user actually opens.
@MainActor final class ActionMenu: NSMenu {
  private var actions: [() -> Void] = []

  func option(_ title: String, checked: Bool = false, enabled: Bool = true,
              destructive: Bool = false, run: @escaping () -> Void) {
    let item = NSMenuItem(title:title, action:#selector(choose(_:)), keyEquivalent:"")
    item.target = self
    item.tag = actions.count
    item.isEnabled = enabled
    if destructive {
      item.attributedTitle = NSAttributedString(string:title,attributes:[.foregroundColor:NSColor.systemRed])
    }
    if checked { item.state = .on }
    actions.append(run)
    addItem(item)
  }

  func info(_ text: String) {
    addItem(NSMenuItem(title:text, action:nil, keyEquivalent:""))
    items.last?.isEnabled = false
  }

  @objc private func choose(_ item: NSMenuItem) {
    guard item.isEnabled, actions.indices.contains(item.tag) else { return }
    actions[item.tag]()
  }
}

@MainActor private final class AnchorRef {
  weak var view: NSView?
}

private struct MenuAnchor: NSViewRepresentable {
  let anchor: AnchorRef
  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    anchor.view = view
    return view
  }
  func updateNSView(_ view: NSView, context: Context) {}
}

struct ActionButton<Label: View>: View {
  let populate: (ActionMenu) -> Void
  @ViewBuilder let label: () -> Label
  @ViewState private var anchor = AnchorRef()

  var body: some View {
    Button {
      guard let view = anchor.view, view.window != nil else { return }
      let menu = ActionMenu()
      menu.autoenablesItems = false
      populate(menu)
      let edge = view.isFlipped ? view.bounds.maxY : view.bounds.minY
      menu.popUp(positioning:nil, at:NSPoint(x:0,y:edge), in:view)
    } label: {
      label().background(MenuAnchor(anchor:anchor).allowsHitTesting(false))
    }.buttonStyle(.plain)
  }
}
