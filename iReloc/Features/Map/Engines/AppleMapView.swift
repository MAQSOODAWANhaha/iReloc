import CoreLocation
import MapKit
import SwiftUI
import UIKit

// MARK: - Interactive MKMapView Wrapper

final class MKFreehandHostView: UIView {
    let mapView = MKMapView(frame: .zero)
    let freehandOverlay = FreehandDrawingOverlayView(frame: .zero)

    override init(frame: CGRect) {
        super.init(frame: frame)
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        freehandOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(mapView)
        addSubview(freehandOverlay)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        mapView.frame = bounds
        freehandOverlay.frame = bounds
    }
}

private final class HeadingPuckAnnotationView: MKAnnotationView {
    private let rotatableContainer = UIView()
    private let pointerTipLayer = CAShapeLayer()
    private let badge = UIView()
    private let coreGradient = CAGradientLayer()
    private let sheenLayer = CAGradientLayer()
    private let arrowIcon = UIImageView()
    private var hasAppliedInitialHeading = false
    private var lastAppliedHeading: Double?
    private var lastIsRunning: Bool?

    private static let arrowSymbolConfig = UIImage.SymbolConfiguration(pointSize: 13.5, weight: .bold)

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 46, height: 46)
        centerOffset = .zero
        canShowCallout = false
        displayPriority = .required
        collisionMode = .none

        rotatableContainer.frame = bounds
        rotatableContainer.isUserInteractionEnabled = false
        addSubview(rotatableContainer)

        let tipPath = UIBezierPath()
        tipPath.move(to: CGPoint(x: 23, y: 0.5))
        tipPath.addLine(to: CGPoint(x: 17.5, y: 10.5))
        tipPath.addLine(to: CGPoint(x: 28.5, y: 10.5))
        tipPath.close()
        pointerTipLayer.path = tipPath.cgPath
        pointerTipLayer.strokeColor = UIColor.white.cgColor
        pointerTipLayer.lineWidth = 1.6
        pointerTipLayer.lineJoin = .round
        rotatableContainer.layer.addSublayer(pointerTipLayer)

        badge.frame = CGRect(x: 7, y: 7, width: 32, height: 32)
        badge.layer.cornerRadius = 16
        badge.layer.borderWidth = 2.5
        badge.layer.borderColor = UIColor.white.cgColor
        badge.layer.shadowColor = UIColor(iRelocTheme.deepCobalt).cgColor
        badge.layer.shadowOpacity = 0.34
        badge.layer.shadowRadius = 7
        badge.layer.shadowOffset = CGSize(width: 0, height: 4)
        rotatableContainer.addSubview(badge)

        coreGradient.frame = badge.bounds
        coreGradient.cornerRadius = 16
        coreGradient.startPoint = CGPoint(x: 0.5, y: 0.0)
        coreGradient.endPoint = CGPoint(x: 0.5, y: 1.0)
        badge.layer.addSublayer(coreGradient)

        sheenLayer.frame = CGRect(x: 4, y: 2, width: 24, height: 12)
        sheenLayer.cornerRadius = 6
        sheenLayer.colors = [
            UIColor.white.withAlphaComponent(0.45).cgColor,
            UIColor.white.withAlphaComponent(0.0).cgColor
        ]
        sheenLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        sheenLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        badge.layer.addSublayer(sheenLayer)

        arrowIcon.image = UIImage(systemName: "location.north.fill", withConfiguration: Self.arrowSymbolConfig)
        arrowIcon.tintColor = .white
        arrowIcon.contentMode = .center
        arrowIcon.frame = badge.bounds
        badge.addSubview(arrowIcon)
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(headingDegrees: Double, mapHeading: CLLocationDirection, isRunning: Bool, animated: Bool) {
        if lastIsRunning != isRunning {
            lastIsRunning = isRunning
            if isRunning {
                coreGradient.colors = [
                    UIColor(iRelocTheme.routeGreen).cgColor,
                    UIColor(red: 0.05, green: 0.56, blue: 0.40, alpha: 1.0).cgColor
                ]
                pointerTipLayer.fillColor = UIColor(iRelocTheme.routeGreen).cgColor
            } else {
                coreGradient.colors = [
                    UIColor(iRelocTheme.skyBlue).cgColor,
                    UIColor(iRelocTheme.cobaltBlue).cgColor,
                    UIColor(iRelocTheme.deepCobalt).cgColor
                ]
                pointerTipLayer.fillColor = UIColor(iRelocTheme.cobaltBlue).cgColor
            }
        }

        guard headingDegrees.isFinite else { return }
        let relativeDeg = headingDegrees - (mapHeading.isFinite ? mapHeading : 0.0)
        let norm = (relativeDeg.truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
        if let prev = lastAppliedHeading {
            let delta = abs(norm - prev)
            if min(delta, 360.0 - delta) < 0.1 {
                return
            }
        }
        lastAppliedHeading = norm
        let radians = CGFloat(norm * .pi / 180.0)
        let shouldAnimate = animated && hasAppliedInitialHeading
        hasAppliedInitialHeading = true
        if shouldAnimate {
            UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction]) {
                self.rotatableContainer.transform = CGAffineTransform(rotationAngle: radians)
            }
        } else {
            rotatableContainer.transform = CGAffineTransform(rotationAngle: radians)
        }
    }
}

