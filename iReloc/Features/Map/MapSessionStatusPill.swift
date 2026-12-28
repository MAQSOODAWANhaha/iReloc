import GeoKit
import SwiftUI

extension LocationNotice {
    func title(in strings: L10n.Resources) -> String { strings.tr("map.notice.\(rawValue).title") }
    func detail(in strings: L10n.Resources) -> String { strings.tr("map.notice.\(rawValue).detail") }
}

extension FixedLocationStatus {
    func title(in strings: L10n.Resources) -> String { strings.tr("map.fixed.\(rawValue).title") }
}

extension FixedLocationProgress {
    func detail(in strings: L10n.Resources) -> String {
        switch self {
        case .connecting: return strings.tr("map.live.connecting")
        case .reconnecting: return strings.tr("map.fixed.reconnecting.detail")
        case .waitingSubscription: return strings.tr("map.live.waking_sub")
        case .waitingForSecond: return LocationNotice.waitingForSecond.title(in: strings)
        case .awaitingDwell: return strings.tr("map.fixed.awaiting_dwell.detail")
        case .restoringUpdates: return strings.tr("map.fixed.restoring_updates.detail")
        }
    }
}

extension FixedMeasuredSummary {
    var formattedDistance: String {
        guard let meters = distanceMeters, meters.isFinite else { return "—" }
        return meters < 1000 ? String(format: "%.2f m", meters) : RouteGeometry.formatDistance(meters)
    }

    var roundedAccuracy: Double? {
        guard let acc = horizontalAccuracyMeters, acc.isFinite, acc >= 0 else { return nil }
        return acc.rounded()
    }
}

/// Read live values inside this view's body so a packet never invalidates its parent.
struct TelemetryObserved<Content: View>: View {
    @ObservedObject var telemetryStore: LiveSessionTelemetryStore
    @ViewBuilder let content: (LiveSessionTelemetryStore) -> Content

    var body: some View {
        content(telemetryStore)
    }
}

struct MapSessionStatusPill: View {
    @Environment(\.appStrings) private var strings
    @ObservedObject private var viewModel: iRelocViewModel
    @ObservedObject private var telemetry: LiveSessionTelemetryStore
    let openLogs: () -> Void

    init(viewModel: iRelocViewModel, openLogs: @escaping () -> Void) {
        self.viewModel = viewModel
        self.telemetry = viewModel.telemetryStore
        self.openLogs = openLogs
    }

    var body: some View {
        let cornerRadius: CGFloat = telemetry.snapshot.isRunning ? 16 : 999
        return Button {
            iRelocTheme.hapticLight()
            openLogs()
        } label: {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        PulsingStatusDot(
                            color: statusDotColor,
                            isPulsing: telemetry.snapshot.isRunning
                        )
                        Text(viewModel.locationStatusTitle)
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(iRelocTheme.onSurface)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                    }

                    if telemetry.snapshot.isRunning {
                        liveSimulationStatusLine
                    }
                }

