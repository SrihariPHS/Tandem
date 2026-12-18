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
        let bg = NSBezierPath(roundedRect:NSRect(x:94,y:94,width:836,height:836),xRadius:194,yRadius:194)
        // Frosted porcelain tile. Leave the outside transparent, including at Dock sizes.
        color(244,248,255).withAlphaComponent(0.96).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.94).setStroke()
        bg.lineWidth = 6
        bg.stroke()
        ctx.translateBy(x:512,y:512)
        ctx.rotate(by:CGFloat.pi/5)
        let band:CGFloat = side <= 32 ? 86 : 80
        func link(_ x:CGFloat,_ y:CGFloat) -> NSBezierPath {
            let rect = CGRect(x:x-211,y:y-146,width:422,height:292)
            let path = NSBezierPath(roundedRect:rect,xRadius:140,yRadius:140)
            path.append(NSBezierPath(roundedRect:rect.insetBy(dx:band,dy:band),xRadius:140-band,yRadius:140-band))
            path.windingRule = .evenOdd
            return path
        }
        func glass(_ path:NSBezierPath, _ tint:NSColor) {
            tint.withAlphaComponent(0.85).setFill()
            path.fill()
            guard side > 32 else { return }
            ctx.saveGState()
            path.addClip()
            NSColor.white.withAlphaComponent(0.44).setStroke()
            path.lineWidth = 12
            path.stroke()
            tint.withAlphaComponent(0.75).setStroke()
            path.lineWidth = 3
            path.stroke()
            ctx.restoreGState()
        }
        let left = link(-115,54), right = link(115,-54)
        let violet = color(88,62,238), blue = color(0,166,245)
        // Reverse layer order at one crossing, preserving the transmitted colour.
        glass(right,blue)
        glass(left,violet)
        ctx.saveGState()
        ctx.rotate(by:CGFloat.pi/4)
        ctx.clip(to:CGRect(x:-500,y:-500,width:500,height:1000))
        ctx.rotate(by:-CGFloat.pi/4)
        left.addClip()
        right.addClip()
        color(244,248,255).setFill()
        right.fill()
        glass(left,violet)
        glass(right,blue)
        ctx.restoreGState()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(n)x\(n)" + (scale == 1 ? "" : "@2x") + ".png"
        try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name))
    }
}
