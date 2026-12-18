import Foundation
import CryptoKit

// Production codecs and mic callbacks, disposable encrypted stores, scripted identities.
// No HTTP server, Keychain access or real input devices are required.
@MainActor final class PilotCheck {
  let sender = Pilot(), reader = Pilot(), third = Pilot()
  let engine = Process(), requests = Pipe(), replies = Pipe()
  private var outbox: [[String:Any]] = []
  private var outstanding = 0
  private var buffer = Data()
  private func roundTrip(_ request: [String:Any], rejected: Bool = false, drop:String? = nil) throws {
    let bytes = try JSONSerialization.data(withJSONObject:request)
    precondition(!String(decoding:bytes,as:UTF8.self).contains("Private phrase"))
    try requests.fileHandleForWriting.write(contentsOf:bytes + Data([10]))
    while !buffer.contains(10) {
      let part = replies.fileHandleForReading.availableData
      precondition(!part.isEmpty,"Relay fixture ended early")
      buffer.append(part)
    }
    let end = buffer.firstIndex(of:10)!
    let result = try JSONSerialization.jsonObject(with:buffer.prefix(upTo:end)) as! [String:Any]
    buffer.removeSubrange(...end)
    outstanding = result["pending"] as! Int
    if rejected { precondition(result["frames"] is NSNull);return }
    guard let frames = result["frames"] as? [[Any]] else { fatalError("Unexpected rejection") }
    for frame in frames {
      let recipient = frame[0] as! String
      if recipient == drop { continue }
      let pilot = recipient == "a" ? sender : recipient == "c" ? third : reader
      try pilot.receiveFixture(JSONSerialization.data(withJSONObject:frame[1]))
    }
  }
  private func flush() throws {
    var count = 0
    while !outbox.isEmpty {
      count += 1
      precondition(count < 80,"No forward progress")
      try roundTrip(outbox.removeFirst())
    }
  }
  static func stage(_ pilot:Pilot,folder:URL) throws {
    var stores = try (0...2).map { index in
      try PilotVault(api:"fixture",file:folder.appendingPathComponent("test-\(index)"),key:SymmetricKey(size:.bits256))
    }
    let people = ["Alex Morgan","Maya Chen","Leo Rivera"].enumerated().map {
      PilotMember(id:String($0.offset),name:$0.element,key:stores[$0.offset].publicKey)
    }
    let ids = people.map(\.id)
    let room = PilotRoom(room:"hills",readers:ids,joined:ids)
    let roster = PilotRoster(version:1,me:"0",owner:true,members:people,rooms:[room])
    func capture(_ source:Int,_ offset:Double,_ text:String) -> PilotLine {
      PilotLine(nonce:freshCode(),room:room.id,sender:ids[source],text:text,
                date:Date(timeIntervalSince1970:1700000000+offset),readers:ids)
    }
    let phrase = "Can we meet by the lake?"
    let original = capture(0,0,phrase)
    let duplicate = capture(1,0.65,"Can we meet by the lake.")
    let pair = SharedSpeech(lines:[duplicate,original],room:room.id,roster:roster)
    precondition(pair.rows.count == 1 && pair.rows.first?.display == "" && pair.originals.allSatisfy { $0.display.isEmpty })
    precondition(pair.originals.count == 2 && !TranscriptCopy.text(pair.rows).contains(people[1].name))
    for other in [capture(0,0.6,phrase),capture(1,4,phrase),capture(1,1,"Can we meet by the gate?")] {
      precondition(SharedSpeech(lines:[original,other],room:room.id,roster:roster).rows.count == 2)
    }
    let short = [capture(0,1,"Yes"),capture(1,1.1,"Yes")]
    precondition(SharedSpeech(lines:short,room:room.id,roster:roster).rows.count == 2)
    for i in stores.indices {
      try stores[i].identify(PilotRoster(version:1,me:ids[i],owner:i==0,members:people,rooms:[room]))
      for j in stores.indices where j != i { try stores[i].trust(people[j]) }
    }
    for (i,phrase) in Room.opening.enumerated() {
      let who = phrase.1 == "Leo" ? 2 : phrase.1 == "Maya" ? 1 : 0
      let line = PilotLine(nonce:String(i),room:room.id,sender:ids[who],text:phrase.2,
                           date:Date(timeIntervalSince1970:1700000000+Double(phrase.0)),readers:ids)
      let sealed = try stores[who].send(line,to: PilotRoster(version:1,me:ids[who],owner:who==0,members:people,rooms:[room]))
      if who != 0 {
        let packet = PilotPacket(id:line.id,room:room.id,sender:line.sender,recipient:"0",sealed:sealed["0"]!)
        try stores[0].receive(packet,from:people[who])
      }
    }
    let groups = ReaderGroup.recent(Array(stores[0].store.lines.values),roster:roster)
    precondition(groups.count == 1 && groups[0].id == ["1","2"])
    precondition(groups[0] == ReaderGroup(["2","0","1"],excluding:"0"))
    precondition(groups[0] != ReaderGroup(["0","1"],excluding:"0"))
    pilot.useFixture(stores[0])
    pilot.transport = { _ in preconditionFailure("The display must not publish") }
    var frame = try JSONSerialization.jsonObject(with:JSONEncoder().encode(roster)) as! [String:Any]
    frame["type"] = "workspace"
    try pilot.receiveFixture(JSONSerialization.data(withJSONObject:frame))
  }

