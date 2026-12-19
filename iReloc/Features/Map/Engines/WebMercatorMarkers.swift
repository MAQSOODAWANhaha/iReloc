import CoreLocation
import SwiftUI
import UIKit

// MARK: - Projection Helpers

enum WebMercatorProjection {
    static let maxLatitude: Double = 85.05112878

    static func toNormalized(_ coord: CLLocationCoordinate2D) -> CGPoint {
        let lon = coord.longitude.isFinite ? coord.longitude : 0.0
        let lat = min(maxLatitude, max(-maxLatitude, coord.latitude.isFinite ? coord.latitude : 0.0))
        let x = (lon + 180.0) / 360.0
        let rad = lat * .pi / 180.0
        let y = (1.0 - log(tan(rad) + 1.0 / cos(rad)) / .pi) / 2.0
        return CGPoint(x: x - floor(x), y: min(1.0, max(0.0, y)))
    }

    static func toCoordinate(_ normalized: CGPoint) -> CLLocationCoordinate2D {
        let wx = normalized.x - floor(normalized.x)
        let lon = wx * 360.0 - 180.0
        let clampedY = min(1.0, max(0.0, normalized.y))
        let n = .pi - 2.0 * .pi * clampedY
        let lat = atan(sinh(n)) * 180.0 / .pi
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

// MARK: - Real Location Pulsing Halo View

final class RealLocationPulseView: UIView {
    private let outerRing1 = CAShapeLayer()
    private let outerRing2 = CAShapeLayer()
    private let softGlow = CALayer()
    private let centerDot = UIView()
    private var isPulsing = false

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        setupLayers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayers() {
        isUserInteractionEnabled = false
        let accent = UIColor(iRelocTheme.cobaltBlue)
        let sky = UIColor(iRelocTheme.skyBlue)
        let ringRect = CGRect(x: 18, y: 18, width: 28, height: 28)
        let ringPath = UIBezierPath(ovalIn: CGRect(origin: .zero, size: ringRect.size)).cgPath

        for ring in [outerRing1, outerRing2] {
            ring.frame = ringRect
            ring.path = ringPath
            ring.fillColor = sky.withAlphaComponent(0.24).cgColor
            ring.strokeColor = accent.withAlphaComponent(0.75).cgColor
            ring.lineWidth = 2.0
            ring.opacity = 0.0
            layer.addSublayer(ring)
        }

        softGlow.frame = CGRect(x: 19, y: 19, width: 26, height: 26)
        softGlow.cornerRadius = 13
        softGlow.backgroundColor = sky.withAlphaComponent(0.24).cgColor
        layer.addSublayer(softGlow)

        centerDot.frame = CGRect(x: 24, y: 24, width: 16, height: 16)
        centerDot.backgroundColor = accent
        centerDot.layer.cornerRadius = 8
        centerDot.layer.borderWidth = 2.6
        centerDot.layer.borderColor = UIColor.white.cgColor
        centerDot.layer.shadowColor = accent.cgColor
        centerDot.layer.shadowOpacity = 0.38
        centerDot.layer.shadowRadius = 4
        centerDot.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(centerDot)
    }

    func setAnimating(_ active: Bool) {
        guard active != isPulsing else { return }
        isPulsing = active
        if active {
            startPulseAnimations()
        } else {
            outerRing1.removeAllAnimations()
            outerRing2.removeAllAnimations()
            outerRing1.opacity = 0
            outerRing2.opacity = 0
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && isPulsing {
            startPulseAnimations()
        }
    }

    private func startPulseAnimations() {
        outerRing1.removeAllAnimations()
        outerRing2.removeAllAnimations()
        if UIAccessibility.isReduceMotionEnabled {
            outerRing1.transform = CATransform3DMakeScale(1.45, 1.45, 1)
            outerRing1.opacity = 0.55
            outerRing2.opacity = 0.0
            return
        }
        addPulseAnimation(to: outerRing1, delay: 0.0)
        addPulseAnimation(to: outerRing2, delay: 0.85)
    }

    private func addPulseAnimation(to ring: CAShapeLayer, delay: CFTimeInterval) {
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.65
        scale.toValue = 2.35

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.82
        opacity.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = 1.70
        group.beginTime = CACurrentMediaTime() + delay
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        ring.add(group, forKey: "ireloc.realLocation.pulse")
    }
}

// MARK: - Pending Update Target Pin View

final class PendingTargetPinView: UIView {
    static let tipVerticalOffset: CGFloat = 22.0

    private let pinBody = UIView()
    private let pointerLayer = CAShapeLayer()
    private let headView = UIView()
    private let headGradient = CAGradientLayer()
    private let sheenLayer = CAGradientLayer()
    private let iconView = UIImageView()
    private let anchorDot = UIView()
    private let anchorPulse = CAShapeLayer()
    private var isPulsing = false

    private static let symbolConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: 48, height: 56))
        setupLayers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayers() {
        isUserInteractionEnabled = false

        let warmBright = UIColor(red: 1.00, green: 0.72, blue: 0.18, alpha: 1.0)
        let warmMid = UIColor(iRelocTheme.amberSolid)
        let warmDeep = UIColor(red: 0.88, green: 0.44, blue: 0.00, alpha: 1.0)

        let pulseRect = CGRect(x: 17, y: 43, width: 14, height: 14)
        anchorPulse.frame = pulseRect
        anchorPulse.path = UIBezierPath(ovalIn: CGRect(origin: .zero, size: pulseRect.size)).cgPath
        anchorPulse.fillColor = warmMid.withAlphaComponent(0.22).cgColor
        anchorPulse.strokeColor = warmMid.withAlphaComponent(0.75).cgColor
        anchorPulse.lineWidth = 1.6
        anchorPulse.opacity = 0.0
        layer.addSublayer(anchorPulse)

        anchorDot.frame = CGRect(x: 20.5, y: 46.5, width: 7, height: 7)
        anchorDot.backgroundColor = warmMid
        anchorDot.layer.cornerRadius = 3.5
        anchorDot.layer.borderWidth = 1.4
        anchorDot.layer.borderColor = UIColor.white.cgColor
        anchorDot.layer.shadowColor = warmDeep.cgColor
        anchorDot.layer.shadowOpacity = 0.35
        anchorDot.layer.shadowRadius = 2
        anchorDot.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(anchorDot)

        pinBody.frame = bounds
        pinBody.isUserInteractionEnabled = false
        addSubview(pinBody)

        let beakPath = UIBezierPath()
        beakPath.move(to: CGPoint(x: 24, y: 46.5))
        beakPath.addLine(to: CGPoint(x: 17.5, y: 34.5))
        beakPath.addLine(to: CGPoint(x: 30.5, y: 34.5))
        beakPath.close()
        pointerLayer.path = beakPath.cgPath
        pointerLayer.fillColor = warmDeep.cgColor
        pointerLayer.strokeColor = UIColor.white.cgColor
        pointerLayer.lineWidth = 1.8
        pointerLayer.lineJoin = .round
        pinBody.layer.addSublayer(pointerLayer)

        headView.frame = CGRect(x: 7, y: 4, width: 34, height: 34)
        headView.layer.cornerRadius = 17
        headView.layer.borderWidth = 2.4
        headView.layer.borderColor = UIColor.white.cgColor
        headView.layer.shadowColor = warmDeep.cgColor
        headView.layer.shadowOpacity = 0.34
        headView.layer.shadowRadius = 7
        headView.layer.shadowOffset = CGSize(width: 0, height: 4)
        pinBody.addSubview(headView)

        headGradient.frame = headView.bounds
        headGradient.cornerRadius = 17
        headGradient.colors = [warmBright.cgColor, warmMid.cgColor, warmDeep.cgColor]
        headGradient.startPoint = CGPoint(x: 0.5, y: 0.0)
        headGradient.endPoint = CGPoint(x: 0.5, y: 1.0)
        headView.layer.addSublayer(headGradient)

        sheenLayer.frame = CGRect(x: 5, y: 2, width: 24, height: 13)
        sheenLayer.cornerRadius = 6.5
        sheenLayer.colors = [
            UIColor.white.withAlphaComponent(0.46).cgColor,
            UIColor.white.withAlphaComponent(0.0).cgColor,
        ]
        sheenLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        sheenLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        headView.layer.addSublayer(sheenLayer)

        iconView.image = UIImage(systemName: "scope", withConfiguration: Self.symbolConfig)
        iconView.tintColor = .white
        iconView.contentMode = .center
        iconView.frame = headView.bounds
        headView.addSubview(iconView)
    }

    func setAnimating(_ active: Bool) {
        guard active != isPulsing else { return }
        isPulsing = active
        if active {
            startPulseAnimation()
        } else {
            anchorPulse.removeAllAnimations()
            anchorPulse.opacity = 0
        }
    }

    func playDropAnimation() {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        pinBody.layer.removeAllAnimations()
        pinBody.transform = CGAffineTransform(translationX: 0, y: -8).scaledBy(x: 0.78, y: 0.78)
        UIView.animate(
            withDuration: 0.34,
            delay: 0,
            usingSpringWithDamping: 0.66,
            initialSpringVelocity: 0.4,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.pinBody.transform = .identity
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && isPulsing {
            startPulseAnimation()
        }
    }

    private func startPulseAnimation() {
        anchorPulse.removeAllAnimations()
        if UIAccessibility.isReduceMotionEnabled {
            anchorPulse.transform = CATransform3DMakeScale(1.4, 1.4, 1)
            anchorPulse.opacity = 0.50
            return
        }
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.75
        scale.toValue = 2.15

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.75
        opacity.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = 1.55
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        anchorPulse.add(group, forKey: "ireloc.pending.pulse")
    }
}

// MARK: - Pin & Route Markers

final class PassthroughPinContainerView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

final class MapPinView: UIView {
    private let rotatableContainer = UIView()
    private let pointerTipLayer = CAShapeLayer()
    private let badge = UIView()
    private let icon = UIImageView()
    private let stem = UIView()
    private(set) var isDirectional: Bool = false
    private var currentHeadingDegrees: Double?
    private var lastIsRunning: Bool?

    private static let pinSymbolConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)
    private static let headingSymbolConfig = UIImage.SymbolConfiguration(pointSize: 13.5, weight: .bold)

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: 38, height: 46))
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .image

        stem.frame = CGRect(x: 17, y: 32, width: 4, height: 14)
        stem.layer.cornerRadius = 2
        stem.layer.borderWidth = 1
        stem.layer.borderColor = UIColor.white.cgColor
        addSubview(stem)

        rotatableContainer.frame = bounds
        addSubview(rotatableContainer)

        pointerTipLayer.strokeColor = UIColor.white.cgColor
        pointerTipLayer.lineWidth = 1.6
        pointerTipLayer.lineJoin = .round
        pointerTipLayer.isHidden = true
        rotatableContainer.layer.addSublayer(pointerTipLayer)

        badge.frame = CGRect(x: 2, y: 0, width: 34, height: 34)
        badge.layer.cornerRadius = 17
        badge.layer.borderWidth = 2.5
        badge.layer.borderColor = UIColor.white.cgColor
        badge.layer.shadowColor = UIColor.black.cgColor
        badge.layer.shadowOpacity = 0.28
        badge.layer.shadowRadius = 5
        badge.layer.shadowOffset = CGSize(width: 0, height: 3)
        rotatableContainer.addSubview(badge)

        icon.image = UIImage(systemName: "location.fill", withConfiguration: Self.pinSymbolConfig)
        icon.tintColor = .white
        icon.contentMode = .center
        icon.frame = badge.bounds
        badge.addSubview(icon)

        setRunning(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setRunning(_ isRunning: Bool) {
        guard lastIsRunning != isRunning else { return }
        lastIsRunning = isRunning
        let color = isRunning ? UIColor(iRelocTheme.emerald) : UIColor(iRelocTheme.accent)
        badge.backgroundColor = color
        stem.backgroundColor = color
        pointerTipLayer.fillColor = color.cgColor
    }

    private var labelLanguage: String?

    func setHeading(_ degrees: Double?, strings: L10n.Resources) {
        let wantDirectional = (degrees != nil)
        if labelLanguage != strings.resolvedCode || wantDirectional != isDirectional {
            labelLanguage = strings.resolvedCode
            accessibilityLabel = strings.tr(wantDirectional ? "map.pin.simulated" : "map.pin.active")
        }
        if wantDirectional != isDirectional {
            isDirectional = wantDirectional
            if wantDirectional {
                bounds = CGRect(x: 0, y: 0, width: 44, height: 44)
                stem.isHidden = true
                rotatableContainer.transform = .identity
                rotatableContainer.frame = bounds

                let tipPath = UIBezierPath()
                tipPath.move(to: CGPoint(x: 22, y: 0.5))
                tipPath.addLine(to: CGPoint(x: 16.5, y: 10.5))
                tipPath.addLine(to: CGPoint(x: 27.5, y: 10.5))
                tipPath.close()
                pointerTipLayer.path = tipPath.cgPath
                pointerTipLayer.isHidden = false

                badge.frame = CGRect(x: 7, y: 7, width: 30, height: 30)
                badge.layer.cornerRadius = 15
                icon.frame = badge.bounds
                icon.image = UIImage(systemName: "location.north.fill", withConfiguration: Self.headingSymbolConfig)
            } else {
                bounds = CGRect(x: 0, y: 0, width: 38, height: 46)
                stem.isHidden = false
                stem.frame = CGRect(x: 17, y: 32, width: 4, height: 14)
                rotatableContainer.transform = .identity
                rotatableContainer.frame = bounds
                pointerTipLayer.isHidden = true

                badge.frame = CGRect(x: 2, y: 0, width: 34, height: 34)
                badge.layer.cornerRadius = 17
                icon.frame = badge.bounds
                icon.image = UIImage(systemName: "location.fill", withConfiguration: Self.pinSymbolConfig)
                currentHeadingDegrees = nil
            }
        }

        if let deg = degrees, deg.isFinite {
            let norm = (deg.truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
            if let prev = currentHeadingDegrees {
                let delta = abs(norm - prev)
                if min(delta, 360.0 - delta) < 0.1 {
                    return
                }
            }
            let radians = CGFloat(norm * .pi / 180.0)
            let shouldAnimate = currentHeadingDegrees != nil
            currentHeadingDegrees = norm
            if shouldAnimate {
                UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction]) {
                    self.rotatableContainer.transform = CGAffineTransform(rotationAngle: radians)
                }
            } else {
                rotatableContainer.transform = CGAffineTransform(rotationAngle: radians)
            }
        }
    }
}

