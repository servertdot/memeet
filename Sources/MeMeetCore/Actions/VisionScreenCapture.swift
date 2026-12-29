import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit

/// Snapshot of the frontmost macOS window encoded as a downscaled base64 JPEG
/// together with its on-screen window frame for normalized-coordinate click mapping.
public struct VisionWindowSnapshot: Equatable, Sendable {
    public let base64JPEG: String
    public let windowFrame: CGRect
    public let imageWidth: Int
    public let imageHeight: Int
    public let appName: String
    public let windowTitle: String
    public let byteCount: Int

    public init(
        base64JPEG: String,
        windowFrame: CGRect,
        imageWidth: Int,
        imageHeight: Int,
        appName: String,
        windowTitle: String,
        byteCount: Int
    ) {
        self.base64JPEG = base64JPEG
        self.windowFrame = windowFrame
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.appName = appName
        self.windowTitle = windowTitle
        self.byteCount = byteCount
    }
}

/// Opt-in Screen Recording window capture and coordinate mapping utilities for
/// MeMeet's Vision Fallback mode on canvas/design/PDF or visually referenced UIs.
public enum VisionScreenCapture {
    private struct FrontmostWindowDescriptor {
        let windowID: CGWindowID
        let frame: CGRect
        let appName: String
        let windowTitle: String
    }

    private static let canvasAppBundleTokens: [String] = [
        "com.figma.",
        "org.blenderfoundation.blender",
        "com.bohemiancoding.sketch",
        "com.adobe.",
        "com.apple.preview",
        "com.seriflabs.affinity",
        "com.pixelmatorteam.",
        "com.electron.realtimeboard",
        "com.miro.",
        "com.apple.freeform",
        "com.blackmagic-design.davinciresolve",
        "com.canva."
    ]

    private static let canvasAppNameTokens: [String] = [
        "figma",
        "blender",
        "sketch",
        "photoshop",
        "illustrator",
        "after effects",
        "premiere",
        "indesign",
        "acrobat",
        "lightroom",
        "adobe xd",
        "preview",
        "просмотр",
        "affinity",
        "pixelmator",
        "miro",
        "freeform",
        "davinci resolve",
        "canva",
        "excalidraw"
    ]

    private static let visualCommandCues: [String] = [
        // Russian visual/spatial/color cues
        "иконк",
        "значок",
        "значк",
        "картинк",
        "изображен",
        "слева",
        "справа",
        "сверху",
        "снизу",
        "в углу",
        "посередин",
        "в центр",
        "красн",
        "син",
        "зелен",
        "зелён",
        "желт",
        "жёлт",
        "оранжев",
        "фиолетов",
        "посмотри на экран",
        "что на экране",
        "на экране",
        "скриншот",
        "холст",
        "канвас",
        // English visual/spatial/color cues
        "icon",
        "top right",
        "top-right",
        "top left",
        "top-left",
        "bottom right",
        "bottom-right",
        "bottom left",
        "bottom-left",
        "upper right",
        "upper left",
        "lower right",
        "lower left",
        "in the corner",
        "canvas",
        "screenshot",
        "look at screen",
        "look at the screen",
        "what's on screen",
        "on the screen",
        "red button",
        "blue button",
        "green button",
        "yellow button",
        "left side",
        "right side"
    ]

    private static let authLock = NSLock()
    private static var sckConfirmedAuthorized = false

