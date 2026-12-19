import Foundation
import CryptoKit

// Used only by tests/test-workspace.sh. Exercise Pilot's real URLSession,
// pacing, encrypted files and UI state. No browser, clipboard, mic or Keychain.
@MainActor final class WireCheck {
  struct Failure:Error, CustomStringConvertible {
    let description:String
    init(_ reason:String) { description = reason }
  }
  private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private let endpoint = URL(string:ProcessInfo.processInfo.environment["TEST_SOCKET"]!)!
  private let control = URL(string:ProcessInfo.processInfo.environment["TEST_CONTROL"]!)!
  private let names = ["Author","Reader","Visitor"]
  private var tokens:[String] = []
  private let devices = (0..<3).map { _ in Pilot() }
  private let keys = (0..<3).map { _ in SymmetricKey(size:.bits256) }

  private func wait(_ activity:String, seconds:Double = 8, until condition:()->Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by:.seconds(seconds))
    while !condition() {
      if ContinuousClock.now >= deadline {
        let state = devices.enumerated().map { i,d in
          "\(names[i]) ready=\(d.fixtureReady) live=\(d.roster?.rooms.count ?? 0) pending=\(d.pendingCount) lines=\(d.vault?.store.lines.count ?? 0) issue=\(d.issue)"
        }.joined(separator:"\n")
        throw Failure("Timed out during \(activity)\n\(state)")
      }
      try await Task.sleep(for:.milliseconds(20))
    }
  }

  // Drive the native sign-in callback and exchange with a loopback browser
  // substitute. No desktop browser is launched in any UI test configuration.
  private func signIn(_ name:String) async throws -> String {
    precondition(control.host == "127.0.0.1" && control.scheme == "http")
    let login = DesktopLogin()
    let browser = URLSession(configuration:.ephemeral)
    defer { browser.invalidateAndCancel() }
    login.fixtureTokenURL = control.appendingPathComponent("token")
    let route = control.appendingPathComponent("authorize").appendingPathComponent(name)
    login.fixtureBrowser = { [weak login] presented in
      guard let google = URLComponents(url:presented,resolvingAgainstBaseURL:false),
            google.scheme == "https", google.host == "accounts.google.com", google.path == "/o/oauth2/v2/auth",
            var local = URLComponents(url:route,resolvingAgainstBaseURL:false) else { return false }
      local.percentEncodedQuery = google.percentEncodedQuery
      guard let url = local.url else { return false }
      Task { @MainActor [weak login] in
        do {
          let (_,result) = try await browser.data(for:URLRequest(url:url,timeoutInterval:5))
          if (result as? HTTPURLResponse)?.statusCode != 200 { login?.cancel() }
        } catch { login?.cancel() }
      }
      return true
    }
    var finished = 0
    do {
      let token = try await login.signIn(PilotConfig(api:"simulation",
        installed:.init(client_id:"simulation-client",client_secret:"fixture"))) { finished += 1 }
      guard finished == 1 else { throw Failure("Browser handoff missing or repeated") }
      return token
    } catch PilotError.cancelled {
      guard finished == 0 else { throw Failure("A denied login advanced to workspace connection") }
      throw PilotError.cancelled
    }
  }

  private func connect(_ index:Int, code:String = "") async throws {
    let store = try PilotVault(api:"simulation",file:root.appendingPathComponent(names[index]),key:keys[index])
    devices[index].connectFixture(endpoint,store,tokens[index],code)
    try await wait("sign in \(index)",seconds:15) { devices[index].fixtureReady }
  }

  private var issued:[Int:String] = [:]
  private func invite(_ i:Int) async throws {
    let host = devices[0]
    var link:String?
    host.fixtureInvite = { link = $0 }
    host.invite()
    try await wait("invite") { link != nil }
    guard let link, let invite = WorkspaceInvite(link), invite.api == "simulation" else { throw Failure("Bad invite") }
    issued[i] = invite.code
    try await connect(i,code:invite.code)
    try await wait("directory") { host.roster?.members.count == i+1 }
  }

  private func fault(_ name:String, _ type:String, _ op:String) async throws {
    precondition(control.host == "127.0.0.1")
    var request = URLRequest(url:control)
    request.httpMethod = "POST"
    request.httpBody = try JSONEncoder().encode(["name":name,"type":type,"op":op])
    let (_,response) = try await URLSession.shared.data(for:request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("Fault injection rejected") }
  }

  // The reader hasn't compared codes or even been online during this Steno.
  // Later the same reader edits it before a third person verifies that device.
  private func firstReadAfterStop(host:Pilot, reader:Pilot, visitor:Pilot, text:(UInt64)->String) async throws -> String {
    let recorder = host.roster!.me, peer = reader.roster!.me, extra = visitor.roster!.me
    host.verify(host.roster!.member(extra)!)
    visitor.stop()
    try await wait("owner ready") { host.canShare && !host.syncing }
    host.beginHosted([peer,extra],title:"Trail review",local:74)
    try await wait("offline member included") { host.broadcasting == 74 }
    let room = host.roster!.joined!.id
    host.publishLocal(74,text:text(74),onset:st_ms(),recordID:74)
    host.endBroadcast(74)
    try await wait("offline share closed") {
      host.canSwitch && reader.incoming.contains { $0.id == room && !$0.live } && !reader.syncing
    }
    try await connect(2)
    guard visitor.pendingSenders.contains(recorder),
          let locked = visitor.incoming.first(where:{ $0.id == room && !$0.live }),
          locked.date != nil, locked.title != "Trail review", visitor.searchableLines().isEmpty,
          TranscriptSource.workspace(visitor,room) == nil else {
      throw Failure("First offline share wasn't discoverable for verification without exposing content")
    }
    visitor.verify(visitor.roster!.member(recorder)!)
    visitor.verify(visitor.roster!.member(peer)!)
    try await wait("verified reader caught up") {
      !visitor.syncing && visitor.incoming.first { $0.id == room }?.title == "Trail review"
    }
    let first = visitor.vault!.store.lines.values.first { $0.room == room }!
    // An offline Mac that has this phrase but never compared the editor's code.
    try FileManager.default.copyItem(at:root.appendingPathComponent(names[1]),
      to:root.appendingPathComponent("before-edit"))
    let previous = try SharedSnapshot(reader,room:room,live:false)
    _ = try previous.payload()
    visitor.correct(first,text:"Fixture replacement")
    try await wait("hold unknown editor") {
      visitor.pendingCount == 0 && reader.pendingSenders.contains(extra) && host.pendingCount == 0
    }
    guard reader.searchableLines(in:room).isEmpty, !reader.searchableLines().isEmpty,
          reader.incoming.first(where:{ $0.id == room })?.title != "Trail review",
          TranscriptSource.workspace(reader,room) == nil, (try? previous.payload()) == nil else {
      throw Failure("Stale copies leaked into previews, search, exports or links before verifying the editor")
    }
    reader.verify(reader.roster!.member(extra)!)
    guard TranscriptSource.workspace(reader,room) == nil else {
      throw Failure("An unconfirmed stale revision resurfaced while refreshing")
    }
    try await wait("verified edit applied") {
      !reader.syncing && reader.searchableLines(in:room).map(\.text) == ["Fixture replacement"] &&
        reader.pendingSenders.isEmpty && reader.incoming.contains { $0.id == room && $0.title == "Trail review" }
    }
    print("Wire: first offline share discoverable, pending editor holds only affected previews, search and exports")
    return room
  }

  private func expiredLogin(_ host:Pilot, _ reader:Pilot, _ peer:String, _ text:(UInt64)->String) async throws {
    host.stop()
    let saved = try PilotVault(api:"simulation",file:root.appendingPathComponent(names[0]),key:keys[0])
    host.connectFixture(endpoint,saved,try await signIn("Expiring"),"")
    try await wait("short-lived sign-in") { host.fixtureReady && host.canShare }
    host.beginHosted([peer],title:"Short meeting",local:84)
    try await wait("short meeting live") { host.broadcasting == 84 && reader.incoming.contains { $0.live } }
    let room = host.roster!.joined!.id
    host.publishLocal(84,text:text(84),onset:st_ms(),recordID:84)
    try await wait("delivered before expiry") {
      host.pendingCount == 0 && reader.searchableLines(in:room).map(\.text) == [text(84)]
    }
    try await wait("expired token closes sharing",seconds:10) {
      host.roster == nil && !host.connecting && !reader.incoming.contains { $0.live }
    }
    guard host.issue.contains("expired"), !host.reconnecting, host.permitsLocalStart, host.broadcasting == nil else {
      throw Failure("Expired workspace did not return the recorder to private capture")
    }
    host.publishLocal(84,text:text(85),onset:st_ms(),recordID:85)
    tokens[0] = try await signIn("Author")
    try await connect(0)
    try await wait("expired meeting reconciled") {
      host.canSwitch && host.canShare && host.roster?.interrupted == nil && !reader.syncing
    }
    host.publishLocal(84,text:text(86),onset:st_ms(),recordID:86)
    guard host.pendingCount == 0, host.broadcasting == nil, !devices.contains(where:{ $0.mic.active }),
          host.searchableLines(in:room).map(\.text) == [text(84)],
          reader.searchableLines(in:room).map(\.text) == [text(84)] else {
      throw Failure("Fresh sign-in restarted sharing or exposed later private speech")
    }
    print("Wire: recorder sign-in expired mid-transcript, fresh login retained only the earlier phrase")
  }

  // Simulate the reader's encrypted store becoming unwritable without
  // touching any permissions or storage outside this test's own directory.
  private func unavailableStore(_ host:Pilot, _ reader:Pilot, _ peer:String, _ text:(UInt64)->String) async throws {
    reader.stop()
    let fm = FileManager.default
    let folder = root.appendingPathComponent("reader-store")
    let aside = root.appendingPathComponent("unmounted-reader-store")
    let file = folder.appendingPathComponent("copy")
    try fm.createDirectory(at:folder,withIntermediateDirectories:false)
    try fm.copyItem(at:root.appendingPathComponent("before-edit"),to:file)
    reader.connectFixture(endpoint,try PilotVault(api:"simulation",file:file,key:keys[1]),tokens[1],"")
    try await wait("reader reopened") { reader.fixtureReady && !reader.syncing && host.canShare }
    host.beginHosted([peer],title:"Save interrupted",local:87)
    try await wait("reader live") { host.broadcasting == 87 && reader.incoming.contains { $0.live } }
    let room = host.roster!.joined!.id
    host.publishLocal(87,text:text(87),onset:st_ms(),recordID:87)
    try await wait("reader saved before storage issue") {
      !reader.syncing && host.pendingCount == 0 && reader.searchableLines(in:room).map(\.text) == [text(87)]
    }
    let link = try SharedSnapshot(reader,room:room,live:true)
    _ = try link.payload()
    try fm.moveItem(at:folder,to:aside)
    let phrase = host.vault!.store.lines.values.first { $0.room == room }!
    host.redact(phrase)
    try await wait("save failed after receiving redaction") {
      host.pendingCount == 0 && !reader.issue.isEmpty
    }
    guard reader.contentHeld(room), reader.searchableLines(in:room).isEmpty, !reader.searchableLines().isEmpty,
          TranscriptSource.workspace(reader,room) == nil, (try? link.payload()) == nil else {
      throw Failure("A failed local save left the redacted text available to search, export or agents")
    }
    try fm.moveItem(at:aside,to:folder)
    reader.refreshShared(room)
    try await wait("save recovered without sign-in") {
      !reader.syncing && !reader.contentHeld(room) && reader.issue.isEmpty &&
        reader.vault?.isRedacted(room:room,id:phrase.id) == true
    }
    let reopened = try PilotVault(api:"simulation",file:file,key:keys[1])
    guard reopened.isRedacted(room:room,id:phrase.id) && reopened.store.lines[phrase.id] == nil else {
      throw Failure("Recovered deletion did not persist")
    }
    host.endBroadcast(87)
    try await wait("storage recovery complete") { host.canSwitch && !reader.incoming.contains { $0.live } }
    print("Wire: failed save blocked a stale redaction, retry recovered and persisted without sign-in")
  }

  private func offlineBeforeDeparture(_ host:Pilot, _ reader:Pilot, room:String) async throws {
    reader.stop()
    let delayed = try PilotVault(api:"simulation",file:root.appendingPathComponent("before-edit"),key:keys[1])
    guard let old = delayed.store.lines.values.first(where:{ $0.room == room }), old.revision == 1 else {
      throw Failure("Missing offline fixture")
    }
    reader.connectFixture(endpoint,delayed,tokens[1],"")
    try await wait("offline reader after editor left") { reader.fixtureReady && !reader.syncing }
    guard reader.contentHeld(room), reader.needsVerification(room) == nil, reader.pendingSenders.isEmpty,
          reader.searchableLines(in:room).isEmpty, TranscriptSource.workspace(reader,room) == nil,
          reader.incoming.first(where:{ $0.id == room })?.title != "Trail review" else {
      throw Failure("An offline Mac presented the superseded phrase after its unverified editor left")
    }
    guard let latest = host.vault?.store.lines[old.id], latest.revision == 2 else { throw Failure("Missing edit") }
    host.redact(latest)
    try await wait("trusted redaction supersedes unverifiable update") {
      host.pendingCount == 0 && !reader.contentHeld(room) &&
        reader.vault?.isRedacted(room:room,id:old.id) == true && reader.searchableLines(in:room).isEmpty
    }
    print("Wire: departed editor held stale copy, later authorized redaction resolved it")
  }

  // Finish a long read after a newer redaction to its already-read first
  // page. Returning to that view must not be swallowed by the older read.
  private func changedDuringRead(host:Pilot, reader:Pilot, room:String) async throws {
    guard let first = host.searchableLines(in:room).min(by: {
      ($0.order ?? 0,$0.id) < ($1.order ?? 0,$1.id)
    }) else { throw Failure("Missing first page of recording") }
    try await fault("Reader","phrase","drop")
    host.correct(first,text:"Fixture replacement on the first page")
    try await wait("first revision committed") { host.pendingCount == 0 && host.vault?.store.lines[first.id]?.revision == 2 }
    try await fault("Reader","finalPage","drop")
    reader.refreshShared(room)
    try await wait("read first page") { reader.vault?.store.lines[first.id]?.revision == 2 && reader.syncing }
    try await fault("Reader","phrase","drop")
    host.redact(host.vault!.store.lines[first.id]!)
    try await wait("concurrent redaction") {
      host.pendingCount == 0 && host.vault?.isRedacted(room:room,id:first.id) == true
    }
    guard reader.syncing && reader.vault?.store.lines[first.id] != nil else {
      throw Failure("Did not interrupt a paginated refresh")
    }
    reader.becameActive(viewing:room)
    try await wait("redaction of an already-read page",seconds:6) {
      !reader.syncing && reader.vault?.isRedacted(room:room,id:first.id) == true &&
        !reader.searchableLines(in:room).contains { $0.id == first.id }
    }
    print("Wire: an in-flight read did not mask a newer redaction on the first page")
  }

  // Miss every reader callback for a complete recording while the TCP
  // connection stays up. The next presence check must discover the document.
  private func missingRoom(host:Pilot,reader:Pilot,text:(UInt64)->String) async throws {
    let peer = reader.roster!.me
    try await wait("idle reader") { host.canShare && !reader.syncing && reader.roster?.rooms.isEmpty == true }
    try await fault("Reader","rooms","drop")
    try await fault("Reader","phrase","drop")
    try await fault("Reader","workspace","drop")
    host.beginHosted([peer],title:"Short meeting",local:8)
    try await wait("short recording") { host.broadcasting == 8 }
    let short = host.roster!.joined!.id
    host.publishLocal(8,text:text(88),onset:st_ms(),recordID:88)
    host.endBroadcast(8)
    try await wait("missed entire recording") { host.canSwitch && host.pendingCount == 0 }
    guard !reader.incoming.contains(where:{ $0.id == short }) else { throw Failure("Incomplete drop fixture") }
    reader.becameActive(viewing:nil)
    try await wait("inbox after return") { reader.roster?.version == host.roster?.version && !reader.syncing }
    guard reader.incoming.contains(where:{ $0.id == short && !$0.live }),
          reader.searchableLines(in:short).map(\.text) == [text(88)] else {
      throw Failure("A complete Steno was missing after returning to a connected workspace")
    }
    // Switch away and back again while a change to the open transcript
    // is lost. Repeated foreground events should still recover the last one.
    guard let line = host.vault?.store.lines.values.first(where:{ $0.room == short }) else {
      throw Failure("Missing short recording on the recorder")
    }
    try await fault("Reader","phrase","drop")
    host.redact(line)
    try await wait("redaction while reading another app") {
      host.pendingCount == 0 && host.vault?.isRedacted(room:short,id:line.id) == true
    }
    guard reader.searchableLines(in:short).first?.id == line.id else { throw Failure("Incomplete redaction drop") }
    for _ in 0..<5 { reader.becameActive(viewing:nil) }
    reader.becameActive(viewing:short)
    try await wait("missed redaction on rapid app return",seconds:5) {
      reader.vault?.isRedacted(room:short,id:line.id) == true && !reader.syncing
    }
    guard reader.searchableLines(in:short).isEmpty else { throw Failure("Still searchable after a rapid return") }
    print("Wire: repeated foreground events recovered an offline redaction in the last visible transcript")
    // A phrase can also arrive before any Live badge. Restore the room
    // from the roster rather than treating a new utterance as saved history.
    try await fault("Reader","rooms","drop")
    host.beginHosted([peer],title:"Already speaking",local:9)
    try await wait("live with no Start callback") { host.broadcasting == 9 }
    let live = host.roster!.joined!.id
    host.publishLocal(9,text:text(89),onset:st_ms(),recordID:89)
    try await wait("repair live indicator",seconds:4) {
      reader.incoming.contains { $0.id == live && $0.live && $0.title == "Already speaking" }
    }
    host.endBroadcast(9)
    try await wait("repaired recording complete") {
      host.canSwitch && !reader.syncing && reader.incoming.contains { $0.id == live && !$0.live }
    }
    print("Wire: missed meeting recovered on return, first phrase restored missing Live badge")
  }

  func run() async throws {
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer {
      for device in devices { device.stop() }
      try? FileManager.default.removeItem(at:root)
    }
    let host = devices[0], reader = devices[1], visitor = devices[2]
    let text:(UInt64)->String = { id in
      let body = "Fixture phrase \(id)"
      // A cluster of near-limit rows exercises the byte boundary inside a page.
      return id >= 1040 ? body + String(repeating:" testing the next crossing",count:94) : body
    }
    host.canShareLocal = { id,value in value == text(id) }
    host.deliverySource = { id in text(id) }
    var local = [UInt64:String]()
    host.didReviseLocal = { id,value in local[id] = value; return true }
    let start = ContinuousClock.now
    do {
      _ = try await signIn("Cancel")
      throw Failure("Browser denial left a signed-in session")
    } catch PilotError.cancelled {
      guard start.duration(to:.now) < .seconds(3) else { throw Failure("Browser cancellation was slow") }
    }
    for name in names { tokens.append(try await signIn(name)) }
    try await connect(0,code:fingerprint("fixture"))
    if ProcessInfo.processInfo.environment["STENO_WIRE_LEGACY"] != "1" {
      guard host.roster?.me == fingerprint("simulation:fixture-0") else { throw Failure("Account mismatch") }
    }
    print("Wire: sign-in cancellation, native callback and three local identity exchanges")
    try await invite(1)
    try await invite(2)
    try await wait("all members") { devices.allSatisfy { $0.roster?.members.count == 3 } }
    let recorder = host.roster!.me, peer = reader.roster!.me
    host.verify(host.roster!.member(peer)!)
    host.beginHosted([peer],title:"Loopback fixture",local:1)
    try await wait("live before first speech") { host.broadcasting == 1 && reader.incoming.first?.live == true }
    let room = host.roster!.joined!.id
    host.publishLocal(1,text:text(10),onset:st_ms(),recordID:10)
    try await wait("unverified hold") { host.pendingCount == 0 && reader.pendingSenders.contains(recorder) }
    guard reader.vault!.store.lines.isEmpty else { throw Failure("Unverified text shown") }
    reader.verify(reader.roster!.member(recorder)!)
    try await wait("first phrase") { reader.vault?.store.lines.count == 1 }
    for id in UInt64(11)...22 { host.publishLocal(1,text:text(id),onset:st_ms(),recordID:id) }
    host.endBroadcast(1)
    try await wait("drain and close",seconds:20) {
      host.pendingCount == 0 && host.roster?.joined == nil && reader.incoming.first?.live == false &&
        reader.vault?.store.lines.count == 13
    }
    guard visitor.incoming.isEmpty && visitor.vault!.store.lines.isEmpty && !devices.contains(where:{ $0.mic.active })
      else { throw Failure("Unrelated member or mic affected") }
    print("Wire: private invitation, verification hold, encrypted delivery, isolated third client, ordered Stop")
    let first = reader.vault!.store.lines.values.first { $0.room == room && $0.text == text(10) }!
    reader.correct(first,text:"Fixture replacement")
    try await wait("edit") { local[10] == "Fixture replacement" && reader.pendingCount == 0 }
    reader.stop()
    host.redact(host.vault!.store.lines[first.id]!)
    try await wait("offline redaction") { host.pendingCount == 0 && local[10] == nil }
    if host.roster?.scopedSync == 1 {
      // A dropped first page widens the gap between sign-in and reconciliation.
      // The local copy still contains text a peer has already removed.
      try await fault("Reader","documents","drop")
      let store = try PilotVault(api:"simulation",file:root.appendingPathComponent(names[1]),key:keys[1])
      reader.connectFixture(endpoint,store,tokens[1],"")
      try await wait("initial inbox read") { reader.roster?.subscribed == true && reader.syncing }
      guard reader.vault?.store.lines[first.id] != nil, reader.restoringReader,
            reader.incoming.isEmpty, reader.sharedLibrary.isEmpty, reader.searchableLines().isEmpty,
            TranscriptSource.workspace(reader,room) == nil else {
        throw Failure("The library exposed a stale shared transcript before applying offline changes")
      }
      try await wait("replayed inbox read") { reader.fixtureReady && !reader.syncing }
      guard reader.incoming.contains(where:{ $0.id == room }) else { throw Failure("Room stayed hidden") }
      print("Wire: offline changes applied before restoring the shared library")
    } else {
      try await connect(1)
    }
    guard reader.vault!.isRedacted(room:room,id:first.id), reader.vault!.store.lines.count == 12 else {
      throw Failure("Reconnection missed a tombstone")
    }
    print("Wire: correction, offline redaction, multi-page reconciliation")

    host.beginHosted([peer],title:"Second pass",local:2)
    try await wait("second live") { host.broadcasting == 2 && reader.incoming.contains { $0.live } }
    let second = host.roster!.joined!.id
    try await fault("Reader","phrase","drop")
    host.publishLocal(2,text:text(40),onset:st_ms(),recordID:40)
    host.publishLocal(2,text:text(41),onset:st_ms(),recordID:41)
    host.endBroadcast(2)
    try await wait("recovery after silent drop",seconds:6) {
      host.roster?.joined == nil && host.pendingCount == 0 &&
        !reader.incoming.contains { $0.live } && reader.vault?.store.lines.values.filter { $0.room == second }.count == 2
    }
    print("Wire: missed live push recovered on Stop")
    // A 0.2.19 workspace accepts no additional JSON fields. On that relay a
    // lost receipt requires a new subscription, never an optimistic repost.
    if host.roster?.scopedSync != 1 {
      guard ProcessInfo.processInfo.environment["STENO_WIRE_LEGACY"] == "1" else {
        throw Failure("New relay didn't advertise scoped sync")
      }
      host.beginHosted([peer],title:"Legacy",local:3)
      try await wait("legacy start") { host.broadcasting == 3 }
      try await fault("Author","phrase","drop")
      host.publishLocal(3,text:text(50),onset:st_ms(),recordID:50)
      try await wait("legacy reconnect",seconds:15) {
        host.fixtureReady && host.canSwitch && host.broadcasting == nil && host.roster?.interrupted == nil &&
          host.pendingCount == 0 && host.vault?.store.lines.values.contains { $0.text == text(50) } == true
      }
      guard reader.vault?.store.lines.values.filter({$0.text == text(50)}).count == 1 else {
        throw Failure("Legacy delivery not unique")
      }
      print("Wire: prior relay accepted legacy messages, missing receipt recovered with private capture")
      return
    }

    try await wait("reconciliation finished") { !reader.syncing }
    try await changedDuringRead(host:host,reader:reader,room:room)
    try await fault("Author","phrase","drop")
    try await fault("Reader","phrase","repeat")
    host.beginHosted([peer],title:"Delayed receipts",local:3)
    try await wait("third live") { host.broadcasting == 3 && reader.incoming.contains { $0.live } }
    let third = host.roster!.joined!.id
    let before = reader.documentRevision
    host.publishLocal(3,text:text(50),onset:st_ms(),recordID:50)
    try await wait("retry without losing recording") { host.pendingCount == 0 && host.broadcasting == 3 }
    guard reader.documentRevision == before + 1 else { throw Failure("Duplicate changed the document twice") }
    try await fault("DynamoDB","TransactWriteItems","conflict")
    host.publishLocal(3,text:text(51),onset:st_ms(),recordID:51)
    try await wait("receipt after contention") { host.pendingCount == 0 }
    guard host.broadcasting == 3, host.issue.isEmpty,
          host.vault?.store.lines.values.contains(where:{ $0.text == text(51) }) == true else {
      throw Failure("A transient transaction conflict discarded a phrase")
    }
    try await fault("DynamoDB","TransactWriteItems","capacity")
    host.publishLocal(3,text:text(52),onset:st_ms(),recordID:52)
    try await wait("recovered from capacity pressure") {
      host.broadcasting == 3 && host.pendingCount == 0 &&
      reader.vault?.store.lines.values.contains { $0.text == text(52) } == true
    }
    guard host.issue.isEmpty && reader.documentRevision == before + 3 else {
      throw Failure("Incorrect delivery after retry")
    }
    print("Wire: transaction contention and throttling recover without losing a phrase or ending the recording")
    try await fault("Author","send:phrase","throttle")
    host.publishLocal(3,text:text(53),onset:st_ms(),recordID:53)
    try await wait("gateway overload during speech",seconds:5) {
      host.broadcasting == 3 && host.pendingCount == 0 && reader.documentRevision == before+4
    }
    try await fault("Reader","send:documents","throttle")
    reader.refreshShared(third)
    try await wait("gateway overload while opening a transcript",seconds:5) {
      reader.fixtureReady && !reader.syncing && reader.issue.isEmpty
    }
    print("Wire: one identical retry after gateway rejection, recorder and reader both kept their sessions")
    host.endBroadcast(3)
    try await wait("repeated push") {
      host.roster?.joined == nil && !reader.incoming.contains { $0.live } && !reader.syncing &&
      reader.vault?.store.lines.values.filter { $0.room == third }.count == 4
    }
    print("Wire: lost receipt retried while live, duplicate push applied once")
    let line = host.vault!.store.lines.values.first { $0.room == third && $0.text == text(51) }!
    try await fault("Reader","phrase","drop")
    host.correct(line,text:"Fixture replacement")
    try await wait("edit committed") { host.pendingCount == 0 && local[51] == "Fixture replacement" }
    try await fault("Reader","documents","drop")
    reader.refreshShared(third)
    try await wait("dropped edit on reopen") { reader.vault?.store.lines[line.id]?.text == "Fixture replacement" && !reader.syncing }
    print("Wire: opening a shared transcript catches a lost edit after a dropped reconciliation page")

    try await fault("Author","workspace","drop")
    host.beginHosted([peer],title:"Quiet room",local:4)
    try await wait("Start despite missing workspace acknowledgment",seconds:5) { host.broadcasting == 4 }
    try await fault("Author","workspace","drop")
    host.endBroadcast(4)
    try await wait("lost Stop acknowledgment",seconds:5) { host.fixtureReady && host.roster?.joined == nil && host.canSwitch }
    print("Wire: missed Start and Stop replies recovered without a second recording")

    try await missingRoom(host:host,reader:reader,text:text)
    host.beginHosted([peer],title:"Interrupted",local:5)
    try await wait("fifth live") { host.broadcasting == 5 && reader.incoming.contains { $0.live } }
    let interrupted = host.roster!.joined!.id
    try await fault("Author","phrase","close")
    for id in UInt64(60)...63 { host.publishLocal(5,text:text(id),onset:st_ms(),recordID:id) }
    try await wait("loss detected") { host.broadcasting == nil }
    host.publishLocal(5,text:text(64),onset:st_ms(),recordID:64)
    try await wait("resume only previously queued phrases",seconds:15) {
      host.fixtureReady && host.roster?.interrupted == nil && host.roster?.joined == nil && host.pendingCount == 0 &&
        reader.vault?.store.lines.values.filter { $0.room == interrupted }.count == 4 && !reader.syncing
    }
    host.publishLocal(5,text:text(65),onset:st_ms(),recordID:65)
    for app in [host,reader] {
      guard let vault = app.vault, !app.mic.active, app.broadcasting == nil, app.pendingCount == 0,
            Set(vault.store.lines.values.filter { $0.room == interrupted }.map(\.text)) == Set((60...63).map { text(UInt64($0)) })
        else { throw Failure("Unexpected shared speech or duplicate after connection loss") }
    }
    print("Wire: writer transport interrupted, queued changes recovered, subsequent speech private")

    let contested = host.vault!.store.lines.values.first { $0.room == interrupted && $0.text == text(61) }!
    let stale = reader.vault!.store.lines[contested.id]!
    host.correct(contested,text:"First proposal")
    reader.correct(stale,text:"Second proposal")
    try await wait("concurrent correction") {
      host.pendingCount == 0 && reader.pendingCount == 0 && host.awaiting.isEmpty && reader.awaiting.isEmpty &&
        !host.syncing && !reader.syncing && host.vault?.store.lines[contested.id]?.revision == 2 &&
        reader.vault?.store.lines[contested.id]?.text == host.vault?.store.lines[contested.id]?.text
    }
    let winner = host.vault!.store.lines[contested.id]!
    guard ["First proposal","Second proposal"].contains(winner.text), local[61] == winner.text,
          [host,reader].filter({ $0.issue.contains("changed") }).count == 1 else {
      throw Failure("Concurrent writers did not agree on the winning edit")
    }
    host.issue = ""; reader.issue = ""
    try await fault("Reader","phrase","drop")
    host.redact(winner)
    try await wait("author redaction") { host.pendingCount == 0 && local[61] == nil }
    reader.correct(reader.vault!.store.lines[contested.id]!,text:"Superseded edit")
    try await wait("stale client sees final redaction") {
      reader.pendingCount == 0 && !reader.syncing && reader.vault?.isRedacted(room:interrupted,id:contested.id) == true
    }
    guard reader.issue.contains("changed") else { throw Failure("No conflict feedback for the stale editor") }
    print("Wire: concurrent edits converge, stale correction cannot replace redacted text")

    host.beginHosted([peer],title:"Reconnect reader",local:6)
    try await wait("sixth live") { host.broadcasting == 6 && reader.incoming.contains { $0.live } }
    let sixth = host.roster!.joined!.id
    try await fault("Reader","phrase","close")
    try await fault("Reader","documents","repeat")
    host.publishLocal(6,text:text(71),onset:st_ms(),recordID:71)
    try await wait("reader reconnecting") { reader.reconnecting }
    guard reader.keepReaderOpen(sixth), reader.searchableLines().isEmpty,
          reader.roster == nil && !reader.mic.active else { throw Failure("Lost place or stale access during reconnect") }
    // The pre-subscription directory omits live rooms. Losing the second
    // snapshot used to strand a reader in a transcript marked as finished.
    try await fault("Reader","rooms","drop")
    host.publishLocal(6,text:text(72),onset:st_ms(),recordID:72)
    try await wait("reader reopens active room",seconds:12) {
      host.broadcasting == 6 && reader.fixtureReady && !reader.syncing &&
        reader.incoming.contains { $0.id == sixth && $0.live } &&
        reader.vault?.store.lines.values.filter { $0.room == sixth }.count == 2
    }
    try await fault("Reader","workspace","drop")
    host.endBroadcast(6)
    try await wait("recorder ended") { host.canSwitch }
    guard reader.roster?.rooms.contains(where:{ $0.id == sixth }) == true else { throw Failure("Lost Stop fixture failed") }
    reader.refreshShared(sixth)
    try await wait("room status repaired") { reader.fixtureReady && reader.roster?.rooms.isEmpty == true && !reader.syncing }
    print("Wire: reconnect to a live room, duplicate page ignored, stale Live badge cleared")

    let editedRoom = try await firstReadAfterStop(host:host,reader:reader,visitor:visitor,text:text)
    for client in devices {
      for member in client.roster!.members where member.id != client.roster!.me && client.vault?.verified(member) != true {
        client.verify(member)
      }
    }
    try await wait("verified changes") { devices.allSatisfy { !$0.syncing && $0.pendingSenders.isEmpty } }
    let extra = visitor.roster!.me
    host.beginHosted([peer],title:"One",local:80)
    visitor.beginHosted([peer],title:"Two",local:81)
    try await wait("two simultaneous rooms") {
      host.broadcasting == 80 && visitor.broadcasting == 81 && reader.incoming.filter { $0.live }.count == 2
    }
    visitor.canShareLocal = { id,value in value == text(id) }
    host.publishLocal(80,text:text(90),onset:st_ms(),recordID:90)
    visitor.publishLocal(81,text:text(91),onset:st_ms(),recordID:91)
    try await wait("two live transcripts") { Set(reader.incoming.filter { $0.live }.map(\.title)) == ["One","Two"] }
    host.endBroadcast(80)
    try await wait("one ended and one live") { host.canSwitch && reader.incoming.filter { $0.live }.map(\.title) == ["Two"] }
    guard !host.sharedLibrary.contains(where:{ $0.title == "Two" }) &&
          !visitor.sharedLibrary.contains(where:{ $0.title == "One" }) else { throw Failure("Room isolation failed") }
    visitor.endBroadcast(81)
    try await wait("both ended") { visitor.canSwitch && !reader.incoming.contains { $0.live } && !reader.syncing }
    print("Wire: independent recorders, one passive reader, two isolated live transcripts")

    if ProcessInfo.processInfo.environment["STENO_WIRE_BENCH"] == "1" {
      reader.stop()
      host.beginHosted([peer],title:"Offline backlog",local:99)
      try await wait("backlog live") { host.broadcasting == 99 }
      let room = host.roster!.joined!.id
      let sent = ContinuousClock.now
      host.publishLocal(99,text:text(1000),onset:st_ms(),recordID:1000)
      try await wait("first receipt") { host.pendingCount == 0 }
      let firstReceipt = sent.duration(to:.now)
      for id in UInt64(1001)...1059 {
        host.publishLocal(99,text:text(id),onset:st_ms(),recordID:id)
      }
      host.endBroadcast(99)
      guard host.permitsLocalStart && !host.canShare && !host.canSwitch else {
        throw Failure("Draining transcript should not block a private recording")
      }
      try await wait("offline backlog committed",seconds:45) { host.canSwitch && host.pendingCount == 0 }
      let began = ContinuousClock.now
      try await connect(1)
      let elapsed = began.duration(to:.now)
      let received = reader.vault!.store.lines.values.filter { $0.room == room }
      guard Set(received.map(\.text)) == Set((1000...1059).map { text(UInt64($0)) }) else {
        throw Failure("Missing text at large page boundary")
      }
      let start = ContinuousClock.now
      reader.refreshShared(room)
      try await wait("scoped refresh",seconds:15) { !reader.syncing }
      print("Wire benchmark: first receipt \(firstReceipt), offline catch-up \(elapsed), scoped check \(start.duration(to:.now))")
    }

    try await fault("Gateway","deliveries","barrier")
    host.beginHosted([peer,extra],title:"Three readers",local:7)
    try await wait("shared with two readers") {
      host.broadcasting == 7 && reader.incoming.contains { $0.live } && visitor.incoming.contains { $0.live }
    }
    let seventh = host.roster!.joined!.id
    host.publishLocal(7,text:text(80),onset:st_ms(),recordID:80)
    try await wait("three copies") { devices.allSatisfy { $0.vault?.store.lines.values.contains { $0.room == seventh } == true } }
    let common = visitor.vault!.store.lines.values.first { $0.room == seventh }!
    let link = try SharedSnapshot(visitor,room:seventh,live:true)
    _ = try link.payload()
    guard let target = host.roster!.member(extra), let removal = host.reviewRemoval(target),
          host.reviewRemoval(host.roster!.member(recorder)!) == nil,
          reader.reviewRemoval(target) == nil else { throw Failure("Removal available to the wrong member") }
    try await fault("Author","workspace","drop")
    host.removeMember(removal)
    guard host.removing?.id == extra && !host.canSwitch && host.reviewRemoval(target) == nil else {
      throw Failure("Duplicate removal allowed")
    }
    try await wait("reader removed from live transcript") {
      host.removing == nil && host.broadcasting == nil && host.roster?.joined == nil && visitor.roster == nil && !visitor.connecting &&
        reader.roster?.rooms.isEmpty == true && !reader.syncing
    }
    guard (try? link.payload()) == nil && visitor.issue.contains("access") else { throw Failure("Old session remained active") }
    host.publishLocal(7,text:text(81),onset:st_ms(),recordID:81)
    guard host.pendingCount == 0 else { throw Failure("Recorder kept publishing after a roster change") }
    reader.redact(reader.vault!.store.lines[common.id]!)
    try await wait("redact after a reader is removed") {
      reader.pendingCount == 0 && host.vault?.isRedacted(room:seventh,id:common.id) == true
    }
    guard local[80] == nil && !devices.contains(where:{ $0.mic.active }) else { throw Failure("Local data diverged") }
    print("Wire: membership removal ends sharing, revokes live links and still permits redaction")

    try await offlineBeforeDeparture(host,reader,room:editedRoom)
    let replacementKey = SymmetricKey(size:.bits256)
    let clean = try PilotVault(api:"simulation",file:root.appendingPathComponent("replacement"),key:replacementKey)
    visitor.connectFixture(endpoint,clean,tokens[2],issued[2]!)
    try await wait("one-use invite remains spent") { !visitor.connecting }
    guard visitor.roster == nil && !visitor.issue.isEmpty else { throw Failure("Reused an old invite") }
    var fresh:String?
    host.fixtureInvite = { fresh = WorkspaceInvite($0)?.code }
    host.invite()
    try await wait("repeat invitation") { fresh != nil }
    visitor.connectFixture(endpoint,clean,tokens[2],fresh!)
    try await wait("new enrollment") { visitor.fixtureReady && host.roster?.members.count == 3 }
    guard visitor.roster?.me == extra && visitor.vault!.store.lines.isEmpty &&
      visitor.vault!.store.tombstones?.isEmpty != false &&
      host.vault?.verified(host.roster!.member(extra)!) == false else {
      throw Failure("New enrollment inherited grants from an earlier one")
    }
    let changed = host.roster!.member(extra)!
    guard host.verificationBlock(changed) != nil && !host.verify(changed) &&
          host.audience([extra]) == nil && host.vault?.verified(target) == true else {
      throw Failure("A different Mac inherited a device verification")
    }
    host.removeMember(removal)
    guard host.removing == nil && host.issue.contains("workspace changed") &&
          host.reviewRemoval(target) == nil && visitor.fixtureReady else {
      throw Failure("Old confirmation could affect a new membership")
    }
    host.issue = ""
    print("Wire: lost removal confirmation recovered, old invite spent, fresh membership isolated")

    let copy = root.appendingPathComponent("replacement-session")
    try FileManager.default.copyItem(at:root.appendingPathComponent("replacement"),to:copy)
    let replacement = Pilot()
    defer { replacement.stop() }
    replacement.connectFixture(endpoint,try PilotVault(api:"simulation",file:copy,key:replacementKey),tokens[2],"")
    try await wait("replaced session") { replacement.fixtureReady && visitor.roster == nil && !visitor.connecting }
    guard visitor.issue.contains("session ended") else { throw Failure("Replaced session did not stop") }
    // A callback may be lost even if a socket still answers pings. Returning
    // to Steno must notice the old session was superseded, without retrying.
    try await fault("Visitor","accessEnded","drop")
    visitor.connectFixture(endpoint,clean,tokens[2],"")
    try await wait("current session restored") { visitor.fixtureReady }
    guard replacement.fixtureReady else { throw Failure("Session replacement drop was not simulated") }
    replacement.becameActive(viewing:nil)
    try await wait("stale socket rejected") { replacement.roster == nil && !replacement.connecting }
    guard !replacement.reconnecting, visitor.fixtureReady else { throw Failure("Session replacement loop") }
    try await fault("Visitor","workspace","close")
    visitor.send(["action":"sync"])
    try await wait("disconnect before retry") { visitor.reconnecting }
    visitor.stop()
    try await Task.sleep(for:.milliseconds(650))
    guard visitor.roster == nil && !visitor.connecting && !visitor.reconnecting else {
      throw Failure("Explicit disconnect was undone by a pending retry")
    }
    print("Wire: session replacement and explicit disconnect cancel future retries")
    try await expiredLogin(host,reader,peer,text)
    try await unavailableStore(host,reader,peer,text)
  }
}
