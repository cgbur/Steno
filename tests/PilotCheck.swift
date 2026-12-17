import Foundation
import CryptoKit

// Production codecs and mic callbacks, disposable encrypted stores, scripted identities.
// No HTTP server, Keychain access or real input devices are required.
@MainActor final class PilotCheck {
  let sender = Pilot(), reader = Pilot()
  let engine = Process(), requests = Pipe(), replies = Pipe()
  private var outbox: [[String:Any]] = []
  private var outstanding = 0
  private var buffer = Data()
  private func roundTrip(_ request: [String:Any], rejected: Bool = false) throws {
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
      let pilot = frame[0] as! String == "a" ? sender : reader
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
  func run() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    engine.executableURL = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
      .appendingPathComponent("infra/relay/target/debug/examples/rehearsal")
    engine.standardInput = requests
    engine.standardOutput = replies
    try engine.run()
    defer { try? requests.fileHandleForWriting.close(); engine.waitUntilExit() }
    let key = SymmetricKey(size:.bits256)
    func readerStore() throws -> PilotVault {
      try PilotVault(api:"fixture",file:folder.appendingPathComponent("b"),key:key)
    }
    sender.useFixture(try PilotVault(api:"fixture",file:folder.appendingPathComponent("a"),key:SymmetricKey(size:.bits256)))
    reader.useFixture(try readerStore())
    sender.transport = { [weak self] op in self?.outbox.append(["socket":"a","command":op]) }
    reader.transport = { [weak self] op in self?.outbox.append(["socket":"b","command":op]) }
    try roundTrip(["op":"connect","socket":"a","name":"Maya","key":sender.vault!.publicKey,"invite":fingerprint("fixture")])
    let join = ["op":"connect","socket":"b","name":"Leo","key":reader.vault!.publicKey]
    try roundTrip(join,rejected:true)
    let code = freshCode()
    sender.send(["action":"invite","digest":fingerprint(code)])
    try flush()
    try roundTrip(join.merging(["invite":code]){_,x in x})
    let me = sender.roster!.me, peer = reader.roster!.me
    let a = reader.roster!.member(me)!, b = sender.roster!.member(peer)!
    precondition(sender.vault!.code(b) == reader.vault!.code(a))
    sender.verify(b)
    try flush()
    sender.begin(with:[peer])
    try flush()
    let room = sender.roster!.joined!.id
    precondition(!sender.takeMicRequest(for:sender.roster!.joined!) && !sender.mic.active)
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
    sender.contribute(sender.roster!.joined!)
    for index in 0..<14 {
      if index == 1 {
        try roundTrip(["op":"disconnect","socket":"b"])
        reader.stop()
      }
      let onset = UInt64(1000 + index*10000)
      sender.mic.update(.speech,onset)
      sender.mic.commit("Private phrase \(index)",onset)
      try flush()
      precondition(sender.awaiting.isEmpty)
      if index == 0 { precondition(reader.vault!.store.lines.count == 1 && outstanding == 0) }
    }
    precondition(outstanding == 13)
    sender.mic.stop()
    sender.send(["action":"leave","room":room])
    try flush()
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
