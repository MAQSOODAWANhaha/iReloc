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
            let reason = viewModel.telemetryStore.fixedProgress?.rawValue
                ?? viewModel.telemetryStore.fixedDisplayState?.rawValue
                ?? viewModel.telemetryStore.displayedLocationNotice?.rawValue ?? ""
            return "running-\(viewModel.injectionPhase)-\(viewModel.needsLocationServiceRefresh)-\(reason)"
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
                            Text(L10n.tr("map.permission.denied"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.onSurface)
                            Spacer()
                            Button(L10n.tr("common.enable")) {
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
                            Text(L10n.tr("map.permission.reduced"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.onSurface)
                            Spacer()
                            Button(L10n.tr("common.enable")) {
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
                            Text(L10n.tr("map.restored.notice"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(iRelocTheme.tertiary)
                            Spacer()
                        }
                        .padding(10)
                        .background(iRelocTheme.routeGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else if let err = viewModel.snapshot.lastError {
                        Text(L10n.format("map.last_error", err))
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
            Text(L10n.format("map.distant.warning", RouteGeometry.formatDistance(meters)))
                .font(.caption)
                .foregroundStyle(iRelocTheme.onSurface)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(L10n.tr("map.distant.rules_button")) {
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
                    Text(L10n.tr("map.restore.banner.stale"))
                        .font(.caption)
                        .foregroundStyle(iRelocTheme.onSurface)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button {
                    iRelocTheme.hapticMedium()
                    viewModel.launchOneTapRestoreRefresh()
                } label: {
                    Label(L10n.tr("map.restore.banner.button"), systemImage: "pip.enter")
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
                Text(L10n.tr("map.restore.banner.working"))
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(L10n.tr("map.restore.banner.refresh_now")) {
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
        if let progress = viewModel.telemetryStore.fixedProgress {
            locationProgressBanner(progress.detail, allowRefresh: false)
        } else if let fixedState = viewModel.telemetryStore.fixedDisplayState {
            // Measurements can change without a phase change. Observe them here
            // so the timestamp and distance advance together without redrawing the map.
            TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                fixedModeStatusBanner(fixedState, measured: telemetry.measuredSummary)
            }
        } else if let notice = viewModel.telemetryStore.displayedLocationNotice {
            if viewModel.needsLocationServiceRefresh && notice != .waitingForSecond {
                locationRefreshBanner(notice.detail)
            } else if viewModel.injectionPhase == .recovering
                        && notice != .waitingForSecond
                        && !viewModel.isLocationRefreshGuideActive {
                locationRefreshBanner(notice.detail, optional: true)
            } else {
                locationProgressBanner(
                    notice.detail,
                    allowRefresh: notice != .waitingForSecond && viewModel.injectionPhase == .injectingPendingLock
                        && !viewModel.isLocationRefreshGuideActive
                )
            }
        } else {
            phaseStatusBanner
        }
    }

    @ViewBuilder
    private func fixedModeStatusBanner(_ state: FixedLocationDisplayState, measured: FixedMeasuredSummary?) -> some View {
        switch state {
        case .confirmed, .horizontalMatchVerticalRisk:
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                fixedConfirmedCard(
                    title: state.title,
                    subtitle: fixedConfirmedSubtitle(summary: measured, now: ctx.date, state: state),
                    icon: state == .confirmed ? "checkmark.seal.fill" : "checkmark.circle.fill",
                    accent: iRelocTheme.tertiary,
                    fill: iRelocTheme.routeGreen.opacity(0.12),
                    stroke: iRelocTheme.routeGreen.opacity(0.28)
                )
            }

        case .waitingInitialConfirmation:
            if viewModel.needsLocationServiceRefresh && !viewModel.isLocationRefreshGuideActive {
                locationRefreshBanner(L10n.tr("map.fixed.waiting_initial.detail"))
            } else {
                locationProgressBanner(
                    L10n.tr("map.fixed.waiting_initial.detail"),
                    allowRefresh: !viewModel.isLocationRefreshGuideActive
                )
            }

        case .awaitingUpdate:
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let detail = fixedAwaitingUpdateDetail(summary: measured, now: ctx.date)
                if viewModel.needsLocationServiceRefresh && !viewModel.isLocationRefreshGuideActive {
                    locationRefreshBanner(detail, optional: true)
                } else {
                    fixedInfoBanner(detail, icon: "clock.arrow.circlepath", accent: iRelocTheme.accent)
                }
            }

        case .qualityInsufficient:
            let detail = viewModel.telemetryStore.locationNotice?.detail ?? L10n.tr("map.fixed.quality_insufficient.detail")
            locationProgressBanner(detail, allowRefresh: !viewModel.isLocationRefreshGuideActive)

        case .reviewingDeviation:
            locationProgressBanner(L10n.tr("map.fixed.reviewing_deviation.detail"), allowRefresh: false)

        case .sustainedDeviation, .suspectedSnapback:
            if let measured, !measured.isHistorical, measured.deviationStreak > 0 {
                let key = state == .suspectedSnapback
                    ? "map.fixed.suspected_snapback.detail" : "map.fixed.sustained_deviation.detail"
                fixedProblemBanner(L10n.format(key, measured.deviationStreak, measured.formattedDistance))
            } else {
                fixedInfoBanner(LocationNotice.noUpdates.detail, icon: "clock.arrow.circlepath", accent: iRelocTheme.accent)
            }

        case .serviceFault:
            fixedProblemBanner(L10n.tr("map.fixed.service_fault.detail"))
        }
    }

    @ViewBuilder
    private func fixedProblemBanner(_ detail: String) -> some View {
        if viewModel.isLocationRefreshGuideActive {
            fixedInfoBanner(detail, icon: "exclamationmark.triangle", accent: iRelocTheme.amber)
        } else {
            locationRefreshBanner(detail)
        }
    }

    private func fixedConfirmedSubtitle(summary: FixedMeasuredSummary?, now: Date, state: FixedLocationDisplayState) -> String {
        guard let summary, !summary.isHistorical, let accuracy = summary.roundedAccuracy else {
            return L10n.tr("map.live.confirmed.subtitle")
        }
        if state == .horizontalMatchVerticalRisk {
            let detail = L10n.format("map.fixed.measured.vertical_risk_note", summary.formattedDistance, accuracy)
            guard let age = summary.elapsedSeconds(at: now) else { return detail }
            return detail + " · " + L10n.format("logs.telemetry.age", Double(age))
        }
        if let age = summary.elapsedSeconds(at: now) {
            return L10n.format("map.fixed.measured.confirmed_detail", summary.formattedDistance, accuracy, age)
        }
        return L10n.format("map.fixed.measured.confirmed_no_age", summary.formattedDistance, accuracy)
    }

    private func fixedAwaitingUpdateDetail(summary: FixedMeasuredSummary?, now: Date) -> String {
        guard let summary, let age = summary.elapsedSeconds(at: now) else {
            return L10n.tr("map.fixed.awaiting_update.no_age")
        }
        let key = summary.isHistorical ? "map.fixed.awaiting_update.historical_detail" : "map.fixed.awaiting_update.detail"
        return L10n.format(key, summary.formattedDistance, age)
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
                    Text(L10n.tr("map.live.confirmed.title"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iRelocTheme.tertiary)
                    Text(L10n.tr("map.live.confirmed.subtitle"))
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
            locationProgressBanner(L10n.tr("map.live.quality_degraded"), allowRefresh: false)
        case .recovering:
            if viewModel.needsLocationServiceRefresh {
                locationRefreshBanner(L10n.tr("map.live.recovery_pending"))
            } else {
                locationProgressBanner(L10n.tr("map.live.recovering"), allowRefresh: false)
            }
        case .waitingSubscription where viewModel.needsLocationServiceRefresh:
            locationRefreshBanner(L10n.tr("map.live.waiting_sub.detail"))
        case .injectingPendingLock where viewModel.needsLocationServiceRefresh:
            locationRefreshBanner(viewModel.isDistantFromRealLocation
                ? L10n.tr("map.live.pending_lock.distant_detail")
                : L10n.tr("map.live.pending_lock.detail"))
        case .connecting:
            locationProgressBanner(L10n.tr("map.live.connecting"), allowRefresh: true)
        case .waitingSubscription:
            locationProgressBanner(L10n.tr("map.live.waking_sub"), allowRefresh: true)
        case .injectingPendingLock, .idle:
            locationProgressBanner(L10n.tr("map.live.injecting"), allowRefresh: true)
        }
    }

    private func locationRefreshBanner(_ detail: String, optional: Bool = false) -> some View {
        let accent = optional ? iRelocTheme.onSurfaceVariant : iRelocTheme.amberSolid
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: optional ? "info.circle" : "bolt.circle.fill")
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
                    Label(L10n.tr(optional ? "map.live.force_refresh" : "map.live.refresh_button"), systemImage: "pip.enter")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(optional ? iRelocTheme.surfaceLowest : iRelocTheme.amberSolid, in: Capsule())
                        .foregroundStyle(optional ? iRelocTheme.onSurface : Color.white)
                }
                .buttonStyle(.plain)

                Button {
                    iRelocTheme.hapticLight()
                    viewModel.retryAutoLock()
                } label: {
                    Text(L10n.tr("common.retry"))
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
            if allowRefresh && viewModel.snapshot.authenticated {
                Button(L10n.tr("map.live.force_refresh")) {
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
