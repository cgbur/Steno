import SwiftUI

// Isolated design comparison. The release links only the selected design.
struct OutlineStudy: View {
  static var sample:[Message] {
    var t: UInt64 = 0
    let details = [
      2:"The gates open early. Should we use the east entrance?",
      7:"There are 12 more maps at the front desk.",
      15:"If the weather holds, I’ll bring the camera.",
      23:"Can we meet at 9:30 am by the old mill?",
      30:"The loop adds about 20 minutes to the walk.",
      39:"All right, let’s take the bridge instead.",
      44:"After the turn, is the trail still marked?",
      55:"There’s another stop in 2 miles."
    ]
    return Moment.fixtures().filter { $0.entry.speech }.enumerated().map { i, row in
      let pause = [3,11,16,18,23,31,34,39,44,51,59].contains(i) ? 21_000 : 0
      let brief = i.isMultiple(of:5)
      let words = details[i] ?? (brief ? "That works." : i.isMultiple(of:3) ? "If we all leave the station together, there should be at least an hour before the path starts getting busy." : row.entry.text)
      t += UInt64(pause + words.utf8.count * 60)
      return Message(entry:Entry(id:row.id,ms:t,unixMS:t,pending:false,text:words,speech:true),author:"You")
    }
  }
  let rows: [Message]
  @ViewState private var preview:UInt64?
  var body: some View {
    VStack(alignment:.leading,spacing:22) {
      Text("Steno.").font(.system(size:28,weight:.bold,design:.serif).italic())
      Spacer()
      Text(rows.last?.entry.text ?? "")
        .font(.system(size:34,design:.serif)).lineSpacing(4)
      Spacer()
      Group {
        Text("01    Pages")
        PassageStrip(rows:rows,preview:$preview,read:{_ in})
        Divider()
        Text("02    Tide")
        QuietTide(rows:rows,preview:$preview,read:{_ in})
        Divider()
        Text("03    Score")
        QuietScore(rows:rows,preview:$preview,read:{_ in})
      }.font(.system(size:13,weight:.medium)).foregroundStyle(.secondary)
      Spacer()
    }.padding(.horizontal,78).padding(.vertical,40)
      .background(ReadingPaper(speakers:SpeakerWash(rows,names:["You"])))
  }
}
