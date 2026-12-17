#if STENO_UI_CHECK
import Foundation

@MainActor enum RetentionCheck {
  static func run() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:root) }
    let suite = "steno.retention.check." + UUID().uuidString
    let defaults = UserDefaults(suiteName:suite)!
    defer { defaults.removePersistentDomain(forName:suite) }
    try HistoryDB.open(root.appendingPathComponent("fixture").path,Data(repeating:81,count:32),true)
    let book = Notebook()
    book.activate()

    // Crossing daylight saving time must not shift the date boundary.
    var calendar = Calendar(identifier:.gregorian)
    calendar.timeZone = TimeZone(identifier:"America/Los_Angeles")!
    let now = calendar.date(from:DateComponents(year:2026,month:3,day:16,hour:14))!
    let boundary = calendar.date(from:DateComponents(year:2026,month:2,day:14))!
    let nextDay = calendar.date(byAdding:.day,value:1,to:now)!
    let month = PersonalRetention.month
    precondition(month.boundary(now:now,calendar:calendar) == boundary)
    let start = UInt64(boundary.timeIntervalSince1970 * 1000)

    func insert(_ wall: UInt64, close: Bool = true) throws -> UInt64 {
      let id = try HistoryDB.call("session",wall:wall).id!
      _ = try HistoryDB.call("phrase",id:id,text:"Local fixture",wall:wall)
      if close { _ = try HistoryDB.call("stop",id:id,ms:2000) }
      return id
    }
    func run(_ when: Date) throws {
      try PersonalRetention.run(in:book,now:when,calendar:calendar,defaults:defaults)
    }
    func save(_ preview:CleanupPreview, _ when:Date) throws {
      try month.enable(preview,in:book,now:when,calendar:calendar,defaults:defaults)
    }

    let open = try insert(start-2,close:false)
    let first = try insert(start-1)
    let atBoundary = try insert(start)
    let recent = try insert(start + 86_400_000)
    book.reload()
    try run(now)
    precondition(PersonalRetention.current(in:defaults) == .forever && book.items.count == 4)
    let old = try month.preview(in:book,now:now,calendar:calendar)!
    precondition(old.ids == [first])
    let second = try insert(start-1)
    do { try save(old,now); preconditionFailure("A stale list was accepted") } catch {}
    let exact = try month.preview(in:book,now:now,calendar:calendar)!
    precondition(exact.ids == [first,second])
    do { try save(exact,nextDay); preconditionFailure("A stale cutoff was accepted") } catch {}
    precondition(PersonalRetention.current(in:defaults) == .forever)
    try save(exact,now)
    precondition(Set(book.items.map(\.id)) == [open,atBoundary,recent])
    precondition(PersonalRetention.current(in:defaults) == month)
    book.begin()
    do { try run(nextDay); preconditionFailure("Cleanup ran during capture") } catch {}
    precondition(book.items.contains { $0.id == atBoundary })
    book.finish()
    try run(nextDay)
    precondition(!book.items.contains { $0.id == atBoundary })
    try PersonalRetention.forever.enable(nil,in:book,now:now,calendar:calendar,defaults:defaults)
    try run(calendar.date(byAdding:.year,value:2,to:now)!)
    precondition(book.items.contains { $0.id == recent } && book.items.contains { $0.id == open })
    print("Retention passed: opt-in, stale preview rejection, cutoff, open recording, daily cleanup, off")
  }
}
#endif
