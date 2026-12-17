import SwiftUI

// Static design study. The two source labels reflect what one recorder
// knows, without assigning names to the voices in the meeting audio.
struct ReadingStudy: View {
  let rows: [Message]
  @Environment(\.colorScheme) private var scheme

  private var dark: Bool { scheme == .dark }
  private var ink: Color { Color(white:dark ? 0.94 : 0.105) }
  private var paper: Color { Color(white:dark ? 0.105 : 0.987) }
  private var ember: Color {
    dark ? Color(red:1,green:0.49,blue:0.32) : Color(red:0.81,green:0.235,blue:0.09)
  }

  var body: some View {
    VStack(spacing:0) {
      toolbar
      VStack(alignment:.leading,spacing:0) {
        HStack(alignment:.center,spacing:26) {
          VStack(alignment:.trailing,spacing:4) {
            Text("Thursday").fontWeight(.medium)
            Text("June 18").foregroundStyle(ink.opacity(0.55))
          }.font(.system(size:13)).frame(width:99,alignment:.trailing)
          Text("The riverside trail")
            .font(.system(size:42,weight:.semibold,design:.serif))
            .tracking(-1.3)
        }
        Rectangle().fill(ink.opacity(0.14)).frame(height:1).padding(.top,21).padding(.bottom,26)
        VStack(alignment:.leading,spacing:24) {
          passage("Meeting audio","9:41 AM",
            "I walked down to the landing yesterday. You can see the old mill from there, right across the water. I think that’s where we should start the trail.")
          passage("Microphone","9:42 AM",
            "How did you get down there? I followed the signs from the station and ended up on the bridge.")
          passage("Meeting audio","9:42 AM",
            "That’s the tricky part. There’s a little path just before the bridge. You have to turn back to see it, because the willows hide the entrance.")
          passage("Microphone","9:43 AM",
            "What if we moved the first sign up to the station? We could try it on Saturday", arriving:" and see where people go.")
        }
      }
      .frame(maxWidth:718,alignment:.leading)
      .padding(.horizontal,32).padding(.top,28)
      Spacer(minLength:12)
      controls.padding(.bottom,30)
    }
    .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
    .foregroundStyle(ink)
    .background(paper)
  }

  private var toolbar: some View {
    HStack(spacing:20) {
      HStack(spacing:7) {
        Image(systemName:"chevron.left").font(.system(size:12,weight:.semibold))
        Text("Transcripts").font(.system(size:14,weight:.medium))
      }
      Spacer()
      HStack(spacing:7) {
        Circle().fill(ember).frame(width:7,height:7)
        Text("Transcribing").font(.system(size:13,weight:.medium))
      }
      Rectangle().fill(ink.opacity(0.16)).frame(width:1,height:16)
      Image(systemName:"link")
      Image(systemName:"ellipsis").fontWeight(.semibold)
    }
    .font(.system(size:16)).foregroundStyle(ink.opacity(0.76))
    .frame(height:28).padding(.horizontal,32).padding(.top,21)
  }

  private func passage(_ source:String, _ time:String, _ body:String, arriving:String = "") -> some View {
    let current = !arriving.isEmpty
    return HStack(alignment:.top,spacing:26) {
      VStack(alignment:.trailing,spacing:5) {
        Text(source).font(.system(size:13,weight:.semibold))
          .foregroundStyle(current ? ember : ink.opacity(0.79))
        Text(time).font(.system(size:12)).monospacedDigit().foregroundStyle(ink.opacity(0.5))
      }
      .frame(width:99,alignment:.trailing)
      .padding(.top,5)
      Text("\(Text(verbatim:body).foregroundStyle(current ? ink : ink.opacity(0.84)))\(Text(verbatim:arriving).foregroundStyle(ink.opacity(0.52)))")
        .font(.system(size:21,design:.serif))
        .lineSpacing(5).fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
    }
  }

  private var controls: some View {
    HStack(spacing:18) {
      HStack(spacing:9) {
        Image(systemName:"mic.fill").font(.system(size:16))
        Image(systemName:"chevron.down").font(.system(size:10,weight:.semibold))
      }
      Rectangle().fill(ink.opacity(0.17)).frame(width:1,height:18)
      Image(systemName:"pause.fill").font(.system(size:14))
      HStack(spacing:7) {
        RoundedRectangle(cornerRadius:2).fill(ember).frame(width:10,height:10)
        Text("Stop").font(.system(size:14,weight:.medium))
      }
      .padding(.horizontal,16).frame(height:36)
      .background(ember.opacity(dark ? 0.14 : 0.09),in:Capsule())
    }
    .padding(.leading,19).padding(.trailing,6).frame(height:48)
    .background {
      Capsule(style:.circular).fill(Color(white:dark ? 0.155 : 1))
        .overlay(Capsule(style:.circular).strokeBorder(ink.opacity(0.1),lineWidth:1))
        .shadow(color:.black.opacity(dark ? 0.2 : 0.07),radius:12,y:4)
    }
  }
}
