import AppKit

// Keep the italic in the sidebar and the Dock icon in the same typeface.
enum Lettermark {
  static func font(size: CGFloat) -> NSFont {
    NSFont(name: "IowanOldStyle-BoldItalic", size: size)
      ?? NSFont(name: "Georgia-BoldItalic", size: size)
      ?? NSFontManager.shared.convert(.boldSystemFont(ofSize: size), toHaveTrait: .italicFontMask)
  }
}
