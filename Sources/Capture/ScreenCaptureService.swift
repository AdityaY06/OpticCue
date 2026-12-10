import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

enum ScreenCaptureService {
    struct CaptureTarget: Sendable {
        let screenRect: CGRect
        let primaryDisplayHeight: CGFloat
        let preferredDisplayID: CGDirectDisplayID?
        let displayScaleFactors: [CGDirectDisplayID: CGFloat]
        let fallbackScaleFactor: CGFloat

        init(
            screenRect: CGRect,
            primaryDisplayHeight: CGFloat? = nil,
            preferredDisplayID: CGDirectDisplayID? = nil,
            displayScaleFactors: [CGDirectDisplayID: CGFloat] = [:],
            fallbackScaleFactor: CGFloat = 2.0
        ) {
            self.screenRect = screenRect
            self.primaryDisplayHeight = primaryDisplayHeight ?? CGDisplayBounds(CGMainDisplayID()).height
            self.preferredDisplayID = preferredDisplayID
            self.displayScaleFactors = displayScaleFactors
            self.fallbackScaleFactor = fallbackScaleFactor
        }

        @MainActor
        init(panel: NSPanel) {
            let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero })
                ?? NSScreen.screens.first
            let panelScreen = panel.screen
                ?? NSScreen.screens.first(where: { $0.frame.intersects(panel.frame) })
                ?? NSScreen.main

            var scaleFactorsByDisplayID: [CGDirectDisplayID: CGFloat] = [:]
            for screen in NSScreen.screens {
                if let displayID = screen.displayID {
                    scaleFactorsByDisplayID[displayID] = screen.backingScaleFactor
                }
            }

