import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import os
import ScreenCaptureKit

/// Process-wide lazy Metal-backed Core Image context. Sharing a single instance avoids allocating
/// ~10-30 MB of duplicate Metal heaps/pipelines per PiP panel, glow overlay, and lyrics view.
enum SharedCIContext {
    static let shared: CIContext = CIContext(options: [
        .cacheIntermediates: false,
    ])
}

/// Pure, testable fullscreen detection policy shared by gesture guards and capture startup.
enum FullscreenWindowPolicy {
    /// Detects borderless fullscreen windows (games, video players, custom fullscreen shells) that
    /// do not publish `AXFullScreen` yet cover an entire physical display including its menu-bar
    /// edge. Ordinary maximized windows sit below the menu bar (minY >= display.minY + 22) and
    /// remain eligible.
    static func isBorderlessFullscreen(
        windowFrame: CGRect,
        physicalFrames: [CGRect],
        edgeTolerance: CGFloat = 4
    ) -> Bool {
        guard windowFrame.width > 0, windowFrame.height > 0 else { return false }
        for display in physicalFrames where display.width > 0 && display.height > 0 {
            let coversEdges = abs(windowFrame.minX - display.minX) <= edgeTolerance
                && abs(windowFrame.minY - display.minY) <= edgeTolerance
                && abs(windowFrame.maxX - display.maxX) <= edgeTolerance
                && abs(windowFrame.maxY - display.maxY) <= edgeTolerance
            if coversEdges {
                return true
            }
            let intersection = windowFrame.intersection(display)
            if !intersection.isNull {
                let coverage = (intersection.width * intersection.height) / (display.width * display.height)
                if coverage >= 0.985 && abs(windowFrame.minY - display.minY) <= edgeTolerance {
                    return true
                }
            }
        }
        return false
    }

    static func shouldBlockGestureActivation(
        isAXFullScreen: Bool,
        windowFrame: CGRect,
        physicalFrames: [CGRect]
    ) -> Bool {
        isAXFullScreen || isBorderlessFullscreen(windowFrame: windowFrame, physicalFrames: physicalFrames)
    }
}

/// Event-driven cache of display topology metrics in Quartz global coordinates.
/// Eliminates repeated `NSScreen.screens` and `CGDisplayBounds` queries on 120-1000 Hz mouse-move
/// and video-frame hot paths. Automatically refreshes when macOS publishes a screen parameter
/// change or when PiPanel's own `VirtualDisplayHost` registry mutates.
@MainActor
final class ScreenGeometryCache {
    static let shared = ScreenGeometryCache()

    private var cachedPrimaryScreenHeight: CGFloat = 0
    private var cachedPhysicalFrames: [CGRect] = []
    private var cachedManagedFrames: [CGRect] = []
    private var cachedMaxPhysicalFPS: Int = DisplayRefreshRate.fallbackFPS
    private var lastTopologyVersion: UInt64 = .max
    private var isDirty = true
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.invalidate()
            }
        }
    }

    func invalidate() {
        isDirty = true
    }

    var primaryScreenHeight: CGFloat {
        refreshIfNeeded()
        return cachedPrimaryScreenHeight
    }

    var physicalDisplayFrames: [CGRect] {
        refreshIfNeeded()
        return cachedPhysicalFrames
    }

    var managedDisplayFrames: [CGRect] {
        refreshIfNeeded()
        return cachedManagedFrames
    }

    var maximumPhysicalFPS: Int {
        refreshIfNeeded()
        return cachedMaxPhysicalFPS
    }

    func quartzPoint(fromAppKitPoint point: CGPoint) -> CGPoint {
        CoordinateTranslator.quartzPoint(
            fromAppKitPoint: point,
            primaryScreenHeight: primaryScreenHeight
        )
    }

    func appKitFrame(fromQuartzFrame frame: CGRect) -> CGRect {
        CoordinateTranslator.appKitFrame(
            fromQuartzFrame: frame,
            primaryScreenHeight: primaryScreenHeight
        )
    }

    private func refreshIfNeeded() {
        let topologyVersion = VirtualDisplayHost.topologyVersion
        guard isDirty || topologyVersion != lastTopologyVersion else { return }
        isDirty = false
        lastTopologyVersion = topologyVersion

        let screens = NSScreen.screens
        cachedPrimaryScreenHeight = screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height

        let managedIDs = VirtualDisplayHost.activeDisplayIDs
        var managed: [CGRect] = []
        managed.reserveCapacity(managedIDs.count)
        for displayID in managedIDs {
            let bounds = CGDisplayBounds(displayID)
            if bounds.width > 0 && bounds.height > 0 {
                managed.append(bounds)
            }
        }
        cachedManagedFrames = managed

        var physical: [CGRect] = []
        physical.reserveCapacity(screens.count)
        var maxFPS = 0
        for screen in screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = CGDirectDisplayID(number.uint32Value)
            guard !managedIDs.contains(displayID) else { continue }
            let bounds = CGDisplayBounds(displayID)
            if bounds.width > 0 && bounds.height > 0 {
                physical.append(bounds)
            }
            maxFPS = max(maxFPS, screen.maximumFramesPerSecond)
        }
        cachedPhysicalFrames = physical
        cachedMaxPhysicalFPS = maxFPS > 0 ? maxFPS : DisplayRefreshRate.fallbackFPS
    }
}

