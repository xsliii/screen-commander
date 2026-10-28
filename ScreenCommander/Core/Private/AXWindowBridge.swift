import ApplicationServices
import CoreGraphics
import Foundation

/// Resolves the private `_AXUIElementGetWindow` (AX element -> CGWindowID) at runtime (no hard link).
public final class AXWindowBridge: @unchecked Sendable {
    public typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    /// Shared instance; nil if the symbol could not be resolved.
    public static let shared: AXWindowBridge? = resolve()

    private let getWindowFn: GetWindowFn

    private init(fn: GetWindowFn) { getWindowFn = fn }

    public func windowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard getWindowFn(element, &id) == .success, id != 0 else { return nil }
        return id
    }

    private static let images = [
        "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices",
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
    ]

    private static func resolve() -> AXWindowBridge? {
        for image in images {
            guard let handle = dlopen(image, RTLD_LAZY | RTLD_LOCAL),
                  let sym = dlsym(handle, "_AXUIElementGetWindow") else { continue }
            return AXWindowBridge(fn: unsafeBitCast(sym, to: GetWindowFn.self))
        }
        return nil
    }
}
