import Foundation
import CryptoKit

// Only opaque, disposable identities. Simulate the reader receiving two live
// recordings, then a correction and a redaction from an offline recorder.
@MainActor final class ReadingFixture {
  let recording: PilotRoster
  let open: PilotRoster
  var writer: PilotVault
  let app: Pilot
  let room: PilotRoom
  var sample: PilotLine?
  private var frames:[String:Any] = [:]
  init(_ app: Pilot, folder:URL) throws {
    self.app = app
    var source = try PilotVault(api:"demo",file:folder.appendingPathComponent("recorder"),key:SymmetricKey(size:.bits256))
    var reader = try PilotVault(api:"demo",file:folder.appendingPathComponent("viewer"),key:SymmetricKey(size:.bits256))
    let peer = try PilotVault(api:"demo",file:folder.appendingPathComponent("third"),key:SymmetricKey(size:.bits256))
    let a = PilotMember(id:freshCode(),name:"Maya Chen",key:source.publicKey)
    let b = PilotMember(id:freshCode(),name:"Alex Morgan",key:reader.publicKey)
    let c = PilotMember(id:freshCode(),name:"Leo Rivera",key:peer.publicKey)
    let one = PilotRoom(room:freshCode(),readers:[a.id,b.id].sorted(),joined:[a.id],recorder:a.id)
    let two = PilotRoom(room:freshCode(),readers:[b.id,c.id].sorted(),joined:[c.id],recorder:c.id)
    room = one
    recording = PilotRoster(version:1,me:a.id,owner:true,members:[a,b,c],rooms:[one],documents:1,retentionDays:30)
    open = PilotRoster(version:1,me:b.id,owner:false,members:[a,b,c],rooms:[one,two],documents:1,retentionDays:30)
    try source.identify(recording)
    try source.trust(b)
    try reader.identify(open)
    try reader.trust(c)
    writer = source
    app.useFixture(reader)
    app.transport = { [weak self] request in
      guard let self, let action = request["action"] as? String else { return }
      if action == "sync" { return }
      precondition(action == "documents")
      try! self.app.receiveFixture(JSONSerialization.data(withJSONObject:["type":"documents","phrases":Array(self.frames.values)]))
    }
    try connect()
    for (index, statement) in [
      "I walked the site yesterday. There’s a narrow path along the water that’s easy to miss from the road.",
      "Could we put a sign by the footbridge? I don’t want people to think they have to cross that whole field.",
      "The ranger suggested a wayfinding post at the first bend. We could use the same oak as the benches.",
      "Let’s try a temporary one on Saturday. If everyone finds their way to the landing, we can order the permanent sign."
    ].enumerated() {
      let line = PilotLine(nonce:freshCode(),room:one.id,sender:a.id,text:statement,date:Date().addingTimeInterval(Double(index*16-88)),readers:one.readers,title:"The riverside trail")
      try deliver(line)
      if index == 2 { sample = writer.store.lines[line.id] }
    }
  }
  func connect() throws {
    var frame = try JSONSerialization.jsonObject(with:JSONEncoder().encode(open)) as! [String:Any]
    frame["type"] = "workspace"
    try app.receiveFixture(JSONSerialization.data(withJSONObject:frame))
  }
  func deliver(_ line:PilotLine, edit:String? = nil, remove:Bool = false) throws {
    let command = try writer.documentCommand(line,roster:recording,edit:edit,redact:remove)
    let boxes = command["boxes"] as! [String:String]
    let expiry = line.expires ?? UInt64(Date().timeIntervalSince1970 + 86400)
    func projection(_ to:String) -> DocumentPhrase {
      DocumentPhrase(room:room.id,id:line.id,order:command["order"] as! UInt64,revision:(line.revision ?? 0)+1,
        recorder:recording.me,editor:recording.me,readers:room.readers,sealed:boxes[to]!,expires:expiry,deleted:command["deleted"] as? Bool)
    }
    try writer.apply(projection(recording.me),roster:recording)
    let frame = try JSONSerialization.jsonObject(with:JSONEncoder().encode(projection(open.me)))
    frames[line.id] = frame
    try app.receiveFixture(JSONSerialization.data(withJSONObject:["type":"phrase","phrase":frame]))
  }
}