  private let senderKey = SymmetricKey(size:.bits256)
  private let readerKey = SymmetricKey(size:.bits256)
  private func startClients(_ folder:URL) throws {
    engine.executableURL = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
      .appendingPathComponent("infra/relay/target/debug/examples/rehearsal")
    engine.standardInput = requests
    engine.standardOutput = replies
    try engine.run()
    sender.useFixture(try PilotVault(api:"fixture",file:folder.appendingPathComponent("a"),key:senderKey))
    reader.useFixture(try PilotVault(api:"fixture",file:folder.appendingPathComponent("b"),key:readerKey))
    sender.transport = { [weak self] op in self?.outbox.append(["socket":"a","command":op]) }
    reader.transport = { [weak self] op in self?.outbox.append(["socket":"b","command":op]) }
    try roundTrip(["op":"connect","socket":"a","name":"Maya","key":sender.vault!.publicKey,"invite":fingerprint("fixture")])
    let join = ["op":"connect","socket":"b","name":"Leo","key":reader.vault!.publicKey]
    try roundTrip(join,rejected:true)
    let code = freshCode()
    sender.send(["action":"invite","digest":fingerprint(code)])
    try flush()
    try roundTrip(join.merging(["invite":code]){_,x in x})
  }
  func oneRecorder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    try startClients(folder)
    defer { try? requests.fileHandleForWriting.close(); engine.waitUntilExit() }
    let me = sender.roster!.me, peer = reader.roster!.me
    sender.verify(sender.roster!.member(peer)!)
    reader.verify(reader.roster!.member(me)!)
    try flush()
    precondition(sender.roster?.documents == 1 && reader.roster?.retentionDays == 30)
    let now = UInt64(Date().timeIntervalSince1970 * 1000)
    func record(_ n:UInt64, parent:UInt64 = 8, removed:Bool = false, kind:String = "phrase") -> Record {
      Record(id:n,parent:parent,kind:kind,text:"Private phrase \(n)",
        unixMS:now-100000+n,ms:n,removed:removed,preview:nil,people:nil,markCount:nil,bookmarked:nil)
    }
    sender.canShareLocal = { id,text in text == "Private phrase \(id)" }
    let history = (10...19).reversed().map { record(UInt64($0)) }
      + [record(20,parent:9),record(21,removed:true),record(22,kind:"note")]
    sender.beginHosted([peer],title:"Field review",local:8,history:history)
    precondition(sender.broadcasting == nil)
    sender.publishLocal(8,text:"Private phrase 23",onset:st_ms(),recordID:23)
    sender.publishLocal(7,text:"Private phrase 24",onset:st_ms())
    try flush()
    precondition(sender.broadcasting == 8 && !sender.mic.active && !reader.mic.active)
    precondition(reader.roster?.rooms.count == 1 && reader.roster?.joined == nil)
    let live = reader.roster!.rooms[0]
    precondition(live.recorder == me && sender.awaiting.isEmpty)
    let lines = reader.vault!.store.lines.values
    let snapshot = try SharedSnapshot(reader,room:live.id,live:true)
    _ = try snapshot.payload()
    precondition(lines.count == 11 && lines.allSatisfy { $0.title == "Field review" && $0.revision == 1 })
    precondition(!String(decoding:try! JSONEncoder().encode(Array(lines)),as:UTF8.self).contains("\"source\""))
    let first = lines.min { $0.date < $1.date }!
    precondition(first.text == "Private phrase 10" && first.order == history[9].unixMS)
    precondition(reader.vault?.store.localRecordIDs == nil)
    reader.enter(live,withMic:true)
    try flush()
    let joined = reader.roster!.joined!
    precondition(!reader.takeMicRequest(for:joined))
    reader.contribute(joined)
    precondition(!reader.mic.active && !reader.canUnmute(joined))
    let readerLogin = ["op":"connect","socket":"b","name":"Leo","key":reader.vault!.publicKey]
    try roundTrip(["op":"disconnect","socket":"b"])
    reader.stop()
    for i:UInt64 in 25...30 {
      sender.publishLocal(8,text:"Private phrase \(i)",onset:st_ms(),recordID:i)
    }
    sender.endBroadcast(8)
    sender.publishLocal(8,text:"Private phrase 31",onset:st_ms())
    precondition(sender.leaving && sender.awaiting.count == 6 && outbox.count == 1)
    try flush()
    precondition(sender.broadcasting == nil && sender.awaiting.isEmpty && sender.roster!.rooms.isEmpty)
    precondition(sender.vault?.store.lines.count == 17)
    reader.useFixture(try PilotVault(api:"fixture",file:folder.appendingPathComponent("b"),key:readerKey))
    try roundTrip(readerLogin)
    try flush()
    precondition(reader.vault?.store.lines.count == 17 && (try? snapshot.payload()) == nil)
    var changedRooms: [String] = []
    sender.didChangeDocument = { changedRooms.append($0) }
    var updates: [(UInt64,String?)] = []
    sender.didReviseLocal = { updates.append(($0,$1)); return true }
    // Both clients submit the same base before seeing each other's change.
    reader.correct(first,text:"Correction")
    sender.correct(first,text:"Stale")
    precondition(outbox.count == 2)
    try flush()
    precondition(sender.issue.contains("changed") && sender.awaiting.isEmpty)
    precondition(sender.vault!.store.lines[first.id]?.text == "Correction")
    precondition(updates.count == 1 && updates[0].0 == 10 && updates[0].1 == "Correction")
    let senderLogin = ["op":"connect","socket":"a","name":"Maya","key":sender.vault!.publicKey]
    try roundTrip(["op":"disconnect","socket":"a"])
    sender.stop()
    reader.redact(reader.vault!.store.lines[first.id]!)
    try flush()
    precondition(reader.vault!.store.lines[first.id] == nil)
    sender.useFixture(try PilotVault(api:"fixture",file:folder.appendingPathComponent("a"),key:senderKey))
    try roundTrip(senderLogin)
    try flush()
    precondition(sender.vault!.store.lines[first.id] == nil && sender.vault!.store.lines.count == 16)
    precondition(updates.count == 2 && updates[1].0 == 10 && updates[1].1 == nil)
    precondition(sender.vault!.store.pendingLocal?.isEmpty == true)
    precondition(changedRooms == [live.id,live.id])
    // One recorder stays live while the other independently shares to the
    // same readers. Stop before approval still drains the requested backfill.
    reader.beginHosted([me],title:"Unrelated recording",local:9)
    try flush()
    sender.canShareLocal = { id,_ in id != 32 }
    sender.beginHosted([peer],title:"Closing",local:11,history:[31,32,33].map { record($0,parent:11) })
    sender.endBroadcast(11)
    sender.publishLocal(11,text:"Private phrase 34",onset:st_ms(),recordID:34)
    try flush()
    precondition(sender.issue.contains("Skipped") && sender.awaiting.isEmpty)
    precondition(reader.broadcasting == 9 && sender.roster?.joined == nil)
    let closing = reader.vault!.store.lines.values.filter { $0.title == "Closing" }
    precondition(Set(closing.map(\.text)) == ["Private phrase 31","Private phrase 33"])
    reader.endBroadcast(9)
    try flush()
    precondition(sender.roster?.rooms.isEmpty == true)
    let saved = Record(id:41,parent:nil,kind:"session",text:"Saved trip",
      unixMS:now-9000,ms:8000,removed:false,preview:nil,people:nil,markCount:nil,bookmarked:nil)
    sender.shareFinished([peer],item:saved,history:[record(32,parent:41)])
    precondition(sender.entering == nil && !sender.issue.isEmpty)
    sender.shareFinished([peer],item:saved,history:[record(42,parent:41),record(43,parent:41)])
    try flush()
    let received = reader.vault!.store.lines.values.filter { $0.title == saved.text }
    precondition(Set(received.map(\.text)) == ["Private phrase 42","Private phrase 43"])
    precondition(sender.roster?.joined == nil && reader.roster?.rooms.isEmpty == true && !sender.mic.active)
    // A third device joins the workspace but receives no earlier documents.
    let thirdKey = SymmetricKey(size:.bits256)
    let thirdPath = folder.appendingPathComponent("c")
    third.useFixture(try PilotVault(api:"fixture",file:thirdPath,key:thirdKey))
    third.transport = { [weak self] op in self?.outbox.append(["socket":"c","command":op]) }
    let invite = freshCode()
    sender.send(["action":"invite","digest":fingerprint(invite)])
    try flush()
    let thirdLogin = ["op":"connect","socket":"c","name":"Robin","key":third.vault!.publicKey]
    try roundTrip(thirdLogin.merging(["invite":invite]) { _,v in v })
    try flush()
    precondition(third.incoming.isEmpty && third.vault!.store.lines.isEmpty)
    let other = third.roster!.me
    for app in [sender,reader,third] {
      for member in app.roster!.members where member.id != app.roster!.me && !app.vault!.verified(member) {
        app.verify(member)
      }
    }
    try flush()
    try roundTrip(["op":"disconnect","socket":"c"])
    third.stop()
    sender.beginHosted([other,peer],title:"Resilience",local:51)
    try flush()
    let interrupted = sender.roster!.joined!.id
    for id in UInt64(60)...63 {
      sender.publishLocal(51,text:"Private phrase \(id)",onset:st_ms(),recordID:id)
    }
    precondition(sender.pendingCount == 4 && outbox.count == 1)
    // Server committed 60. Simulate losing its receipt and the Mac process.
    try roundTrip(outbox.removeFirst(),drop:"a")
    try roundTrip(["op":"disconnect","socket":"a"])
    sender.stop()
    sender.useFixture(try PilotVault(api:"fixture",file:folder.appendingPathComponent("a"),key:senderKey))
    precondition(sender.pendingCount == 4)
    sender.deliverySource = { id in
      if id == 62 { return nil } // removed before delivery
      if id == 63 { return "new local text" }
      return "Private phrase \(id)"
    }
    try roundTrip(senderLogin)
    try flush()
    precondition(sender.pendingCount == 0 && sender.roster?.interrupted == nil)
    precondition(sender.awaiting.isEmpty && sender.broadcasting == nil && !sender.mic.active)
    third.useFixture(try PilotVault(api:"fixture",file:thirdPath,key:thirdKey))
    try roundTrip(thirdLogin)
    try flush()
    func delivered(_ app:Pilot) -> [PilotLine] {
      app.vault!.store.lines.values.filter { $0.room == interrupted }
    }
    for app in [sender,reader,third] {
      precondition(delivered(app).count == 2 && !app.mic.active)
      precondition(Set(delivered(app).map(\.text)) == ["Private phrase 60","Private phrase 61"])
    }
    let original = delivered(third).first { $0.text == "Private phrase 61" }!
    // Lose an edit before upload and reconnect with the encrypted queue.
    third.correct(original,text:"Updated arrival")
    precondition(outbox.count == 1 && third.pendingCount == 1)
    outbox.removeAll()
    try roundTrip(["op":"disconnect","socket":"c"])
    third.stop()
    third.useFixture(try PilotVault(api:"fixture",file:thirdPath,key:thirdKey))
    try roundTrip(thirdLogin)
    try flush()
    precondition(third.pendingCount == 0)
    let revised = reader.vault!.store.lines[original.id]!
    precondition(revised.text == "Updated arrival" && revised.revision == 2)
    // A queued stale edit must never revive an offline redaction.
    third.correct(revised,text:"Stale")
    outbox.removeAll()
    try roundTrip(["op":"disconnect","socket":"c"])
    third.stop()
    reader.redact(revised)
    try flush()
    third.useFixture(try PilotVault(api:"fixture",file:thirdPath,key:thirdKey))
    try roundTrip(thirdLogin)
    try flush()
    for app in [sender,reader,third] {
      precondition(app.pendingCount == 0 && delivered(app).count == 1)
      precondition(app.vault!.isRedacted(room:interrupted,id:original.id))
    }
    // Refresh before the gateway delivers the previous socket's disconnect.
    sender.beginHosted([peer],title:"Socket refresh",local:71)
    try flush()
    let refreshed = sender.roster!.joined!.id
    sender.publishLocal(71,text:"Private phrase 72",onset:st_ms(),recordID:72)
    outbox.removeAll()
    sender.stop()
    sender.useFixture(try PilotVault(api:"fixture",file:folder.appendingPathComponent("a"),key:senderKey))
    try roundTrip(senderLogin)
    try flush()
    precondition(sender.pendingCount == 0 && sender.roster?.joined == nil)
    precondition(reader.incoming.first(where:{ $0.id == refreshed })?.live == false)
    precondition(!sender.incoming.contains { $0.id == refreshed })
    precondition(sender.sharedLibrary.contains { $0.id == refreshed && !$0.live })
    precondition(reader.vault!.store.lines.values.filter { $0.room == refreshed }.map(\.text) == ["Private phrase 72"])
    print("Three clients passed lost receipt, interrupted upload, cold restart, offline edit, stale source and final redaction")
    print("Finished transcript sent to verified reader, stale speech rejected and room closed")
    print("One recorder passed private backfill, consent, ordered Stop, reconnect, edits, conflict and offline redaction")
  }

  func run() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    try startClients(folder)
    defer { try? requests.fileHandleForWriting.close(); engine.waitUntilExit() }
    func readerStore() throws -> PilotVault {
      try PilotVault(api:"fixture",file:folder.appendingPathComponent("b"),key:readerKey)
    }
    let join = ["op":"connect","socket":"b","name":"Leo","key":reader.vault!.publicKey]
    let me = sender.roster!.me, peer = reader.roster!.me
    let a = reader.roster!.member(me)!, b = sender.roster!.member(peer)!
    precondition(sender.vault!.code(b) == reader.vault!.code(a))
    sender.verify(b)
    try flush()
    sender.begin(with:[peer],withMic:true)
    try flush()
    let room = sender.roster!.joined!.id
    precondition(sender.takeMicRequest(for:sender.roster!.joined!) && !sender.mic.active)
    precondition(!sender.takeMicRequest(for:sender.roster!.joined!))
    precondition(reader.roster!.joined == nil && reader.roster?.rooms.first?.joined == [me])
    reader.enter(reader.roster!.rooms[0],withMic:false)
    reader.enter(reader.roster!.rooms[0],withMic:true)
    precondition(outbox.count == 1)
    try flush()
    precondition(!reader.mic.active && !sender.mic.active)
    precondition(!reader.takeMicRequest(for:reader.roster!.joined!))
    reader.contribute(reader.roster!.joined!)
    precondition(!reader.mic.active)
    reader.verify(a)
    try flush()
    reader.send(["action":"leave","room":room])
    try flush()
    reader.enter(reader.roster!.rooms[0],withMic:true)
    try flush()
    let joined = reader.roster!.joined!
    precondition(reader.takeMicRequest(for:joined) && !reader.mic.active)
    precondition(!reader.takeMicRequest(for:joined))
    reader.send(["action":"leave","room":room])
    try flush()
    reader.begin(with:[me])
    try flush()
    precondition(reader.roster!.joined?.id == room && !reader.takeMicRequest(for:joined))
    reader.send(["action":"leave","room":room])
    try flush()
    reader.enter(reader.roster!.rooms[0],withMic:true)
    try flush()
    let changed = PilotRoom(room:room,readers:[me],joined:joined.joined)
    precondition(!reader.takeMicRequest(for:changed) && !reader.mic.active)
    // One held envelope must not suppress the next page, or be acknowledged.
    let cursor = freshCode()
    let held = ["id":cursor,"room":room,"sender":freshCode(),"recipient":peer,"sealed":"invalid"]
    try reader.receiveFixture(JSONSerialization.data(withJSONObject:["type":"mail","packets":[held],"next":cursor]))
    precondition(outbox.count == 1)
    let continuation = outbox[0]["command"] as! [String:Any]
    precondition(continuation["action"] as? String == "sync" && continuation["after"] as? String == cursor)
    try flush()
    let original = sender.roster!.joined!
    precondition(!sender.canUnmute(original))
    sender.contribute(original)
    sender.mic.stop()
    precondition(!sender.mic.active && sender.canUnmute(original))
    precondition(!sender.canUnmute(changed))
    precondition(!sender.canUnmute(PilotRoom(room:"different",readers:original.readers,joined:original.joined)))
    sender.contribute(original)
    precondition(sender.mic.active)
    for index in 0..<14 {
      if index == 1 {
        try roundTrip(["op":"disconnect","socket":"b"])
        reader.stop()
      }
      let onset = UInt64(1000 + index*10000)
      sender.mic.update(.speech,onset)
      sender.mic.commit("Private phrase \(index)",onset)
      if index == 13 {
        sender.leave(sender.roster!.joined!)
        precondition(!sender.canUnmute(original))
        precondition(!sender.mic.active && sender.leaving && sender.awaiting.count == 1)
        precondition(outbox.count == 1,"Leave must wait for the last delivery receipt")
      }
      try flush()
      precondition(sender.awaiting.isEmpty)
      if index == 0 { precondition(reader.vault!.store.lines.count == 1 && outstanding == 0) }
    }
    precondition(outstanding == 13)
    precondition(sender.roster?.joined == nil && !sender.leaving)
    try roundTrip(["op":"disconnect","socket":"a"])
    sender.stop()
    reader.useFixture(try readerStore())
    try roundTrip(join)
    reader.send(["action":"sync"])
    try flush()
    let stored = try readerStore()
    precondition(outstanding == 0 && stored.store.lines.count == 14 && reader.roster!.rooms.isEmpty)
    precondition(Set(stored.store.lines.values.map(\.text)) == Set((0..<14).map { "Private phrase \($0)" }))
    print("Pilot rehearsal passed: invite, trust, mic consent, live speech, 13 offline phrases across three pages, writer exit and reader restart")
  }
}

