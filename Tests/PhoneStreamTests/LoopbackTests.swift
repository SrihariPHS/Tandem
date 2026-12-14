import AppKit
import AVFoundation
import XCTest
import MacStream
import PhoneStream

final class LoopbackTests: XCTestCase {
    @MainActor func testLocalVideoAndRecording() async throws {
        guard let path = ProcessInfo.processInfo.environment["TANDEM_FIXTURE"] else {
            throw XCTSkip("Run scripts/test-video.sh to create the local stream fixture")
        }
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath:path)
        let stream = PhoneViewer()
        stream.connect(serial:"fixture",adb:folder.appendingPathComponent("adb"),scrcpy:folder.appendingPathComponent("scrcpy"),maxSize:1024)
        for _ in 0..<100 where stream.connecting { try await Task.sleep(for:.milliseconds(100)) }
        XCTAssertTrue(stream.connected,stream.status)
        XCTAssertEqual(stream.size, CGSize(width:320,height:240))
        let url = folder.appendingPathComponent("test.mp4")
        stream.record(to:url)
        try await Task.sleep(for:.milliseconds(600))
        stream.key(3)
        stream.disconnect()
        await stream.finishPendingWork()
        XCTAssertTrue(stream.movieStatus.contains("Saved"),stream.movieStatus)
        let tracks = try await AVURLAsset(url:url).loadTracks(withMediaType:.video)
        XCTAssertEqual(tracks.count,1)

        let port = try XCTUnwrap(UInt16(ProcessInfo.processInfo.environment["TANDEM_TEST_PORT"] ?? ""))
        let viewer = MacViewer()
        viewer.connect(host:"127.0.0.1",token:"test-session",basePort:port)
        for _ in 0..<100 where viewer.connecting { try await Task.sleep(for:.milliseconds(100)) }
        XCTAssertTrue(viewer.connected,viewer.status)
        XCTAssertFalse(viewer.control)
        viewer.disconnect()
    }
}
