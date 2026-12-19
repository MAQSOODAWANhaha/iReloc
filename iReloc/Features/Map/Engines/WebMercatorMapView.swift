import CoreLocation
import MapKit
import SwiftUI
import UIKit

/// Pure UIKit Web Mercator (EPSG:3857) tile map view for WGS-84 global tile sources.
/// Completely independent of `MKMapView` so Apple China GeoServices / AutoNavi
/// logos and GCJ-02 shifts never appear.
struct WebMercatorMapView: UIViewRepresentable {
    let activeCoordinate: CLLocationCoordinate2D
    var activeHeadingDegrees: Double? = nil
    let isSessionRunning: Bool
    let pendingCoordinate: CLLocationCoordinate2D?
    var realLocationCoordinate: CLLocationCoordinate2D? = nil
    var routePolyline: [CLLocationCoordinate2D] = []
    var routeWaypoints: [CLLocationCoordinate2D] = []
    var routeRevision: UInt64 = 0
    var showActivePin: Bool = true
    var isFreehandDrawing: Bool = false
    var freehandHeadCoordinate: CLLocationCoordinate2D? = nil
    var freehandTailCoordinate: CLLocationCoordinate2D? = nil
    var canDragRouteWaypoints: Bool = false
    let mapSource: MapSource
    @Binding var cameraTarget: CLLocationCoordinate2D?
    let onTapCoordinate: (CLLocationCoordinate2D) -> Void
    var onRegionChange: ((MKCoordinateRegion) -> Void)? = nil
    var onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)? = nil
    var onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)? = nil

    func makeUIView(context: Context) -> WebMercatorCanvasView {
        let view = WebMercatorCanvasView(frame: .zero)
        view.semanticContentAttribute = .forceLeftToRight
        view.onTapCoordinate = onTapCoordinate
        view.onRegionChange = onRegionChange
        view.onFinishFreehandStroke = onFinishFreehandStroke
        view.onMoveRouteWaypoint = onMoveRouteWaypoint
        view.isFreehandDrawing = isFreehandDrawing
        view.updateFreehandEndpoints(head: freehandHeadCoordinate, tail: freehandTailCoordinate)
        view.canDragRouteWaypoints = canDragRouteWaypoints
        view.mapSource = mapSource
        view.setCenter(activeCoordinate, zoom: 15.0, animated: false)
        view.updatePins(
            active: activeCoordinate,
            strings: context.environment.appStrings,
            headingDegrees: activeHeadingDegrees,
            isRunning: isSessionRunning,
            pending: pendingCoordinate,
            showActive: showActivePin
        )
        view.updateRealLocation(realLocationCoordinate)
        view.updateRoute(
            polyline: routePolyline,
            waypoints: routeWaypoints,
            revision: routeRevision,
            isRunning: isSessionRunning
        )
        return view
    }

    func updateUIView(_ uiView: WebMercatorCanvasView, context: Context) {
        uiView.onTapCoordinate = onTapCoordinate
        uiView.onRegionChange = onRegionChange
        uiView.onFinishFreehandStroke = onFinishFreehandStroke
        uiView.onMoveRouteWaypoint = onMoveRouteWaypoint
        if uiView.isFreehandDrawing != isFreehandDrawing {
            uiView.isFreehandDrawing = isFreehandDrawing
        }
        if isFreehandDrawing {
            uiView.updateFreehandEndpoints(head: freehandHeadCoordinate, tail: freehandTailCoordinate)
        }
        if uiView.canDragRouteWaypoints != canDragRouteWaypoints {
            uiView.canDragRouteWaypoints = canDragRouteWaypoints
        }
        if uiView.mapSource != mapSource {
            uiView.mapSource = mapSource
        }
        uiView.updatePins(
            active: activeCoordinate,
            strings: context.environment.appStrings,
            headingDegrees: activeHeadingDegrees,
            isRunning: isSessionRunning,
            pending: pendingCoordinate,
            showActive: showActivePin,
            deferLayout: true
        )
        uiView.updateRealLocation(realLocationCoordinate, deferLayout: true)
        uiView.updateRoute(
            polyline: routePolyline,
            waypoints: routeWaypoints,
            revision: routeRevision,
            isRunning: isSessionRunning
        )

        if let target = cameraTarget {
            let desiredZoom = max(uiView.currentZoom, 14.5)
            uiView.setCenter(target, zoom: desiredZoom, animated: true)
            DispatchQueue.main.async {
                cameraTarget = nil
            }
        }
    }

    static func dismantleUIView(_ uiView: WebMercatorCanvasView, coordinator: ()) {
        uiView.cleanup()
    }
}

// MARK: - Native UIKit Tile Map Canvas

final class WebMercatorCanvasView: UIView, UIGestureRecognizerDelegate {
    private struct TileKey: Hashable {
        let source: MapSource
        let z: Int
        let x: Int
        let y: Int

