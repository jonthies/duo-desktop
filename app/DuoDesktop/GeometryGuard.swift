import CoreGraphics
import GlassActSession
import GlassActWire

/// What the app may ask a Host for its picture (DESIGN §4.10, `HELLO_OK` geometry). The ONLY place in the app
/// that makes a geometry request. Scale (2) at 1920 x 1080: the Host scales its capture of the main display and
/// leaves the display alone. Native (3): nothing changes. Never Client Resolution (1: switches the physical
/// display's mode) and never Virtual Display (4: makes a display and mirrors every other one onto it, which on
/// this Mac would take over its second screen). A test proves 1 and 4 cannot be sent.
///
/// The Mac version alone (`MacDesk`) may also ask for Virtual Display, at the size of its window: a Mac with no
/// monitor (or a small one) then gives a screen as large and as sharp as the window. The Host allows it only when
/// its owner has turned on "Viewers Can Set Screen Size"; otherwise it answers with Scale, as before. An iPhone
/// build still cannot send 4, and no build can send 1.
protocol GeometrySink: AnyObject {
    func setRequestedGeometry(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int)
    func requestResize(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int)
}

extension ViewerController: GeometrySink {}

enum GeometryGuard {
    static let width = 1920
    static let height = 1080
    static let allowedModes: Set<UInt8> = MacDesk.on
        ? [GeometryMode.scale, GeometryMode.native, GeometryMode.virtualDisplay]
        : [GeometryMode.scale, GeometryMode.native]

    /// Whether `mode` may ever leave this app.
    static func isAllowed(_ mode: UInt8) -> Bool { allowedModes.contains(mode) }

    /// Sends the handshake geometry request if `mode` is allowed; refuses (and sends nothing) otherwise.
    @discardableResult
    static func request(mode: UInt8, on sink: any GeometrySink) -> Bool {
        guard isAllowed(mode) else { return false }
        sink.setRequestedGeometry(mode: mode, widthPoints: width, heightPoints: height, scale: 1)
        return true
    }

    /// The app's one request: Scale at 1920 x 1080.
    static func requestStandard(on sink: any GeometrySink) {
        request(mode: GeometryMode.scale, on: sink)
    }

    // MARK: - The Mac version: a screen the size of the window

    /// A screen to ask for: points, and pixels per point (1 or 2).
    struct DeskSize: Equatable {
        var width: Int, height: Int, scale: Int
    }

    /// The smallest and largest screen the Mac version asks for, in points.
    static let deskMinimum = (width: 640, height: 400)
    static let deskMaximum = (width: 3840, height: 2400)

    /// The screen for a picture area of `points` on a display with `displayScale` pixels per point. Nil for an
    /// area with no size yet. Even sides, so the pixels are whole at either scale.
    static func deskSize(points: CGSize, displayScale: CGFloat) -> DeskSize? {
        guard points.width.isFinite, points.height.isFinite, points.width >= 1, points.height >= 1 else { return nil }
        let w = min(max(Int(points.width.rounded()), deskMinimum.width), deskMaximum.width) & ~1
        let h = min(max(Int(points.height.rounded()), deskMinimum.height), deskMaximum.height) & ~1
        return DeskSize(width: w, height: h, scale: displayScale >= 1.5 ? 2 : 1)
    }

    /// Asks for a screen of `size`: with the handshake, or (`live`) in a running session. Refused, sending
    /// nothing, in any build but the Mac version.
    @discardableResult
    static func requestDesk(_ size: DeskSize, on sink: any GeometrySink, live: Bool) -> Bool {
        let mode = GeometryMode.virtualDisplay
        guard MacDesk.on, isAllowed(mode) else { return false }
        if live {
            sink.requestResize(mode: mode, widthPoints: size.width, heightPoints: size.height, scale: size.scale)
        } else {
            sink.setRequestedGeometry(mode: mode, widthPoints: size.width, heightPoints: size.height, scale: size.scale)
        }
        return true
    }
}
