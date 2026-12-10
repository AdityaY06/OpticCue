import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import ScreenCaptureKit
import VideoToolbox

final class LiveFrameBuffer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct LatestFrameEntry: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
        let screenRect: CGRect
        let displayLocalRect: CGRect
        let scaleFactor: CGFloat
        let capturedAt: Date
        let sequence: UInt64
    }

    struct StreamSnapshot: Sendable {
        let capturedImage: ScreenCaptureService.CapturedImage
        let sequence: UInt64
    }

    private struct StreamGeometry: Sendable {
        let screenRect: CGRect
        let displayLocalRect: CGRect
        let scaleFactor: CGFloat
    }

    private struct StreamBox: @unchecked Sendable {
        let stream: SCStream
    }

    private struct PixelBufferBox: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
    }

    private struct SessionState: @unchecked Sendable {
        var stream: SCStream?
        var geometry: StreamGeometry?
    }

    private let frameLock = OSAllocatedUnfairLock<LatestFrameEntry?>(initialState: nil)
    private let sessionLock = OSAllocatedUnfairLock<SessionState>(initialState: SessionState())
    private let outputQueue = DispatchQueue(
        label: "com.sinofgreed.opticcue.liveframebuffer.output",
        qos: .userInteractive
    )

    var isActive: Bool {
        sessionLock.withLock { $0.stream != nil }
    }

    func start(target: ScreenCaptureService.CaptureTarget) async throws {
        await stop()

        let setup = try await ScreenCaptureService.resolveStreamSetup(for: target)
        try Task.checkCancellation()
        let config = setup.configuration
        config.minimumFrameInterval = CMTime(value: 1, timescale: 8) // 8 FPS cap
        config.queueDepth = 3
        config.showsCursor = false

        let geometry = StreamGeometry(
            screenRect: setup.screenRect,
            displayLocalRect: setup.displayLocalRect,
            scaleFactor: setup.scaleFactor
        )

        let stream = SCStream(filter: setup.filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)

        let streamBox = StreamBox(stream: stream)
        sessionLock.withLock { session in
            session.stream = streamBox.stream
            session.geometry = geometry
        }
        frameLock.withLock { $0 = nil }

        do {
            try await stream.startCapture()
            try Task.checkCancellation()
        } catch {
            await stop()
            if error is CancellationError {
                throw error
            }
            throw ScreenCaptureService.CaptureError.captureFailed(error.localizedDescription)
        }

        // Wait briefly for the initial frame to arrive in the ring buffer.
        let deadline = ContinuousClock.now + .milliseconds(350)
        while ContinuousClock.now < deadline {
            if latestFrameSequence() != nil {
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    func stop() async {
        let streamBox: StreamBox? = sessionLock.withLock { session in
            let current = session.stream.map { StreamBox(stream: $0) }
            session.stream = nil
            session.geometry = nil
            return current
        }
        frameLock.withLock { $0 = nil }

        if let streamToStop = streamBox?.stream {
            try? await streamToStop.stopCapture()
        }
    }

    func latestFrameSequence() -> UInt64? {
        frameLock.withLock { $0?.sequence }
    }

    func latestFrameSnapshot() -> StreamSnapshot? {
        guard let entry = frameLock.withLock({ $0 }) else {
            return nil
        }

        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(entry.pixelBuffer, options: nil, imageOut: &cgImage)
        guard status == noErr, let cgImage else {
            return nil
        }

        let captured = ScreenCaptureService.CapturedImage(
            cgImage: cgImage,
            screenRect: entry.screenRect,
            displayLocalRect: entry.displayLocalRect,
            pixelSize: CGSize(width: cgImage.width, height: cgImage.height),
            scaleFactor: entry.scaleFactor,
            capturedAt: entry.capturedAt
        )
        return StreamSnapshot(capturedImage: captured, sequence: entry.sequence)
    }

    func captureFrame(fallbackTarget: ScreenCaptureService.CaptureTarget) async throws -> ScreenCaptureService.CapturedImage {
        if let snapshot = latestFrameSnapshot() {
            return snapshot.capturedImage
        }
        return try await ScreenCaptureService.capture(fallbackTarget)
    }

    // MARK: - SCStreamOutput & SCStreamDelegate

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete
        else {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let streamBox = StreamBox(stream: stream)
        let bufferBox = PixelBufferBox(pixelBuffer: pixelBuffer)

        let geometry = sessionLock.withLock { session -> StreamGeometry? in
            guard session.stream === streamBox.stream else { return nil }
            return session.geometry
        }
        guard let geometry else { return }

        frameLock.withLock { current in
            let nextSeq = (current?.sequence ?? 0) &+ 1
            current = LatestFrameEntry(
                pixelBuffer: bufferBox.pixelBuffer,
                screenRect: geometry.screenRect,
                displayLocalRect: geometry.displayLocalRect,
                scaleFactor: geometry.scaleFactor,
                capturedAt: Date(),
                sequence: nextSeq
            )
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let streamBox = StreamBox(stream: stream)
        sessionLock.withLock { session in
            if session.stream === streamBox.stream {
                session.stream = nil
                session.geometry = nil
            }
        }
        frameLock.withLock { $0 = nil }
    }
}
