import CoreLocation
import GeoKit
import SwiftUI
import UIKit

struct ProtocolLogsView: View {
    @Environment(\.appStrings) private var strings
    let viewModel: iRelocViewModel
    @ObservedObject private var logStore: ProtocolLogStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var filterText = ""
    @State private var categoryFilter: LogCategory = .business
    @State private var copiedBanner = false
    @State private var copiedBannerTask: Task<Void, Never>?
    @State private var scrollTask: Task<Void, Never>?

    enum LogCategory: String, CaseIterable, Identifiable {
        case business
        case diagnostics
        case all
        case nmea
        case errors
        var id: String { rawValue }
        func title(in strings: L10n.Resources) -> String {
            switch self {
            case .business: return strings.tr("logs.category.business")
            case .all: return strings.tr("logs.category.all")
            case .diagnostics: return strings.tr("logs.category.diagnostics")
            case .nmea: return strings.tr("logs.category.nmea")
            case .errors: return strings.tr("logs.category.errors")
            }
        }
    }

    init(viewModel: iRelocViewModel) {
        self.viewModel = viewModel
        self._logStore = ObservedObject(wrappedValue: viewModel.logStore)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var filteredEvents: (events: [ProtocolEvent], emptyKey: String) {
        guard !logStore.events.isEmpty else { return ([], "logs.empty") }
        let base: [ProtocolEvent]
        switch categoryFilter {
        case .business:
            base = logStore.events.filter { ProtocolLogStore.isBusinessEvent($0) }
        case .all:
            base = logStore.events
        case .diagnostics:
            base = logStore.events.filter { $0.isError || ProtocolLogStore.diagnosticEventNames.contains($0.name) }
        case .nmea:
            base = logStore.events.filter {
                $0.name.localizedCaseInsensitiveContains("location")
                    || $0.name.localizedCaseInsensitiveContains("nmea")
                    || $0.detail.localizedCaseInsensitiveContains("GP")
                    || $0.detail.localizedCaseInsensitiveContains("FFFA")
                    || $0.detail.localizedCaseInsensitiveContains("FFFB")
            }
        case .errors:
            base = logStore.events.filter(\.isError)
        }

        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !base.isEmpty, !q.isEmpty else { return (base, "logs.empty.category") }
        let matches = base.filter {
            $0.name.lowercased().contains(q) || $0.detail.lowercased().contains(q)
        }
        return (matches, "logs.empty.search")
    }

    private static let bottomAnchorID = "ireloc-logs-bottom-anchor"

    var body: some View {
        let (events, emptyKey) = filteredEvents
        let compact = verticalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize

        ZStack {
            iRelocTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                stickyHeader

                VStack(spacing: 14) {
                    if !compact {
                        logControls(eventCount: events.count)
                    }
                    if events.isEmpty && !compact {
                        emptyLogState(key: emptyKey)
                    } else {
                        scrollableLogs(events, compact: compact, emptyKey: emptyKey)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
            }
        }
        .onDisappear {
            copiedBannerTask?.cancel()
            copiedBannerTask = nil
            copiedBanner = false
        }
    }

    private func logControls(eventCount: Int) -> some View {
        VStack(spacing: 14) {
            ProtocolTelemetryDashboardView(viewModel: viewModel)

            VStack(alignment: .leading, spacing: 6) {
                FlowChipLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(LogCategory.allCases) { cat in
                        let selected = categoryFilter == cat
                        Button {
                            iRelocTheme.hapticLight()
                            withAnimation(.easeInOut(duration: 0.15)) {
                                categoryFilter = cat
                            }
                        } label: {
                            Text(cat.title(in: strings))
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? iRelocTheme.skyBlue.opacity(0.16) : iRelocTheme.cardSurface,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? iRelocTheme.cobaltBlue.opacity(0.65) : iRelocTheme.outlineVariant.opacity(0.50),
                                        lineWidth: 0.85
                                    )
                                )
                                .foregroundStyle(selected ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(strings.tr("logs.copy_hint"))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text(strings.format("logs.events_count", eventCount))
                        .monospacedDigit()
                        .fixedSize(horizontal: true, vertical: false)
                }
                .font(.caption)
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                if logStore.droppedEvents > 0 {
                    let total = strings.format("logs.dropped", logStore.droppedEvents)
                    let channels = strings.format("logs.dropped_channels", logStore.droppedDiagnosticEvents, logStore.droppedTransportEvents)
                    Text(total + " · " + channels)
                        .font(.caption2)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                }
            }
        }
    }

    private func emptyLogState(key: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(iRelocTheme.onSurfaceVariant.opacity(0.75))
            Text(strings.tr("\(key).title"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(iRelocTheme.onSurface)
            Text(strings.tr("\(key).subtitle"))
                .font(.caption)
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scrollableLogs(_ events: [ProtocolEvent], compact: Bool, emptyKey: String) -> some View {
        // In landscape, allow the dashboard to scroll away. Incoming packets must
        // not pull the controls off screen while the user is selecting a filter.
        let latestEventID = compact ? nil : events.last?.id
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 14) {
                    if compact {
                        logControls(eventCount: events.count)
                    }
                    if events.isEmpty {
                        emptyLogState(key: emptyKey).padding(.vertical, 16)
                    } else {
                        logRows(events)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .irelocOnChange(of: latestEventID) { newID in
                scrollTask?.cancel()
                guard newID != nil else { return }
                scrollTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
            }
            .onDisappear {
                scrollTask?.cancel()
                scrollTask = nil
            }
        }
    }

    private func logRows(_ events: [ProtocolEvent]) -> some View {
        // Keep the lazy stack and stable scroll target to avoid List updates during bursts on iOS 16.
        let firstID = events.first?.id
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(events) { event in
                if event.id != firstID {
                    Divider()
                        .overlay(iRelocTheme.outlineVariant.opacity(0.35))
                }
                logEventRow(event)
            }

            Color.clear
                .frame(height: 1)
                .id(Self.bottomAnchorID)
        }
        .padding(.horizontal, 16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(iRelocTheme.surfaceLowest)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 6, y: 2)
        .padding(.bottom, 16)
    }

    private func copyLogs(entry: ProtocolEvent? = nil) {
        // Redact on demand, never while SwiftUI is measuring or updating rows.
        UIPasteboard.general.string = logStore.export(entry)
        iRelocTheme.hapticSuccess()
        copiedBanner = true
        copiedBannerTask?.cancel()
        copiedBannerTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            copiedBanner = false
        }
    }

    private var stickyHeader: some View {
        iRelocModalHeader(title: strings.tr("logs.title"), onDismiss: { dismiss() }) {
            HStack(spacing: 8) {
                MapHUDIconButton(
                    systemName: copiedBanner ? "checkmark" : "doc.on.doc",
                    isActive: copiedBanner,
                    activeColor: iRelocTheme.cobaltBlue
                ) {
                    copyLogs()
                }
                .disabled(logStore.events.isEmpty)
                .opacity(logStore.events.isEmpty ? 0.40 : 1.0)
                .accessibilityLabel(strings.tr("logs.copy_all"))
                .accessibilityHint(Text(strings.tr("logs.copy_hint")))

                MapHUDIconButton(
                    systemName: "trash",
                    foregroundColor: iRelocTheme.error
                ) {
                    viewModel.clearLogs()
                }
                .disabled(logStore.events.isEmpty)
                .opacity(logStore.events.isEmpty ? 0.40 : 1.0)
                .accessibilityLabel(strings.tr("common.clear"))
            }
        } bottomContent: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(iRelocTheme.primary)

                TextField(strings.format("logs.search.prompt", categoryFilter.title(in: strings)), text: $filterText)
                    .font(.subheadline)
                    .foregroundStyle(iRelocTheme.onSurface)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if !filterText.isEmpty {
                    Button {
                        filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background {
                Capsule()
                    .fill(.regularMaterial)
                    .overlay(Capsule().fill(iRelocTheme.pillGlassTint))
            }
            .overlay(
                Capsule()
                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.9)
            )
            .shadow(color: Color.black.opacity(0.05), radius: 5, y: 2)
        }
    }

    private func logEventRow(_ event: ProtocolEvent) -> some View {
        let dotColor = event.isError
            ? iRelocTheme.error
            : (event.name.localizedCaseInsensitiveContains("nmea") ? iRelocTheme.tertiary : iRelocTheme.cobaltBlue)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                Text(event.name)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(event.isError ? iRelocTheme.error : iRelocTheme.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(Self.timeFormatter.string(from: event.timestamp))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
            }
            Text(event.detail)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(event.isError ? iRelocTheme.error : iRelocTheme.onSurface)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection, .leftToRight)
                .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(.vertical, 12)
        .textSelection(.disabled)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                copyLogs(entry: event)
            } label: {
                Label(strings.tr("logs.copy_entry"), systemImage: "doc.on.doc")
            }
        }
    }
}