        var cacheKey: NSString {
            "\(source.rawValue)/\(z)/\(x)/\(y)" as NSString
        }
    }

    private struct DisplayTileKey: Hashable {
        let source: MapSource
        let z: Int
        let rawX: Int
        let y: Int

        func dataKey(worldTiles n: Int) -> TileKey {
            let wrappedX = ((rawX % n) + n) % n
            return TileKey(source: source, z: z, x: wrappedX, y: y)
        }
    }

    var onTapCoordinate: ((CLLocationCoordinate2D) -> Void)?
    var onRegionChange: ((MKCoordinateRegion) -> Void)?
    var onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)?
    var onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)?
    var isFreehandDrawing: Bool = false {
        didSet {
            if oldValue != isFreehandDrawing {
                updateGestureModeForFreehand()
            }
        }
    }
    var canDragRouteWaypoints: Bool = false {
        didSet {
            if oldValue != canDragRouteWaypoints {
                updateWaypointDragInteraction()
            }
        }
    }
    private var draggingWaypointIndex: Int?
    private var draggingWaypointOriginalNorm: CGPoint?
    private var hasReportedInitialRegion = false
    var mapSource: MapSource = .globalStreet {
        didSet {
            if oldValue != mapSource {
                clearRenderedTiles()
                setNeedsLayout()
            }
        }
    }

    private(set) var currentZoom: Double = 15.0
    private var centerNorm = CGPoint(x: 0.5, y: 0.5)
    private let minZoom: Double = 2.0
    private let maxZoom: Double = 18.5

    private let tileContainer = UIView()
    private let routeContainer = UIView()
    private let routePathTransformLayer = CALayer()
    private let routeCasingLayer = CAShapeLayer()
    private let routeStrokeLayer = CAShapeLayer()
    private let pinContainer = PassthroughPinContainerView()
    private let freehandOverlay = FreehandDrawingOverlayView()
    private let realLocationPin = RealLocationPulseView()
    private let activePin = MapPinView()
    private let pendingPin = PendingTargetPinView()

    private final class WeakDisplayLinkProxy: NSObject {
        weak var target: WebMercatorCanvasView?

        init(target: WebMercatorCanvasView) {
            self.target = target
        }

        @objc func handleTick(_ link: CADisplayLink) {
            if let target {
                target.stepDisplayLink(link)
            } else {
                link.invalidate()
            }
        }
    }

    private var routeWaypointViews: [RouteBadgeView] = []
    private var routePolylineNorms: [CGPoint] = []
    private var routeWaypointNorms: [CGPoint] = []
    private var lastRouteRevision: UInt64?
    private var lastRoutePointCount: Int = 0
    private var lastWaypointCount: Int = 0
    private var routeBuildRevision: UInt64?
    private var routeBuildZoom: Double = 15.0
    private var routeAnchorNorm: CGPoint?
    private var lastRouteIsRunning: Bool?
    private var needsPinLayout = false
    private var lastFreehandHead: CLLocationCoordinate2D?
    private var lastFreehandTail: CLLocationCoordinate2D?

    private var panGesture: UIPanGestureRecognizer?
    private var pinchGesture: UIPinchGestureRecognizer?
    private var doubleTapGesture: UITapGestureRecognizer?
    private var singleTapGesture: UITapGestureRecognizer?

    private var activeCoord = CLLocationCoordinate2D(latitude: 37.334606, longitude: -122.009102)
    private var pendingCoord: CLLocationCoordinate2D?
    private var realLocationCoord: CLLocationCoordinate2D?
    private var showActivePin = true

    private var tileViews: [DisplayTileKey: UIImageView] = [:]
    private var reusableTileViews: [UIImageView] = []
    private var inFlightTasks: [TileKey: URLSessionDataTask] = [:]
    private var failedTiles: [TileKey: CFAbsoluteTime] = [:]

    // Pan / Pinch / Animation state
    private var panStartCenterNorm = CGPoint.zero
    private var pinchStartZoom: Double = 15.0
    private var pinchAnchorNorm = CGPoint.zero
    private var isPinchActive = false
    private var panNeedsRebaseAfterPinch = false
    private var displayLink: CADisplayLink?
    private var velocityPixelsPerSec = CGPoint.zero
    private var animationStartTime: CFTimeInterval = 0
    private var animationDuration: CFTimeInterval = 0
    private var animFromNorm = CGPoint.zero
    private var animToNorm = CGPoint.zero
    private var animFromZoom: Double = 15.0
    private var animToZoom: Double = 15.0
    private var isCameraAnimating = false

    private static let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 260
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private static let tileSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(
            memoryCapacity: 32 * 1024 * 1024,
            diskCapacity: 128 * 1024 * 1024,
            diskPath: "ireloc_mercator_tiles"
        )
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpAdditionalHeaders = [
            "User-Agent": "iReloc/1.0 (iOS; https://github.com/ireloc)",
        ]
        config.timeoutIntervalForRequest = 12
        return URLSession(configuration: config)
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    deinit {
        cleanup()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopDisplayLink()
        }
    }

    static func clearMemoryCache() {
        memoryCache.removeAllObjects()
    }

    @objc private func handleMemoryOrBackgroundNotification() {
        Self.clearMemoryCache()
    }

    func cleanup() {
        NotificationCenter.default.removeObserver(self)
        stopDisplayLink()
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
    }

    private func setup() {
        backgroundColor = UIColor.secondarySystemBackground
        clipsToBounds = true

        tileContainer.isUserInteractionEnabled = false
        addSubview(tileContainer)

        routeContainer.isUserInteractionEnabled = false
        routeContainer.clipsToBounds = true
        addSubview(routeContainer)

        routePathTransformLayer.anchorPoint = .zero
        routePathTransformLayer.position = .zero
        routePathTransformLayer.bounds = .zero
        routeContainer.layer.addSublayer(routePathTransformLayer)

        routeCasingLayer.fillColor = UIColor.clear.cgColor
        routeCasingLayer.strokeColor = UIColor.white.withAlphaComponent(0.92).cgColor
        routeCasingLayer.lineWidth = 8.0
        routeCasingLayer.lineCap = .round
        routeCasingLayer.lineJoin = .round
        routePathTransformLayer.addSublayer(routeCasingLayer)

        routeStrokeLayer.fillColor = UIColor.clear.cgColor
        routeStrokeLayer.strokeColor = UIColor(iRelocTheme.accent).cgColor
        routeStrokeLayer.lineWidth = 5.0
        routeStrokeLayer.lineCap = .round
        routeStrokeLayer.lineJoin = .round
        routePathTransformLayer.addSublayer(routeStrokeLayer)

        pinContainer.isUserInteractionEnabled = false
        addSubview(pinContainer)

        realLocationPin.isHidden = true
        pinContainer.addSubview(realLocationPin)
        pinContainer.addSubview(activePin)
        pendingPin.isHidden = true
        pinContainer.addSubview(pendingPin)

        freehandOverlay.convertPointToCoordinate = { [weak self] pt in
            guard let self else { return kCLLocationCoordinate2DInvalid }
            return WebMercatorProjection.toCoordinate(self.normalized(forScreenPoint: pt))
        }
        freehandOverlay.convertCoordinateToPoint = { [weak self] coord in
            guard let self else { return CGPoint(x: CGFloat.nan, y: CGFloat.nan) }
            return self.screenPoint(for: WebMercatorProjection.toNormalized(coord))
        }
        freehandOverlay.onFinishStroke = { [weak self] coords in
            self?.onFinishFreehandStroke?(coords)
        }
        freehandOverlay.onTwoFingerPan = { [weak self] gesture in
            self?.handlePan(gesture)
        }
        freehandOverlay.onTwoFingerPinch = { [weak self] gesture in
            self?.handlePinch(gesture)
        }
        addSubview(freehandOverlay)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)
        self.panGesture = pan

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
        self.pinchGesture = pinch

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        self.doubleTapGesture = doubleTap

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
        self.singleTapGesture = singleTap

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMemoryOrBackgroundNotification),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMemoryOrBackgroundNotification),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        tileContainer.frame = bounds
        routeContainer.frame = bounds
        pinContainer.frame = bounds
        freehandOverlay.frame = bounds
        renderScene()
        if !hasReportedInitialRegion, bounds.width > 1, bounds.height > 1 {
            hasReportedInitialRegion = true
            notifyRegionChanged()
        }
    }

    var currentVisibleRegion: MKCoordinateRegion {
        let center = WebMercatorProjection.toCoordinate(centerNorm)
        guard bounds.width > 1, bounds.height > 1 else {
            return MKCoordinateRegion(
                center: center,
                span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
            )
        }
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        let lonDelta = min(360.0, max(0.002, Double(bounds.width) / worldPixels * 360.0))
        let topCoord = WebMercatorProjection.toCoordinate(normalized(forScreenPoint: CGPoint(x: bounds.midX, y: 0)))
        let bottomCoord = WebMercatorProjection.toCoordinate(normalized(forScreenPoint: CGPoint(x: bounds.midX, y: bounds.height)))
        let latDelta = min(170.0, max(0.002, abs(topCoord.latitude - bottomCoord.latitude)))
        return MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
        )
    }

    private func notifyRegionChanged() {
        guard let onRegionChange else { return }
        let region = currentVisibleRegion
        DispatchQueue.main.async {
            onRegionChange(region)
        }
    }

    func setCenter(_ coordinate: CLLocationCoordinate2D, zoom: Double, animated: Bool) {
        let targetNorm = WebMercatorProjection.toNormalized(coordinate)
        let clampedZoom = min(maxZoom, max(minZoom, zoom))
        stopDisplayLink()

        if !animated || bounds.isEmpty {
            centerNorm = targetNorm
            currentZoom = clampedZoom
            renderScene()
            if !bounds.isEmpty {
                notifyRegionChanged()
            }
            return
        }

        animFromNorm = centerNorm
        animToNorm = targetNorm
        // Take shortest longitudinal path across the antimeridian
        var dx = animToNorm.x - animFromNorm.x
        if dx > 0.5 { dx -= 1.0 }
        if dx < -0.5 { dx += 1.0 }
        animToNorm.x = animFromNorm.x + dx

        animFromZoom = currentZoom
        animToZoom = clampedZoom
        animationStartTime = CACurrentMediaTime()
        animationDuration = 0.36
        isCameraAnimating = true
        startDisplayLink()
    }

    private static func coordsEqual(_ a: CLLocationCoordinate2D?, _ b: CLLocationCoordinate2D?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (let ca?, let cb?):
            return abs(ca.latitude - cb.latitude) <= 1e-9 && abs(ca.longitude - cb.longitude) <= 1e-9
        default: return false
        }
    }

    func updateFreehandEndpoints(head: CLLocationCoordinate2D?, tail: CLLocationCoordinate2D?) {
        guard !Self.coordsEqual(lastFreehandHead, head) || !Self.coordsEqual(lastFreehandTail, tail) else {
            return
        }
        lastFreehandHead = head
        lastFreehandTail = tail
        freehandOverlay.setContinuationEndpoints(head: head, tail: tail)
    }

    func updatePins(
        active: CLLocationCoordinate2D,
        strings: L10n.Resources,
        headingDegrees: Double? = nil,
        isRunning: Bool,
        pending: CLLocationCoordinate2D?,
        showActive: Bool = true,
        deferLayout: Bool = false
    ) {
        let wasDirectional = activePin.isDirectional
        activePin.setRunning(isRunning)
        activePin.setHeading(headingDegrees, strings: strings)
        let activeChanged = abs(activeCoord.latitude - active.latitude) > 1e-9
            || abs(activeCoord.longitude - active.longitude) > 1e-9
            || showActivePin != showActive
            || wasDirectional != activePin.isDirectional
        activeCoord = active
        showActivePin = showActive
        activePin.isHidden = !showActive
        let pendingChanged: Bool = {
            switch (pendingCoord, pending) {
            case (nil, nil): return false
            case (let a?, let b?): return abs(a.latitude - b.latitude) > 1e-9 || abs(a.longitude - b.longitude) > 1e-9
            default: return true
            }
        }()
        pendingCoord = pending
        let showPending = (pending != nil)
        pendingPin.isHidden = !showPending
        pendingPin.setAnimating(showPending)
        if showPending && pendingChanged {
            pendingPin.playDropAnimation()
        }
        if activeChanged || pendingChanged {
            needsPinLayout = true
        }
        if !deferLayout {
            layoutPins()
        }
    }

    func updateRealLocation(_ coordinate: CLLocationCoordinate2D?, deferLayout: Bool = false) {
        let realChanged: Bool = {
            switch (realLocationCoord, coordinate) {
            case (nil, nil): return false
            case (let a?, let b?): return abs(a.latitude - b.latitude) > 1e-9 || abs(a.longitude - b.longitude) > 1e-9
            default: return true
            }
        }()
        realLocationCoord = coordinate
        let shouldShow = (coordinate != nil)
        realLocationPin.isHidden = !shouldShow
        realLocationPin.setAnimating(shouldShow)
        if realChanged {
            needsPinLayout = true
        }
        if !deferLayout {
            layoutPins()
        }
    }

    func updateRoute(
        polyline: [CLLocationCoordinate2D],
        waypoints: [CLLocationCoordinate2D],
        revision: UInt64,
        isRunning: Bool
    ) {
        if lastRouteIsRunning != isRunning {
            lastRouteIsRunning = isRunning
            routeStrokeLayer.strokeColor = (isRunning ? UIColor(iRelocTheme.emerald) : UIColor(iRelocTheme.accent)).cgColor
        }

        var routeChanged = false
        let needsSync = lastRouteRevision != revision
            || lastRoutePointCount != polyline.count
            || lastWaypointCount != waypoints.count
        if needsSync {
            lastRouteRevision = revision
            lastRoutePointCount = polyline.count
            lastWaypointCount = waypoints.count
            routePolylineNorms = polyline.map { WebMercatorProjection.toNormalized($0) }
            routeBuildRevision = nil
            routeAnchorNorm = nil
            routeWaypointNorms = waypoints.map { WebMercatorProjection.toNormalized($0) }
            routeChanged = true
            for v in routeWaypointViews {
                v.removeFromSuperview()
            }
            routeWaypointViews.removeAll()
            for idx in waypoints.indices {
                let role: RouteBadgeView.Role
                if idx == 0 {
                    role = .start
                } else if idx == waypoints.count - 1 {
                    role = .end
                } else {
                    role = .via(idx)
                }
                let badge = RouteBadgeView(role: role)
                badge.tag = idx
                let drag = UILongPressGestureRecognizer(target: self, action: #selector(handleWaypointLongPress(_:)))
                drag.minimumPressDuration = 0.22
                drag.allowableMovement = 20
                badge.addGestureRecognizer(drag)
                badge.isUserInteractionEnabled = canDragRouteWaypoints
                pinContainer.insertSubview(badge, belowSubview: activePin)
                routeWaypointViews.append(badge)
            }
            updateWaypointDragInteraction()
        }
        if routeChanged || needsPinLayout {
            needsPinLayout = false
            layoutPins()
        }
    }

    private func updateWaypointDragInteraction() {
        pinContainer.isUserInteractionEnabled = canDragRouteWaypoints
        for badge in routeWaypointViews {
            badge.isUserInteractionEnabled = canDragRouteWaypoints
        }
    }

    @objc private func handleWaypointLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard canDragRouteWaypoints, let badge = gesture.view else { return }
        let idx = badge.tag
        guard routeWaypointNorms.indices.contains(idx) else { return }
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            stopDisplayLink()
            draggingWaypointIndex = idx
            draggingWaypointOriginalNorm = routeWaypointNorms[idx]
            iRelocTheme.hapticMedium()
            UIView.animate(withDuration: 0.14) {
                badge.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
            }
            badge.center = pt
        case .changed:
            badge.center = pt
            routeWaypointNorms[idx] = normalized(forScreenPoint: pt)
        case .ended:
            draggingWaypointIndex = nil
            draggingWaypointOriginalNorm = nil
            let norm = normalized(forScreenPoint: pt)
            routeWaypointNorms[idx] = norm
            UIView.animate(withDuration: 0.14) {
                badge.transform = .identity
            }
            let coord = WebMercatorProjection.toCoordinate(norm)
            onMoveRouteWaypoint?(idx, coord)
        case .cancelled, .failed:
            draggingWaypointIndex = nil
            if let orig = draggingWaypointOriginalNorm, routeWaypointNorms.indices.contains(idx) {
                routeWaypointNorms[idx] = orig
            }
            draggingWaypointOriginalNorm = nil
            UIView.animate(withDuration: 0.14) {
                badge.transform = .identity
            }
            layoutPins()
        default:
            break
        }
    }

    // MARK: - Gestures

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Pinch already tracks two-finger anchor translation; disallowing simultaneous pan+pinch
        // prevents competing centerNorm writes and camera jumps.
        false
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        switch gesture.state {
        case .began:
            stopDisplayLink()
            panStartCenterNorm = centerNorm
            panNeedsRebaseAfterPinch = false
        case .changed:
            if isPinchActive {
                panNeedsRebaseAfterPinch = true
                return
            }
            if panNeedsRebaseAfterPinch {
                gesture.setTranslation(.zero, in: self)
                panStartCenterNorm = centerNorm
                panNeedsRebaseAfterPinch = false
                return
            }
            let translation = gesture.translation(in: self)
            let nx = panStartCenterNorm.x - Double(translation.x) / worldPixels
            let ny = panStartCenterNorm.y - Double(translation.y) / worldPixels
            centerNorm = CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))
            renderScene()
        case .ended:
            panNeedsRebaseAfterPinch = false
            if isPinchActive {
                return
            }
            let vel = gesture.velocity(in: self)
            let speed = hypot(vel.x, vel.y)
            if speed > 80 {
                velocityPixelsPerSec = vel
                isCameraAnimating = false
                startDisplayLink()
            } else {
                notifyRegionChanged()
            }
        case .cancelled:
            panNeedsRebaseAfterPinch = false
            notifyRegionChanged()
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            stopDisplayLink()
            isPinchActive = true
            panNeedsRebaseAfterPinch = true
            pinchStartZoom = currentZoom
            pinchAnchorNorm = normalized(forScreenPoint: location)
        case .changed:
            guard gesture.scale > 0 else { return }
            let nextZoom = min(maxZoom, max(minZoom, pinchStartZoom + log2(Double(gesture.scale))))
            currentZoom = nextZoom
            let newWorld = 256.0 * pow(2.0, currentZoom)
            let dx = Double(location.x - bounds.midX) / newWorld
            let dy = Double(location.y - bounds.midY) / newWorld
            let nx = pinchAnchorNorm.x - dx
            let ny = pinchAnchorNorm.y - dy
            centerNorm = CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))
            renderScene()
        case .ended, .cancelled, .failed:
            isPinchActive = false
            panNeedsRebaseAfterPinch = true
            notifyRegionChanged()
        default:
            break
        }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        let pt = gesture.location(in: self)
        let coord = WebMercatorProjection.toCoordinate(normalized(forScreenPoint: pt))
        setCenter(coord, zoom: min(maxZoom, currentZoom + 1.25), animated: true)
    }

    private func updateGestureModeForFreehand() {
        // Isolate single-finger touches exclusively inside `freehandOverlay` while preserving
        // 2-finger pan + pinch zoom forwarded from `freehandOverlay`.
        freehandOverlay.isDrawingEnabled = isFreehandDrawing
        panGesture?.isEnabled = !isFreehandDrawing
        pinchGesture?.isEnabled = !isFreehandDrawing
        doubleTapGesture?.isEnabled = !isFreehandDrawing
        singleTapGesture?.isEnabled = !isFreehandDrawing
    }

    @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
        let pt = gesture.location(in: self)
        let norm = normalized(forScreenPoint: pt)
        let coord = WebMercatorProjection.toCoordinate(norm)
        onTapCoordinate?(coord)
    }

    // MARK: - DisplayLink Physics & Camera Animation

    private func startDisplayLink() {
        stopDisplayLink()
        let proxy = WeakDisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(WeakDisplayLinkProxy.handleTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        isCameraAnimating = false
        velocityPixelsPerSec = .zero
    }

    @objc private func stepDisplayLink(_ link: CADisplayLink) {
        if isCameraAnimating {
            let elapsed = CACurrentMediaTime() - animationStartTime
            let t = min(1.0, max(0.0, elapsed / max(0.01, animationDuration)))
            // Cubic ease-out
            let eased = 1.0 - pow(1.0 - t, 3.0)
            let nx = animFromNorm.x + (animToNorm.x - animFromNorm.x) * eased
            let ny = animFromNorm.y + (animToNorm.y - animFromNorm.y) * eased
            centerNorm = CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))
            currentZoom = animFromZoom + (animToZoom - animFromZoom) * eased
            renderScene()
            if t >= 1.0 {
                stopDisplayLink()
                notifyRegionChanged()
            }
            return
        }

        // Inertial pan deceleration
        let dt = min(0.05, max(0.001, link.targetTimestamp - link.timestamp))
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        let nx = centerNorm.x - Double(velocityPixelsPerSec.x) * dt / worldPixels
        let ny = centerNorm.y - Double(velocityPixelsPerSec.y) * dt / worldPixels
        centerNorm = CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))

        let damping = pow(0.04, dt)
        velocityPixelsPerSec.x *= damping
        velocityPixelsPerSec.y *= damping
        renderScene()

        if hypot(velocityPixelsPerSec.x, velocityPixelsPerSec.y) < 18.0 {
            stopDisplayLink()
            notifyRegionChanged()
        }
    }

    // MARK: - Coordinate <-> Screen Mapping

    private func screenPoint(for norm: CGPoint) -> CGPoint {
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        var dx = norm.x - centerNorm.x
        if dx > 0.5 { dx -= 1.0 }
        if dx < -0.5 { dx += 1.0 }
        let dy = norm.y - centerNorm.y
        return CGPoint(
            x: bounds.midX + dx * worldPixels,
            y: bounds.midY + dy * worldPixels
        )
    }

    private func normalized(forScreenPoint pt: CGPoint) -> CGPoint {
        let worldPixels = 256.0 * pow(2.0, currentZoom)
        let nx = centerNorm.x + Double(pt.x - bounds.midX) / worldPixels
        let ny = centerNorm.y + Double(pt.y - bounds.midY) / worldPixels
        return CGPoint(x: nx - floor(nx), y: min(0.999, max(0.001, ny)))
    }

    // MARK: - Tile Rendering & Caching

    private func clearRenderedTiles() {
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
        failedTiles.removeAll()
        for view in tileViews.values {
            view.image = nil
            view.tag = 0
            view.removeFromSuperview()
            if reusableTileViews.count < 64 {
                reusableTileViews.append(view)
            }
        }
        tileViews.removeAll()
    }

    private func renderScene() {
        guard bounds.width > 1, bounds.height > 1 else { return }

        let worldPixels = 256.0 * pow(2.0, currentZoom)
        let tileZ = max(2, min(19, Int(ceil(currentZoom))))
        let n = 1 << tileZ

        let halfW = Double(bounds.width) / 2.0 / worldPixels
        let halfH = Double(bounds.height) / 2.0 / worldPixels

        let minTileX = Int(floor((centerNorm.x - halfW) * Double(n))) - 1
        let maxTileX = Int(floor((centerNorm.x + halfW) * Double(n))) + 1
        let minTileY = max(0, Int(floor((centerNorm.y - halfH) * Double(n))) - 1)
        let maxTileY = min(n - 1, Int(floor((centerNorm.y + halfH) * Double(n))) + 1)

        var neededDisplayKeys = Set<DisplayTileKey>()
        var neededDataKeys = Set<TileKey>()

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let fallbackScale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2.0
        let pixelScale = max(1.0, Double(window?.windowScene?.screen.scale ?? fallbackScale))

        for ty in minTileY...maxTileY {
            for rawTx in minTileX...maxTileX {
                let displayKey = DisplayTileKey(source: mapSource, z: tileZ, rawX: rawTx, y: ty)
                let dataKey = displayKey.dataKey(worldTiles: n)
                neededDisplayKeys.insert(displayKey)
                neededDataKeys.insert(dataKey)

                let tileNormX = Double(rawTx) / Double(n)
                let tileNormY = Double(ty) / Double(n)
                let nextNormX = Double(rawTx + 1) / Double(n)
                let nextNormY = Double(ty + 1) / Double(n)
                let screenX = Double(bounds.midX) + (tileNormX - centerNorm.x) * worldPixels
                let screenY = Double(bounds.midY) + (tileNormY - centerNorm.y) * worldPixels
                let nextScreenX = Double(bounds.midX) + (nextNormX - centerNorm.x) * worldPixels
                let nextScreenY = Double(bounds.midY) + (nextNormY - centerNorm.y) * worldPixels
                // Snap both tile edges to exact device pixels so tiles meet seamlessly with
                // sub-pixel (<0.33pt) geometric alignment relative to pins and route polylines.
                let x0 = floor(screenX * pixelScale) / pixelScale
                let y0 = floor(screenY * pixelScale) / pixelScale
                let x1 = ceil(nextScreenX * pixelScale) / pixelScale
                let y1 = ceil(nextScreenY * pixelScale) / pixelScale
                let frame = CGRect(
                    x: x0,
                    y: y0,
                    width: max(1.0, x1 - x0),
                    height: max(1.0, y1 - y0)
                )

                if let existing = tileViews[displayKey] {
                    existing.frame = frame
                    if existing.tag != 1 {
                        if let cached = Self.memoryCache.object(forKey: dataKey.cacheKey) {
                            existing.layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                            existing.image = cached
                            existing.tag = 1
                        } else {
                            fetchTile(for: dataKey)
                        }
                    }
                } else {
                    let imgView: UIImageView
                    if let recycled = reusableTileViews.popLast() {
                        imgView = recycled
                        imgView.frame = frame
                        imgView.layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                        imgView.image = nil
                        imgView.tag = 0
                    } else {
                        imgView = UIImageView(frame: frame)
                        imgView.contentMode = .scaleToFill
                        imgView.clipsToBounds = true
                        imgView.tag = 0
                    }
                    tileContainer.addSubview(imgView)
                    tileViews[displayKey] = imgView

                    if let cached = Self.memoryCache.object(forKey: dataKey.cacheKey) {
                        imgView.image = cached
                        imgView.tag = 1
                    } else {
                        applyParentPreviewIfAvailable(to: imgView, for: dataKey)
                        fetchTile(for: dataKey)
                    }
                }
            }
        }

        // Prune off-screen tile views (returning them to reuse pool) and cancel stale downloads
        // without mutating dictionaries while iterating.
        let staleDisplayKeys = tileViews.keys.filter { !neededDisplayKeys.contains($0) }
        for displayKey in staleDisplayKeys {
            if let view = tileViews.removeValue(forKey: displayKey) {
                view.image = nil
                view.tag = 0
                view.removeFromSuperview()
                if reusableTileViews.count < 64 {
                    reusableTileViews.append(view)
                }
            }
        }
        let staleDataKeys = inFlightTasks.keys.filter { !neededDataKeys.contains($0) }
        for dataKey in staleDataKeys {
            inFlightTasks.removeValue(forKey: dataKey)?.cancel()
        }

        layoutPins()
        CATransaction.commit()
    }

    private func layoutPins() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        needsPinLayout = false

        if routePolylineNorms.count >= 2 {
            let currentRev = lastRouteRevision ?? 0
            let scale = pow(2.0, currentZoom - routeBuildZoom)
            let needsRebuild = routeBuildRevision != currentRev
                || routeAnchorNorm == nil
                || scale < 0.25
                || scale > 4.0
            if needsRebuild {
                let anchor = routePolylineNorms[0]
                routeAnchorNorm = anchor
                routeBuildZoom = currentZoom
                routeBuildRevision = currentRev
                let worldAtBuild = 256.0 * pow(2.0, routeBuildZoom)
                let path = CGMutablePath()
                path.move(to: .zero)
                for idx in 1..<routePolylineNorms.count {
                    let pt = routePolylineNorms[idx]
                    var dx = pt.x - anchor.x
                    if dx > 0.5 { dx -= 1.0 }
                    if dx < -0.5 { dx += 1.0 }
                    let dy = pt.y - anchor.y
                    path.addLine(to: CGPoint(x: dx * worldAtBuild, y: dy * worldAtBuild))
                }
                routeCasingLayer.path = path
                routeStrokeLayer.path = path
            }
            if let anchor = routeAnchorNorm {
                let effectiveScale = CGFloat(pow(2.0, currentZoom - routeBuildZoom))
                let anchorScreen = screenPoint(for: anchor)
                let t = CATransform3DTranslate(CATransform3DIdentity, anchorScreen.x, anchorScreen.y, 0)
                routePathTransformLayer.transform = CATransform3DScale(t, effectiveScale, effectiveScale, 1.0)
                routeCasingLayer.lineWidth = 8.0 / effectiveScale
                routeStrokeLayer.lineWidth = 5.0 / effectiveScale
            }
        } else if routeCasingLayer.path != nil {
            routeCasingLayer.path = nil
            routeStrokeLayer.path = nil
            routeAnchorNorm = nil
            routePathTransformLayer.transform = CATransform3DIdentity
        }

        for (idx, norm) in routeWaypointNorms.enumerated() where idx < routeWaypointViews.count {
            if idx == draggingWaypointIndex { continue }
            let pt = screenPoint(for: norm)
            routeWaypointViews[idx].center = pt
        }

        if showActivePin {
            let activePt = screenPoint(for: WebMercatorProjection.toNormalized(activeCoord))
            if activePin.isDirectional {
                activePin.center = activePt
            } else {
                activePin.center = CGPoint(x: activePt.x, y: activePt.y - activePin.bounds.height / 2.0)
            }
        }

        if let real = realLocationCoord {
            realLocationPin.center = screenPoint(for: WebMercatorProjection.toNormalized(real))
        }

        if let pending = pendingCoord {
            let pendingPt = screenPoint(for: WebMercatorProjection.toNormalized(pending))
            pendingPin.center = CGPoint(x: pendingPt.x, y: pendingPt.y - PendingTargetPinView.tipVerticalOffset)
        }

        if isFreehandDrawing {
            freehandOverlay.refreshAnchorOverlay()
        }
    }

    private func applyParentPreviewIfAvailable(to imgView: UIImageView, for key: TileKey) {
        for delta in 1...3 {
            let pz = key.z - delta
            guard pz >= 2 else { break }
            let scale = 1 << delta
            let px = key.x / scale
            let py = key.y / scale
            let parentKey = TileKey(source: key.source, z: pz, x: px, y: py)
            if let parentImage = Self.memoryCache.object(forKey: parentKey.cacheKey) {
                imgView.image = parentImage
                let subX = CGFloat(key.x % scale) / CGFloat(scale)
                let subY = CGFloat(key.y % scale) / CGFloat(scale)
                let size = 1.0 / CGFloat(scale)
                imgView.layer.contentsRect = CGRect(x: subX, y: subY, width: size, height: size)
                return
            }
        }
    }

    private func tileURL(for key: TileKey) -> URL? {
        switch key.source {
        case .globalStreet, .appleNative:
            return URL(string: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/\(key.z)/\(key.y)/\(key.x)")
        case .globalOSM:
            return URL(string: "https://tile.openstreetmap.org/\(key.z)/\(key.x)/\(key.y).png")
        case .globalSatellite:
            return URL(string: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/\(key.z)/\(key.y)/\(key.x)")
        }
    }

    private func fetchTile(for key: TileKey) {
        guard inFlightTasks[key] == nil, let url = tileURL(for: key) else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if let failedAt = failedTiles[key] {
            if now - failedAt < 15.0 {
                return
            }
            failedTiles.removeValue(forKey: key)
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .returnCacheDataElseLoad

        var createdTask: URLSessionDataTask?
        let task = Self.tileSession.dataTask(with: req) { [weak self] data, response, error in
            let wasCancelled = (error as? URLError)?.code == .cancelled
            let image: UIImage?
            if error == nil,
               let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let data,
               let decoded = UIImage(data: data) {
                // Decompress off the main thread for smooth panning & zooming.
                image = decoded.preparingForDisplay() ?? decoded
            } else {
                image = nil
            }

            DispatchQueue.main.async {
                guard let self else { return }
                if self.inFlightTasks[key] === createdTask {
                    self.inFlightTasks.removeValue(forKey: key)
                }
                guard let image else {
                    if !wasCancelled {
                        if self.failedTiles.count > 500 {
                            self.failedTiles.removeAll()
                        }
                        self.failedTiles[key] = CFAbsoluteTimeGetCurrent()
                    }
                    return
                }
                self.failedTiles.removeValue(forKey: key)
                let pixelCost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
                Self.memoryCache.setObject(image, forKey: key.cacheKey, cost: max(1, pixelCost))
                let n = 1 << key.z
                for (displayKey, imgView) in self.tileViews
                where displayKey.source == key.source && displayKey.z == key.z && displayKey.y == key.y {
                    let wrappedX = ((displayKey.rawX % n) + n) % n
                    if wrappedX == key.x {
                        imgView.layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                        imgView.image = image
                        imgView.tag = 1
                    }
                }
            }
        }
        createdTask = task
        inFlightTasks[key] = task
        task.resume()
    }
}
