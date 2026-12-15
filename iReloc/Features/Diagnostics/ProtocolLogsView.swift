import SwiftUI
import UIKit

struct ProtocolLogsView: View {
    let viewModel: iRelocViewModel
    @ObservedObject private var logStore: ProtocolLogStore
    @Environment(\.dismiss) private var dismiss
    @State private var filterText = ""
    @State private var categoryFilter: LogCategory = .all
    @State private var copiedBanner = false
    @State private var copiedBannerTask: Task<Void, Never>?
    @State private var scrollTask: Task<Void, Never>?

    enum LogCategory: String, CaseIterable, Identifiable {
        case all
        case nmea
        case errors
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return L10n.tr("logs.category.all")
            case .nmea: return L10n.tr("logs.category.nmea")
            case .errors: return L10n.tr("logs.category.errors")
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

    private var filteredEvents: [ProtocolEvent] {
        let base: [ProtocolEvent]
        switch categoryFilter {
        case .all:
            base = logStore.events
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
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.name.lowercased().contains(q) || $0.detail.lowercased().contains(q)
        }
    }

    private static let bottomAnchorID = "ireloc-logs-bottom-anchor"

    var body: some View {
        let events = filteredEvents
        let latestEventID = events.last?.id

        ZStack {
            iRelocTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                stickyHeader

                VStack(spacing: 14) {
                    ProtocolTelemetryDashboardView(
                        monitor: viewModel.coreLocation,
                        telemetryStore: viewModel.telemetryStore
                    )

                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            ForEach(LogCategory.allCases) { cat in
                                let selected = categoryFilter == cat
                                Button {
                                    iRelocTheme.hapticLight()
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        categoryFilter = cat
                                    }
                                } label: {
                                    Text(cat.title)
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
                            }
                        }
                        Spacer()
                        Text(L10n.format("logs.events_count", events.count))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    }

                    if events.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 34, weight: .light))
                                .foregroundStyle(iRelocTheme.onSurfaceVariant.opacity(0.75))
                            Text(L10n.tr("logs.empty.title"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(iRelocTheme.onSurface)
                            Text(L10n.tr("logs.empty.subtitle"))
                                .font(.caption)
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        // Use ScrollView + LazyVStack with a static bottom sentinel and debounced scrolling
                        // instead of List + synchronous withAnimation(scrollTo), avoiding an iOS 16.0 SwiftUI
                        // UICollectionView ListCoreCoordinator Collection.endIndex SIGTRAP crash under bursts.
                        ScrollViewReader { proxy in
                            ScrollView(.vertical, showsIndicators: false) {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(Array(events.enumerated()), id: \.element.id) { idx, event in
                                        if idx > 0 {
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
                            .scrollDismissesKeyboard(.interactively)
                            .irelocOnChange(of: latestEventID) { newID in
                                guard newID != nil else { return }
                                scrollTask?.cancel()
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
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
            }
        }
    }

    private var stickyHeader: some View {
        iRelocModalHeader(title: L10n.tr("logs.title"), onDismiss: { dismiss() }) {
            HStack(spacing: 8) {
                MapHUDIconButton(
                    systemName: copiedBanner ? "checkmark" : "doc.on.doc",
                    isActive: copiedBanner,
                    activeColor: iRelocTheme.cobaltBlue
                ) {
                    UIPasteboard.general.string = viewModel.exportedLogsText()
                    iRelocTheme.hapticSuccess()
                    copiedBanner = true
                    copiedBannerTask?.cancel()
                    copiedBannerTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        guard !Task.isCancelled else { return }
                        copiedBanner = false
                    }
                }
                .disabled(logStore.events.isEmpty)
                .opacity(logStore.events.isEmpty ? 0.40 : 1.0)
                .accessibilityLabel(L10n.tr("proxy_rules.copy_short"))

                MapHUDIconButton(
                    systemName: "trash",
                    foregroundColor: iRelocTheme.error
                ) {
                    viewModel.clearLogs()
                }
                .disabled(logStore.events.isEmpty)
                .opacity(logStore.events.isEmpty ? 0.40 : 1.0)
                .accessibilityLabel(L10n.tr("common.clear"))
            }
        } bottomContent: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(iRelocTheme.primary)

                TextField(L10n.tr("logs.search.prompt"), text: $filterText)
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
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection, .leftToRight)
                .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(.vertical, 12)
    }
}

private struct ProtocolTelemetryDashboardView: View {
    @ObservedObject var monitor: LiveCoreLocationMonitor
    @ObservedObject var telemetryStore: LiveSessionTelemetryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SettingsIconBadge(
                    systemName: "sensor.tag.radiowaves.forward.fill",
                    color: monitor.isMonitoring ? iRelocTheme.routeGreen : iRelocTheme.primary,
                    size: 38
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("logs.telemetry.title"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(iRelocTheme.onSurface)
                    Text(monitor.isMonitoring ? L10n.tr("logs.telemetry.monitoring") : L10n.tr("logs.telemetry.idle"))
                        .font(.caption)
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if telemetryStore.snapshot.isRunning {
                    Text(L10n.tr("places.active_badge"))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(iRelocTheme.routeGreen.opacity(0.15), in: Capsule())
                        .overlay(Capsule().strokeBorder(iRelocTheme.routeGreen.opacity(0.35), lineWidth: 0.85))
                        .foregroundStyle(iRelocTheme.tertiary)
                } else {
                    Button {
                        iRelocTheme.hapticLight()
                        if monitor.isMonitoring {
                            monitor.stop()
                        } else {
                            monitor.requestAndStart()
                        }
                    } label: {
                        Text(monitor.isMonitoring ? L10n.tr("common.stop") : L10n.tr("logs.telemetry.start"))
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

            if let t = monitor.latest {
                HStack(spacing: 8) {
                    telemetryMetric(label: L10n.tr("logs.telemetry.coords"), value: String(format: "%.5f, %.5f", t.latitude, t.longitude))
                    telemetryMetric(label: L10n.tr("logs.telemetry.acc_alt"), value: String(format: "±%.1fm · %.0fm", t.horizontalAccuracy, t.altitude))
                }

                HStack(spacing: 8) {
                    flagBadge(
                        title: L10n.tr("logs.telemetry.simulated"),
                        key: "isSimulatedBySoftware",
                        value: t.isSimulatedBySoftware,
                        goodWhen: false
                    )
                    flagBadge(
                        title: L10n.tr("logs.telemetry.accessory"),
                        key: "isProducedByAccessory",
                        value: t.isProducedByAccessory,
                        goodWhen: true
                    )
                }
            } else {
                Text(L10n.tr("logs.telemetry.hint"))
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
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

    private func telemetryMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
            Text(value)
                .font(.caption.monospaced().monospacedDigit().weight(.medium))
                .foregroundStyle(iRelocTheme.onSurface)
                .lineLimit(1)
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