@MainActor final class RecordingFixture {
  let recorder, reader: PilotMember
  let app: Pilot
  private var remote: PilotVault
  private var queue = [[String:Any]]()
  private var version: UInt64 = 1
  private let expires = UInt64(Date().timeIntervalSince1970 + 86400)
  init(_ app:Pilot, folder:URL) throws {
    self.app = app
    var a = try PilotVault(api:"host",file:folder.appendingPathComponent("sending"),key:SymmetricKey(size:.bits256))
    var b = try PilotVault(api:"host",file:folder.appendingPathComponent("observing"),key:SymmetricKey(size:.bits256))
    recorder = PilotMember(id:freshCode(),name:"Alex Morgan",key:a.publicKey)
    reader = PilotMember(id:freshCode(),name:"Maya Chen",key:b.publicKey,handle:"maps")
    try a.trust(reader)
    try b.trust(recorder)
    remote = b
    app.useFixture(a)
    app.transport = { [weak self] op in
      if op["action"] as? String != "documents" { self?.queue.append(op) }
    }
    try workspace([])
  }

  private func workspace(_ rooms:[PilotRoom]) throws {
    version += 1
    let host = PilotRoster(version:version,me:recorder.id,owner:true,members:[recorder,reader],rooms:rooms,documents:1,retentionDays:30)
    var frame = try JSONSerialization.jsonObject(with:JSONEncoder().encode(host)) as! [String:Any]
    frame["type"] = "workspace"
    try app.receiveFixture(JSONSerialization.data(withJSONObject:frame))
  }

  func acknowledge() throws {
    let op = queue.removeFirst()
    precondition(op["action"] as? String == "record" && queue.isEmpty)
    let requested = PilotRoom(room:op["room"] as! String,readers:op["readers"] as! [String],
      joined:[recorder.id],recorder:recorder.id)
    try workspace([requested])
    try remote.identify(viewer)
  }

  func acknowledgeLeave() throws {
    let op = queue.removeFirst()
    precondition(op["action"] as? String == "leave" && queue.isEmpty)
    try workspace([])
  }

  var viewer: PilotRoster {
    PilotRoster(version:version,me:reader.id,owner:false,members:[recorder,reader],rooms:app.roster!.rooms,documents:1,retentionDays:30)
  }

  func submitFromRecorder() throws -> PilotLine {
    let op = queue.removeFirst()
    precondition(op["action"] as? String == "phrase" && queue.isEmpty)
    try deliver(op,editor:recorder)
    return remote.store.lines[op["id"] as! String]!
  }

  func remove(_ line:PilotLine) throws {
    try deliver(remote.documentCommand(line,roster:viewer,redact:true),editor:reader)
  }

  private func deliver(_ op:[String:Any],editor:PilotMember) throws {
    let boxes = op["boxes"] as! [String:String]
    func projection(_ to:String) -> DocumentPhrase {
      DocumentPhrase(room:op["room"] as! String,id:op["id"] as! String,order:op["order"] as! UInt64,
        revision:(op["base"] as! UInt64)+1,recorder:recorder.id,editor:editor.id,
        readers:[recorder.id,reader.id].sorted(),sealed:boxes[to]!,expires:expires,deleted:op["deleted"] as? Bool)
    }
    try remote.apply(projection(reader.id),roster:viewer)
    let frame = try JSONSerialization.jsonObject(with:JSONEncoder().encode(projection(recorder.id)))
    try app.receiveFixture(JSONSerialization.data(withJSONObject:["type":"phrase","phrase":frame]))
  }
}