private final class RealLocationPulseAnnotationView: MKAnnotationView {
    private let pulseView = RealLocationPulseView()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 64, height: 64)
        centerOffset = .zero
        canShowCallout = false
        isUserInteractionEnabled = false
        displayPriority = .required
        collisionMode = .none
        pulseView.frame = bounds
        pulseView.setAnimating(true)
        addSubview(pulseView)
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        pulseView.setAnimating(true)
    }
}

private final class PendingPinAnnotationView: MKAnnotationView {
    private let pinView = PendingTargetPinView()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 48, height: 56)
        centerOffset = CGPoint(x: 0, y: -PendingTargetPinView.tipVerticalOffset)
        canShowCallout = false
        displayPriority = .required
        collisionMode = .none
        pinView.frame = bounds
        pinView.setAnimating(true)
        addSubview(pinView)
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func playDropAnimation() {
        pinView.setAnimating(true)
        pinView.playDropAnimation()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        pinView.setAnimating(true)
    }
}

struct InteractiveMKMapView: UIViewRepresentable {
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
    let mapStyle: MapDisplayStyle
    @Binding var cameraTarget: CLLocationCoordinate2D?
    let onTapCoordinate: (CLLocationCoordinate2D) -> Void
    var onRegionChange: ((MKCoordinateRegion) -> Void)? = nil
    var onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)? = nil
    var onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTapCoordinate: onTapCoordinate,
            onRegionChange: onRegionChange,
            onFinishFreehandStroke: onFinishFreehandStroke,
            onMoveRouteWaypoint: onMoveRouteWaypoint
        )
    }

    func makeUIView(context: Context) -> MKFreehandHostView {
        context.coordinator.strings = context.environment.appStrings
        let host = MKFreehandHostView(frame: .zero)
        let mapView = host.mapView
        mapView.delegate = context.coordinator
        mapView.showsCompass = true
        mapView.showsScale = true

        let doubleTap = UITapGestureRecognizer(target: nil, action: nil)
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = context.coordinator
        context.coordinator.doubleTapRecognizer = doubleTap
        mapView.addGestureRecognizer(doubleTap)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        tap.require(toFail: doubleTap)
        context.coordinator.singleTapRecognizer = tap
        mapView.addGestureRecognizer(tap)

        context.coordinator.bindFreehandOverlay(host.freehandOverlay, mapView: mapView)
        context.coordinator.updateFreehandDrawing(
            isFreehandDrawing,
            head: freehandHeadCoordinate,
            tail: freehandTailCoordinate,
            on: host
        )

        applyMapStyle(to: mapView)
        context.coordinator.activeHeadingDegrees = activeHeadingDegrees

        if showActivePin {
            let activeAnn = TaggedAnnotation(kind: .active, isDirectional: activeHeadingDegrees != nil)
            activeAnn.coordinate = activeCoordinate
            activeAnn.title = context.coordinator.activePinTitle
            mapView.addAnnotation(activeAnn)
            context.coordinator.activeAnnotation = activeAnn
        }

        context.coordinator.syncRoute(
            on: mapView,
            polyline: routePolyline,
            waypoints: routeWaypoints,
            revision: routeRevision,
            isRunning: isSessionRunning
        )

        let region = MKCoordinateRegion(
            center: activeCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
        )
        mapView.setRegion(region, animated: false)
        if let onRegionChange {
            DispatchQueue.main.async {
                onRegionChange(region)
            }
        }
        return host
    }

    func updateUIView(_ uiView: MKFreehandHostView, context: Context) {
        let mapView = uiView.mapView
        let strings = context.environment.appStrings
        if context.coordinator.strings.resolvedCode != strings.resolvedCode {
            context.coordinator.strings = strings
            context.coordinator.lastRouteRevision = nil
        }
        context.coordinator.onTapCoordinate = onTapCoordinate
        context.coordinator.onRegionChange = onRegionChange
        context.coordinator.onFinishFreehandStroke = onFinishFreehandStroke
        context.coordinator.onMoveRouteWaypoint = onMoveRouteWaypoint
        context.coordinator.isSessionRunning = isSessionRunning
        context.coordinator.activeHeadingDegrees = activeHeadingDegrees
        let dragChanged = context.coordinator.canDragRouteWaypoints != canDragRouteWaypoints
        context.coordinator.canDragRouteWaypoints = canDragRouteWaypoints
        if dragChanged {
            for ann in context.coordinator.routeWaypointAnnotations {
                mapView.view(for: ann)?.isDraggable = canDragRouteWaypoints
            }
        }
        context.coordinator.updateFreehandDrawing(
            isFreehandDrawing,
            head: freehandHeadCoordinate,
            tail: freehandTailCoordinate,
            on: uiView
        )

        applyMapStyle(to: mapView)

        if showActivePin {
            let wantDirectional = (activeHeadingDegrees != nil)
            if let existing = context.coordinator.activeAnnotation, existing.isDirectional != wantDirectional {
                mapView.removeAnnotation(existing)
                context.coordinator.activeAnnotation = nil
            }
            if let activeAnn = context.coordinator.activeAnnotation {
                let activeTitle = context.coordinator.activePinTitle
                if activeAnn.title != activeTitle {
                    activeAnn.title = activeTitle
                }
                if abs(activeAnn.coordinate.latitude - activeCoordinate.latitude) > 1e-9 ||
                   abs(activeAnn.coordinate.longitude - activeCoordinate.longitude) > 1e-9 {
                    activeAnn.coordinate = activeCoordinate
                }
                if let heading = activeHeadingDegrees,
                   let puckView = mapView.view(for: activeAnn) as? HeadingPuckAnnotationView {
                    puckView.configure(
                        headingDegrees: heading,
                        mapHeading: mapView.camera.heading,
                        isRunning: isSessionRunning,
                        animated: true
                    )
                } else if let markerView = mapView.view(for: activeAnn) as? MKMarkerAnnotationView {
                    markerView.markerTintColor = isSessionRunning ? UIColor(iRelocTheme.emerald) : UIColor(iRelocTheme.accent)
                }
            } else {
                let activeAnn = TaggedAnnotation(kind: .active, isDirectional: wantDirectional)
                activeAnn.coordinate = activeCoordinate
                activeAnn.title = context.coordinator.activePinTitle
                mapView.addAnnotation(activeAnn)
                context.coordinator.activeAnnotation = activeAnn
            }
        } else if let activeAnn = context.coordinator.activeAnnotation {
            mapView.removeAnnotation(activeAnn)
            context.coordinator.activeAnnotation = nil
        }

        if let pending = pendingCoordinate {
            let pendingTitle = context.coordinator.pendingPinTitle
            if let existing = context.coordinator.pendingAnnotation {
                if existing.title != pendingTitle {
                    existing.title = pendingTitle
                }
                if abs(existing.coordinate.latitude - pending.latitude) > 1e-9 ||
                   abs(existing.coordinate.longitude - pending.longitude) > 1e-9 {
                    existing.coordinate = pending
                    if let pendingView = mapView.view(for: existing) as? PendingPinAnnotationView {
                        pendingView.playDropAnimation()
                    }
                }
            } else {
                let ann = TaggedAnnotation(kind: .pending)
                ann.coordinate = pending
                ann.title = pendingTitle
                mapView.addAnnotation(ann)
                context.coordinator.pendingAnnotation = ann
            }
        } else if let existing = context.coordinator.pendingAnnotation {
            mapView.removeAnnotation(existing)
            context.coordinator.pendingAnnotation = nil
        }

        if let real = realLocationCoordinate {
            if let existing = context.coordinator.realLocationAnnotation {
                if abs(existing.coordinate.latitude - real.latitude) > 1e-9 ||
                   abs(existing.coordinate.longitude - real.longitude) > 1e-9 {
                    existing.coordinate = real
                }
            } else {
                let ann = RealLocationAnnotation()
                ann.coordinate = real
                mapView.addAnnotation(ann)
                context.coordinator.realLocationAnnotation = ann
            }
        } else if let existing = context.coordinator.realLocationAnnotation {
            mapView.removeAnnotation(existing)
            context.coordinator.realLocationAnnotation = nil
        }

        context.coordinator.syncRoute(
            on: mapView,
            polyline: routePolyline,
            waypoints: routeWaypoints,
            revision: routeRevision,
            isRunning: isSessionRunning
        )

        if let target = cameraTarget {
            let region = MKCoordinateRegion(
                center: target,
                span: mapView.region.span.latitudeDelta > 0.25
                    ? MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
                    : mapView.region.span
            )
            mapView.setRegion(region, animated: true)
            DispatchQueue.main.async {
                cameraTarget = nil
            }
        }
    }

    private func applyMapStyle(to mapView: MKMapView) {
        let targetType: MKMapType
        switch mapStyle {
        case .standard: targetType = .standard
        case .satellite: targetType = .satellite
        case .hybrid: targetType = .hybrid
        }
        if mapView.mapType != targetType {
            mapView.mapType = targetType
        }
    }

    final class RealLocationAnnotation: MKPointAnnotation {}

    final class TaggedAnnotation: MKPointAnnotation {
        enum Kind { case active, pending }
        let kind: Kind
        let isDirectional: Bool
        init(kind: Kind, isDirectional: Bool = false) {
            self.kind = kind
            self.isDirectional = isDirectional
            super.init()
        }
    }

    final class RoutePinAnnotation: MKPointAnnotation {
        enum Role {
            case start
            case via(Int)
            case end
        }
        let role: Role
        let index: Int
        init(role: Role, index: Int) {
            self.role = role
            self.index = index
            super.init()
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var onTapCoordinate: (CLLocationCoordinate2D) -> Void
        var onRegionChange: ((MKCoordinateRegion) -> Void)?
        var onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)?
        var onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)?
        weak var doubleTapRecognizer: UITapGestureRecognizer?
        weak var singleTapRecognizer: UITapGestureRecognizer?
        weak var freehandOverlayView: FreehandDrawingOverlayView?
        var isSessionRunning = false
        var activeHeadingDegrees: Double?
        var canDragRouteWaypoints = false
        var activeAnnotation: TaggedAnnotation?
        var pendingAnnotation: TaggedAnnotation?
        var realLocationAnnotation: RealLocationAnnotation?
        var routeOverlay: MKPolyline?
        var routeWaypointAnnotations: [RoutePinAnnotation] = []
        var lastRouteRevision: UInt64?
        var lastRoutePointCount: Int = 0
        var lastWaypointCount: Int = 0
        var lastRunningColorState = false
        var strings = L10n.resources()
        var activePinTitle: String {
            strings.tr(activeHeadingDegrees == nil ? "map.pin.active" : "map.pin.simulated")
        }
        var pendingPinTitle: String { strings.tr("map.pin.pending") }
        private var lastFreehandEnabled: Bool?
        private var lastFreehandHead: CLLocationCoordinate2D?
        private var lastFreehandTail: CLLocationCoordinate2D?

        private var twoFingerStartRect: MKMapRect?
        private var twoFingerAnchorPoint: MKMapPoint?
        private var twoFingerPanActive = false
        private var twoFingerPinchActive = false
        private var twoFingerScale: Double = 1.0
        private var twoFingerMidPoint: CGPoint = .zero
        private weak var activeTwoFingerPinchGesture: UIPinchGestureRecognizer?

        init(
            onTapCoordinate: @escaping (CLLocationCoordinate2D) -> Void,
            onRegionChange: ((MKCoordinateRegion) -> Void)?,
            onFinishFreehandStroke: (([CLLocationCoordinate2D]) -> Void)?,
            onMoveRouteWaypoint: ((Int, CLLocationCoordinate2D) -> Void)?
        ) {
            self.onTapCoordinate = onTapCoordinate
            self.onRegionChange = onRegionChange
            self.onFinishFreehandStroke = onFinishFreehandStroke
            self.onMoveRouteWaypoint = onMoveRouteWaypoint
        }

        private func resetTwoFingerAnchor(on mapView: MKMapView, midPoint: CGPoint) {
            twoFingerStartRect = mapView.visibleMapRect
            twoFingerAnchorPoint = MKMapPoint(mapView.convert(midPoint, toCoordinateFrom: mapView))
            twoFingerMidPoint = midPoint
            twoFingerScale = 1.0
            activeTwoFingerPinchGesture?.scale = 1.0
        }

        private func applyTwoFingerCameraTransform(on mapView: MKMapView) {
            guard let startRect = twoFingerStartRect,
                  let anchor = twoFingerAnchorPoint,
                  mapView.bounds.width > 1,
                  mapView.bounds.height > 1 else { return }

            let worldW = MKMapSize.world.width
            let worldH = MKMapSize.world.height
            let aspect = startRect.size.height / max(1.0, startRect.size.width)
            let targetW = min(worldW * 0.9, max(400.0, startRect.size.width / max(0.05, twoFingerScale)))
            let targetH = min(worldH * 0.9, max(400.0, targetW * aspect))

            let normX = Double(twoFingerMidPoint.x / mapView.bounds.width)
            let normY = Double(twoFingerMidPoint.y / mapView.bounds.height)
            var originX = anchor.x - normX * targetW
            if originX < 0 { originX += worldW }
            if originX >= worldW { originX = originX.truncatingRemainder(dividingBy: worldW) }
            let rawOriginY = anchor.y - normY * targetH
            let originY = min(max(0.0, rawOriginY), max(0.0, worldH - targetH))

            mapView.setVisibleMapRect(
                MKMapRect(x: originX, y: originY, width: targetW, height: targetH),
                animated: false
            )
        }

        func bindFreehandOverlay(_ overlay: FreehandDrawingOverlayView, mapView: MKMapView) {
            freehandOverlayView = overlay
            overlay.convertPointToCoordinate = { [weak mapView] pt in
                guard let mapView else { return kCLLocationCoordinate2DInvalid }
                return mapView.convert(pt, toCoordinateFrom: mapView)
            }
            overlay.convertCoordinateToPoint = { [weak mapView, weak overlay] coord in
                guard let mapView, let overlay else { return CGPoint(x: CGFloat.nan, y: CGFloat.nan) }
                return mapView.convert(coord, toPointTo: overlay)
            }
            overlay.onFinishStroke = { [weak self] coords in
                self?.onFinishFreehandStroke?(coords)
            }
            overlay.onTwoFingerPan = { [weak self, weak mapView] gesture in
                guard let self, let mapView, mapView.bounds.width > 1, mapView.bounds.height > 1 else { return }
                let mid = gesture.location(in: mapView)
                switch gesture.state {
                case .began:
                    let wasIdle = !self.twoFingerPanActive && !self.twoFingerPinchActive
                    self.twoFingerPanActive = true
                    if wasIdle {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                case .changed:
                    guard gesture.numberOfTouches >= 2 else { return }
                    if self.twoFingerStartRect == nil {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                    self.twoFingerMidPoint = mid
                    self.applyTwoFingerCameraTransform(on: mapView)
                case .ended, .cancelled, .failed:
                    self.twoFingerPanActive = false
                    if !self.twoFingerPinchActive {
                        self.twoFingerStartRect = nil
                        self.twoFingerAnchorPoint = nil
                        self.twoFingerScale = 1.0
                    } else {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                default:
                    break
                }
            }
            overlay.onTwoFingerPinch = { [weak self, weak mapView] gesture in
                guard let self, let mapView, mapView.bounds.width > 1, mapView.bounds.height > 1 else { return }
                self.activeTwoFingerPinchGesture = gesture
                let mid = gesture.location(in: mapView)
                switch gesture.state {
                case .began:
                    let wasIdle = !self.twoFingerPanActive && !self.twoFingerPinchActive
                    self.twoFingerPinchActive = true
                    if wasIdle {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                    self.twoFingerScale = max(0.05, Double(gesture.scale))
                case .changed:
                    guard gesture.numberOfTouches >= 2, gesture.scale > 0.05 else { return }
                    if self.twoFingerStartRect == nil {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                    self.twoFingerScale = Double(gesture.scale)
                    self.twoFingerMidPoint = mid
                    self.applyTwoFingerCameraTransform(on: mapView)
                case .ended, .cancelled, .failed:
                    self.twoFingerPinchActive = false
                    if !self.twoFingerPanActive {
                        self.twoFingerStartRect = nil
                        self.twoFingerAnchorPoint = nil
                        self.twoFingerScale = 1.0
                    } else {
                        self.resetTwoFingerAnchor(on: mapView, midPoint: mid)
                    }
                default:
                    break
                }
            }
        }

        private static func coordsEqual(_ a: CLLocationCoordinate2D?, _ b: CLLocationCoordinate2D?) -> Bool {
            switch (a, b) {
            case (nil, nil): return true
            case (let ca?, let cb?):
                return abs(ca.latitude - cb.latitude) <= 1e-9 && abs(ca.longitude - cb.longitude) <= 1e-9
            default: return false
            }
        }

        func updateFreehandDrawing(
            _ enabled: Bool,
            head: CLLocationCoordinate2D?,
            tail: CLLocationCoordinate2D?,
            on host: MKFreehandHostView
        ) {
            let enabledChanged = (lastFreehandEnabled != enabled)
            let endpointsChanged = enabled && (!Self.coordsEqual(lastFreehandHead, head) || !Self.coordsEqual(lastFreehandTail, tail))
            guard enabledChanged || endpointsChanged else { return }
            lastFreehandEnabled = enabled
            if enabled {
                lastFreehandHead = head
                lastFreehandTail = tail
            } else {
                lastFreehandHead = nil
                lastFreehandTail = nil
            }

            let mapView = host.mapView
            host.freehandOverlay.isDrawingEnabled = enabled
            if enabled {
                host.freehandOverlay.setContinuationEndpoints(head: head, tail: tail)
            }
            if mapView.isScrollEnabled == enabled {
                mapView.isScrollEnabled = !enabled
            }
            if mapView.isZoomEnabled == enabled {
                mapView.isZoomEnabled = !enabled
            }
            if mapView.isRotateEnabled == enabled {
                mapView.isRotateEnabled = !enabled
            }
            if mapView.isPitchEnabled == enabled {
                mapView.isPitchEnabled = !enabled
            }
            singleTapRecognizer?.isEnabled = !enabled
            doubleTapRecognizer?.isEnabled = !enabled
        }

        func syncRoute(
            on mapView: MKMapView,
            polyline: [CLLocationCoordinate2D],
            waypoints: [CLLocationCoordinate2D],
            revision: UInt64,
            isRunning: Bool
        ) {
            let needsSync = lastRouteRevision != revision
                || lastRoutePointCount != polyline.count
                || lastWaypointCount != waypoints.count
            if needsSync || lastRunningColorState != isRunning {
                lastRunningColorState = isRunning
                if let existing = routeOverlay {
                    mapView.removeOverlay(existing)
                    routeOverlay = nil
                }
                if polyline.count >= 2 {
                    let overlay = MKPolyline(coordinates: polyline, count: polyline.count)
                    mapView.addOverlay(overlay, level: .aboveRoads)
                    routeOverlay = overlay
                }
            }

            if needsSync {
                lastRouteRevision = revision
                lastRoutePointCount = polyline.count
                lastWaypointCount = waypoints.count
                if !routeWaypointAnnotations.isEmpty {
                    mapView.removeAnnotations(routeWaypointAnnotations)
                    routeWaypointAnnotations.removeAll()
                }
                for (idx, coord) in waypoints.enumerated() {
                    let role: RoutePinAnnotation.Role
                    let title: String
                    if idx == 0 {
                        role = .start
                        title = strings.tr("route.pin.start")
                    } else if idx == waypoints.count - 1 {
                        role = .end
                        title = strings.tr("route.pin.end")
                    } else {
                        role = .via(idx)
                        title = strings.format("route.pin.via", idx)
                    }
                    let ann = RoutePinAnnotation(role: role, index: idx)
                    ann.coordinate = coord
                    ann.title = title
                    routeWaypointAnnotations.append(ann)
                }
                if !routeWaypointAnnotations.isEmpty {
                    mapView.addAnnotations(routeWaypointAnnotations)
                }
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === singleTapRecognizer {
                var currentView = touch.view
                while let v = currentView {
                    if v is MKAnnotationView {
                        return false
                    }
                    currentView = v.superview
                }
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Allow MKMapView's native double-tap zoom to fire alongside our guard recognizer
            // so single-tap pin placement is suppressed on double-tap zoom.
            gestureRecognizer === doubleTapRecognizer || otherGestureRecognizer === doubleTapRecognizer
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: mapView)
            let coord = mapView.convert(point, toCoordinateFrom: mapView)
            onTapCoordinate(coord)
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            if let overlay = freehandOverlayView, overlay.isDrawingEnabled {
                overlay.refreshAnchorOverlay()
            }
            guard let heading = activeHeadingDegrees,
                  let activeAnn = activeAnnotation,
                  let puckView = mapView.view(for: activeAnn) as? HeadingPuckAnnotationView else {
                return
            }
            puckView.configure(
                headingDegrees: heading,
                mapHeading: mapView.camera.heading,
                isRunning: isSessionRunning,
                animated: false
            )
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let region = mapView.region
            DispatchQueue.main.async { [weak self] in
                self?.onRegionChange?(region)
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let polyline = overlay as? MKPolyline {
                let renderer = MKPolylineRenderer(polyline: polyline)
                renderer.strokeColor = isSessionRunning ? UIColor(iRelocTheme.routeGreen) : UIColor(iRelocTheme.cobaltBlue)
                renderer.lineWidth = 5.5
                renderer.lineCap = .round
                renderer.lineJoin = .round
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let routePin = annotation as? RoutePinAnnotation {
                let id = "ireloc.route.pin"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                view.displayPriority = .required
                view.isDraggable = canDragRouteWaypoints
                switch routePin.role {
                case .start:
                    view.markerTintColor = UIColor(iRelocTheme.routeGreen)
                    view.glyphText = nil
                    view.glyphImage = UIImage(systemName: "flag.fill")
                case .end:
                    view.markerTintColor = UIColor(iRelocTheme.cobaltBlue)
                    view.glyphText = nil
                    view.glyphImage = UIImage(systemName: "flag.checkered")
                case .via(let number):
                    view.markerTintColor = UIColor(iRelocTheme.routeCyan)
                    view.glyphImage = nil
                    view.glyphText = "\(number)"
                }
                return view
            }
            if annotation is RealLocationAnnotation {
                let id = "ireloc.real.location"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? RealLocationPulseAnnotationView)
                    ?? RealLocationPulseAnnotationView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                return view
            }
            guard let tagged = annotation as? TaggedAnnotation else { return nil }
            if tagged.kind == .active && tagged.isDirectional {
                let id = "ireloc.active.heading"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? HeadingPuckAnnotationView)
                    ?? HeadingPuckAnnotationView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                view.configure(
                    headingDegrees: activeHeadingDegrees ?? 0.0,
                    mapHeading: mapView.camera.heading,
                    isRunning: isSessionRunning,
                    animated: false
                )
                return view
            }
            if tagged.kind == .pending {
                let id = "ireloc.pending.pin"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? PendingPinAnnotationView)
                    ?? PendingPinAnnotationView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                view.playDropAnimation()
                return view
            }
            let id = "ireloc.active"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.displayPriority = .required
            view.markerTintColor = isSessionRunning ? UIColor(iRelocTheme.emerald) : UIColor(iRelocTheme.accent)
            view.glyphImage = UIImage(systemName: "location.fill")
            return view
        }

        func mapView(
            _ mapView: MKMapView,
            annotationView view: MKAnnotationView,
            didChange newState: MKAnnotationView.DragState,
            fromOldState oldState: MKAnnotationView.DragState
        ) {
            guard let routePin = view.annotation as? RoutePinAnnotation else { return }
            if newState == .ending {
                view.setDragState(.none, animated: true)
                onMoveRouteWaypoint?(routePin.index, routePin.coordinate)
            } else if newState == .canceling {
                view.setDragState(.none, animated: true)
            }
        }
    }
}