final class RouteBadgeView: UIView {
    enum Role {
        case start
        case via(Int)
        case end
    }

    init(role: Role) {
        let size: CGFloat
        switch role {
        case .start, .end: size = 28
        case .via: size = 22
        }
        super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
        isUserInteractionEnabled = false
        layer.cornerRadius = size / 2.0
        layer.borderWidth = 2.0
        layer.borderColor = UIColor.white.cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)

        switch role {
        case .start:
            backgroundColor = UIColor(iRelocTheme.emerald)
            let img = UIImageView(frame: bounds)
            img.image = UIImage(systemName: "flag.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold))
            img.tintColor = .white
            img.contentMode = .center
            addSubview(img)
        case .end:
            backgroundColor = UIColor(iRelocTheme.crimson)
            let img = UIImageView(frame: bounds)
            img.image = UIImage(systemName: "flag.checkered", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold))
            img.tintColor = .white
            img.contentMode = .center
            addSubview(img)
        case .via(let number):
            backgroundColor = UIColor(iRelocTheme.accent)
            let lbl = UILabel(frame: bounds)
            lbl.text = "\(number)"
            lbl.textColor = .white
            lbl.font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
            lbl.textAlignment = .center
            addSubview(lbl)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -10, dy: -10).contains(point)
    }
}
