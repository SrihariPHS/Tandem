import AppKit
import SwiftUI
import XCTest
import MotoMirrorCore
@testable import Tandem

final class DisplayTests: XCTestCase {
    func testNavigationBranches() {
        let peer = ScreenPeer(nodeID:"fixture",name:"Studio Mac",addr:"100.64.0.1")
        for page in [Destination.linked(peer), .viewer, .phone, .wireless, .access] {
            XCTAssertEqual(page.root, .home)
        }
        XCTAssertEqual(Destination.session.root, .share)
        XCTAssertEqual(Destination.standby.root, .share)
        XCTAssertEqual(Destination.settings.root, .settings)
    }

    @MainActor func testWorkspaceLayouts() throws {
        for dark in [true,false] {
            try render(dark:dark)
        }
    }

    @MainActor private func render(dark:Bool) throws {
        _ = NSApplication.shared
        let model = Workspace()
        model.previewLayout = true
        let root = Dashboard(model:model,host:model.host,relay:model.relay).environment(\.colorScheme,dark ? .dark : .light)
        let view = NSHostingView(rootView:root)
        view.sizingOptions = []
        let size = NSSize(width:dark ? 1024 : 930,height:dark ? 690 : 630)
        let win = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.borderless],backing:.buffered,defer:false)
        win.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        win.contentView = view
        for name in ["empty","linked","settings","standby","session","phone","wireless","viewer","share","access"] {
            switch name {
            case "linked": model.page = .linked(ScreenPeer(nodeID:"fixture",name:"Studio Mac",addr:"100.64.0.1"))
            case "settings": model.page = .settings
            case "standby": model.page = .standby
            case "session": model.page = .session
            case "phone":
                model.page = .phone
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
                try data.write(to:URL(fileURLWithPath:directory).appendingPathComponent((dark ? "dark-" : "light-")+name+".png"))
            }
        }
        win.contentView = nil
    }
}
