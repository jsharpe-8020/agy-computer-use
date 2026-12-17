import AppKit
import CoreGraphics
import Foundation

/// Logical display point in CoreGraphics / Accessibility top-left global coordinate space.
/// Cannot be constructed directly outside `AgyCUCore` without going through validated geometry factories.
public struct GlobalPoint: Equatable, Sendable {
    public let x: Double
    public let y: Double

    internal init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }

    public func toDict() -> [String: Double] {
        ["x": (x * 100).rounded() / 100, "y": (y * 100).rounded() / 100]
    }
}

/// Logical point relative to the top-left of a specific window.
public struct WindowPoint: Equatable, Sendable {
    public let x: Double
    public let y: Double

    internal init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Pixel coordinate inside a specific captured/returned image (top-left origin).
public struct ImagePoint: Equatable, Sendable {
    public let x: Double
    public let y: Double

    internal init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Rectangle in CG/AX top-left global logical coordinates.
public struct GlobalRect: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    internal init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    public var center: GlobalPoint { GlobalPoint(x: x + width / 2.0, y: y + height / 2.0) }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public func contains(_ p: GlobalPoint, tolerance: Double = 0.5) -> Bool {
        p.x >= x - tolerance && p.x <= maxX + tolerance &&
        p.y >= y - tolerance && p.y <= maxY + tolerance
    }

    public func intersects(_ other: GlobalRect) -> Bool {
        x < other.maxX && maxX > other.x && y < other.maxY && maxY > other.y
    }

    public func approxEquals(_ other: GlobalRect, tolerance: Double = 1.5) -> Bool {
        abs(x - other.x) <= tolerance &&
        abs(y - other.y) <= tolerance &&
        abs(width - other.width) <= tolerance &&
        abs(height - other.height) <= tolerance
    }

    public func toArray() -> [Int] {
        [Int(x.rounded()), Int(y.rounded()), Int(width.rounded()), Int(height.rounded())]
    }
}

/// Rectangle relative to the top-left of a scoped window (logical points).
public struct WindowRect: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    internal init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public func toArray() -> [Int] {
        [Int(x.rounded()), Int(y.rounded()), Int(width.rounded()), Int(height.rounded())]
    }
}

/// Pixel rectangle inside a returned image (top-left origin).
public struct ImageRect: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    internal init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public var center: ImagePoint { ImagePoint(x: x + width / 2.0, y: y + height / 2.0) }

    public func toArray() -> [Int] {
        [Int(x.rounded()), Int(y.rounded()), Int(width.rounded()), Int(height.rounded())]
    }
}

/// Validated coordinate space constructors for internal & test callers.
public enum CoordinateSpace {
    public static func globalPoint(x: Double, y: Double) -> GlobalPoint {
        GlobalPoint(x: x, y: y)
    }

    public static func globalRect(x: Double, y: Double, width: Double, height: Double) -> GlobalRect {
        GlobalRect(x: x, y: y, width: width, height: height)
    }

    public static func windowRect(x: Double, y: Double, width: Double, height: Double) -> WindowRect {
        WindowRect(x: x, y: y, width: width, height: height)
    }

    public static func imagePoint(x: Double, y: Double) -> ImagePoint {
        ImagePoint(x: x, y: y)
    }

    public static func imageRect(x: Double, y: Double, width: Double, height: Double) -> ImageRect {
        ImageRect(x: x, y: y, width: width, height: height)
    }
}

/// Display descriptor in CG global top-left logical coordinates.
public struct DisplayInfo: Sendable {
    public let displayId: CGDirectDisplayID
    public let name: String
    public let isMain: Bool
    public let frame: GlobalRect
    public let visibleFrame: GlobalRect
    public let backingScaleFactor: Double

    public func toDict() -> [String: Any] {
        [
            "display_id": Int(displayId),
            "name": name,
            "is_main": isMain,
            "frame": frame.toArray(),
            "visible_frame": visibleFrame.toArray(),
            "scale": backingScaleFactor
        ]
    }
}

/// Isolates AppKit (bottom-left, primary-screen-relative) <-> CG/AX (top-left global) Y-flip math.
public enum DisplayGeometry {
    /// Convert an AppKit bottom-left point (e.g. `NSEvent.mouseLocation`) to CG top-left global space.
    /// `primaryScreenHeight` MUST be `NSScreen.screens.first?.frame.height` (the screen with origin (0,0) in AppKit).
    public static func appKitToGlobal(_ nsPoint: CGPoint, primaryScreenHeight: Double) -> GlobalPoint {
        GlobalPoint(x: Double(nsPoint.x), y: primaryScreenHeight - Double(nsPoint.y))
    }

