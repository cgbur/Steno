import CoreGraphics

// Two turns of the same ink stroke. Use the same outlines in the app and its icon.
enum Lettermark {
  static let upper: CGPath = {
    let p = CGMutablePath()
    p.move(to: CGPoint(x:72,y:21))
    p.addCurve(to:.init(x:39,y:1),control1:.init(x:72,y:10),control2:.init(x:56,y:1))
    p.addCurve(to:.init(x:3,y:31),control1:.init(x:18,y:1),control2:.init(x:3,y:13))
    p.addCurve(to:.init(x:23,y:54),control1:.init(x:3,y:42),control2:.init(x:11,y:49))
    p.addLine(to:.init(x:48,y:40))
    p.addCurve(to:.init(x:18,y:19),control1:.init(x:28,y:32),control2:.init(x:18,y:28))
    p.addCurve(to:.init(x:39,y:6),control1:.init(x:18,y:11),control2:.init(x:28,y:6))
    p.addCurve(to:.init(x:61,y:12),control1:.init(x:48,y:6),control2:.init(x:57,y:8))
    p.addCurve(to:.init(x:52,y:22),control1:.init(x:56,y:12),control2:.init(x:52,y:16))
    p.addCurve(to:.init(x:62,y:32),control1:.init(x:52,y:28),control2:.init(x:56,y:32))
    p.addCurve(to:.init(x:72,y:21),control1:.init(x:68,y:32),control2:.init(x:72,y:28))
    p.closeSubpath()
    return p.copy()!
  }()
  static let lower: CGPath = {
    var turn = CGAffineTransform(a:-1,b:0,c:0,d:-1,tx:76,ty:100)
    return upper.copy(using:&turn)!
  }()
}