private struct ProtocolTelemetryDashboardView: View {
    @Environment(\.appStrings) private var strings
    @ObservedObject private var viewModel: iRelocViewModel
    @ObservedObject private var monitor: LiveCoreLocationMonitor
    @ObservedObject private var telemetryStore: LiveSessionTelemetryStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(viewModel: iRelocViewModel) {
        self.viewModel = viewModel
        self.monitor = viewModel.coreLocation
        self.telemetryStore = viewModel.telemetryStore
    }

    private var fixedTarget: TargetLocation? {
        guard telemetryStore.snapshot.isRunning, telemetryStore.snapshot.mode == .send,
              !viewModel.isRouteSessionActive, !viewModel.isJoystickSessionActive,
              !telemetryStore.isStoppingSession else { return nil }
        return viewModel.targetLocation
    }

    private var permissionBlocked: Bool {
        monitor.authorizationStatus == .denied || monitor.authorizationStatus == .restricted
    }

    private var status: String {
        if telemetryStore.snapshot.isRunning { return viewModel.locationStatusTitle }
        if permissionBlocked { return strings.tr("map.status.permission_off") }
        if monitor.isReducedAccuracy { return strings.tr("map.status.reduced") }
        return strings.tr(monitor.isMonitoring ? "logs.telemetry.monitoring" : "logs.telemetry.idle")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SettingsIconBadge(
                    systemName: "sensor.tag.radiowaves.forward.fill",
                    color: monitor.isMonitoring ? iRelocTheme.routeGreen : iRelocTheme.primary,
                    size: 38
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(strings.tr("logs.telemetry.title"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(iRelocTheme.onSurface)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if telemetryStore.snapshot.isRunning {
                    Text(strings.tr("places.active_badge"))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(iRelocTheme.routeGreen.opacity(0.15), in: Capsule())
                        .overlay(Capsule().strokeBorder(iRelocTheme.routeGreen.opacity(0.35), lineWidth: 0.85))
                        .foregroundStyle(iRelocTheme.tertiary)
                } else if permissionBlocked {
                    Button(strings.tr("common.enable")) { viewModel.openAppSettings() }
                        .font(.caption.weight(.semibold))
                } else {
                    Button {
                        iRelocTheme.hapticLight()
                        if monitor.isMonitoring {
                            monitor.stop()
                        } else {
                            monitor.requestAndStart()
                        }
                    } label: {
                        Text(monitor.isMonitoring ? strings.tr("common.stop") : strings.tr("logs.telemetry.start"))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(
                                (monitor.isMonitoring ? iRelocTheme.error : iRelocTheme.routeGreen).opacity(0.15),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    (monitor.isMonitoring ? iRelocTheme.error : iRelocTheme.routeGreen).opacity(0.35),
                                    lineWidth: 0.85
                                )
                            )
                            .foregroundStyle(monitor.isMonitoring ? iRelocTheme.error : iRelocTheme.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }

            // Tick only while this panel is visible. The raw monitor can still
            // hold a fix from before a target switch or a rejected duplicate.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let running = telemetryStore.snapshot.isRunning
                let fix = running ? viewModel.currentObservedFix : monitor.latest
                if !running && permissionBlocked {
                    // The header already explains why no reading can be requested.
                    EmptyView()
                } else if !running && viewModel.needsRestoreLocationRefresh && !monitor.isMonitoring {
                    Text(strings.tr("map.restore.banner.stale")).font(.caption)
                } else if viewModel.isRestoringRealLocation {
                    Text(strings.tr("map.restore.banner.working")).font(.caption)
                } else if let fix {
                    let summary = running ? telemetryStore.measuredSummary : nil
                    let age = summary?.age(at: LocationDiagnosticClock.now) ?? Date().timeIntervalSince(fix.timestamp)
                    reading(fix, age: age)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        if let target = fixedTarget { targetMetric(target) }
                        if running, !permissionBlocked, let summary = telemetryStore.measuredSummary,
                           summary.isHistorical, let age = summary.elapsedSeconds(at: LocationDiagnosticClock.now) {
                            Text(strings.format("map.fixed.awaiting_update.historical_detail", summary.formattedDistance, age))
                                .font(.caption)
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        }
                        Text(strings.tr(running || monitor.isMonitoring ? "logs.telemetry.waiting" : "logs.telemetry.hint"))
                            .font(.caption)
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    }
                }
            }
        }
        .padding(14)
        .background(iRelocTheme.surfaceLowest, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 6, y: 2)
    }

    private func targetMetric(_ target: TargetLocation) -> some View {
        telemetryMetric(
            label: strings.tr("logs.telemetry.target"),
            value: String(format: "%.6f, %.6f", target.latitude, target.longitude)
        )
    }

    private func distanceText(from target: TargetLocation, to fix: LiveLocationTelemetry) -> String {
        guard CLLocationCoordinate2DIsValid(fix.coordinate),
              CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: target.latitude, longitude: target.longitude))
        else { return "—" }
        let meters = CLLocation(latitude: fix.latitude, longitude: fix.longitude)
            .distance(from: CLLocation(latitude: target.latitude, longitude: target.longitude))
        guard meters.isFinite else { return "—" }
        return meters < 1000 ? String(format: "%.2f m", meters) : RouteGeometry.formatDistance(meters)
    }

    private func reading(_ fix: LiveLocationTelemetry, age: TimeInterval) -> some View {
        let validAge = age.isFinite && age >= 0
        let expiry = telemetryStore.snapshot.isRunning ? viewModel.locationAwaitingUpdateThreshold : LocationFixAssessment.maximumAge
        let stale = !validAge || age >= expiry
        let ageLabel = validAge
            ? strings.format(stale ? "logs.telemetry.stale_age" : "logs.telemetry.age", age.rounded(.down))
            : strings.tr("logs.telemetry.invalid_time")
        let horizontal = fix.horizontalAccuracy.isFinite && fix.horizontalAccuracy >= 0
            ? String(format: "±%.1fm", fix.horizontalAccuracy) : "—"
        let vertical = fix.verticalAccuracy.isFinite && fix.verticalAccuracy > 0
            ? strings.format("logs.telemetry.vertical", fix.verticalAccuracy) : nil
        let altitude = vertical != nil && fix.altitude.isFinite ? String(format: "%.0fm", fix.altitude) : "—"
        let row = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        let target = fixedTarget
        return VStack(spacing: 8) {
            row {
                Text(ageLabel)
                if let vertical { Text(vertical) }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(iRelocTheme.onSurfaceVariant)
            .frame(maxWidth: .infinity, alignment: .leading)

            row {
                if let target { targetMetric(target) }
                telemetryMetric(
                    label: strings.tr("logs.telemetry.coords"),
                    value: String(format: "%.6f, %.6f", fix.latitude, fix.longitude)
                )
            }

            row {
                if let target {
                    telemetryMetric(label: strings.tr("logs.telemetry.distance"), value: distanceText(from: target, to: fix))
                }
                telemetryMetric(label: strings.tr("logs.telemetry.acc_alt"), value: "\(horizontal) · \(altitude)")
            }

            row {
                flagBadge(
                    title: strings.tr("logs.telemetry.simulated"), key: "isSimulatedBySoftware",
                    value: fix.isSimulatedBySoftware, goodWhen: false
                )
                flagBadge(
                    title: strings.tr("logs.telemetry.accessory"), key: "isProducedByAccessory",
                    value: fix.isProducedByAccessory, goodWhen: true
                )
            }
        }
        .grayscale(stale ? 1 : 0)
    }

    private func telemetryMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
            Text(value)
                .font(.caption.monospaced().monospacedDigit().weight(.medium))
                .foregroundStyle(iRelocTheme.onSurface)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .environment(\.layoutDirection, .leftToRight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func flagBadge(title: String, key: String, value: Bool?, goodWhen: Bool) -> some View {
        let text = value.map { $0 ? "true" : "false" } ?? "nil"
        let isGood = (value == goodWhen)
        let tint: Color = value == nil ? iRelocTheme.onSurfaceVariant : (isGood ? iRelocTheme.tertiary : iRelocTheme.error)
        return HStack(spacing: 6) {
            Image(systemName: isGood ? "checkmark.circle.fill" : (value == nil ? "questionmark.circle" : "exclamationmark.triangle.fill"))
                .font(.caption)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(title): \(text)")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(key)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(tint.opacity(0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tint.opacity(0.25), lineWidth: 0.75)
        )
        .foregroundStyle(tint)
    }
}
