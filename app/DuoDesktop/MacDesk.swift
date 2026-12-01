import UIKit

/// The Mac version (the same app built with Mac Catalyst): the computer's picture fills the window and the Mac's own
/// mouse and keyboard drive it. No on-screen trackpad, key band or keyboard; no outer screen. Decided at compile time,
/// so an iPhone build has none of it.
enum MacDesk {
    #if targetEnvironment(macCatalyst)
    static let on = true
    #else
    static let on = false
    #endif

    /// The smallest window: the list and a session's top bar still fit.
    static let minimumWindow = CGSize(width: 720, height: 520)

    /// Where a session's picture goes in the window, in points, and the display's pixels per point: kept from the
    /// session screen so a new connection asks for a screen of that size straight away (`GeometryGuard`).
    @MainActor static var pictureArea: CGSize?
    @MainActor static var displayScale: CGFloat = 2

    /// The picture area before a session screen has measured it: the window, less the top bar.
    @MainActor static func likelyPictureArea() -> CGSize? {
        if let pictureArea { return pictureArea }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            guard let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { continue }
            let size = window.bounds.size
            return CGSize(width: size.width, height: max(1, size.height - 52))
        }
        return nil
    }

    /// Called once the window is up: the window never gets smaller than `minimumWindow`.
    @MainActor static func prepareWindows() {
        guard on else { return }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.sizeRestrictions?.minimumSize = minimumWindow
        }
    }
}
