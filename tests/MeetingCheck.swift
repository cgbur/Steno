import AVFoundation
import SwiftUI

// Developer-only replay of the AMI Meeting Corpus. The track number identifies
// a microphone, never an inferred speaker. No library, microphone or relay access.
enum MeetingCheck {
  static let names = (0...3).map { "Headset \($0)" }
  static func transcribe(mix:Bool = false) throws -> [Message] {
    let decoder = try DecoderSession()
    var rows: [Message] = []
    for (track, name) in (mix ? ["Room mix"] : names).enumerated() {
      let channel = mix ? "Mix-Headset" : "Headset-\(track)"
      let file = try AVAudioFile(forReading: URL(fileURLWithPath:"target/ami/EN2002b.\(channel).wav"))
      let format = file.processingFormat
      precondition(format.channelCount == 1 && format.sampleRate == 16000)
      let start = 60
      let end = AVAudioFramePosition(240 * 16000)
      precondition(file.length >= end)
      file.framePosition = AVAudioFramePosition(start * 16000)
      let pipe = try AudioPipeline(format,decoder:decoder) { text, offset in
        guard !text.isEmpty else { return }
        let ms = UInt64(start * 1000) + offset
        rows.append(Message(entry:Entry(id:UInt64(rows.count+1),ms:ms,unixMS:ms,
          pending:false,text:text,speech:true),author:name))
      }
      let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:2048)!
      while file.framePosition < end {
        try file.read(into:buffer,frameCount:AVAudioFrameCount(min(2048,end-file.framePosition)))
        precondition(buffer.frameLength > 0)
        try pipe.push(buffer)
      }
      try pipe.finish()
    }
    return rows.sorted { ($0.entry.ms,$0.id) < ($1.entry.ms,$1.id) }
  }

  @MainActor static func run() async throws {
    let rows = try transcribe()
    let blocks = Moment.group(rows)
    precondition(Set(rows.map(\.author)).count >= 2 && rows.count >= 10)
    precondition(blocks.flatMap(\.speech).map(\.id) == rows.map(\.id))
    let document = TranscriptDocument(rows:Passage.rows(blocks,wide:false),highlight:nil,size:20,solo:false,liveNames:names)
    for row in rows {
      precondition(document.text.string.contains(row.entry.text))
      let anchor = Moment.anchor(for:row.id,in:blocks)
      precondition(document.offsets[anchor] != nil)
    }
    precondition(blocks.count < rows.count)
    PossibleEcho.check()
    let echoes = PossibleEcho.flags(rows)
    precondition(!echoes.isEmpty && document.echoes == echoes)
    print("Possible echoes",echoes.count,"of",rows.count,"phrases")
    print("AMI EN2002b 01:00–04:00",rows.count,"phrases,",blocks.count,"paragraphs")
    try TranscriptCopy.text(rows).write(toFile:"target/ui/ami-recognition.txt",atomically:true,encoding:.utf8)
    SessionCheck.window.contentView = NSHostingView(rootView:MeetingSample(rows:rows))
    SessionCheck.window.orderBack(nil)
    await SessionCheck.render("ami")
    await SessionCheck.render("ami-dark",dark:true,compact:true)
    SessionCheck.window.contentView = NSHostingView(rootView:MeetingSample(rows:rows.filter { $0.entry.ms >= 176000 }))
    await SessionCheck.render("ami-echo")
    let mix = try transcribe(mix:true)
    precondition(PossibleEcho.flags(mix).isEmpty)
    precondition(mix.count > 1 && Moment.group(mix).flatMap(\.speech).map(\.id) == mix.map(\.id))
    print("Room mix",mix.count,"phrases,",Moment.group(mix).count,"paragraphs")
    try TranscriptCopy.text(mix).write(toFile:"target/ui/ami-mix.txt",atomically:true,encoding:.utf8)
    SessionCheck.window.contentView = NSHostingView(rootView:MeetingSample(rows:mix))
    await SessionCheck.render("ami-mix")
  }
}

private struct MeetingSample: View {
  let rows:[Message]
  var body: some View {
    LiveStage(title:"AMI · EN2002b",status:"Recorded meeting · Local transcription",people:rows.first?.author == "Room mix" ? ["Room mix"] : MeetingCheck.names,rows:rows,
      expanded:true,toggle:{},reveal:{_ in}) {
        StageButton(label:"Library",icon:"chevron.left") {}
    } trailing: {
      StageButton(label:"Copy transcript",icon:"doc.on.doc",iconOnly:true) {}
    } controls: {
      StageButton(label:"Leave",icon:"rectangle.portrait.and.arrow.right",destructive:true) {}
    } reading: {
      ScrollView {
        TranscriptPage(blocks:Moment.group(rows),wide:false,highlight:nil,allowEdits:false,edit:{_ in},redact:{_ in})
          .environment(\.readingSize,20)
      }
    }
  }
}
