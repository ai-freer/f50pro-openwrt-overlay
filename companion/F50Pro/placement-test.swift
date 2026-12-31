import AppKit
@main struct GeometryTest {
    static func main() {
        var count=0
        for screen in [NSRect(x:0,y:72,width:1512,height:877),NSRect(x:-1536,y:0,width:1536,height:612),NSRect(x:1210,y:-510,width:750,height:480),NSRect(x:0,y:1000,width:1366,height:650),NSRect(x:80,y:0,width:1200,height:720)] {
            for top in [screen.maxY,screen.maxY-36] {
                for x in [screen.minX-1024,screen.minX,screen.minX+30,screen.midX,screen.maxX-20,screen.maxX,screen.maxX+1024] {
                    let r=Placement.frame(visible:screen,top:top,anchorX:x)
                    precondition(screen.insetBy(dx:9,dy:9).contains(r) && r.maxY<=top-9)
                    precondition(r.height<=638 && r.width==382 && r.height>400)
                    count+=1
                }
            }
        }
        print(count,"placement cases passed")
    }
}
