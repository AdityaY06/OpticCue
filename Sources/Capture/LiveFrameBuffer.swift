import AppKit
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

    private struct ObserverBox: @unchecked Sendable {
        let wakeObserver: NSObjectProtocol?
        let screenObserver: NSObjectProtocol?
    }

    private struct SessionState: @unchecked Sendable {
        var stream: SCStream?
        var geometry: StreamGeometry?
        var targetProvider: (@MainActor @Sendable () -> ScreenCaptureService.CaptureTarget?)?
        var fallbackTarget: ScreenCaptureService.CaptureTarget?
        var observers: ObserverBox?
        var isRestarting: Bool = false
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

    func start(
        target: ScreenCaptureService.CaptureTarget,
        targetProvider: (@MainActor @Sendable () -> ScreenCaptureService.CaptureTarget?)? = nil
    ) async throws {
        await stop()

        installLifecycleObservers()
        sessionLock.withLock { session in
            session.targetProvider = targetProvider
            session.fallbackTarget = target
        }

        try await startStreamInternal(target: target)
    }

    func stop() async {
        let (streamBox, observers): (StreamBox?, ObserverBox?) = sessionLock.withLock { session in
            let currentStream = session.stream.map { StreamBox(stream: $0) }
            let currentObservers = session.observers
            session.stream = nil
            session.geometry = nil
            session.targetProvider = nil
            session.fallbackTarget = nil
            session.observers = nil
            session.isRestarting = false
            return (currentStream, currentObservers)
        }
        frameLock.withLock { $0 = nil }

        if let wakeObserver = observers?.wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let screenObserver = observers?.screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }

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

    // MARK: - Internal Stream & Sleep/Display Recovery

    private func startStreamInternal(target: ScreenCaptureService.CaptureTarget) async throws {
        let setup = try await ScreenCaptureService.resolveStreamSetup(for: target)
        try Task.checkCancellation()
        let config = setup.configuration
        config.minimumFrameInterval = CMTime(value: 1, timescale: 8) // 8 FPS cap during active automation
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
        let oldStream: StreamBox? = sessionLock.withLock { session in
            let previous = session.stream.map { StreamBox(stream: $0) }
            session.stream = streamBox.stream
            session.geometry = geometry
            session.fallbackTarget = target
            return previous
        }
        frameLock.withLock { $0 = nil }

        if let previous = oldStream?.stream {
            try? await previous.stopCapture()
        }

        do {
            try await stream.startCapture()
            try Task.checkCancellation()
        } catch {
            sessionLock.withLock { session in
                if session.stream === streamBox.stream {
                    session.stream = nil
                    session.geometry = nil
                }
            }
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

    private func installLifecycleObservers() {
        let wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.recoverStreamAfterSystemChange(reason: "wake")
            }
        }

        let screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.recoverStreamAfterSystemChange(reason: "display change")
            }
        }

        let box = ObserverBox(wakeObserver: wakeObserver, screenObserver: screenObserver)
        sessionLock.withLock { session in
            if let oldWake = session.observers?.wakeObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(oldWake)
            }
            if let oldScreen = session.observers?.screenObserver {
                NotificationCenter.default.removeObserver(oldScreen)
            }
            session.observers = box
        }
    }

    private func recoverStreamAfterSystemChange(reason: String) async {
        let stateInfo = sessionLock.withLock { session -> (shouldRecover: Bool, provider: (@MainActor @Sendable () -> ScreenCaptureService.CaptureTarget?)?, fallback: ScreenCaptureService.CaptureTarget?) in
            guard session.observers != nil, !session.isRestarting else {
                return (false, nil, nil)
            }
            session.isRestarting = true
            return (true, session.targetProvider, session.fallbackTarget)
        }
        guard stateInfo.shouldRecover else { return }

        defer {
            sessionLock.withLock { $0.isRestarting = false }
        }

        // Brief settle after wake or display reconfiguration before probing SCShareableContent.
        try? await Task.sleep(for: .milliseconds(250))

        let refreshedTarget: ScreenCaptureService.CaptureTarget?
        if let provider = stateInfo.provider {
            refreshedTarget = await MainActor.run { provider() }
        } else {
            refreshedTarget = stateInfo.fallback
        }

        guard let refreshedTarget else { return }
        do {
            try await startStreamInternal(target: refreshedTarget)
            await MainActor.run {
                DiagnosticLog.shared.record("Recovered SCStream after \(reason)")
            }
        } catch {
            // Will gracefully fall back to one-shot ScreenCaptureService.capture in AutomationEngine.
        }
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
        let hadObservers = sessionLock.withLock { session -> Bool in
            if session.stream === streamBox.stream {
                session.stream = nil
                session.geometry = nil
            }
            return session.observers != nil
        }
        frameLock.withLock { $0 = nil }

        if hadObservers {
            Task {
                await recoverStreamAfterSystemChange(reason: "stream stop")
            }
        }
    }
}
