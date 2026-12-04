import AppKit
import SwiftUI

/// Provider logos, shown in the panel header in place of the provider name.
/// The SVG paths come from each provider's `logoPath`
enum ProviderIcon {
    @MainActor private static var cache: [String: NSImage] = [:]

    /// A template image (tinted by foregroundStyle), or nil for an unknown provider or if the SVG can't be loaded
    @MainActor
    static func image(for provider: String) -> NSImage? {
        if let hit = cache[provider] { return hit }
        guard let d = Providers.named(provider)?.logoPath,
              let image = NSImage(data: Data(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="\#(d)"/></svg>"#.utf8))
        else { return nil }
        image.isTemplate = true
        cache[provider] = image
        return image
    }
}