/// Zero-bridging CoreFoundation reader for `CGWindowListCopyWindowInfo`.
/// Bridging `CFArray` to `[[String: Any]]` materializes hundreds of Swift dictionaries on every
/// call even when callers inspect only the top 3-5 windows. Reading `CFDictionary` entries directly
/// with early-exit cuts window-list scan overhead by 30-100x with near-zero heap allocations.
enum WindowListReader {
    struct Entry {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let layer: Int
        let alpha: Double
        let isOnScreen: Bool
        let frame: CGRect
        private let rawDict: CFDictionary

        fileprivate init(
            windowID: CGWindowID,
            ownerPID: pid_t,
            layer: Int,
            alpha: Double,
            isOnScreen: Bool,
            frame: CGRect,
            rawDict: CFDictionary
        ) {
            self.windowID = windowID
            self.ownerPID = ownerPID
            self.layer = layer
            self.alpha = alpha
            self.isOnScreen = isOnScreen
            self.frame = frame
            self.rawDict = rawDict
        }

        /// Lazily bridges `kCGWindowName` only for entries that actually pass all geometric/layer checks.
        var title: String? {
            guard let raw = CFDictionaryGetValue(rawDict, WindowListReader.nameKey) else { return nil }
            let cf = Unmanaged<CFTypeRef>.fromOpaque(raw).takeUnretainedValue()
            return cf as? String
        }
    }

    private static let layerKey = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
    private static let ownerPIDKey = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
    private static let numberKey = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()
    private static let boundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
    private static let alphaKey = Unmanaged.passUnretained(kCGWindowAlpha).toOpaque()
    private static let nameKey = Unmanaged.passUnretained(kCGWindowName).toOpaque()
    private static let isOnScreenKey = Unmanaged.passUnretained(kCGWindowIsOnscreen).toOpaque()

