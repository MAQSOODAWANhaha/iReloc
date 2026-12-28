import GeoKit
import SwiftUI

extension MapControlDeck {
    var statusBannerAnimation: Animation {
        reduceMotion
            ? .easeInOut(duration: 0.20)
            : .spring(response: 0.36, dampingFraction: 0.84)
    }

    var activeStatusBannerAnimationKey: String {
        let showDistant = !isBottomDeckCollapsed && (!isRouteMode || viewModel.plannedRoutePoints.count >= 2)
        return statusBannerStateKey(showDistantWarning: showDistant)
    }

    private var statusBannerTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)),
            removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .bottom))
        )
    }

    private func statusBannerStateKey(showDistantWarning: Bool) -> String {
        if viewModel.locationAuthorizationStatus == .denied || viewModel.locationAuthorizationStatus == .restricted {
            return "denied"
        } else if viewModel.isLocationReducedAccuracy {
            return "reduced"
        } else if viewModel.snapshot.isRunning {
            if let fixed = viewModel.telemetryStore.fixedPresentation {
                return "fixed-\(fixed.progress?.rawValue ?? fixed.detail.rawValue)-\(fixed.action)"
            }
            return "running-\(viewModel.injectionPhase)-\(viewModel.needsLocationServiceRefresh)"
        } else if viewModel.isRestoringRealLocation || viewModel.needsRestoreLocationRefresh {
            return "restoring-\(viewModel.needsRestoreLocationRefresh)"
        } else if viewModel.realLocationRestoredNotice && !isRouteMode && !isJoystickMode {
            return "restored"
        } else if let err = viewModel.snapshot.lastError {
            return "error-\(err)"
        } else if showDistantWarning,
                  viewModel.isInspectedLocationDistant,
                  viewModel.distanceFromRealLocationMeters != nil {
            return "distant"
        }
        return "none"
    }

    @ViewBuilder
    func sharedSessionStatusBanners(showDistantWarning: Bool) -> some View {
        let bannerKey = statusBannerStateKey(showDistantWarning: showDistantWarning)
        if bannerKey != "none" {
            ZStack {
                Group {
                    if viewModel.locationAuthorizationStatus == .denied || viewModel.locationAuthorizationStatus == .restricted {
                        HStack(spacing: 8) {
                            Image(systemName: "location.slash.fill")
                                .foregroundStyle(iRelocTheme.error)
                            Text(strings.tr("map.permission.denied"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.onSurface)
                            Spacer()
                            Button(strings.tr("common.enable")) {
                                viewModel.openAppSettings()
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(iRelocTheme.crimson, in: Capsule())
                            .foregroundStyle(.white)
                        }
                        .padding(10)
                        .background(iRelocTheme.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else if viewModel.isLocationReducedAccuracy {
                        HStack(spacing: 8) {
                            Image(systemName: "scope")
                                .foregroundStyle(iRelocTheme.amberSolid)
                            Text(strings.tr("map.permission.reduced"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.onSurface)
                            Spacer()
                            Button(strings.tr("common.enable")) {
                                viewModel.openAppSettings()
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(iRelocTheme.amberSolid, in: Capsule())
                            .foregroundStyle(.white)
                        }
                        .padding(10)
                        .background(iRelocTheme.amberSolid.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else if viewModel.snapshot.isRunning {
                        liveTriggerStatusBanner
                    } else if viewModel.isRestoringRealLocation || viewModel.needsRestoreLocationRefresh {
                        restoreLocationStatusBanner
                    } else if viewModel.realLocationRestoredNotice && !isRouteMode && !isJoystickMode {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(iRelocTheme.tertiary)
                            Text(strings.tr("map.restored.notice"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.tertiary)
                            Spacer()
                        }
                        .padding(10)
                        .background(iRelocTheme.routeGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else if let err = viewModel.snapshot.lastError {
                        Text(strings.format("map.last_error", err))
                            .font(.caption)
                            .foregroundStyle(iRelocTheme.error)
                            .lineLimit(2)
                    } else if showDistantWarning,
                              viewModel.isInspectedLocationDistant,
                              let distMeters = viewModel.distanceFromRealLocationMeters {
                        distantLocationWarningBanner(distMeters)
                    }
                }
                .id(bannerKey)
                .transition(statusBannerTransition)
            }
            .animation(statusBannerAnimation, value: bannerKey)
            .transition(statusBannerTransition)
        }
    }

    private func distantLocationWarningBanner(_ meters: Double) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "mappin.and.ellipse")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(iRelocTheme.amberSolid, in: Circle())
            Text(strings.format("map.distant.warning", RouteGeometry.formatDistance(meters)))
                .font(.caption)
                .foregroundStyle(iRelocTheme.onSurface)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(strings.tr("map.distant.rules_button")) {
                iRelocTheme.hapticLight()
                onShowProxyRules()
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(iRelocTheme.amberSolid.opacity(0.20), in: Capsule())
            .foregroundStyle(iRelocTheme.amber)
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(iRelocTheme.amberSolid.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(iRelocTheme.amberSolid.opacity(0.26), lineWidth: 0.8)
        )
    }

    @ViewBuilder
    private var restoreLocationStatusBanner: some View {
        if viewModel.needsRestoreLocationRefresh {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .foregroundStyle(iRelocTheme.amberSolid)
                    Text(strings.tr("map.restore.banner.stale"))
                        .font(.caption)
                        .foregroundStyle(iRelocTheme.onSurface)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button {
                    iRelocTheme.hapticMedium()
                    viewModel.launchOneTapRestoreRefresh()
                } label: {
                    Label(strings.tr("map.restore.banner.button"), systemImage: "pip.enter")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(iRelocTheme.amberSolid, in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(12)
            .background(iRelocTheme.amberSolid.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.amberSolid.opacity(0.28), lineWidth: 0.85)
            )
        } else {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(strings.tr("map.restore.banner.working"))
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(strings.tr("map.restore.banner.refresh_now")) {
                    iRelocTheme.hapticLight()
                    viewModel.launchOneTapRestoreRefresh()
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(iRelocTheme.surfaceLowest, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.55), lineWidth: 0.8)
                )
                .foregroundStyle(iRelocTheme.primary)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
            )
        }
    }

    @ViewBuilder
    private var liveTriggerStatusBanner: some View {
        if let presentation = viewModel.telemetryStore.fixedPresentation {
            if let recovery = presentation.recovery {
                TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                    recoveryBanner(recovery, presentation: presentation, measured: telemetry.measuredSummary)
                }
            } else if let progress = presentation.progress {
                locationProgressBanner(progress.detail(in: strings), allowRefresh: presentation.action == .manualRefresh)
            } else {
                TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                    fixedModeStatusBanner(presentation, measured: telemetry.measuredSummary)
                }
            }
        } else {
            phaseStatusBanner
        }
    }

    @ViewBuilder
    private func recoveryBanner(_ recovery: LocationLossRecovery, presentation: FixedLocationPresentation,
                                measured: FixedMeasuredSummary?) -> some View {
        let evidence = recoveryEvidence(presentation, measured: measured)
        if recovery.phase == .failed {
            let fallback = presentation.detail == .serviceFault ? "map.fixed.service_fault.detail" : "map.fixed.recovery.failed"
            let key = presentation.recoveryHint.map { "map.fixed.recovery.\($0.rawValue)" } ?? fallback
            locationRefreshBanner(evidence + strings.tr(key), allowRetry: false)
        } else if let progress = presentation.progress {
            locationProgressBanner(progress.detail(in: strings), allowRefresh: presentation.action == .manualRefresh)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let remaining = max(0, Int(ceil(recovery.deadline - LocationDiagnosticClock.now)))
                let key = recovery.phase == .verifying ? "map.fixed.recovery.verifying" : "map.fixed.recovery.reviewing"
                fixedFeedback(evidence + strings.format(key, remaining), presentation)
            }
        }
    }

    private func recoveryEvidence(_ presentation: FixedLocationPresentation, measured: FixedMeasuredSummary?) -> String {
        if presentation.detail.status == .deviated, let measured, !measured.isHistorical {
            let reference = presentation.notice.map { $0.title(in: strings) + " · " } ?? ""
            return reference + strings.format("map.fixed.measured.last_report", measured.formattedDistance) + " · "
        }
        if presentation.detail == .qualityInsufficient, let notice = presentation.notice {
            return notice.title(in: strings) + " · "
        }
        if presentation.detail == .reviewingDeviation {
            return LocationNotice.checkingDeviation.title(in: strings) + " · "
        }
        return ""
    }

    @ViewBuilder
    private func fixedModeStatusBanner(_ presentation: FixedLocationPresentation, measured: FixedMeasuredSummary?) -> some View {
        let state = presentation.detail
        switch state {
        case .confirmed, .horizontalMatchVerticalRisk:
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                fixedConfirmedCard(
                    title: state.status.title(in: strings),
                    subtitle: fixedConfirmedSubtitle(summary: measured, now: LocationDiagnosticClock.now, state: state),
                    icon: state == .confirmed ? "checkmark.seal.fill" : "checkmark.circle.fill",
                    accent: iRelocTheme.tertiary,
                    fill: iRelocTheme.routeGreen.opacity(0.12),
                    stroke: iRelocTheme.routeGreen.opacity(0.28)
                )
            }
        case .waitingInitialConfirmation:
            fixedFeedback(presentation.notice?.detail(in: strings) ?? strings.tr("map.fixed.waiting_initial.detail"), presentation)
        case .awaitingUpdate:
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let detail = fixedAwaitingUpdateDetail(summary: measured, now: LocationDiagnosticClock.now)
                if let healthy = presentation.trafficHealthy {
                    let traffic = strings.tr(healthy ? "map.fixed.traffic_healthy.detail" : "map.fixed.traffic_pending.detail")
                    fixedInfoBanner(detail + "\n" + traffic, icon: "clock", accent: healthy ? iRelocTheme.accent : iRelocTheme.amber)
                } else {
                    let warning = presentation.notice.map { $0.title(in: strings) + " · " } ?? ""
                    fixedFeedback(warning + detail, presentation)
                }
            }
        case .qualityInsufficient, .reviewingDeviation:
            if presentation.notice == .deviceSource, let measured {
                let distance = strings.format("map.fixed.measured.last_report", measured.formattedDistance)
                fixedFeedback(distance + " · " + LocationNotice.deviceSource.detail(in: strings), presentation)
            } else if state == .reviewingDeviation {
                fixedFeedback(strings.tr("map.fixed.reviewing_deviation.detail"), presentation)
            } else {
                fixedFeedback(presentation.notice?.detail(in: strings) ?? strings.tr("map.fixed.quality_insufficient.detail"), presentation)
            }
        case .sustainedDeviation, .suspectedSnapback:
            if let measured, !measured.isHistorical, measured.deviationStreak == 1 {
                fixedFeedback(strings.format("map.fixed.measured.last_report", measured.formattedDistance), presentation)
            } else if let measured, !measured.isHistorical, measured.deviationStreak > 1 {
                let key = state == .suspectedSnapback
                    ? "map.fixed.suspected_snapback.detail" : "map.fixed.sustained_deviation.detail"
                fixedFeedback(strings.format(key, measured.deviationStreak, measured.formattedDistance), presentation)
            } else {
                fixedInfoBanner(LocationNotice.noUpdates.detail(in: strings), icon: "clock.arrow.circlepath", accent: iRelocTheme.accent)
            }
        case .serviceFault:
            fixedFeedback(strings.tr("map.fixed.service_fault.detail"), presentation)
        }
    }

    @ViewBuilder
    private func fixedFeedback(_ detail: String, _ presentation: FixedLocationPresentation) -> some View {
        switch presentation.action {
        case .recommendRecovery:
            locationRefreshBanner(detail)
        case .manualRefresh:
            locationProgressBanner(detail, allowRefresh: true)
        case .none:
            if presentation.detail.status == .review {
                fixedInfoBanner(detail, icon: "clock.arrow.circlepath", accent: iRelocTheme.amber)
            } else if presentation.detail.status == .deviated || presentation.detail == .serviceFault {
                fixedInfoBanner(detail, icon: "exclamationmark.triangle", accent: iRelocTheme.amber)
            } else {
                locationProgressBanner(detail, allowRefresh: false)
            }
        }
    }

    private func fixedConfirmedSubtitle(summary: FixedMeasuredSummary?, now: TimeInterval, state: FixedLocationDetail) -> String {
        guard let summary, !summary.isHistorical, let accuracy = summary.roundedAccuracy else {
            return strings.tr("map.live.confirmed.subtitle")
        }
        if state == .horizontalMatchVerticalRisk {
            let key = summary.accuracyDegrading ? "map.fixed.measured.degrading_note" : "map.fixed.measured.vertical_risk_note"
            let detail = strings.format(key, summary.formattedDistance, accuracy)
            guard let age = summary.elapsedSeconds(at: now) else { return detail }
            return detail + " · " + strings.format("logs.telemetry.age", Double(age))
        }
        if let age = summary.elapsedSeconds(at: now) {
            return strings.format("map.fixed.measured.confirmed_detail", summary.formattedDistance, accuracy, age)
        }
        return strings.format("map.fixed.measured.confirmed_no_age", summary.formattedDistance, accuracy)
    }

    private func fixedAwaitingUpdateDetail(summary: FixedMeasuredSummary?, now: TimeInterval) -> String {
        guard let summary, let age = summary.elapsedSeconds(at: now) else {
            return strings.tr("map.fixed.awaiting_update.no_age")
        }
        if !summary.isHistorical && viewModel.snapshot.activeSentences.isEmpty {
            return strings.format("map.fixed.awaiting_update.unsubscribed_detail", summary.formattedDistance, age)
        }
        let key = summary.isHistorical ? "map.fixed.awaiting_update.historical_detail" : "map.fixed.awaiting_update.detail"
        return strings.format(key, summary.formattedDistance, age)
    }

    private func fixedConfirmedCard(
        title: String,
        subtitle: String,
        icon: String,
        accent: Color,
        fill: Color,
        stroke: Color
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(fill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(stroke, lineWidth: 0.85)
        )
    }

    private func fixedInfoBanner(_ detail: String, icon: String, accent: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(accent)
            Text(detail)
                .font(.caption)
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(accent.opacity(0.24), lineWidth: 0.85)
        )
    }

    @ViewBuilder
    private var phaseStatusBanner: some View {
        switch viewModel.injectionPhase {
        case .activeConfirmed:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(iRelocTheme.tertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(strings.tr("map.live.confirmed.title"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iRelocTheme.tertiary)
                    Text(strings.tr("map.live.confirmed.subtitle"))
                        .font(.caption2)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(iRelocTheme.routeGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.routeGreen.opacity(0.28), lineWidth: 0.85)
            )

        case .qualityDegraded:
            locationProgressBanner(strings.tr("map.live.quality_degraded"), allowRefresh: false)
        case .recovering:
            if viewModel.needsLocationServiceRefresh {
                locationRefreshBanner(strings.tr("map.live.recovery_pending"))
            } else {
                locationProgressBanner(strings.tr("map.live.recovering"), allowRefresh: false)
            }
        case .waitingSubscription where viewModel.needsLocationServiceRefresh:
            locationRefreshBanner(strings.tr("map.live.waiting_sub.detail"))
        case .injectingPendingLock where viewModel.needsLocationServiceRefresh:
            locationRefreshBanner(viewModel.isDistantFromRealLocation
                ? strings.tr("map.live.pending_lock.distant_detail")
                : strings.tr("map.live.pending_lock.detail"))
        case .connecting:
            locationProgressBanner(strings.tr("map.live.connecting"), allowRefresh: viewModel.snapshot.authenticated)
        case .waitingSubscription:
            locationProgressBanner(strings.tr("map.live.waking_sub"), allowRefresh: viewModel.snapshot.authenticated)
        case .injectingPendingLock, .idle:
            locationProgressBanner(strings.tr("map.live.injecting"), allowRefresh: viewModel.snapshot.authenticated)
        }
    }

    private func locationRefreshBanner(_ detail: String, allowRetry: Bool = true) -> some View {
        let accent = iRelocTheme.amberSolid
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "bolt.circle.fill")
                    .foregroundStyle(accent)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button {
                    iRelocTheme.hapticMedium()
                    viewModel.launchOneTapLocationRefresh()
                } label: {
                    Label(strings.tr("map.live.refresh_button"), systemImage: "pip.enter")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(iRelocTheme.amberSolid, in: Capsule())
                        .foregroundStyle(Color.white)
                }
                .buttonStyle(.plain)

                if allowRetry {
                    Button {
                        iRelocTheme.hapticLight()
                        viewModel.retryAutoLock()
                    } label: {
                        Text(strings.tr("common.retry"))
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(iRelocTheme.surfaceLowest, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.55), lineWidth: 0.8)
                            )
                            .foregroundStyle(iRelocTheme.onSurface)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(accent.opacity(0.28), lineWidth: 0.85)
        )
    }

    private func locationProgressBanner(_ detail: String, allowRefresh: Bool) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .tint(iRelocTheme.primary)
            Text(detail)
                .font(.caption)
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if allowRefresh {
                Button(strings.tr("map.live.force_refresh")) {
                    iRelocTheme.hapticLight()
                    viewModel.launchOneTapLocationRefresh()
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(iRelocTheme.surfaceLowest, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.55), lineWidth: 0.8)
                )
                .foregroundStyle(iRelocTheme.primary)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
        )
    }
}
