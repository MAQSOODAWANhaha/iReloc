import SwiftUI

extension LocationNotice {
    var title: String { L10n.tr("map.notice.\(rawValue).title") }
    var detail: String { L10n.tr("map.notice.\(rawValue).detail") }
}

extension FixedLocationDisplayState {
    var title: String { L10n.tr("map.fixed.\(rawValue).title") }
}

extension FixedLocationProgress {
    var title: String {
        switch self {
        case .connecting: return L10n.tr("map.status.connecting")
        case .reconnecting: return L10n.tr("map.fixed.reconnecting.title")
        case .waitingSubscription: return L10n.tr("map.status.auth_waking")
        case .waitingForSecond: return LocationNotice.waitingForSecond.title
        case .awaitingDwell: return L10n.tr("map.fixed.awaiting_dwell.title")
        }
    }

    var detail: String {
        switch self {
        case .connecting: return L10n.tr("map.live.connecting")
        case .reconnecting: return L10n.tr("map.fixed.reconnecting.detail")
        case .waitingSubscription: return L10n.tr("map.live.waking_sub")
        case .waitingForSecond: return LocationNotice.waitingForSecond.detail
        case .awaitingDwell: return L10n.tr("map.fixed.awaiting_dwell.detail")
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

    func elapsedSeconds(at date: Date) -> Int? {
        guard let lastUpdatedAt else { return nil }
        let sec = date.timeIntervalSince(lastUpdatedAt)
        guard sec.isFinite, sec >= 0 else { return nil }
        return Int(sec.rounded(.down))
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
        .accessibilityLabel(L10n.tr("tab.logs"))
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
                    Text(L10n.format("map.fixed.target_line", live.latitude, live.longitude, live.altitude))
                        .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .environment(\.layoutDirection, .leftToRight)
                    if let fixedState = telemetry.fixedDisplayState,
                       let measured = telemetry.measuredSummary {
                        Text(fixedMeasuredLine(state: fixedState, summary: measured))
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(fixedState.isDeviationAlert && !measured.isHistorical && telemetry.fixedProgress == nil
                                ? iRelocTheme.crimson : iRelocTheme.onSurfaceVariant)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
            }
        }
    }

    private func fixedMeasuredLine(state: FixedLocationDisplayState, summary: FixedMeasuredSummary) -> String {
        if summary.isHistorical {
            return L10n.format("map.fixed.measured.historical_compact", summary.formattedDistance)
        }
        if state.isDeviationAlert && telemetry.fixedProgress == nil {
            return L10n.format("map.fixed.measured.deviation_compact", summary.formattedDistance, summary.deviationStreak)
        }
        guard state != .awaitingUpdate, state != .serviceFault, let accuracy = summary.roundedAccuracy else {
            return L10n.format("map.fixed.measured.last_report", summary.formattedDistance)
        }
        return L10n.format("map.fixed.measured.compact", summary.formattedDistance, accuracy)
    }

    private var statusDotColor: Color {
        if viewModel.locationPermissionTitle != nil { return iRelocTheme.amber }
        if telemetry.fixedProgress != nil { return iRelocTheme.accent }
        if let fixedState = telemetry.fixedDisplayState {
            switch fixedState {
            case .confirmed, .horizontalMatchVerticalRisk:
                return iRelocTheme.emerald
            case .waitingInitialConfirmation, .awaitingUpdate:
                return iRelocTheme.accent
            case .qualityInsufficient, .reviewingDeviation:
                return iRelocTheme.amber
            case .sustainedDeviation, .suspectedSnapback, .serviceFault:
                return iRelocTheme.crimson
            }
        }
        if telemetry.displayedLocationNotice != nil { return iRelocTheme.amber }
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
            return L10n.tr("map.status.permission_off")
        }
        return isLocationReducedAccuracy ? L10n.tr("map.status.reduced") : nil
    }

    /// The map and the telemetry panel describe the same session.
    var locationStatusTitle: String {
        if let permission = locationPermissionTitle { return permission }
        if let progress = telemetryStore.fixedProgress { return progress.title }
        if let fixedState = telemetryStore.fixedDisplayState { return fixedState.title }
        if let title = telemetryStore.displayedLocationNotice?.title { return title }
        switch injectionPhase {
        case .activeConfirmed:
            return L10n.tr("map.status.confirmed")
        case .qualityDegraded:
            return L10n.tr("map.status.quality_degraded")
        case .recovering:
            return needsLocationServiceRefresh
                ? L10n.tr("map.status.recovery_pending")
                : L10n.tr("map.status.recovering")
        case .injectingPendingLock:
            return needsLocationServiceRefresh
                ? L10n.format("map.status.pending_refresh", snapshot.packetsAcknowledged)
                : L10n.format("map.status.switching", snapshot.packetsAcknowledged)
        case .waitingSubscription:
            return needsLocationServiceRefresh ? L10n.tr("map.status.auth_refresh") : L10n.tr("map.status.auth_waking")
        case .connecting:
            return L10n.tr("map.status.connecting")
        case .idle:
            return L10n.tr("map.status.idle")
        }
    }
}
