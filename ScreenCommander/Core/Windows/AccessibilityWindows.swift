import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// A live window: its current state plus an opaque handle for `setFrame` (nil in fakes).
public struct LiveWindow: @unchecked Sendable {
    public var window: SavedWindow
    public let element: AXUIElement?

    public init(window: SavedWindow, element: AXUIElement? = nil) {
        self.window = window
        self.element = element
    }
}

public protocol WindowAccessing: Sendable {
    /// Movable windows of regular apps (minimized and fullscreen windows skipped). Blocking.
    func listWindows() -> [LiveWindow]
    /// Blocking; true if position and size were accepted.
    @discardableResult
    func setFrame(_ frame: CGRect, for window: LiveWindow) -> Bool
    /// Current frame; nil if the window is gone.
    func currentFrame(of window: LiveWindow) -> CGRect?
}

/// Accessibility (TCC) permission. Bound to the code signature: lost after ad-hoc rebuilds.
public enum AccessibilityPermission {
    public static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt if not trusted; returns the current state.
    @discardableResult
    public static func request() -> Bool {
        // String literal: the kAXTrustedCheckOptionPrompt global is not concurrency-safe in Swift 6.
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
}

/// Production `WindowAccessing` via AXUIElement. Safe to call off the main thread.
public struct AXWindowAccess: WindowAccessing {
    /// Per-app messaging timeout so a hung app cannot stall capture/restore.
    public var timeout: Float = 0.5
    public var excludedPIDs: Set<pid_t>

    public init(excludedPIDs: Set<pid_t> = [ProcessInfo.processInfo.processIdentifier]) {
        self.excludedPIDs = excludedPIDs
    }

    public func listWindows() -> [LiveWindow] {
        guard AccessibilityPermission.isTrusted else { return [] }
        var result: [LiveWindow] = []
        for (pid, bundleID) in regularApps() where !excludedPIDs.contains(pid) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, timeout)
            guard let windows: [AXUIElement] = copy(app, kAXWindowsAttribute) else { continue }
            var index = 0
            for element in windows {
                AXUIElementSetMessagingTimeout(element, timeout)
                guard copy(element, kAXRoleAttribute) as String? == kAXWindowRole,
                      copy(element, kAXMinimizedAttribute) as Bool? != true,
                      copy(element, "AXFullScreen") as Bool? != true,
                      let frame = frame(of: element), frame.width > 0, frame.height > 0 else { continue }
                let saved = SavedWindow(pid: pid, bundleID: bundleID, windowID: AXWindowBridge.shared?.windowID(of: element),
                                        title: copy(element, kAXTitleAttribute) ?? "", frame: frame, index: index)
                result.append(LiveWindow(window: saved, element: element))
                index += 1
            }
        }
        return result
    }

    @discardableResult
    public func setFrame(_ frame: CGRect, for window: LiveWindow) -> Bool {
        guard let element = window.element else { return false }
        // Position first (moves onto the target display), then size, then position again:
        // the size may have been clamped by the old display, the position by the old size.
        let p1 = setPosition(frame.origin, element)
        let s = setSize(frame.size, element)
        let p2 = setPosition(frame.origin, element)
        return (p1 || p2) && (s || window.window.frame.size == frame.size)
    }

    public func currentFrame(of window: LiveWindow) -> CGRect? {
        window.element.flatMap(frame(of:))
    }

    // MARK: Internals

    private func regularApps() -> [(pid_t, String?)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .map { ($0.processIdentifier, $0.bundleIdentifier) }
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let posValue: AXValue = copy(element, kAXPositionAttribute),
              let sizeValue: AXValue = copy(element, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posValue, .cgPoint, &origin), AXValueGetValue(sizeValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private func setPosition(_ point: CGPoint, _ element: AXUIElement) -> Bool {
        var p = point
        guard let value = AXValueCreate(.cgPoint, &p) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
    }

    private func setSize(_ size: CGSize, _ element: AXUIElement) -> Bool {
        var s = size
        guard let value = AXValueCreate(.cgSize, &s) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .success
    }

    private func copy<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else {
            return nil
        }
        if T.self == AXValue.self {
            guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            return (value as! T)
        }
        if T.self == [AXUIElement].self {
            // Third-party AX implementations may return foreign CF objects; drop them instead of crashing.
            let elements = (value as? [AnyObject])?.compactMap {
                CFGetTypeID($0) == AXUIElementGetTypeID() ? unsafeDowncast($0, to: AXUIElement.self) : nil
            }
            return elements as? T
        }
        return value as? T
    }
}
