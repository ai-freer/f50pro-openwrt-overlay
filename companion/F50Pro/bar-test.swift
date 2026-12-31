import AppKit
@main struct TestBar {
    @MainActor static func main() {
        _ = NSApplication.shared
        let b=NSButton()
        b.isBordered=false
        b.imagePosition = .imageLeading
        b.font = .monospacedDigitSystemFont(ofSize:12.5,weight:.medium)
        for (name,val,wifi) in [("电信 1.6G",0.67,true),("联通 205M",0.75,false),("F50",0.0,false)] {
            BarArtwork.update(b,text:name,signal:val,wifi:wifi)
            b.sizeToFit()
            precondition(b.title==" "+name && b.attributedTitle.string==" "+name && b.image!.isTemplate)
            precondition(b.image!.size.width<28 && b.imagePosition == .imageLeading)
            print("one label",b.title,"symbol size",b.image!.size)
        }
    }
}