    /// Returns `true` if macOS Screen Recording permission is already granted (never prompts).
    /// Combines `CGPreflightScreenCaptureAccess()`, confirmed `ScreenCaptureKit` state, and a
    /// non-prompting window-title probe (macOS only exposes other apps' `kCGWindowName` when
    /// Screen Recording is granted — works live on macOS 15–27 even when `CGPreflight` is stale).
    public static func isScreenRecordingAuthorized() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        let sckOk = authLock.withLock { sckConfirmedAuthorized }
        if sckOk {
            return true
        }
        return canReadOtherAppWindowTitles()
    }

    /// Prompts the user for macOS Screen Recording permission via the system dialog.
    @discardableResult
    public static func requestScreenRecordingAccess() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Authoritative async macOS 14+ ScreenCaptureKit authorization check/prompt.
    /// Triggers the native macOS ScreenCaptureKit consent flow if not yet granted and caches
    /// confirmation for the current process when granted.
    public static func verifyScreenCaptureKitAccess() async -> Bool {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let ok = !content.displays.isEmpty || !content.windows.isEmpty
            setSCKConfirmedAuthorized(ok)
            return ok
        } catch {
            setSCKConfirmedAuthorized(false)
            return isScreenRecordingAuthorized()
        }
    }

    private static func setSCKConfirmedAuthorized(_ value: Bool) {
        authLock.withLock {
            sckConfirmedAuthorized = value
        }
    }

    /// Non-prompting fallback probe: macOS redacts `kCGWindowName` on all regular windows owned
    /// by other applications unless Screen Recording permission is actively granted to this process.
    private static func canReadOtherAppWindowTitles() -> Bool {
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let windowInfoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }
        let ignoredOwners: Set<String> = ["Window Server", "Dock", "Control Center", "SystemUIServer", "Wallpaper", "Notification Center"]
        for info in windowInfoList {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID != myPID else {
                continue
            }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            if ignoredOwners.contains(ownerName) { continue }
            if let title = info[kCGWindowName as String] as? String,
               !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }
        return false
    }

    /// Returns the on-screen Quartz frame of the frontmost app's primary window, if available.
    public static func frontmostWindowFrame() -> CGRect? {
        findFrontmostWindowDescriptor()?.frame
    }

    /// Captures the frontmost app's active onscreen window as a downscaled JPEG snapshot via
    /// modern ScreenCaptureKit (`SCScreenshotManager`).
    /// Returns `nil` immediately if Screen Recording permission is not already authorized
    /// (never triggers an unexpected permission prompt).
    public static func captureFrontmostWindow(
        maxDimension: CGFloat = 1280,
        jpegQuality: CGFloat = 0.72
    ) -> VisionWindowSnapshot? {
        guard isScreenRecordingAuthorized() else { return nil }
        guard let target = findFrontmostWindowDescriptor() else { return nil }

        guard let rawImage = captureWindowImageViaScreenCaptureKit(
            windowID: target.windowID,
            fallbackBounds: target.frame,
            maxDimension: maxDimension
        ) else {
            return nil
        }

        guard let finalImage = downscaleIfNeeded(rawImage, maxDimension: maxDimension) else {
            return nil
        }

        let clampedQuality = min(1.0, max(0.1, Double(jpegQuality)))
        let bitmapRep = NSBitmapImageRep(cgImage: finalImage)
        guard let jpegData = bitmapRep.representation(
            using: .jpeg,
            properties: [.compressionFactor: NSNumber(value: clampedQuality)]
        ), !jpegData.isEmpty else {
            return nil
        }

        return VisionWindowSnapshot(
            base64JPEG: jpegData.base64EncodedString(),
            windowFrame: target.frame,
            imageWidth: finalImage.width,
            imageHeight: finalImage.height,
            appName: target.appName,
            windowTitle: target.windowTitle,
            byteCount: jpegData.count
        )
    }

    private static func captureWindowImageViaScreenCaptureKit(
        windowID: CGWindowID,
        fallbackBounds: CGRect,
        maxDimension: CGFloat
    ) -> CGImage? {
        final class ImageBox: @unchecked Sendable {
            var image: CGImage?
        }
        let box = ImageBox()
        let semaphore = DispatchSemaphore(value: 0)

        Task.detached(priority: .userInitiated) {
            defer { semaphore.signal() }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
                    return
                }
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                let config = SCStreamConfiguration()
                let srcW = max(1.0, Double(scWindow.frame.width > 0 ? scWindow.frame.width : fallbackBounds.width))
                let srcH = max(1.0, Double(scWindow.frame.height > 0 ? scWindow.frame.height : fallbackBounds.height))
                let scale = min(2.0, Double(maxDimension) / max(srcW, srcH))
                config.width = max(64, Int((srcW * scale).rounded()))
                config.height = max(64, Int((srcH * scale).rounded()))
                config.showsCursor = false
                config.captureResolution = .best
                box.image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                setSCKConfirmedAuthorized(true)
            } catch {
                box.image = nil
            }
        }

        _ = semaphore.wait(timeout: .now() + 2.5)
        return box.image
    }

    /// Decides whether the current Accessibility snapshot + user command warrants attaching a
    /// Vision screenshot of the frontmost window.
    public static func shouldTriggerVisionFallback(
        snapshot: UIInspectionSnapshot,
        command: String
    ) -> Bool {
        // 1. Sparse or empty Accessibility tree (canvas, WebGL, custom GPU/PDF views)
        if snapshot.elements.count < 4 {
            return true
        }

        // 2. Known canvas, design, or PDF viewer applications (or browser tabs hosting them)
        let bundleLower = snapshot.appBundleId.lowercased()
        let appLower = snapshot.appName.lowercased()
        let titleLower = snapshot.windowTitle.lowercased()

        if !bundleLower.isEmpty,
           canvasAppBundleTokens.contains(where: { bundleLower.contains($0) }) {
            return true
        }
        if !appLower.isEmpty,
           canvasAppNameTokens.contains(where: { appLower.contains($0) }) {
            return true
        }
        if titleLower.hasSuffix(".pdf")
            || titleLower.contains(".pdf ")
            || titleLower.contains("figma")
            || titleLower.contains("excalidraw")
            || titleLower.contains("miro") {
            return true
        }

        // 3. Spoken command explicitly references visual layout, icons, colors, or screen inspection
        let commandLower = command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !commandLower.isEmpty else { return false }
        return visualCommandCues.contains { commandLower.contains($0) }
    }

    /// Maps normalized coordinates (`normX`, `normY` in `[0.0, 1.0]`, top-left origin)
    /// into absolute Quartz screen coordinates inside `windowFrame`.
    public static func resolveScreenPoint(
        normX: Double,
        normY: Double,
        windowFrame: CGRect
    ) -> CGPoint {
        let safeX = normX.isFinite ? normX : 0.5
        let safeY = normY.isFinite ? normY : 0.5
        let cx = min(1.0, max(0.0, safeX))
        let cy = min(1.0, max(0.0, safeY))
        return CGPoint(
            x: windowFrame.origin.x + CGFloat(cx) * windowFrame.width,
            y: windowFrame.origin.y + CGFloat(cy) * windowFrame.height
        )
    }

    // MARK: - Private Helpers

    private static func findFrontmostWindowDescriptor() -> FrontmostWindowDescriptor? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let bundleId = app.bundleIdentifier ?? ""
        if SmartContextReader.privacyBlacklist.contains(bundleId)
            || (!bundleId.isEmpty && bundleId == Bundle.main.bundleIdentifier) {
            return nil
        }

        let targetPID = app.processIdentifier
        guard let windowInfoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        for info in windowInfoList {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == targetPID else {
                continue
            }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 80,
                  bounds.height >= 80 else {
                continue
            }

            guard let windowNumber = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else {
                continue
            }

            let appName = app.localizedName
                ?? (info[kCGWindowOwnerName as String] as? String)
                ?? ""
            let windowTitle = (info[kCGWindowName as String] as? String) ?? ""

            return FrontmostWindowDescriptor(
                windowID: CGWindowID(windowNumber),
                frame: bounds,
                appName: appName,
                windowTitle: windowTitle
            )
        }

        return nil
    }

    private static func downscaleIfNeeded(_ image: CGImage, maxDimension: CGFloat) -> CGImage? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }

        let limit = max(64.0, Double(maxDimension))
        let maxSide = Double(max(srcW, srcH))
        guard maxSide > limit else { return image }

        let scale = limit / maxSide
        let dstW = max(1, Int((Double(srcW) * scale).rounded()))
        let dstH = max(1, Int((Double(srcH) * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage() ?? image
    }
}
