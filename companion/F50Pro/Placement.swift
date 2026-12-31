import AppKit
enum Placement {
    // AppKit coordinates are in points. Screen origins can be negative.
    static func frame(visible:NSRect, top:CGFloat, anchorX:CGFloat) -> NSRect {
        let pad:CGFloat=10
        let bounds=visible.insetBy(dx:pad,dy:pad)
        let width=min(382,bounds.width)
        let maxY=min(bounds.maxY,top-pad)
        let height=min(638,maxY-bounds.minY)
        let left=min(max(anchorX-width/2,bounds.minX),bounds.maxX-width)
        return NSRect(x:ceil(left),y:floor(maxY-height),width:floor(width),height:floor(height))
    }
}