    @inline(__always)
    private static func intValue(_ dict: CFDictionary, key: UnsafeRawPointer) -> Int? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        let number = Unmanaged<CFNumber>.fromOpaque(raw).takeUnretainedValue()
        var value: Int = 0
        guard CFNumberGetValue(number, .nsIntegerType, &value) else { return nil }
        return value
    }

    @inline(__always)
    private static func uint32Value(_ dict: CFDictionary, key: UnsafeRawPointer) -> UInt32? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        let number = Unmanaged<CFNumber>.fromOpaque(raw).takeUnretainedValue()
        var value: Int64 = 0
        guard CFNumberGetValue(number, .sInt64Type, &value), value >= 0 else { return nil }
        return UInt32(truncatingIfNeeded: value)
    }

    @inline(__always)
    private static func int32Value(_ dict: CFDictionary, key: UnsafeRawPointer) -> Int32? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        let number = Unmanaged<CFNumber>.fromOpaque(raw).takeUnretainedValue()
        var value: Int32 = 0
        guard CFNumberGetValue(number, .sInt32Type, &value) else { return nil }
        return value
    }

    @inline(__always)
    private static func doubleValue(_ dict: CFDictionary, key: UnsafeRawPointer) -> Double? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        let number = Unmanaged<CFNumber>.fromOpaque(raw).takeUnretainedValue()
        var value: Double = 0
        guard CFNumberGetValue(number, .doubleType, &value) else { return nil }
        return value
    }

    @inline(__always)
    private static func boolValue(_ dict: CFDictionary, key: UnsafeRawPointer) -> Bool? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        let cf = Unmanaged<CFTypeRef>.fromOpaque(raw).takeUnretainedValue()
        if CFGetTypeID(cf) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((cf as! CFBoolean))
        }
        if CFGetTypeID(cf) == CFNumberGetTypeID() {
            var value: Int32 = 0
            if CFNumberGetValue((cf as! CFNumber), .sInt32Type, &value) {
                return value != 0
            }
        }
        return nil
    }

    @inline(__always)
    private static func rectValue(_ dict: CFDictionary, key: UnsafeRawPointer) -> CGRect? {
        guard let raw = CFDictionaryGetValue(dict, key) else { return nil }
        let boundsDict = Unmanaged<CFDictionary>.fromOpaque(raw).takeUnretainedValue()
        return CGRect(dictionaryRepresentation: boundsDict)
    }

    /// Streams WindowServer entries front-to-back without Swift dictionary bridging.
    /// Return `false` from `body` to stop scanning immediately.
    static func forEachWindow(
        options: CGWindowListOption,
        relativeToWindow windowID: CGWindowID = kCGNullWindowID,
        _ body: (Entry) -> Bool
    ) {
        guard let cfArray = CGWindowListCopyWindowInfo(options, windowID) else { return }
        let count = CFArrayGetCount(cfArray)
        let onScreenDefault = options.contains(.optionOnScreenOnly)
        for index in 0..<count {
            guard let rawDict = CFArrayGetValueAtIndex(cfArray, index) else { continue }
            let dict = Unmanaged<CFDictionary>.fromOpaque(rawDict).takeUnretainedValue()
            guard let layer = intValue(dict, key: layerKey),
                  let ownerPID = int32Value(dict, key: ownerPIDKey),
                  let id = uint32Value(dict, key: numberKey),
                  let frame = rectValue(dict, key: boundsKey) else {
                continue
            }
            let alpha = doubleValue(dict, key: alphaKey) ?? 1.0
            let isOnScreen = boolValue(dict, key: isOnScreenKey) ?? onScreenDefault
            let entry = Entry(
                windowID: CGWindowID(id),
                ownerPID: pid_t(ownerPID),
                layer: layer,
                alpha: alpha,
                isOnScreen: isOnScreen,
                frame: frame,
                rawDict: dict
            )
            if !body(entry) {
                return
            }
        }
    }

    /// Fast single-window bounds lookup (`O(1)` in WindowServer, zero Swift dict bridging).
    static func windowBounds(for windowID: CGWindowID) -> CGRect? {
        var result: CGRect?
        forEachWindow(options: [.optionIncludingWindow, .excludeDesktopElements], relativeToWindow: windowID) { entry in
            if entry.frame.width > 0, entry.frame.height > 0 {
                result = entry.frame
            }
            return false
        }
        return result
    }

    /// Single-window metadata lookup including onscreen state and layer.
    static func windowSnapshot(for windowID: CGWindowID) -> (frame: CGRect, isOnScreen: Bool, ownerPID: pid_t, title: String?)? {
        var result: (frame: CGRect, isOnScreen: Bool, ownerPID: pid_t, title: String?)?
        forEachWindow(options: [.optionIncludingWindow, .excludeDesktopElements], relativeToWindow: windowID) { entry in
            guard entry.frame.width > 0, entry.frame.height > 0 else { return false }
            result = (entry.frame, entry.isOnScreen, entry.ownerPID, entry.title)
            return false
        }
        return result
    }

    /// Returns the frontmost visible layer-0 window under `quartzPoint` (ignoring excluded IDs and
    /// system overlay layers above normal windows). Stops immediately upon hitting the first
    /// occluding application window.
    static func frontmostWindow(
        at quartzPoint: CGPoint,
        excluding excludedWindowIDs: Set<CGWindowID> = [],
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> (windowID: CGWindowID, ownerPID: pid_t, frame: CGRect, title: String?)? {
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
        var matched: (windowID: CGWindowID, ownerPID: pid_t, frame: CGRect, title: String?)?
        forEachWindow(options: [.optionOnScreenOnly, .excludeDesktopElements]) { entry in
            guard entry.layer >= 0,
                  entry.layer < dockLayer,
                  !excludedWindowIDs.contains(entry.windowID),
                  !entry.frame.isEmpty,
                  entry.alpha > 0.01,
                  entry.frame.contains(quartzPoint) else {
                return true
            }
            if entry.layer == 0,
               entry.ownerPID != ownPID,
               entry.frame.width > 60,
               entry.frame.height > 60 {
                matched = (entry.windowID, entry.ownerPID, entry.frame, entry.title)
            }
            // Stop at the very first visible application window covering this point so an obscured
            // window underneath can never be picked through it.
            return false
        }
        return matched
    }
}

