import CryptoKit
import Foundation

// Two disposable devices. Mirror the relay's per-recipient projection; no
// networking, Keychain access, microphone, or real transcript data.
enum DocumentCheck {
  static func run() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let key = SymmetricKey(size: .bits256)
    let path = root.appendingPathComponent("reader")
    var a = try PilotVault(api:"test",file:root.appendingPathComponent("writer"),key:SymmetricKey(size:.bits256))
    var b = try PilotVault(api:"test",file:path,key:key)
    let recorder = PilotMember(id:freshCode(),name:"Recorder",key:a.publicKey)
    let reader = PilotMember(id:freshCode(),name:"Reader",key:b.publicKey)
    let ids = [reader.id,recorder.id].sorted()
    let room = PilotRoom(room:freshCode(),readers:ids,joined:[recorder.id],recorder:recorder.id)
    func roster(_ id:String, live:Bool = false) -> PilotRoster {
      PilotRoster(version:1,me:id,owner:id == recorder.id,members:[reader,recorder],
                  rooms:live ? [room] : [],documents:1,retentionDays:30)
    }
    let recording = roster(recorder.id,live:true)
    let writer = roster(recorder.id)
    let viewer = roster(reader.id)
    try a.identify(recording)
    try b.identify(viewer)
    let original = PilotLine(nonce:freshCode(),room:room.id,sender:recorder.id,text:"Original fixture phrase",
      date:Date(timeIntervalSince1970:1000),readers:ids,source:"Meeting audio",title:"Fixture")
    precondition((try? a.documentCommand(original,roster:recording)) == nil)
    try a.trust(reader)
    precondition((try? a.documentCommand(original,roster:writer)) == nil)
    let post = try a.documentCommand(original,roster:recording)
    let boxes = post["boxes"] as! [String:String]
    precondition(Set(boxes.keys) == Set(ids) && boxes[reader.id] != boxes[recorder.id])
    precondition(a.store.lines.isEmpty && post["id"] as? String == original.id)
    let payload = try JSONSerialization.data(withJSONObject:post)
    precondition(payload.range(of:Data(original.text.utf8)) == nil)
    func projection(_ command:[String:Any], from actor:String, to target:String) throws -> DocumentPhrase {
      let sealed = command["boxes"] as! [String:String]
      let phrase = DocumentPhrase(room:room.id,id:original.id,order:command["order"] as! UInt64,
        revision:(command["base"] as! UInt64) + 1,recorder:recorder.id,editor:actor,
        readers:ids,sealed:sealed[target]!,expires:5000,deleted:command["deleted"] as? Bool)
      return try JSONDecoder().decode(DocumentPhrase.self,from:JSONEncoder().encode(phrase))
    }
    let first = try projection(post,from:recorder.id,to:reader.id)
    let own = try projection(post,from:recorder.id,to:recorder.id)
    precondition((try? b.apply(first,roster:viewer,now:4000)) == nil)
    try b.trust(recorder)
    let offline = root.appendingPathComponent("offline")
    let late = root.appendingPathComponent("late")
    try FileManager.default.copyItem(at:path,to:offline)
    try FileManager.default.copyItem(at:path,to:late)
    precondition((try? b.apply(own,roster:viewer,now:4000)) == nil)
    precondition((try? b.apply(first,roster:viewer,now:5000)) == nil)
    for (field,value) in ["room":freshCode(),"order":42,"revision":2,"id":freshCode(),
                          "readers":(ids+[freshCode()]).sorted()] as [String:Any] {
      var object = try JSONSerialization.jsonObject(with:JSONEncoder().encode(first)) as! [String:Any]
      object[field] = value
      let changed = try JSONDecoder().decode(DocumentPhrase.self,from:JSONSerialization.data(withJSONObject:object))
      precondition((try? b.apply(changed,roster:viewer,now:4000)) == nil)
    }
    try a.apply(own,roster:recording,now:4000)
    try b.apply(first,roster:viewer,now:4000)
    let saved = b.store.lines[original.id]!
    precondition(saved.text == original.text && saved.revision == 1 && saved.order == 1000000)
    precondition((try? b.apply(first,roster:viewer,now:4000)) == false)
    let changed = try b.documentCommand(saved,roster:viewer,edit:"New words")
    let updated = try projection(changed,from:reader.id,to:recorder.id)
    try a.apply(updated,roster:writer,now:4000)
    let second = try projection(changed,from:reader.id,to:reader.id)
    try b.apply(second,roster:viewer,now:4000)
    let latest = a.store.lines[original.id]!
    precondition(latest.text == "New words" && latest.sender == recorder.id && latest.editor == reader.id)
    precondition(latest.source == original.source && latest.title == original.title)
    precondition((try? b.documentCommand(saved,roster:viewer,edit:"Stale")) == nil)
    precondition((try? b.apply(first,roster:viewer,now:4000)) == false)
    var catchup = try PilotVault(api:"test",file:offline,key:key)
    try catchup.apply(second,roster:viewer,now:4000)
    precondition(catchup.store.lines[original.id]?.text == latest.text)
    let removal = try a.documentCommand(latest,roster:writer,redact:true)
    precondition((removal["boxes"] as! [String:String]).count == 2 && removal["deleted"] as? Bool == true)
    let tombstone = try projection(removal,from:recorder.id,to:reader.id)
    var missing = try JSONSerialization.jsonObject(with:JSONEncoder().encode(tombstone)) as! [String:Any]
    missing.removeValue(forKey:"sealed")
    let malformed = try JSONSerialization.data(withJSONObject:missing)
    precondition((try? JSONDecoder().decode(DocumentPhrase.self,from:malformed)) == nil)
    missing["sealed"] = NSNull()
    let unsigned = try JSONSerialization.data(withJSONObject:missing)
    precondition((try? JSONDecoder().decode(DocumentPhrase.self,from:unsigned)) == nil)
    var disguised = second
    disguised.deleted = true
    precondition((try? b.apply(disguised,roster:viewer,now:4000)) == false)
    var tampered = tombstone
    tampered.deleted = nil
    precondition((try? b.apply(tampered,roster:viewer,now:4000)) == nil)
    // A malicious writer in another room can reuse a public phrase ID.
    // Its tombstone cannot suppress a valid phrase arriving later.
    let wrongRoom = DocumentPhrase(room:freshCode(),id:original.id,order:tombstone.order,
      revision:3,recorder:recorder.id,editor:recorder.id,readers:ids,sealed:tombstone.sealed,expires:5000,deleted:true)
    precondition((try? catchup.apply(wrongRoom,roster:viewer,now:4000)) == nil)
    precondition(catchup.store.lines[original.id]?.text == latest.text)
    var delayed = try PilotVault(api:"test",file:late,key:key)
    precondition((try? delayed.apply(wrongRoom,roster:viewer,now:4000)) == nil)
    precondition((try? delayed.apply(disguised,roster:viewer,now:4000)) == nil)
    try delayed.apply(second,roster:viewer,now:4000)
    precondition(delayed.store.lines[original.id]?.text == latest.text)
    let departed = PilotRoster(version:2,me:reader.id,owner:false,members:[reader],rooms:[],documents:1)
    try b.apply(tombstone,roster:departed,now:4000)
    b = try PilotVault(api:"test",file:path,key:key)
    precondition(b.store.lines.isEmpty && b.isRedacted(room: room.id, id: original.id))
    precondition(!b.isRedacted(room: freshCode(), id: original.id))
    precondition((try? b.apply(second,roster:viewer,now:4000)) == false && b.store.lines.isEmpty)
    precondition((try? b.apply(tombstone,roster:viewer,now:4000)) == false)
    print("Document check passed. Private copies, verification, offline edits and redaction replay.")
  }
}
