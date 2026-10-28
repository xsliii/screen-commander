import AppKit
import SwiftUI

/// Deep link into System Settings > Privacy & Security > Accessibility.
enum AccessibilitySettings {
    static let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    @MainActor
    static func open() {
        NSWorkspace.shared.open(url)
    }
}

/// Banner shown while window restore is enabled but the Accessibility permission is missing.
struct AccessibilityMissingBanner: View {
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "macwindow.badge.plus").foregroundStyle(.orange)
            Text("Fensterpositionen werden nicht wiederhergestellt – Bedienungshilfen-Berechtigung fehlt.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Erlauben…", action: onOpenSettings)
                .font(.caption)
                .buttonStyle(.link)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.15)))
    }
}

enum WindowCountText {
    static func saved(_ count: Int) -> String {
        count == 1 ? "1 Fenster gesichert" : "\(count) Fenster gesichert"
    }
}