import SwiftUI

// Two native clients, ephemeral encrypted vaults and the Rust relay state
// machine. This file only enters the developer test executable.
extension PilotCheck {
  @MainActor func rehearse() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    try startClients(folder)
    let first = sender.roster!, second = reader.roster!
    sender.verify(first.member(second.me)!)
    reader.verify(second.member(first.me)!)
    try flush()
    sender.begin(with:[second.me])
    try flush()
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1160,height:710),
                          styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
    window.title = "Steno · Local rehearsal · Simulated microphones"
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView:HStack(spacing:0) {
      RehearsalSide(pilot:sender,mic:sender.mic,name:"A · Maya")
      Divider()
      RehearsalSide(pilot:reader,mic:reader.mic,name:"B · Leo")
    })
    window.minSize = NSSize(width:1040,height:580)
    window.center()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps:true)
    let timer = Timer.scheduledTimer(withTimeInterval:0.1,repeats:true) { [weak self] _ in
      MainActor.assumeIsolated {
        if !window.isVisible && !window.isMiniaturized { app.stop(nil); return }
        guard let self, !self.outbox.isEmpty else { return }
        do { try self.flush() }
        catch { self.sender.issue = "Rehearsal interrupted. Relaunch to retry." }
      }
    }
    app.run()
    timer.invalidate()
    try requests.fileHandleForWriting.close()
    engine.waitUntilExit()
  }
}

