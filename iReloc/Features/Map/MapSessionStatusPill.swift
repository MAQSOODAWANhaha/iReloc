import SwiftUI

extension LocationNotice {
    var title: String { L10n.tr("map.notice.\(rawValue).title") }
    var detail: String { L10n.tr("map.notice.\(rawValue).detail") }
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
                Text(String(format: "%.4f, %.4f · %.0fm", live.latitude, live.longitude, live.altitude))
                    .font(.caption2.monospaced().monospacedDigit().weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .environment(\.layoutDirection, .leftToRight)
            }
        }
    }

    private var statusDotColor: Color {
        if viewModel.locationPermissionTitle != nil || telemetry.displayedLocationNotice != nil { return iRelocTheme.amber }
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
        if let title = locationPermissionTitle ?? telemetryStore.displayedLocationNotice?.title { return title }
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
