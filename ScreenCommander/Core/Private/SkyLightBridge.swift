import CoreGraphics
import Foundation

public enum SkyLightBridgeError: Error, CustomStringConvertible, Equatable {
    case symbolUnavailable(tried: [String])

    public var description: String {
        switch self {
        case .symbolUnavailable(let tried):
            return "no ConfigureDisplayEnabled symbol found (tried: \(tried.joined(separator: ", ")))"
        }
    }
}

/// Resolves the private `*ConfigureDisplayEnabled` function at runtime (no hard link).
public final class SkyLightBridge: @unchecked Sendable {
    public typealias ConfigureDisplayEnabledFn =
        @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError

    /// Shared instance; nil if no candidate symbol could be resolved.
    public static let shared: Result<SkyLightBridge, SkyLightBridgeError> = resolve()

    /// "<image>:<symbol>" that was resolved, for diagnostics.
    public let symbolName: String
    private let configureFn: ConfigureDisplayEnabledFn

    private init(symbolName: String, fn: ConfigureDisplayEnabledFn) {
        self.symbolName = symbolName
        self.configureFn = fn
    }

    public func configureDisplayEnabled(
        _ config: CGDisplayConfigRef?, display: CGDirectDisplayID, enabled: Bool
    ) -> CGError {
        configureFn(config, display, enabled)
    }

    private static let candidates: [(image: String, symbol: String)] = [
        ("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", "SLSConfigureDisplayEnabled"),
        ("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", "CGSConfigureDisplayEnabled"),
        ("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", "CGSConfigureDisplayEnabled"),
    ]

    private static func resolve() -> Result<SkyLightBridge, SkyLightBridgeError> {
        for candidate in candidates {
            guard let handle = dlopen(candidate.image, RTLD_LAZY | RTLD_LOCAL),
                  let sym = dlsym(handle, candidate.symbol) else { continue }
            let fn = unsafeBitCast(sym, to: ConfigureDisplayEnabledFn.self)
            let image = (candidate.image as NSString).lastPathComponent
            return .success(SkyLightBridge(symbolName: "\(image):\(candidate.symbol)", fn: fn))
        }
        return .failure(.symbolUnavailable(tried: candidates.map(\.symbol)))
    }
}
