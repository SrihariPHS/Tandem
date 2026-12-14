import AVFoundation

// Record the exact frames displayed. Only publish the movie after the writer closes cleanly.
@MainActor final class Recording {
    let size: CGSize
    let destination: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private var start = CMClockGetTime(CMClockGetHostTimeClock())
    private var hasFrames = false

    init(size: CGSize, destination: URL) throws {
        self.size = size
        self.destination = destination
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID()).mp4")
        writer = try AVAssetWriter(url: temp, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)
        ])
        input.expectsMediaDataInRealTime = true
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw CocoaError(.featureUnsupported) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        start = CMClockGetTime(CMClockGetHostTimeClock())
    }
    func append(_ frame: CVPixelBuffer) {
        guard input.isReadyForMoreMediaData else { return }
        let time = hasFrames ? CMClockGetTime(CMClockGetHostTimeClock()) - start : .zero
        if pixels.append(frame, withPresentationTime: time) { hasFrames = true }
    }
    func finish() async throws {
        guard hasFrames else { writer.cancelWriting(); throw CocoaError(.fileWriteUnknown) }
        writer.endSession(atSourceTime: CMClockGetTime(CMClockGetHostTimeClock()) - start)
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: writer.outputURL)
        } else {
            try FileManager.default.moveItem(at: writer.outputURL, to: destination)
        }
    }
}
