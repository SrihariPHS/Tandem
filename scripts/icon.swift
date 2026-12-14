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
        NSGradient(starting:color(12,23,40),ending:color(37,59,89))!.draw(in:bg,angle:75)
        NSColor.white.withAlphaComponent(0.2).setStroke()
        bg.lineWidth = 5
        bg.stroke()
        for (box,tint) in [(CGRect(x:240,y:414,width:440,height:360),color(114,157,255)),(CGRect(x:438,y:240,width:350,height:384),color(98,236,210))] {
            let p = NSBezierPath(roundedRect:box,xRadius:91,yRadius:91)
            p.lineWidth = 66
            tint.setStroke()
            p.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(n)x\(n)" + (scale == 1 ? "" : "@2x") + ".png"
        try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name))
    }
}
