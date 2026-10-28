import CoreGraphics
import Foundation

/// Reads the display info dictionary via private CoreDisplay (works on Apple Silicon).
enum CoreDisplayBridge {
    private typealias CreateInfoFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    private static let createInfo: CreateInfoFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let sym = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
        return unsafeBitCast(sym, to: CreateInfoFn.self)
    }()

    /// Product name from `DisplayProductName`, preferring en_US.
    static func productName(for id: CGDirectDisplayID) -> String? {
        guard let createInfo, let dict = createInfo(id)?.takeRetainedValue() as? [String: Any],
              let names = dict["DisplayProductName"] as? [String: String] else { return nil }
        return names["en_US"] ?? names.values.first
    }
}
