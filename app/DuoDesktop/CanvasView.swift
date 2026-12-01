// Adapted from Glass Act Apps/iPad/CanvasView.swift at 486f11518da42d3ff7fac840a7bb9881d1425ca9. Glass Act is MIT
// licensed, Copyright (c) Brian Lopez; see Acknowledgements. Trimmed to presentation and the pointer, plus touch on the
// picture in both layouts (`directTouch`), mapped the way Apple maps touch on a MacBook Pro's touch display.
import GlassActCore
import GlassActSession
import GlassActTransport
import UIKit
import os

/// §5 present path: each display-link tick starts at most one blit on the engine's queue (`SurfacePresenter`),
/// and the main thread only flips the content layer when it lands. The picture is aspect-fitted in the 16:9
/// frame from the negotiated canvas, which need not be 16:9 or 1920 wide (`PictureFit`).
final class CanvasView: UIView, UIGestureRecognizerDelegate {
    /// The old picture while a crossing slide runs (`crossingSlide`).
    private weak var slideSnapshot: UIView?
    /// How long the crossing slide takes.
    static let crossingSlideDuration: TimeInterval = 0.25

    /// An edge crossing's new screen is shown: the old picture slides out and the new one slides in, in the direction
    /// of the crossing (push right, dx 1 → content moves left). Reduce Motion: a cross-fade instead. Visual only: the
    /// layers move, touches and the trackpad carry on at once, a held drag is not touched. The old picture is a
    /// snapshot held at -W; the layer's sublayer transform runs +W → 0, so the snapshot ends at -W and the live
    /// picture at 0, both from one animation.
    func crossingSlide(dx: CGFloat, dy: CGFloat, reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled) {
        guard bounds.width > 0, bounds.height > 0, dx != 0 || dy != 0,
              let snap = snapshotView(afterScreenUpdates: false) else { return }
        slideSnapshot?.removeFromSuperview()
        layer.removeAnimation(forKey: "crossingSlide")
        snap.frame = bounds
        snap.isUserInteractionEnabled = false
        addSubview(snap)
        slideSnapshot = snap
        if reduceMotion {
            UIView.animate(withDuration: Self.crossingSlideDuration, delay: 0,
                           options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState],
                           animations: { snap.alpha = 0 },
                           completion: { _ in snap.removeFromSuperview() })
            return
        }
        let w = bounds.width * dx, h = bounds.height * dy
        snap.layer.transform = CATransform3DMakeTranslation(-w, -h, 0)
        let anim = CABasicAnimation(keyPath: "sublayerTransform")
        anim.fromValue = CATransform3DMakeTranslation(w, h, 0)
        anim.toValue = CATransform3DIdentity
        anim.duration = Self.crossingSlideDuration * SimulatorSwitches.slideSlowdown
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak snap] in snap?.removeFromSuperview() }
        layer.add(anim, forKey: "crossingSlide")
        CATransaction.commit()
    }

    /// The live session's controller; nil while the session is being rejoined, when the last picture stays as it
    /// was (`attach`).
    private var controller: ViewerController?
    private var grid: TileGrid
    private var presenter: SurfacePresenter
    private var presenterGeneration = 0
    private var blitInFlight = false
    private var link: CADisplayLink?

    private let contentLayer = CALayer()
    private let cursorLayer = CALayer()

    /// The pointer as this phone last put it (canvas px): drawn at once, ahead of the Host's report a round
    /// trip later.
    private var localCursor: (x: Int, y: Int)?
    private var localCursorAt: CFTimeInterval = 0
    private static let localCursorHold: CFTimeInterval = 1.0
    /// The Host's pointer moved (canvas px).
    var onHostCursor: ((Int, Int) -> Void)?

    /// Touch on the picture is the Mac's pointer (`DirectTouchEngine`), in both layouts.
    var touchEngine: DirectTouchEngine?
    var directTouch = false {
        didSet {
            guard directTouch != oldValue else { return }
            isUserInteractionEnabled = directTouch
            if !directTouch { touchEngine?.releaseAll() }
            stopGlide()
            resetZoom()
        }
    }
    /// The phone turned: the picture's zoom starts again at fit, and any glide stops. (Held buttons are let go by
    /// `SessionParts.layoutChanged`.)
    func layoutChanged() {
        stopGlide()
        resetZoom()
    }
    /// The centred view: the picture shows a quarter of the Mac screen and follows the pointer so it stays in the
    /// centre; at the screen's edges the view stops and the pointer leaves the centre. The view moves here on the phone
    /// as the pointer is put, never waiting for the stream. A pinch steps views.
    var followPointer = false {
        didSet {
            guard followPointer != oldValue else { return }
            resetZoom()
        }
    }
    /// The horizontal view with our keyboard up: the height of the picture's space above the key row. The picture keeps
    /// the full-screen scale and moves only up and down so the pointer stays in the middle of that space
    /// (`TypingFollow`); nil = the whole screen.
    var typingVisibleHeight: CGFloat? {
        didSet {
            guard typingVisibleHeight != oldValue else { return }
            typingOffset = 0
            resetZoom()
            updateCursorLayer()
        }
    }
    /// With the keyboard up: the picture height (pixels) where typing goes on the Mac, kept in the middle of the
    /// space above the key row instead of the pointer (`AutoKeyboard`); nil = follow the pointer.
    var typingAimY: CGFloat? {
        didSet {
            guard typingAimY != oldValue else { return }
            updateCursorLayer()
        }
    }
    private var typingOffset: CGFloat = 0
    private var baseZoom: CGFloat {
        followPointer ? PictureFit.centredZoom : 1
    }

    // MARK: The outer screen (OuterScreen.swift)

    /// false: the open phone's views. true: the outer screen (`outerMode` picks vertical or free): one Mac pixel per
    /// point over the whole display, the display's top-left at Mac pixel `outerOrigin`; a tap clicks under the finger.
    /// No hold, two-finger tap, pinch or three-finger gestures.
    var outer = false {
        didSet {
            guard outer != oldValue else { return }
            for g in [hold, twoFingerTap, pinch, threeFinger] as [UIGestureRecognizer] { g.isEnabled = !outer }
            outerOrigin = nil
            resetZoom()
        }
    }
    /// The session's full picture width (before any slow-link shrink), so a half-size stream is drawn 2x.
    var fullWidth = 0 {
        didSet { if fullWidth != oldValue { layoutContent() } }
    }
    /// The outer screen's safe area in this view's points (sets the dialog spot's height); the view itself fills
    /// the whole display. nil = the whole view.
    var outerTouchable: CGRect? {
        didSet {
            guard outerTouchable != oldValue else { return }
            layoutContent()
            updateCursorLayer()
        }
    }
    private var touchable: CGRect { outerTouchable ?? CGRect(origin: .zero, size: bounds.size) }
    /// Vertical: one finger scrolls the picture up and down (sending nothing), no sideways movement, two fingers do
    /// nothing. Free: one finger drags on the Mac, two fingers move the picture in any direction.
    var outerMode = OuterMode.vertical {
        didSet {
            guard outerMode != oldValue else { return }
            layoutContent()
            updateCursorLayer()
        }
    }
    /// The Mac pixel at the display's top-left; nil = the opening place (vertical: the password spot; free: the
    /// dialog spot).
    private(set) var outerOrigin: CGPoint?
    /// The system keyboard's top in this view's points while it is up on the outer screen; nil while it is down.
    /// When it comes up, the place last tapped is kept visible above it (`OuterWindow.keepVisible`).
    var outerKeyboardTop: CGFloat? {
        didSet {
            guard outerKeyboardTop != oldValue else { return }
            if let top = outerKeyboardTop, let tapY = lastOuterTapY, let o = outerOrigin {
                outerOrigin = OuterWindow.keepVisible(o, tapY: tapY, keyboardTop: top)
            }
            layoutContent()
            updateCursorLayer()
        }
    }
    /// The Mac y of the last tap on the outer view (Mac pixels), or nil.
    private(set) var lastOuterTapY: CGFloat?
    private var macSize: CGSize {
        OuterWindow.macSize(gridWidth: grid.width, gridHeight: grid.height, fullWidth: fullWidth)
    }
    /// Vertical opens on the lock screen's password field (Mac locked, or a Host that does not say); else at the
    /// dialog spot.
    var outerOpensOnPassword = true
    private func outerHome(_ mode: OuterMode) -> CGPoint {
        mode == .vertical && outerOpensOnPassword
            ? OuterWindow.passwordSpot(mac: macSize, display: bounds.size, touchable: touchable,
                                       keyboardTop: outerKeyboardTop)
            : OuterWindow.dialogSpot(mac: macSize, display: bounds.size, touchable: touchable)
    }
    private func outerClamp(_ o: CGPoint, _ mode: OuterMode) -> CGPoint {
        if mode == .vertical {
            return OuterWindow.verticalClamp(o, mac: macSize, display: bounds.size, touchable: touchable,
                                             keyboardTop: outerKeyboardTop)
        }
        let h = OuterWindow.bottom(touchable: CGRect(origin: .zero, size: bounds.size), keyboardTop: outerKeyboardTop)
        return OuterWindow.clamp(o, mac: macSize, display: CGSize(width: bounds.width, height: h))
    }
    private var outerOriginNow: CGPoint { outerClamp(outerOrigin ?? outerHome(outerMode), outerMode) }

    /// The person chose another view: it starts where the picture is now (each view has its own opening place).
    func switchOuterMode(to mode: OuterMode) {
        guard mode != outerMode else { return }
        if outer, bounds.width > 0 { outerOrigin = outerOriginNow }
        outerMode = mode
    }

    /// Back to the opening place (each time the outer view appears, and choosing vertical): vertical's is the
    /// password spot, one scroll below the dialog spot. Only the picture moves.
    func returnToDialogSpot() {
        outerOrigin = nil
        lastOuterTapY = nil
        layoutContent()
        updateCursorLayer()
    }

    /// Two fingers moved by `d` points: the picture moves with them (fingers right = the picture moves right, so
    /// the display shows more of the Mac's left), stopped at the Mac screen's edges. Nothing is sent to the Mac.
    func moveOuterPicture(by d: CGPoint) {
        let o = outerOriginNow
        outerOrigin = outerClamp(CGPoint(x: o.x - d.x, y: o.y - d.y), outerMode)
        layoutContent()
        updateCursorLayer()
    }

    /// One finger dragging on the outer view: press where it first touched, follow it, let go where it lifts
    /// (the inner view's direct-touch drag, without the hold first).
    func outerDragBegan(at start: CGPoint, now: CGPoint) {
        guard let a = canvasPoint(start, clamp: true), let b = canvasPoint(now, clamp: true) else { return }
        touchEngine?.beginDrag(at: a, now: b)
    }
    func outerDragMoved(to p: CGPoint) {
        guard let q = canvasPoint(p, clamp: true) else { return }
        touchEngine?.dragMoved(to: q)
    }
    func outerDragEnded(at p: CGPoint?) {
        touchEngine?.endDrag(at: p.flatMap { canvasPoint($0, clamp: true) })
    }

    /// The outer view's tap: a click where the finger touched.
    func outerTap(at p: CGPoint, time: CFTimeInterval) {
        guard let q = canvasPoint(p) else { return }
        // From the first tap the picture stays where it is (it no longer follows the opening place), so a
        // keyboard coming up after it only shifts as far as keeping this place visible.
        outerOrigin = outerOriginNow
        lastOuterTapY = p.y + outerOriginNow.y
        touchEngine?.click(at: q, button: 0, time: time, slop: clickSlop)
    }
    /// Fingers on the picture: the view holds still under them (else a drag would chase itself), and catches up
    /// with the pointer when they lift.
    private var fingersDown = Set<ObjectIdentifier>()
    /// Local zoom (1 = fit) and the zoomed picture's offset from centred, in view points.
    private var zoom: CGFloat = 1
    private var pan = CGPoint.zero

    init(controller: ViewerController?, grid: TileGrid) {
        self.grid = grid
        presenter = SurfacePresenter(grid: grid)
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        contentLayer.magnificationFilter = .linear
        contentLayer.minificationFilter = .trilinear
        contentLayer.contentsGravity = .resize
        contentLayer.actions = ["contents": NSNull(), "frame": NSNull(), "position": NSNull(),
                                "bounds": NSNull(), "transform": NSNull()]
        layer.addSublayer(contentLayer)
        cursorLayer.isHidden = true
        cursorLayer.magnificationFilter = .nearest
        cursorLayer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull(), "contents": NSNull()]
        contentLayer.addSublayer(cursorLayer)
        isAccessibilityElement = true
        accessibilityLabel = "Mac screen"
        isMultipleTouchEnabled = true
        installGestures()
        attach(controller)
    }

    /// Changes the session behind the picture. nil (the session ended, a rejoin is on the way): the last picture and
    /// pointer stay exactly as they were, and nothing is drawn or read until a live session is attached. A new
    /// session starts a fresh presenter; the old picture stays until the new one's first frame lands.
    func attach(_ new: ViewerController?) {
        guard new !== controller else { return }
        controller?.onCursorUpdate = nil
        controller = new
        guard let new else { return }
        presenter = SurfacePresenter(grid: grid)
        presenterGeneration += 1
        new.onCursorUpdate = { [weak self, weak new] in
            guard let self, let new, self.controller === new else { return }
            self.updateCursorLayer()
            self.onHostCursor?(new.cursorX, new.cursorY)
        }
        reportPresentedScale()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The size the picture view draws at now.
    var drawnGrid: TileGrid { grid }

    /// Brings the view to the session's size. The hosts (`CanvasHost`, `OuterCanvasHost`) call this on every update:
    /// it reconfigures when the size differs from the one drawn OR the model's size counter moved. Keyed on the
    /// counter alone, a switch to a screen of another size froze the picture (multi-screen build 4): SwiftUI first
    /// updated the host with the new counter and the old size, then skipped the update with the new size because the
    /// counter already matched, so the view kept a presenter of the old size and the library's frames of the new
    /// size never matched it (`SurfacePresenter.blit` returns nil on a size mismatch).
    func follow(grid wanted: TileGrid, generation: Int, lastGeneration: inout Int) {
        guard wanted != grid || generation != lastGeneration else { return }
        lastGeneration = generation
        reconfigure(grid: wanted)
    }

    func reconfigure(grid newGrid: TileGrid) {
        // The picture's size changed in session (1920 <-> 960 on a slow link): the phone's own pointer moves to the
        // same place in the new size, so the centred view stays on it.
        if let c = localCursor, grid.width > 0, grid.height > 0, newGrid.width != grid.width {
            localCursor = (c.x * newGrid.width / grid.width, c.y * newGrid.height / grid.height)
        }
        grid = newGrid
        presenter = SurfacePresenter(grid: newGrid)
        presenterGeneration += 1
        layoutContent()
        updateCursorLayer()
    }

    func startPresenting() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(present))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stopPresenting() {
        link?.invalidate()
        link = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if MacDesk.on, window != nil { DispatchQueue.main.async { [weak self] in self?.becomeFirstResponder() } }
        if window != nil { startPresenting() } else { stopPresenting() }
    }

    @objc private func present() {
        guard !blitInFlight, let controller else { return }
        blitInFlight = true
        let presenter = self.presenter
        let generation = presenterGeneration
        let engine = controller.engine
        controller.queue.async { [weak self] in
            let frame = presenter.blit(from: engine)
            let first = frame == nil ? nil : controller.takeFirstPicture()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.blitLanded(frame, generation: generation)
                    if let first { controller.logFirstPicture(first, presentedUS: MonotonicClock.nowUS) }
                }
            }
        }
    }

    private func blitLanded(_ frame: SurfacePresenter.Frame?, generation: Int) {
        blitInFlight = false
        guard generation == presenterGeneration, let frame else { return }
        contentLayer.contents = frame.surface
        let flippedUS = SurfacePresenter.uptimeUS()
        controller?.recordPresent(blitUS: frame.blitUS,
                                 flipDelayUS: flippedUS > frame.completedUptimeUS ? flippedUS - frame.completedUptimeUS : 0)
    }

    private var screenScale: CGFloat { window?.screen.scale ?? traitCollection.displayScale }

    /// The picture's frame in view points: fit and centred, on whole device pixels.
    var pictureFrame: CGRect {
        if outer {
            return OuterWindow.pictureFrame(mac: macSize, origin: outerOriginNow, screenScale: screenScale)
        }
        if typingVisibleHeight != nil {
            let fit = PictureFit.frame(canvasWidth: grid.width, canvasHeight: grid.height, in: bounds.size,
                                       screenScale: screenScale)
            let s = max(1, screenScale)
            return fit.offsetBy(dx: 0, dy: (typingOffset * s).rounded() / s)
        }
        return PictureFit.zoomed(canvasWidth: grid.width, canvasHeight: grid.height, in: bounds.size,
                          screenScale: screenScale, zoom: zoom, pan: pan).frame
    }

    private func layoutContent() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        pan = PictureFit.zoomed(canvasWidth: grid.width, canvasHeight: grid.height, in: bounds.size,
                                screenScale: screenScale, zoom: zoom, pan: pan).pan
        contentLayer.frame = pictureFrame
        if outer, let image = SimulatorSwitches.outerPicture {
            if stillLayer.superlayer == nil { stillLayer.contents = image.cgImage; layer.insertSublayer(stillLayer, above: contentLayer) }
            stillLayer.frame = pictureFrame
        }
    }
    /// Simulator screenshots only (`--outer-picture`).
    private let stillLayer = CALayer()

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutContent()
        updateCursorLayer()
        reportPresentedScale()
    }

    private func reportPresentedScale() {
        guard let controller, grid.width > 0, bounds.width > 0 else { return }
        let pct = min(100, Int(pictureFrame.width * screenScale / CGFloat(grid.width) * 100))
        controller.updatePresentedScale(max(1, pct))
    }

    // MARK: Pointer (cursor metadata, §5)

    private var localCursorActive: Bool {
        localCursor != nil && CACurrentMediaTime() - localCursorAt < Self.localCursorHold
    }

    func noteLocalCursor(_ x: Int, _ y: Int) {
        localCursor = (x, y)
        let at = CACurrentMediaTime()
        localCursorAt = at
        updateCursorLayer()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.localCursorHold) { [weak self] in
            guard let self, self.localCursorAt == at else { return }
            self.updateCursorLayer()
        }
    }

    private func updateCursorLayer() {
        // No session (being rejoined): the pointer stays where the last picture left it.
        guard let controller else { return }
        let local = localCursorActive ? localCursor : nil
        if followPointer, fingersDown.isEmpty {
            follow(x: CGFloat(local?.x ?? controller.cursorX), y: CGFloat(local?.y ?? controller.cursorY))
        } else if let visible = typingVisibleHeight, fingersDown.isEmpty {
            let fit = PictureFit.frame(canvasWidth: grid.width, canvasHeight: grid.height, in: bounds.size,
                                       screenScale: screenScale)
            let wanted = TypingFollow.offset(pointerY: typingAimY ?? CGFloat(local?.y ?? controller.cursorY),
                                             canvasHeight: grid.height, fit: fit, visibleHeight: visible)
            if wanted != typingOffset {
                typingOffset = wanted
                layoutContent()
            }
        }
        guard controller.cursorVisible || local != nil, let image = controller.cursorImage,
              grid.width > 0, contentLayer.bounds.width > 0 else {
            cursorLayer.isHidden = true
            return
        }
        let k = contentLayer.bounds.width / CGFloat(grid.width)
        let x = CGFloat(local?.x ?? controller.cursorX), y = CGFloat(local?.y ?? controller.cursorY)
        cursorLayer.contents = image
        cursorLayer.frame = CGRect(x: (x - controller.cursorHotspot.x) * k, y: (y - controller.cursorHotspot.y) * k,
                                   width: CGFloat(image.width) * k, height: CGFloat(image.height) * k)
        cursorLayer.isHidden = false
        #if targetEnvironment(simulator)
        // UI tests only (compiled out of device builds): the picture's size and where the pointer is drawn, as a
        // fraction of the picture.
        let tip = CGPoint(x: x * k, y: y * k)
        accessibilityValue = String(format: "picture %dx%d; pointer %.3f,%.3f", grid.width, grid.height,
                                    tip.x / contentLayer.bounds.width, tip.y / contentLayer.bounds.height)
        #endif
    }

    /// The centred view: moves the zoomed picture so (x, y) is in the middle, stopped at the screen's edges.
    private func follow(x: CGFloat, y: CGFloat) {
        guard grid.width > 0, grid.height > 0 else { return }
        zoom = baseZoom
        pan = PictureFit.pan(centring: x, y, canvasWidth: grid.width, canvasHeight: grid.height, in: bounds.size,
                             screenScale: screenScale, zoom: zoom)
        layoutContent()
    }

    func resetZoom() {
        zoom = baseZoom
        pan = .zero
        layoutContent()
        updateCursorLayer()
        reportPresentedScale()
    }

    // MARK: Touch on the picture, both layouts (Apple's touch-display MacBook mapping)

    private let pinch = UIPinchGestureRecognizer()
    private let twoFingerTap = UITapGestureRecognizer()
    private let threeFinger = UIPanGestureRecognizer()
    private let twoFingerPan = UIPanGestureRecognizer()
    private let hold = UILongPressGestureRecognizer()
    /// Two fingers: a scroll or a pinch, decided once per gesture; a pinch takes one step (`PinchLadder`).
    private var twoFinger = PinchTracker()
    private var lastScrollTranslation = CGPoint.zero

    // The Mac version's input state (`MacDesk`; the code is at the file's end).
    /// The button each mouse press holds, by touch.
    private var deskButtons: [ObjectIdentifier: Int] = [:]
    /// Physical keys down now (HID usage → the Mac key code sent with its down).
    private var deskKeys: [Int: UInt16] = [:]
    /// The key that repeats while held, and its timer.
    private var deskRepeat: (usage: Int, code: UInt16, flags: UInt32)?
    private var deskRepeatTimer: Timer?
    /// A pinch on the picture: one step between the views (the session screen picks which, `PinchLadder`).
    var onPinchStep: ((PinchStep) -> Void)?
    /// The held finger's first point (view), to tell a still hold (right click) from a hold then move (drag).
    private var holdStartPoint = CGPoint.zero
    /// One-finger pan: scroll, or a swipe in from an edge (pointer to the edge, nothing else).
    private var oneFingerIsEdgeSwipe = false
    private var glide: CADisplayLink?
    private var glideVelocity = CGPoint.zero

    /// Apple: "Touching, briefly holding, and then moving" drags. No duration is published; 0.5 s is UIKit's
    /// standard touch and hold.
    static let holdDuration: TimeInterval = 0.5
    /// A held finger moving this far (points) is a drag, not a still hold.
    static let holdSlop: CGFloat = 10
    /// A one-finger swipe starting this close (points) to the picture's top or bottom edge, moving inward, is an
    /// edge swipe.
    static let edgeBand: CGFloat = 16
    /// A three-finger swipe needs this much travel (points) along its main direction.
    static let threeFingerTravel: CGFloat = 40

    private func canvasPoint(_ p: CGPoint, clamp: Bool = false) -> (Int, Int)? {
        DirectTouchEngine.canvasPoint(p, picture: pictureFrame, canvasWidth: grid.width, canvasHeight: grid.height,
                                      clamp: clamp)
    }

    /// Canvas pixels per view point: a scroll moves the Mac's content as far as the finger moved on the picture.
    private var canvasPerPoint: CGFloat { CGFloat(grid.width) / max(1, pictureFrame.width) }

    /// Taps this far apart on screen (24 pt) still count as one double click, in canvas pixels.
    private var clickSlop: CGFloat { 24 * canvasPerPoint }

    // The Mac version: the picture holds the keyboard, so the Mac's keys go to the computer (`deskKeys`).
    override var canBecomeFirstResponder: Bool { MacDesk.on }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if MacDesk.on, directTouch, Self.deskEditKeys[action] != nil { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func cut(_ sender: Any?) { deskEdit(#selector(UIResponderStandardEditActions.cut(_:))) }
    override func copy(_ sender: Any?) { deskEdit(#selector(UIResponderStandardEditActions.copy(_:))) }
    override func paste(_ sender: Any?) { deskEdit(#selector(UIResponderStandardEditActions.paste(_:))) }
    override func selectAll(_ sender: Any?) { deskEdit(#selector(UIResponderStandardEditActions.selectAll(_:))) }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !deskKeys(presses, down: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !deskKeys(presses, down: false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !deskKeys(presses, down: false) { super.pressesCancelled(presses, with: event) }
    }

    private func installGestures() {
        // The Mac version: the Mac's mouse and keyboard, none of the touch gestures (`MacDesk`, at the file's end).
        if MacDesk.on { return installDeskInput() }
        hold.addTarget(self, action: #selector(held(_:)))
        hold.minimumPressDuration = Self.holdDuration
        hold.allowableMovement = Self.holdSlop
        addGestureRecognizer(hold)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.require(toFail: hold)
        addGestureRecognizer(tap)

        twoFingerTap.addTarget(self, action: #selector(twoFingerTapped(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        addGestureRecognizer(twoFingerTap)

        let oneFinger = UIPanGestureRecognizer(target: self, action: #selector(oneFingerPanned(_:)))
        oneFinger.maximumNumberOfTouches = 1
        addGestureRecognizer(oneFinger)

        twoFingerPan.addTarget(self, action: #selector(twoFingerPanned(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.delegate = self
        addGestureRecognizer(twoFingerPan)

        pinch.addTarget(self, action: #selector(pinched(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        threeFinger.addTarget(self, action: #selector(threeFingerPanned(_:)))
        threeFinger.minimumNumberOfTouches = 3
        threeFinger.maximumNumberOfTouches = 3
        addGestureRecognizer(threeFinger)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === pinch && other === twoFingerPan) || (g === twoFingerPan && other === pinch)
    }

    /// A new finger on the picture stops a glide, as on a Mac.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if MacDesk.on { deskPressed(touches, with: event) }
        stopGlide()
        for t in touches { fingersDown.insert(ObjectIdentifier(t)) }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if MacDesk.on { deskDragged(touches) }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if MacDesk.on { deskReleased(touches) }
        fingersLifted(touches)
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if MacDesk.on { deskReleased(touches) }
        fingersLifted(touches)
        super.touchesCancelled(touches, with: event)
    }

    private func fingersLifted(_ touches: Set<UITouch>) {
        for t in touches { fingersDown.remove(ObjectIdentifier(t)) }
        // Gesture handlers run before this on the same touch; catch up with where they put the pointer.
        if fingersDown.isEmpty, followPointer { DispatchQueue.main.async { [weak self] in self?.updateCursorLayer() } }
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard directTouch, g.state == .ended else { return }
        if outer { return outerTap(at: g.location(in: self), time: CACurrentMediaTime()) }
        guard let p = canvasPoint(g.location(in: self)) else { return }
        touchEngine?.click(at: p, button: 0, time: CACurrentMediaTime(), slop: clickSlop)
    }

    /// Touch and hold: still, then lift = right click; then move = drag with the button held. The recogniser
    /// keeps tracking the finger after it begins, so a hold that moves is still this gesture.
    @objc private func held(_ g: UILongPressGestureRecognizer) {
        guard directTouch, let engine = touchEngine else { return }
        let here = g.location(in: self)
        switch g.state {
        case .began:
            guard let p = canvasPoint(here) else { return }
            holdStartPoint = here
            KeyFeedback.tap(.medium)
            engine.holdBegan(at: p)
        case .changed:
            guard engine.holdAt != nil else { return }
            if engine.dragging || hypot(here.x - holdStartPoint.x, here.y - holdStartPoint.y) > Self.holdSlop,
               let p = canvasPoint(here, clamp: true) {
                engine.holdMoved(to: p)
            }
        case .ended:
            guard engine.holdAt != nil else { return }
            engine.holdEnded(at: canvasPoint(here, clamp: true), time: CACurrentMediaTime(), slop: clickSlop)
        case .cancelled, .failed:
            engine.holdCancelled()
        default:
            break
        }
    }

    @objc private func twoFingerTapped(_ g: UITapGestureRecognizer) {
        guard directTouch, g.state == .ended, let p = canvasPoint(g.location(in: self)) else { return }
        touchEngine?.click(at: p, button: 1, time: CACurrentMediaTime(), slop: clickSlop)
    }

    /// Whether a one-finger swipe from `start` moving by `t` is a swipe in from the picture's top (true) or bottom
    /// (false) edge; nil if it isn't an edge swipe.
    static func edgeSwipe(start: CGPoint, translation t: CGPoint, picture: CGRect) -> Bool? {
        guard abs(t.y) > abs(t.x) else { return nil }
        if abs(start.y - picture.minY) <= edgeBand, t.y > 0 { return true }
        if abs(start.y - picture.maxY) <= edgeBand, t.y < 0 { return false }
        return nil
    }

    /// One finger moving at once scrolls (the content follows it); a quick swipe glides on after the lift. A swipe
    /// in from the top or bottom edge puts the pointer on that edge instead.
    @objc private func oneFingerPanned(_ g: UIPanGestureRecognizer) {
        guard directTouch, let engine = touchEngine else { return }
        let here = g.location(in: self)
        let t = g.translation(in: self)
        if outer, outerMode == .vertical {
            // Vertical: the drag scrolls the picture up and down (only the up-and-down part counts); nothing is sent.
            if g.state == .began || g.state == .changed {
                moveOuterPicture(by: CGPoint(x: 0, y: t.y))
                g.setTranslation(.zero, in: self)
            }
            return
        }
        if outer {
            // Free: a drag on the Mac under the finger.
            switch g.state {
            case .began: outerDragBegan(at: CGPoint(x: here.x - t.x, y: here.y - t.y), now: here)
            case .changed: outerDragMoved(to: here)
            case .ended: outerDragEnded(at: here)
            case .cancelled, .failed: outerDragEnded(at: nil)
            default: break
            }
            return
        }
        switch g.state {
        case .began:
            let start = CGPoint(x: here.x - t.x, y: here.y - t.y)
            if let top = Self.edgeSwipe(start: start, translation: t, picture: pictureFrame),
               let p = canvasPoint(start, clamp: true) {
                oneFingerIsEdgeSwipe = true
                engine.pointerToEdge(x: p.0, top: top)
                return
            }
            oneFingerIsEdgeSwipe = false
            guard let p = canvasPoint(start, clamp: true) else { return }
            engine.beginScroll(at: p)
            lastScrollTranslation = .zero
            fallthrough
        case .changed:
            guard !oneFingerIsEdgeSwipe else { return }
            let k = canvasPerPoint
            engine.scroll(dx: (t.x - lastScrollTranslation.x) * k, dy: (t.y - lastScrollTranslation.y) * k)
            lastScrollTranslation = t
        case .ended:
            guard !oneFingerIsEdgeSwipe else { return }
            let v = g.velocity(in: self)
            if hypot(v.x, v.y) > 300 { startGlide(velocity: v) }
        default:
            break
        }
    }

    // MARK: Glide after a quick one-finger swipe (Apple: "Scroll quickly: Quickly swipe your finger up or down")

    private func startGlide(velocity: CGPoint) {
        stopGlide()
        glideVelocity = velocity
        let link = CADisplayLink(target: self, selector: #selector(glideTick(_:)))
        link.add(to: .main, forMode: .common)
        glide = link
    }

    @objc private func glideTick(_ link: CADisplayLink) {
        let dt = max(0.001, link.targetTimestamp - link.timestamp)
        guard directTouch, let step = Self.glideStep(glideVelocity, dt: dt) else { return stopGlide() }
        glideVelocity = step.velocity
        let k = canvasPerPoint
        touchEngine?.scroll(dx: step.move.x * k, dy: step.move.y * k)
    }

    /// One display frame of a glide: the velocity (points/s) slows by 5%, and the content moves that far; nil once
    /// it is slower than 20 points/s.
    static func glideStep(_ v: CGPoint, dt: CGFloat) -> (velocity: CGPoint, move: CGPoint)? {
        let slowed = CGPoint(x: v.x * 0.95, y: v.y * 0.95)
        guard hypot(slowed.x, slowed.y) > 20 else { return nil }
        return (slowed, CGPoint(x: slowed.x * dt, y: slowed.y * dt))
    }

    func stopGlide() {
        glide?.invalidate()
        glide = nil
    }

    /// Three fingers: Mission Control (up), App Exposé (down), the next space (left or right), sent once at lift
    /// as the Mac's default shortcuts.
    @objc private func threeFingerPanned(_ g: UIPanGestureRecognizer) {
        guard directTouch, g.state == .ended, let swipe = Self.threeFingerSwipe(g.translation(in: self)) else { return }
        touchEngine?.threeFingerSwipe(swipe)
    }

    static func threeFingerSwipe(_ t: CGPoint) -> DirectTouchEngine.Swipe? {
        if abs(t.y) >= abs(t.x) {
            guard abs(t.y) >= threeFingerTravel else { return nil }
            return t.y < 0 ? .up : .down
        }
        guard abs(t.x) >= threeFingerTravel else { return nil }
        return t.x < 0 ? .left : .right
    }

    /// Two fingers: two fingers moving together scroll the Mac as a trackpad does; a pinch steps between the views
    /// instead of zooming freely. Decided once per gesture (`PinchTracker`).
    @objc private func twoFingerPanned(_ g: UIPanGestureRecognizer) {
        guard directTouch else { return }
        let t = g.translation(in: self)
        if outer {
            // Free: two fingers move the picture, and nothing is sent. Vertical: two fingers do nothing.
            if outerMode == .free, g.state == .began || g.state == .changed {
                moveOuterPicture(by: t)
                g.setTranslation(.zero, in: self)
            }
            return
        }
        switch g.state {
        case .began:
            lastScrollTranslation = t
        case .changed:
            if twoFinger.moved(t) {
                let start = g.location(in: self)
                if let p = canvasPoint(CGPoint(x: start.x - t.x, y: start.y - t.y), clamp: true) {
                    touchEngine?.beginScroll(at: p)
                }
            }
            switch twoFinger.mode {
            case .scroll:
                let k = canvasPerPoint
                touchEngine?.scroll(dx: (t.x - lastScrollTranslation.x) * k, dy: (t.y - lastScrollTranslation.y) * k)
            case .pinch:
                break // a pinch moves nothing
            case .undecided:
                return // don't use up the movement until decided
            }
            lastScrollTranslation = t
        default:
            if pinch.state != .changed && pinch.state != .began { twoFinger.reset() }
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard directTouch, !outer else { return }
        switch g.state {
        case .began, .changed:
            if let step = twoFinger.scaled(g.scale) { onPinchStep?(step) }
        default:
            if twoFingerPan.state != .changed && twoFingerPan.state != .began { twoFinger.reset() }
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil {
            stopGlide()
            touchEngine?.releaseAll()
        }
        super.willMove(toWindow: newWindow)
    }
}

// MARK: - The Mac version: the Mac's own mouse and keyboard (`MacDesk`)

extension CanvasView: UIPointerInteractionDelegate {
    /// Clicks only, never positions or keys: for finding a click that did not reach the computer.
    fileprivate static let deskLog = Logger(subsystem: "DuoDesktop", category: "desk")

    /// A mouse's own double-click slop (6 pt on screen), in canvas pixels.
    private var deskClickSlop: CGFloat { 6 * canvasPerPoint }

    fileprivate func installDeskInput() {
        // The wheel, or two fingers on a Magic Mouse or trackpad (scroll events only, no touches).
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(deskScrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        // Neither recognizer may hold back or take away a click: the buttons come straight from the touches.
        scroll.cancelsTouchesInView = false
        scroll.delaysTouchesBegan = false
        scroll.delaysTouchesEnded = false
        addGestureRecognizer(scroll)
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(deskHovered(_:)))
        hover.cancelsTouchesInView = false
        hover.delaysTouchesBegan = false
        hover.delaysTouchesEnded = false
        addGestureRecognizer(hover)
        // A key or button held when this window stops being the one typed into never gets its release here (Command
        // in Command-Tab is the usual one), and would stay down on the computer: every click after it a
        // Command-click. So everything is let go when the window or the app loses the keyboard, and again on return.
        let centre = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
                     UIScene.willDeactivateNotification, UIWindow.didResignKeyNotification,
                     Notification.Name("NSWindowDidResignKeyNotification"),
                     Notification.Name("NSWindowDidBecomeKeyNotification")] {
            centre.addObserver(self, selector: #selector(deskLetGo), name: name, object: nil)
        }
        // The picture draws the computer's pointer: the Mac's own is hidden over it.
        addInteraction(UIPointerInteraction(delegate: self))
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        MacDesk.on ? .hidden() : nil
    }

    /// Lets go of every key and button held on the computer, and of each modifier whether or not one is recorded
    /// (a stray key up is harmless there).
    @objc fileprivate func deskLetGo() {
        guard MacDesk.on, let engine = touchEngine else { return }
        stopDeskRepeat()
        if !deskKeys.isEmpty || !deskButtons.isEmpty {
            Self.deskLog.notice("focus changed: let go of \(self.deskKeys.count) keys, \(self.deskButtons.count) buttons")
        }
        for (_, code) in deskKeys { engine.key(code: code, flags: 0, down: false) }
        deskKeys.removeAll()
        deskButtons.removeAll()
        for b in Array(engine.mouseDown.keys) { engine.mouseReleased(at: nil, button: b) }
        // Command, Shift, Option, Control and fn, then the right-hand Command, Shift, Option and Control.
        for code: UInt16 in [55, 56, 58, 59, 63, 54, 60, 61, 62] { engine.key(code: code, flags: 0, down: false) }
    }

    @objc private func deskHovered(_ g: UIHoverGestureRecognizer) {
        guard directTouch, g.state == .began || g.state == .changed, deskButtons.isEmpty,
              let p = canvasPoint(g.location(in: self)) else { return }
        touchEngine?.mouseMoved(to: p)
    }

    @objc private func deskScrolled(_ g: UIPanGestureRecognizer) {
        guard directTouch else { return }
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            lastScrollTranslation = t
            touchEngine?.resetScroll()
        case .changed:
            if let p = canvasPoint(g.location(in: self), clamp: true) {
                touchEngine?.wheel(dx: t.x - lastScrollTranslation.x, dy: t.y - lastScrollTranslation.y, at: p)
            }
            lastScrollTranslation = t
        default:
            break
        }
    }

    private static func deskButton(for event: UIEvent?) -> Int {
        guard let mask = event?.buttonMask else { return 0 }
        if mask.contains(.secondary) { return 1 }
        if mask.contains(.button(3)) { return 2 }
        return 0
    }

    fileprivate func deskPressed(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard directTouch else { Self.deskLog.notice("press dropped: picture not taking input"); return }
        if !isFirstResponder { becomeFirstResponder() }
        for touch in touches {
            let b = Self.deskButton(for: event)
            guard let p = canvasPoint(touch.location(in: self)) else {
                Self.deskLog.notice("press dropped: off the picture (button \(b))")
                continue
            }
            guard let engine = touchEngine else { Self.deskLog.notice("press dropped: no engine"); continue }
            // A button this view no longer tracks but the engine still holds (its release never came) is let go
            // first, so this press is a press.
            if engine.mouseDown[b] != nil, !deskButtons.values.contains(b) {
                Self.deskLog.notice("button \(b) was still held: released before the new press")
                engine.mouseReleased(at: p, button: b)
            }
            deskButtons[ObjectIdentifier(touch)] = b
            engine.mousePressed(at: p, button: b, time: touch.timestamp, slop: deskClickSlop)
            Self.deskLog.notice("press button \(b) count \(engine.mouseDown[b] ?? -1) key window \(self.window?.isKeyWindow ?? false) keys held \(self.deskKeys.count)")
        }
    }

    fileprivate func deskDragged(_ touches: Set<UITouch>) {
        for touch in touches where deskButtons[ObjectIdentifier(touch)] != nil {
            if let p = canvasPoint(touch.location(in: self), clamp: true) { touchEngine?.mouseMoved(to: p) }
        }
    }

    fileprivate func deskReleased(_ touches: Set<UITouch>) {
        for touch in touches {
            guard let b = deskButtons.removeValue(forKey: ObjectIdentifier(touch)) else {
                Self.deskLog.notice("release with no press recorded (phase \(touch.phase.rawValue))")
                continue
            }
            Self.deskLog.notice("release button \(b) phase \(touch.phase.rawValue)")
            touchEngine?.mouseReleased(at: canvasPoint(touch.location(in: self), clamp: true), button: b)
        }
    }

    // MARK: Keys

    /// Physical key presses go to the computer as the same physical keys (Glass Act's `HIDKeyMap`). True if any did.
    fileprivate func deskKeys(_ presses: Set<UIPress>, down: Bool) -> Bool {
        guard MacDesk.on, directTouch, let engine = touchEngine else { return false }
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let usage = key.keyCode.rawValue
            let held = KeyModifiers.forwarded(UInt(key.modifierFlags.rawValue))
            if down {
                guard let mapped = HIDKeyMap.key(usage: usage) else { continue }
                // Command-V: this Mac's copied text goes first, so the paste on the computer is that text.
                if key.keyCode == .keyboardV, key.modifierFlags.contains(.command),
                   let text = DuoPasteboard.deskText() {
                    SessionModel.app.sendClipboard(text)
                }
                deskKeys[usage] = mapped.code
                engine.key(code: mapped.code, flags: held | mapped.flags, down: true)
                // A held key repeats, as on the Mac; a modifier does not, and the newest key takes over.
                if HIDKeyMap.isModifier(usage: usage) { stopDeskRepeat() }
                else { startDeskRepeat(usage: usage, code: mapped.code, flags: held | mapped.flags) }
            } else {
                // Up for whatever went down, even if the modifiers changed since.
                guard let code = deskKeys.removeValue(forKey: usage) else { continue }
                if deskRepeat?.usage == usage { stopDeskRepeat() }
                engine.key(code: code, flags: held | (HIDKeyMap.key(usage: usage)?.flags ?? 0), down: false)
            }
            handled = true
        }
        return handled
    }

    /// The Edit menu's Cut, Copy, Paste and Select All (and their shortcuts, when the menu takes them before the
    /// keys arrive here) act on the computer in the picture: each is Command and the letter, typed there.
    fileprivate static let deskEditKeys: [Selector: UInt16] = [
        #selector(UIResponderStandardEditActions.cut(_:)): 7,        // X
        #selector(UIResponderStandardEditActions.copy(_:)): 8,       // C
        #selector(UIResponderStandardEditActions.paste(_:)): 9,      // V
        #selector(UIResponderStandardEditActions.selectAll(_:)): 0,  // A
    ]

    fileprivate func deskEdit(_ action: Selector) {
        guard MacDesk.on, directTouch, let engine = touchEngine, let code = Self.deskEditKeys[action] else { return }
        if code == 9, let text = DuoPasteboard.deskText() { SessionModel.app.sendClipboard(text) }
        let command: UInt32 = 0x0010_0000
        engine.key(code: code, flags: command, down: true)
        engine.key(code: code, flags: command, down: false)
    }

    private func startDeskRepeat(usage: Int, code: UInt16, flags: UInt32) {
        stopDeskRepeat()
        deskRepeat = (usage, code, flags)
        deskRepeatTimer = Timer.scheduledTimer(withTimeInterval: MacKeyboardEngine.repeatDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.deskRepeat?.usage == usage else { return }
                self.deskRepeatTimer = Timer.scheduledTimer(withTimeInterval: MacKeyboardEngine.repeatInterval,
                                                            repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let r = self.deskRepeat, self.directTouch else { return }
                        self.touchEngine?.key(code: r.code, flags: r.flags, down: true)
                    }
                }
            }
        }
    }

    private func stopDeskRepeat() {
        deskRepeatTimer?.invalidate()
        deskRepeatTimer = nil
        deskRepeat = nil
    }

    /// Lifts every physical key still down (the window is losing the keyboard, or the session is ending).
    func releaseDeskKeys() {
        stopDeskRepeat()
        for (_, code) in deskKeys { touchEngine?.key(code: code, flags: 0, down: false) }
        deskKeys.removeAll()
        deskButtons.removeAll()
    }
}