    /// Convert a CG top-left global point to AppKit bottom-left space.
    public static func globalToAppKit(_ point: GlobalPoint, primaryScreenHeight: Double) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    /// Convert an AppKit bottom-left rect to CG top-left global space.
    public static func appKitRectToGlobal(_ nsRect: CGRect, primaryScreenHeight: Double) -> GlobalRect {
        let topY = primaryScreenHeight - Double(nsRect.origin.y + nsRect.size.height)
        return GlobalRect(
            x: Double(nsRect.origin.x),
            y: topY,
            width: Double(nsRect.size.width),
            height: Double(nsRect.size.height)
        )
    }

    /// Primary screen height used as the AppKit/CG origin pivot.
    public static func primaryScreenHeight() -> Double {
        let mainScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        return Double(mainScreen?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height)
    }

    /// Enumerate all connected displays in CG global top-left coordinates.
    public static func currentDisplays() -> [DisplayInfo] {
        let pivotHeight = primaryScreenHeight()
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            let mainId = CGMainDisplayID()
            let bounds = CGDisplayBounds(mainId)
            let rect = GlobalRect(x: bounds.origin.x, y: bounds.origin.y, width: bounds.width, height: bounds.height)
            return [DisplayInfo(displayId: mainId, name: "Main Display", isMain: true, frame: rect, visibleFrame: rect, backingScaleFactor: 1.0)]
        }

        return screens.enumerated().map { idx, screen in
            let idNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            let displayId = CGDirectDisplayID(idNum?.uint32Value ?? (idx == 0 ? CGMainDisplayID() : 0))
            let frame = appKitRectToGlobal(screen.frame, primaryScreenHeight: pivotHeight)
            let visible = appKitRectToGlobal(screen.visibleFrame, primaryScreenHeight: pivotHeight)
            let isMain = (screen.frame.origin == .zero) || (displayId == CGMainDisplayID())
            return DisplayInfo(
                displayId: displayId,
                name: screen.localizedName,
                isMain: isMain,
                frame: frame,
                visibleFrame: visible,
                backingScaleFactor: Double(screen.backingScaleFactor)
            )
        }
    }

    /// Verify a global point lies on at least one active display (or inside provided display rects).
    public static func isPointOnAnyDisplay(_ point: GlobalPoint, displays: [DisplayInfo]? = nil) -> Bool {
        let list = displays ?? currentDisplays()
        return list.contains { $0.frame.contains(point, tolerance: 1.0) }
    }
}

/// Immutable transform tying a returned image ID to the exact window epoch, frame, ROI, and pixel dimensions.
public struct ImageTransform: Sendable {
    public let imageId: String
    public let windowId: CGWindowID
    public let windowEpoch: Int
    public let windowFrame: GlobalRect
    public let roiInWindow: WindowRect
    public let imageWidth: Int
    public let imageHeight: Int
    public let createdAt: Date

    public init(
        imageId: String,
        windowId: CGWindowID,
        windowEpoch: Int,
        windowFrame: GlobalRect,
        roiInWindow: WindowRect,
        imageWidth: Int,
        imageHeight: Int,
        createdAt: Date = Date()
    ) {
        self.imageId = imageId
        self.windowId = windowId
        self.windowEpoch = windowEpoch
        self.windowFrame = windowFrame
        self.roiInWindow = roiInWindow
        self.imageWidth = max(1, imageWidth)
        self.imageHeight = max(1, imageHeight)
        self.createdAt = createdAt
    }

    /// Map an image pixel point back to global display coordinates, rejecting stale windows and out-of-bounds clicks.
    public func toGlobal(
        _ p: ImagePoint,
        currentWindowId: CGWindowID,
        currentWindowFrame: GlobalRect,
        currentEpoch: Int
    ) throws -> GlobalPoint {
        if currentWindowId != windowId {
            throw CUError(
                .staleImage,
                "image_id '\(imageId)' belongs to window \(windowId), not active window \(currentWindowId).",
                details: ["image_id": imageId, "expected_window_id": Int(windowId), "current_window_id": Int(currentWindowId)]
            )
        }
        if currentEpoch != windowEpoch || !windowFrame.approxEquals(currentWindowFrame, tolerance: 1.5) {
            throw CUError(
                .staleImage,
                "Window \(windowId) changed since image '\(imageId)' was captured (epoch \(windowEpoch) vs \(currentEpoch), or moved/resized). Re-run cu_observe.",
                details: [
                    "image_id": imageId,
                    "image_epoch": windowEpoch,
                    "current_epoch": currentEpoch,
                    "image_window_frame": windowFrame.toArray(),
                    "current_window_frame": currentWindowFrame.toArray()
                ]
            )
        }

        guard p.x >= 0, p.x <= Double(imageWidth), p.y >= 0, p.y <= Double(imageHeight) else {
            throw CUError(
                .outOfBounds,
                "Image coordinate (\(p.x), \(p.y)) is outside image bounds \(imageWidth)x\(imageHeight).",
                details: ["x": p.x, "y": p.y, "image_width": imageWidth, "image_height": imageHeight]
            )
        }

        let normX = p.x / Double(imageWidth)
        let normY = p.y / Double(imageHeight)
        let winX = roiInWindow.x + normX * roiInWindow.width
        let winY = roiInWindow.y + normY * roiInWindow.height

        let global = GlobalPoint(x: windowFrame.x + winX, y: windowFrame.y + winY)
        guard currentWindowFrame.contains(global, tolerance: 1.0) else {
            throw CUError(
                .outOfBounds,
                "Resolved point (\(global.x), \(global.y)) falls outside window \(windowId) frame \(currentWindowFrame.toArray())."
            )
        }
        return global
    }