/// Caches `NSRunningApplication.activationPolicy` per PID to avoid repeated LaunchServices Mach IPC
/// during periodic intrusion checks. Invalidates automatically on app launch/termination.
@MainActor
final class PIDActivationPolicyCache {
    static let shared = PIDActivationPolicyCache()

    private var cache: [pid_t: NSApplication.ActivationPolicy] = [:]

    private init() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            MainActor.assumeIsolated {
                if let pid { self?.cache.removeValue(forKey: pid) }
            }
        }
        center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            let policy = app?.activationPolicy
            MainActor.assumeIsolated {
                if let pid, let policy { self?.cache[pid] = policy }
            }
        }
    }

    func isRegularApplication(pid: pid_t) -> Bool {
        if let cached = cache[pid] {
            return cached == .regular
        }
        guard let policy = NSRunningApplication(processIdentifier: pid)?.activationPolicy else {
            return false
        }
        if cache.count > 256 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[pid] = policy
        return policy == .regular
    }
}

/// Single-pass zero-bridging extractor for ScreenCaptureKit sample buffer attachments.
enum CMSampleBufferAttachmentReader {
    private static let statusKeyCF: CFString = SCStreamFrameInfo.status.rawValue as CFString
    private static let displayTimeKeyCF: CFString = SCStreamFrameInfo.displayTime.rawValue as CFString
    private static let statusKey = Unmanaged.passUnretained(statusKeyCF).toOpaque()
    private static let displayTimeKey = Unmanaged.passUnretained(displayTimeKeyCF).toOpaque()

    @inline(__always)
    static func screenFrameMetadata(from sampleBuffer: CMSampleBuffer) -> (status: SCFrameStatus, displayTime: UInt64?)? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0,
              let rawDict = CFArrayGetValueAtIndex(attachments, 0) else {
            return nil
        }
        let dict = Unmanaged<CFDictionary>.fromOpaque(rawDict).takeUnretainedValue()
        guard let rawStatus = CFDictionaryGetValue(dict, statusKey) else { return nil }
        let statusNum = Unmanaged<CFNumber>.fromOpaque(rawStatus).takeUnretainedValue()
        var statusInt: Int = 0
        guard CFNumberGetValue(statusNum, .nsIntegerType, &statusInt),
              let status = SCFrameStatus(rawValue: statusInt) else {
            return nil
        }

        var displayTime: UInt64?
        if let rawTime = CFDictionaryGetValue(dict, displayTimeKey) {
            let timeNum = Unmanaged<CFNumber>.fromOpaque(rawTime).takeUnretainedValue()
            var value: Int64 = 0
            if CFNumberGetValue(timeNum, .sInt64Type, &value) {
                displayTime = UInt64(bitPattern: value)
            }
        }
        return (status, displayTime)
    }
}