private struct RehearsalSide: View {
  @ObservedObject var pilot:Pilot
  @ObservedObject var mic:Microphone
  let name:String
  @StateObject private var access = AgentAccess()
  @ViewState private var index = 0
  @ViewState private var selection:ReaderGroup?
  @ViewState private var browsing = false
  @ViewState private var compose = false
  var body: some View {
    VStack(spacing:0) {
      HStack {
        Text(name).font(.headline)
        Spacer()
        if pilot.roster?.joined == nil {
          Button("New transcript") { selection = nil; compose = true }
        } else {
          Button("Speak sample") {
            let lines = Room.opening.filter { $0.1 == (name.hasPrefix("A") ? "Maya" : "Leo") }
            guard !lines.isEmpty else { return }
            let ms = st_ms()
            mic.update(.speech,ms)
            mic.commit(lines[index % lines.count].2,ms)
            index += 1
          }.disabled(!mic.active)
        }
      }.padding()
      Divider()
      PilotView(config:PilotConfig.current!,pilot:pilot,zoom:0,compose:$compose,name:"Local rehearsal",
                selection:$selection,browsing:$browsing) {}
        .environmentObject(access).environmentObject(TranscriptOutput())
    }.frame(maxWidth:.infinity,maxHeight:.infinity)
  }
}