    /// Map a global display point into this image's pixel space if inside its ROI.
    public func toImage(_ g: GlobalPoint) -> ImagePoint? {
        let winX = g.x - windowFrame.x
        let winY = g.y - windowFrame.y
        guard winX >= roiInWindow.x - 1.0, winX <= roiInWindow.maxX + 1.0,
              winY >= roiInWindow.y - 1.0, winY <= roiInWindow.maxY + 1.0,
              roiInWindow.width > 0, roiInWindow.height > 0 else {
            return nil
        }
        let px = ((winX - roiInWindow.x) / roiInWindow.width) * Double(imageWidth)
        let py = ((winY - roiInWindow.y) / roiInWindow.height) * Double(imageHeight)
        return ImagePoint(x: min(Double(imageWidth), max(0, px)), y: min(Double(imageHeight), max(0, py)))
    }

    /// Map a global rectangle into this image's pixel space (clamped to image bounds), returning nil if disjoint.
    public func toImageRect(_ g: GlobalRect) -> ImageRect? {
        let gx1 = max(g.x, windowFrame.x + roiInWindow.x)
        let gy1 = max(g.y, windowFrame.y + roiInWindow.y)
        let gx2 = min(g.maxX, windowFrame.x + roiInWindow.maxX)
        let gy2 = min(g.maxY, windowFrame.y + roiInWindow.maxY)
        guard gx2 > gx1, gy2 > gy1, roiInWindow.width > 0, roiInWindow.height > 0 else {
            return nil
        }
        let x1 = ((gx1 - windowFrame.x - roiInWindow.x) / roiInWindow.width) * Double(imageWidth)
        let y1 = ((gy1 - windowFrame.y - roiInWindow.y) / roiInWindow.height) * Double(imageHeight)
        let x2 = ((gx2 - windowFrame.x - roiInWindow.x) / roiInWindow.width) * Double(imageWidth)
        let y2 = ((gy2 - windowFrame.y - roiInWindow.y) / roiInWindow.height) * Double(imageHeight)
        return ImageRect(x: x1, y: y1, width: max(1, x2 - x1), height: max(1, y2 - y1))
    }

    /// Convert a zoom region specified in this image's pixel coordinates into window-relative points for the next capture.
    public func subROI(imageRect: ImageRect) throws -> WindowRect {
        guard imageRect.width >= 4, imageRect.height >= 4 else {
            throw CUError(.invalidParams, "ROI region width and height must be at least 4 pixels.")
        }
        let clampedX1 = max(0.0, min(Double(imageWidth), imageRect.x))
        let clampedY1 = max(0.0, min(Double(imageHeight), imageRect.y))
        let clampedX2 = max(0.0, min(Double(imageWidth), imageRect.x + imageRect.width))
        let clampedY2 = max(0.0, min(Double(imageHeight), imageRect.y + imageRect.height))
        guard clampedX2 - clampedX1 >= 4, clampedY2 - clampedY1 >= 4 else {
            throw CUError(.outOfBounds, "ROI region does not overlap image '\(imageId)'.")
        }

        let winX = roiInWindow.x + (clampedX1 / Double(imageWidth)) * roiInWindow.width
        let winY = roiInWindow.y + (clampedY1 / Double(imageHeight)) * roiInWindow.height
        let winW = ((clampedX2 - clampedX1) / Double(imageWidth)) * roiInWindow.width
        let winH = ((clampedY2 - clampedY1) / Double(imageHeight)) * roiInWindow.height
        return WindowRect(x: winX, y: winY, width: winW, height: winH)
    }

    public func toMetadataDict() -> [String: Any] {
        [
            "image_id": imageId,
            "window_id": Int(windowId),
            "window_epoch": windowEpoch,
            "window_frame": windowFrame.toArray(),
            "roi_in_window": roiInWindow.toArray(),
            "image_width": imageWidth,
            "image_height": imageHeight
        ]
    }
}
