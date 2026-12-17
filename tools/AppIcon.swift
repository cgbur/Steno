import AppKit

@main enum AppIcon {
  static func main() throws {
    let folder = URL(fileURLWithPath:CommandLine.arguments[1])
    for size in [16,32,128,256,512] {
      for scale in 1...2 {
        let pixels = size * scale
        let space = CGColorSpace(name:CGColorSpace.sRGB)!
        let ctx = CGContext(data:nil,width:pixels,height:pixels,bitsPerComponent:8,bytesPerRow:0,
                            space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        let factor = CGFloat(pixels)/1024
        ctx.translateBy(x:0,y:CGFloat(pixels))
        ctx.scaleBy(x:factor,y:-factor)
        func rgb(_ hex:Int) -> CGColor {
          CGColor(colorSpace:space,components:[CGFloat(hex>>16)/255,CGFloat(hex>>8 & 255)/255,CGFloat(hex & 255)/255,1])!
        }
        let tile = CGPath(roundedRect:CGRect(x:100,y:100,width:824,height:824),cornerWidth:192,cornerHeight:192,transform:nil)
        ctx.saveGState()
        ctx.setShadow(offset:CGSize(width:0,height:-12*factor),blur:22*factor,color:CGColor(gray:0,alpha:0.22))
        ctx.addPath(tile)
        ctx.setFillColor(rgb(0x282470))
        ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(tile)
        ctx.clip()
        let colors = [rgb(0x8184ff),rgb(0x434ec7),rgb(0x231945)] as CFArray
        ctx.drawLinearGradient(CGGradient(colorsSpace:space,colors:colors,locations:nil)!,
          start:CGPoint(x:355,y:80),end:CGPoint(x:660,y:945),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
        ctx.addPath(tile)
        ctx.setStrokeColor(CGColor(gray:1,alpha:0.28))
        ctx.setLineWidth(8)
        ctx.strokePath()
        let s: CGFloat = pixels <= 32 ? 6.3 : 5.75
        ctx.translateBy(x:512-38*s,y:512-50*s)
        ctx.scaleBy(x:s,y:s)
        ctx.setShadow(offset:CGSize(width:0,height:-5*factor),blur:12*factor,color:CGColor(gray:0,alpha:0.16))
        ctx.addPath(Lettermark.upper)
        ctx.setFillColor(rgb(0xfffcf1))
        ctx.fillPath()
        ctx.addPath(Lettermark.lower)
        ctx.setFillColor(rgb(0xbbcaff))
        ctx.fillPath()
        let suffix = scale == 2 ? "@2x" : ""
        let url = folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        let rep = NSBitmapImageRep(cgImage:ctx.makeImage()!)
        try rep.representation(using:.png,properties:[:])!.write(to:url)
      }
    }
  }
}
