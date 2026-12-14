import AppKit
import SwiftUI
import XCTest
import MotoMirrorCore
@testable import Tandem

final class DisplayTests: XCTestCase {
    @MainActor func testWorkspaceLayouts() throws {
        _ = NSApplication.shared
        let model = Workspace()
        model.previewLayout = true
        let root = Dashboard(model:model,host:model.host,relay:model.relay).environment(\.colorScheme,.dark)
        let view = NSHostingView(rootView:root)
        view.sizingOptions = []
        let size = NSSize(width:1024,height:690)
        let win = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.borderless],backing:.buffered,defer:false)
        win.appearance = NSAppearance(named:.darkAqua)
        win.contentView = view
        for name in ["empty","phone","wireless","viewer","share","access"] {
            switch name {
            case "phone":
                model.devices = [.init(serial:"test",state:.device,model:"Moto G85",transport:.usb)]
                model.details = .init(serial:"test",androidVersion:"15",battery:.init(level:76),storage:.init(totalBytes:128000000000,availableBytes:75000000000),screen:.init(width:1080,height:2400))
            case "wireless": model.page = .wireless
            case "viewer": model.page = .viewer
            case "share": model.page = .share
            case "access": model.page = .access
            default: break
            }
            view.setFrameSize(size)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.bounds.size,size)
            XCTAssertLessThanOrEqual(view.fittingSize.width, size.width)
            XCTAssertLessThanOrEqual(view.fittingSize.height, size.height)
            if let directory = ProcessInfo.processInfo.environment["TANDEM_LAYOUT_DIR"] {
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                view.cacheDisplay(in:view.bounds,to:image)
                let data = try XCTUnwrap(image.representation(using:.png,properties:[:]))
                try data.write(to:URL(fileURLWithPath:directory).appendingPathComponent(name+".png"))
            }
        }
        win.contentView = nil
    }
}