                Image(systemName: "chevron.forward")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, telemetry.snapshot.isRunning ? 8 : 6)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(iRelocTheme.pillGlassTint)
                    )
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
            )
            .shadow(color: Color.black.opacity(0.07), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(strings.tr("tab.logs"))
        .accessibilityValue(Text(viewModel.locationStatusTitle))
    }

    private var liveSimulationStatusLine: some View {
        let live = viewModel.currentLiveCoordinateSummary
        return HStack(spacing: 5) {
            Image(
                systemName: viewModel.isRouteSessionActive
                    ? viewModel.routePreset.systemImage
                    : (viewModel.isJoystickSessionActive ? "gamecontroller.fill" : "location.fill")
            )
            .font(.caption2.weight(.semibold))
            .foregroundStyle(statusDotColor)

            if viewModel.isRouteSessionActive, let prog = telemetry.trajectoryProgress {
                if viewModel.routePreset == .running,
                   let pace = RouteGeometry.formatPacePerKm(prog.currentSpeedMps) {
                    Text("\(pace) · \(Int((prog.progress * 100).rounded()))%")
                        .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                } else {
                    Text("\(RouteGeometry.formatSpeedKmh(prog.currentSpeedMps)) · \(Int((prog.progress * 100).rounded()))%")
                        .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            } else if viewModel.isJoystickSessionActive, let joy = telemetry.joystickProgress {
                Text("\(RouteGeometry.formatHeading(joy.headingDegrees)) · \(RouteGeometry.formatSpeedKmh(joy.currentSpeedMps))")
                    .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(strings.format("map.fixed.target_line", live.latitude, live.longitude, live.altitude))
                        .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .environment(\.layoutDirection, .leftToRight)
                    if let fixedState = telemetry.fixedPresentation?.detail,
                       let measured = telemetry.measuredSummary {
                        Text(fixedMeasuredLine(state: fixedState, summary: measured))
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(fixedState.status == .deviated && !measured.isHistorical
                                ? iRelocTheme.crimson : iRelocTheme.onSurfaceVariant)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
            }
        }
    }

    private func fixedMeasuredLine(state: FixedLocationDetail, summary: FixedMeasuredSummary) -> String {
        if summary.isHistorical {
            return strings.format("map.fixed.measured.historical_compact", summary.formattedDistance)
        }
        if state.status == .deviated && summary.deviationStreak > 1 {
            return strings.format("map.fixed.measured.deviation_compact", summary.formattedDistance, summary.deviationStreak)
        }
        guard state.status != .deviated, state != .awaitingUpdate, state != .serviceFault,
              let accuracy = summary.roundedAccuracy else {
            return strings.format("map.fixed.measured.last_report", summary.formattedDistance)
        }
        return strings.format("map.fixed.measured.compact", summary.formattedDistance, accuracy)
    }

    private var statusDotColor: Color {
        if telemetry.fixedPresentation?.trafficHealthy == true { return iRelocTheme.accent }
        if let status = telemetry.fixedPresentation?.detail.status {
            switch status {
            case .confirmed: return iRelocTheme.emerald
            case .waiting: return iRelocTheme.accent
            case .review: return iRelocTheme.amber
            case .deviated, .serviceFault: return iRelocTheme.crimson
            }
        }
        if viewModel.locationPermissionTitle != nil { return iRelocTheme.amber }
        switch telemetry.injectionPhase {
        case .activeConfirmed:
            return iRelocTheme.emerald
        case .injectingPendingLock, .waitingSubscription, .recovering:
            return viewModel.needsLocationServiceRefresh ? iRelocTheme.amber : iRelocTheme.accent
        case .connecting, .qualityDegraded:
            return iRelocTheme.amber
        case .idle:
            return iRelocTheme.accent
        }
    }
}

extension iRelocViewModel {
    fileprivate var locationPermissionTitle: String? {
        guard snapshot.isRunning else { return nil }
        if locationAuthorizationStatus == .denied || locationAuthorizationStatus == .restricted {
            return strings.tr("map.status.permission_off")
        }
        return isLocationReducedAccuracy ? strings.tr("map.status.reduced") : nil
    }

    /// The map and the telemetry panel describe the same session.
    var locationStatusTitle: String {
        if let presentation = telemetryStore.fixedPresentation {
            if let healthy = presentation.trafficHealthy {
                return strings.tr(healthy ? "map.fixed.awaiting_update.title" : "map.fixed.traffic_pending.title")
            }
            if presentation.detail == .qualityInsufficient && presentation.notice == .deviceSource {
                return LocationNotice.deviceSource.title(in: strings)
            }
            return presentation.detail.status.title(in: strings)
        }
        if let permission = locationPermissionTitle { return permission }
        switch injectionPhase {
        case .activeConfirmed:
            return strings.tr("map.status.confirmed")
        case .qualityDegraded:
            return strings.tr("map.status.quality_degraded")
        case .recovering:
            return needsLocationServiceRefresh
                ? strings.tr("map.status.recovery_pending")
                : strings.tr("map.status.recovering")
        case .injectingPendingLock:
            return needsLocationServiceRefresh
                ? strings.format("map.status.pending_refresh", snapshot.packetsAcknowledged)
                : strings.format("map.status.switching", snapshot.packetsAcknowledged)
        case .waitingSubscription:
            return needsLocationServiceRefresh ? strings.tr("map.status.auth_refresh") : strings.tr("map.status.auth_waking")
        case .connecting:
            return strings.tr("map.status.connecting")
        case .idle:
            return strings.tr("map.status.idle")
        }
    }
}
