import AppKit
let dir=URL(fileURLWithPath:"AppIcon.iconset")
try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
for size in [16,32,128,256,512] {
    for scale in [1,2] {
        let n=size*scale
        let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:n,pixelsHigh:n,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:bitmap)
        let g=NSGraphicsContext.current!.cgContext
        g.scaleBy(x:CGFloat(n)/1024,y:CGFloat(n)/1024)
        let base=NSBezierPath(roundedRect:NSRect(x:89,y:89,width:846,height:846),xRadius:196,yRadius:196)
        NSGradient(starting:NSColor(srgbRed:0.12,green:0.24,blue:0.70,alpha:1),ending:NSColor(srgbRed:0.2,green:0.65,blue:1,alpha:1))!.draw(in:base,angle:70)
        NSColor.white.withAlphaComponent(0.28).setStroke();base.lineWidth=9;base.stroke()
        for i in 0..<4 {
            let h=CGFloat(146+105*i)
            let path=NSBezierPath(roundedRect:NSRect(x:237+146*i,y:305,width:111,height:Int(h)),xRadius:46,yRadius:46)
            (i==3 ? NSColor(srgbRed:0.42,green:1,blue:0.84,alpha:1) : NSColor.white).setFill()
            path.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let name="icon_\(size)x\(size)"+(scale==2 ? "@2x" : "")+".png"
        try bitmap.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent(name))
    }
}
