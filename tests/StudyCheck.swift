import SwiftUI

// Static alternatives use the same frame and data. No inputs or account.
@MainActor enum StudyCheck {
  static func run() async {
    let window = SessionCheck.window
    var rows = OutlineStudy.sample
    let recent = ["What if we moved the first sign up to the station?", "We could try it on Saturday and see where people go."]
    for (i,words) in recent.enumerated() {
      let index = rows.count - recent.count + i
      let item = rows[index].entry
      rows[index] = Message(entry:Entry(id:item.id,ms:item.ms,unixMS:item.unixMS,pending:false,text:words,speech:true),author:"You")
    }
    let live = LiveStage(title:"The riverside trail",
        headline:AnyView(Text("The riverside trail").font(.system(size:19,weight:.medium,design:.serif))),
        status:"Transcribing",people:["Microphone"],rows:rows,expanded:false,toggle:{},reveal:{_ in}) {
      StageButton(label:"Library",icon:"chevron.left",iconOnly:true) {}
    } trailing: {
      StageButton(label:"Copy thread link",icon:"link",iconOnly:true) {}
    } controls: {
      HStack(spacing:7) {
        SpeechIndicator(active:true,speaking:true)
        Text("Audio").font(.system(size:13,weight:.medium))
        Image(systemName:"chevron.down").font(.caption2).foregroundStyle(.secondary)
      }.padding(.horizontal,12).frame(height:36)
      Divider().frame(height:18).padding(.horizontal,4)
      StageButton(label:"Pause",icon:"pause.fill") {}
      StageButton(label:"Stop",icon:"stop.fill",destructive:true) {}
    } reading: { EmptyView() }
    let scenes: [(String, AnyView)] = [
      ("passage", AnyView(live)),
      ("reading", AnyView(ReadingStudy(rows:rows))),
      ("ambient", AnyView(AmbientStudy(rows:rows)))
    ]
    window.setContentSize(NSSize(width:940,height:720))
    for (name,view) in scenes {
      for dark in [false,true] {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView:view.frame(width:940,height:720).preferredColorScheme(dark ? .dark : .light))
        window.contentView = host
        window.orderBack(nil)
        try? await Task.sleep(for:.milliseconds(800))
        host.layoutSubtreeIfNeeded()
        let rep = host.bitmapImageRepForCachingDisplay(in:host.bounds)!
        host.cacheDisplay(in:host.bounds,to:rep)
        let suffix = dark ? "-dark" : ""
        try! rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"target/ui/live-\(name)\(suffix).png"))
      }
    }
  }
}