            self.init(
                screenRect: panel.frame,
                primaryDisplayHeight: primaryScreen?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height,
                preferredDisplayID: panelScreen?.displayID,
                displayScaleFactors: scaleFactorsByDisplayID,
                fallbackScaleFactor: panelScreen?.backingScaleFactor ?? 2.0
            )
        }
    }

    struct CapturedImage: Sendable {
        let cgImage: CGImage
        let screenRect: CGRect
        let displayLocalRect: CGRect
        let pixelSize: CGSize
        let scaleFactor: CGFloat
        let capturedAt: Date

        func pngData() throws -> Data {
            try encode(type: UTType.png, properties: nil)
        }

        func jpegData(compressionQuality: CGFloat = 0.85) throws -> Data {
            let clamped = min(max(compressionQuality, 0.0), 1.0)
            let properties: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: clamped
            ]
            return try encode(type: UTType.jpeg, properties: properties as CFDictionary)
        }

        private func encode(type: UTType, properties: CFDictionary?) throws -> Data {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                data,
                type.identifier as CFString,
                1,
                nil
            ) else {
                throw CaptureError.imageEncodingFailed
            }
            CGImageDestinationAddImage(destination, cgImage, properties)
            guard CGImageDestinationFinalize(destination) else {
                throw CaptureError.imageEncodingFailed
            }
            return data as Data
        }
    }

    enum CaptureError: LocalizedError, Sendable {
        case permissionDenied
        case overlayNotVisible
        case invalidCaptureRect
        case displayNotFound
        case imageEncodingFailed
        case captureFailed(String)

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "Screen Recording permission required (System Settings > Privacy & Security > Screen Recording)"
            case .overlayNotVisible:
                return "Overlay frame is not visible; open Setup Frame first"
            case .invalidCaptureRect:
                return "Overlay frame is outside display bounds or too small to capture"
            case .displayNotFound:
                return "Could not locate a display for the overlay frame"
            case .imageEncodingFailed:
                return "Failed to encode captured screenshot"
            case .captureFailed(let message):
                return "Screen capture failed: \(message)"
            }
        }
    }

    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestPermissionIfNeeded() -> Bool {
        CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
    }

    @MainActor
    static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    static func captureImage(for panel: NSPanel) async throws -> CGImage {
        try await capture(CaptureTarget(panel: panel)).cgImage
    }

    struct StreamSetup: @unchecked Sendable {
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
        let screenRect: CGRect
        let displayLocalRect: CGRect
        let scaleFactor: CGFloat
    }

    static func resolveStreamSetup(for target: CaptureTarget) async throws -> StreamSetup {
        guard target.screenRect.width >= 2, target.screenRect.height >= 2 else {
            throw CaptureError.invalidCaptureRect
        }

        let quartzRect = quartzRect(
            fromAppKitRect: target.screenRect,
            primaryDisplayHeight: target.primaryDisplayHeight
        )

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
        } catch {
            throw mapCaptureError(error)
        }

        guard let display = bestDisplay(
            for: quartzRect,
            in: content.displays,
            preferredDisplayID: target.preferredDisplayID
        ) else {
            throw CaptureError.displayNotFound
        }

        let clippedQuartzRect = quartzRect.intersection(display.frame)
        guard !clippedQuartzRect.isNull,
              clippedQuartzRect.width >= 2,
              clippedQuartzRect.height >= 2
        else {
            throw CaptureError.invalidCaptureRect
        }

        let sourceRect = CGRect(
            x: clippedQuartzRect.origin.x - display.frame.origin.x,
            y: clippedQuartzRect.origin.y - display.frame.origin.y,
            width: clippedQuartzRect.width,
            height: clippedQuartzRect.height
        )
        let capturedScreenRect = appKitRect(
            fromQuartzRect: clippedQuartzRect,
            primaryDisplayHeight: target.primaryDisplayHeight
        )

        let bundleID = Bundle.main.bundleIdentifier
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let excludedApplications = content.applications.filter { app in
            if let bundleID, app.bundleIdentifier == bundleID {
                return true
            }
            return app.processID == currentPID
        }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: excludedApplications,
            exceptingWindows: []
        )

        let screenScale = target.displayScaleFactors[display.displayID]
        let filterScale = CGFloat(SCShareableContent.info(for: filter).pointPixelScale)
        let scaleFactor: CGFloat
        if let screenScale, screenScale > 0 {
            scaleFactor = screenScale
        } else if filterScale > 0 {
            scaleFactor = filterScale
        } else {
            scaleFactor = target.fallbackScaleFactor
        }

        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = max(1, Int((sourceRect.width * scaleFactor).rounded()))
        config.height = max(1, Int((sourceRect.height * scaleFactor).rounded()))
        config.showsCursor = false
        config.preservesAspectRatio = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.captureResolution = .best

        return StreamSetup(
            filter: filter,
            configuration: config,
            screenRect: capturedScreenRect,
            displayLocalRect: sourceRect,
            scaleFactor: scaleFactor
        )
    }

    static func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        let setup = try await resolveStreamSetup(for: target)

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: setup.filter,
                configuration: setup.configuration
            )
        } catch {
            throw mapCaptureError(error)
        }

        return CapturedImage(
            cgImage: image,
            screenRect: setup.screenRect,
            displayLocalRect: setup.displayLocalRect,
            pixelSize: CGSize(width: image.width, height: image.height),
            scaleFactor: setup.scaleFactor,
            capturedAt: Date()
        )
    }

    static func quartzRect(fromAppKitRect rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryDisplayHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    static func appKitRect(fromQuartzRect rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryDisplayHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    static func bestDisplay(
        for quartzRect: CGRect,
        in displays: [SCDisplay],
        preferredDisplayID: CGDirectDisplayID?
    ) -> SCDisplay? {
        let bestByArea = displays.max { lhs, rhs in
            let lhsArea = intersectionArea(quartzRect, lhs.frame)
            let rhsArea = intersectionArea(quartzRect, rhs.frame)
            return lhsArea < rhsArea
        }

        if let bestByArea, intersectionArea(quartzRect, bestByArea.frame) > 0 {
            return bestByArea
        }

        if let preferredDisplayID,
           let preferred = displays.first(where: { $0.displayID == preferredDisplayID }) {
            return preferred
        }

        return displays.first
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        return intersection.width * intersection.height
    }

    private static func mapCaptureError(_ error: Error) -> CaptureError {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           nsError.code == SCStreamError.userDeclined.rawValue {
            return .permissionDenied
        }
        return .captureFailed(error.localizedDescription)
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(number.uint32Value)
    }
}