extension WorkspaceDirectory {
  static func check() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName:suite)!
    defer { try? FileManager.default.removeItem(at:root); prefs.removePersistentDomain(forName:suite) }
    func config(_ id:String) -> PilotConfig {
      PilotConfig(api:id,installed:.init(client_id:"123-\(id).apps.googleusercontent.com",client_secret:"GOCSPX-" + String(repeating:"x",count:24)))
    }
    let person = PilotMember(id:"001",name:"Sample Name",key:"",handle:"sample.handle")
    precondition(PeopleIndex.score("@sample",names:person.searchNames) != nil)
    precondition(PeopleIndex.score("sn",names:person.searchNames) != nil)
    let other = PilotMember(id:"002",name:person.name,key:"")
    let roster = PilotRoster(version:1,me:"001",owner:false,members:[person,other],rooms:[])
    precondition(roster.display(person) != roster.display(other))
    let a = config("0123456789")
    let b = WorkspaceProfile(name:"Studio",config:config("0123456780"))
    var list = Self(seed:a,folder:root,defaults:prefs)
    try list.add(b)
    precondition((try? list.add(b)) == nil)
    precondition((try? list.add(.init(name:"Duplicate",config:PilotConfig(api:"1111111111",installed:a.installed)))) == nil)
    precondition((try? list.add(.init(name:"Bad",config:config("bad.host/other")))) == nil)
    list.select(b)
    let restored = Self(seed:a,folder:root,defaults:prefs)
    precondition(restored.selected?.id == b.id && restored.profiles.count == 2)
    precondition(Self(seed:a,folder:root,defaults:prefs,setup:true).selected?.id == a.api)
    let invite = WorkspaceInvite(api:a.api,code:freshCode())
    precondition(WorkspaceInvite(invite.link) == invite && WorkspaceInvite(invite.link + "?evil") == nil)
    precondition(WorkspaceInvite(invite.link.replacingOccurrences(of:a.api,with:"evil.test/")) == nil)
    print("Workspace profile validation, isolation, restore and invite parsing passed")
  }
}
