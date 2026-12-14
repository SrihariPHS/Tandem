import AppKit

let folder = URL(fileURLWithPath:CommandLine.arguments[1])
for n in [16,32,128,256,512] {
    for scale in 1...2 {
        let side = n * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:side,pixelsHigh:side,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:bitmap)
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x:CGFloat(side)/1024,y:CGFloat(side)/1024)
        func color(_ r:CGFloat, _ g:CGFloat, _ b:CGFloat) -> NSColor { NSColor(srgbRed:r/255,green:g/255,blue:b/255,alpha:1) }
        let bg = NSBezierPath(roundedRect:NSRect(x:75,y:75,width:874,height:874),xRadius:203,yRadius:203)
        NSGradient(colors:[color(36,28,100),color(92,76,215),color(162,150,255)])!.draw(in:bg,angle:72)
        NSColor.white.withAlphaComponent(0.28).setStroke()
        bg.lineWidth = 5
        bg.stroke()
        func pane(_ rect:NSRect,_ radius:CGFloat,_ start:NSColor,_ end:NSColor) {
            let path = NSBezierPath(roundedRect:rect,xRadius:radius,yRadius:radius)
            ctx.saveGState()
            ctx.setShadow(offset:CGSize(width:0,height:-23),blur:48,color:NSColor.black.withAlphaComponent(0.28).cgColor)
            start.setFill()
            path.fill()
            ctx.restoreGState()
            NSGradient(starting:start,ending:end)!.draw(in:path,angle:60)
            NSColor.white.withAlphaComponent(0.6).setStroke()
            path.lineWidth = 6
            path.stroke()
        }
        pane(NSRect(x:191,y:380,width:554,height:379),76,color(179,175,255),.white)
        pane(NSRect(x:236,y:425,width:464,height:289),40,color(89,69,211),color(148,147,255))
        pane(NSRect(x:552,y:237,width:272,height:433),66,color(253,156,113),color(255,230,190))
        let bar=NSBezierPath(roundedRect:NSRect(x:631,y:270,width:114,height:14),xRadius:7,yRadius:7)
        color(140,65,67).setFill()
        bar.fill()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(n)x\(n)" + (scale == 1 ? "" : "@2x") + ".png"
        try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name))
    }
}
