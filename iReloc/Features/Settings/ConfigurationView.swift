import SwiftUI
import UIKit

struct ConfigurationView: View {
    @Environment(\.appStrings) private var strings
    @ObservedObject var viewModel: iRelocViewModel
    @StateObject private var updateChecker = AppUpdateChecker()
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var copiedPrefsURL = false
    @State private var copiedPrefsTask: Task<Void, Never>?
    @State private var showProxyRulesSheet = false
    @State private var sharedFileItem: SharedFileItem?
    @State private var presentedRelease: AppReleaseInfo?
    @State private var updateAlertTitle = ""
    @State private var updateAlertMessage = ""
    @State private var showUpdateAlert = false
    @State private var showOpenReleasesInAlert = false

    private var durationLabel: String {
        switch Int(viewModel.durationSeconds.rounded()) {
        case 0: return strings.tr("settings.duration.continuous")
        case 60: return strings.format("settings.duration.seconds", 60)
        case 180: return strings.format("settings.duration.seconds", 180)
        case 600: return strings.format("settings.duration.seconds", 600)
        case 1800: return strings.format("settings.duration.seconds", 1800)
        case 3600: return strings.format("settings.duration.hours", 1)
        case 7200: return strings.format("settings.duration.hours", 2)
        case 14400: return strings.format("settings.duration.hours", 4)
        case 28800: return strings.format("settings.duration.hours", 8)
        default: return strings.format("settings.duration.seconds", Int(viewModel.durationSeconds.rounded()))
        }
    }

    var body: some View {
        ZStack {
            iRelocTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                stickyHeader

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 22) {
                        locationSection
                        shortcutsSection
                        appearanceSection
                        backupSection
                        aboutSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 18)
                }
            }
        }
        .sheet(item: $sharedFileItem) { item in
            ActivityShareSheet(url: item.url)
        }
        .sheet(isPresented: $showProxyRulesSheet) {
            AntiSnapbackRulesSheet()
        }
        .sheet(item: $presentedRelease) { release in
            ReleaseUpdateSheet(
                currentVersion: AppUpdateChecker.currentAppVersion,
                release: release,
                onDownload: { url in
                    openURL(AppUpdateChecker.validatedReleasePageURL(from: url.absoluteString))
                }
            )
        }
        .alert(updateAlertTitle, isPresented: $showUpdateAlert) {
            if showOpenReleasesInAlert {
                Button(strings.tr("settings.update.open_releases")) {
                    openURL(AppUpdateChecker.githubReleasesPageURL)
                }
            }
            Button(strings.tr("common.ok"), role: .cancel) {}
        } message: {
            Text(updateAlertMessage)
        }
    }

    // MARK: - Sticky Header

    private var stickyHeader: some View {
        iRelocModalHeader(title: strings.tr("settings.title"), onDismiss: { dismiss() })
    }

    // MARK: - Section 1: Location Options

    private var locationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(strings.tr("settings.section.location"))

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    SettingsIconBadge(systemName: "timer", color: iRelocTheme.primary)
                    Text(strings.format("settings.nmea_interval", viewModel.intervalSeconds))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurface)
                        .monospacedDigit()
                    Spacer(minLength: 4)
                    HStack(spacing: 0) {
                        Button {
                            iRelocTheme.hapticLight()
                            let next = ((viewModel.intervalSeconds - 0.5) * 2.0).rounded() / 2.0
                            viewModel.intervalSeconds = max(1.0, next)
                        } label: {
                            Image(systemName: "minus")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(iRelocTheme.onSurface.opacity(viewModel.intervalSeconds <= 1.0 ? 0.30 : 1.0))
                                .frame(width: 38, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.intervalSeconds <= 1.0)
                        .accessibilityLabel(strings.tr("accessibility.decrease_interval"))

                        Rectangle()
                            .fill(iRelocTheme.outlineVariant.opacity(0.50))
                            .frame(width: 0.8, height: 14)

                        Button {
                            iRelocTheme.hapticLight()
                            let next = ((viewModel.intervalSeconds + 0.5) * 2.0).rounded() / 2.0
                            viewModel.intervalSeconds = min(10.0, next)
                        } label: {
                            Image(systemName: "plus")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(iRelocTheme.onSurface.opacity(viewModel.intervalSeconds >= 10.0 ? 0.30 : 1.0))
                                .frame(width: 38, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.intervalSeconds >= 10.0)
                        .accessibilityLabel(strings.tr("accessibility.increase_interval"))
                    }
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                rowDivider

                HStack(spacing: 12) {
                    SettingsIconBadge(systemName: "hourglass", color: iRelocTheme.primary)
                    Text(strings.tr("settings.duration"))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurface)
                    Spacer(minLength: 4)
                    Menu {
                        Button(strings.tr("settings.duration.continuous")) { viewModel.durationSeconds = 0.0 }
                        Button(strings.format("settings.duration.seconds", 60)) { viewModel.durationSeconds = 60.0 }
                        Button(strings.format("settings.duration.seconds", 180)) { viewModel.durationSeconds = 180.0 }
                        Button(strings.format("settings.duration.seconds", 600)) { viewModel.durationSeconds = 600.0 }
                        Button(strings.format("settings.duration.seconds", 1800)) { viewModel.durationSeconds = 1800.0 }
                        Button(strings.format("settings.duration.hours", 1)) { viewModel.durationSeconds = 3600.0 }
                        Button(strings.format("settings.duration.hours", 2)) { viewModel.durationSeconds = 7200.0 }
                        Button(strings.format("settings.duration.hours", 4)) { viewModel.durationSeconds = 14400.0 }
                        Button(strings.format("settings.duration.hours", 8)) { viewModel.durationSeconds = 28800.0 }
                    } label: {
                        menuPickerLabel(durationLabel)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                rowDivider

                Toggle(isOn: $viewModel.gcj02CorrectionEnabled) {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "globe.asia.australia.fill", color: iRelocTheme.tertiary)
                        Text(strings.tr("settings.gcj02"))
                            .font(.subheadline)
                            .foregroundStyle(iRelocTheme.onSurface)
                    }
                }
                .tint(iRelocTheme.routeGreen)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                rowDivider

                Toggle(isOn: $viewModel.microJitterEnabled) {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "dot.radiowaves.left.and.right", color: iRelocTheme.primary)
                        Text(strings.tr("settings.micro_jitter"))
                            .font(.subheadline)
                            .foregroundStyle(iRelocTheme.onSurface)
                    }
                }
                .tint(iRelocTheme.routeGreen)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                rowDivider

                Toggle(isOn: $viewModel.driftNudgesEnabled) {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "scope", color: iRelocTheme.primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(strings.tr("settings.drift_nudges.title"))
                                .font(.subheadline)
                                .foregroundStyle(iRelocTheme.onSurface)
                            Text(strings.tr("settings.drift_nudges.hint"))
                                .font(.caption)
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        }
                    }
                }
                .disabled(!iRelocViewModel.allowsDriftNudges)
                .tint(iRelocTheme.routeGreen)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                rowDivider

                Toggle(isOn: $viewModel.backgroundLocationIndicatorEnabled) {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "iphone.gen3", color: iRelocTheme.primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(strings.tr("settings.dynamic_island.title"))
                                .font(.subheadline)
                                .foregroundStyle(iRelocTheme.onSurface)
                            Text(
                                viewModel.backgroundLocationIndicatorEnabled
                                    ? strings.tr("settings.dynamic_island.on_hint")
                                    : (viewModel.isAlwaysLocationAuthorized
                                        ? strings.tr("settings.dynamic_island.off_ready")
                                        : strings.tr("settings.dynamic_island.off_need_always"))
                            )
                            .font(.caption)
                            .foregroundStyle(
                                !viewModel.backgroundLocationIndicatorEnabled && !viewModel.isAlwaysLocationAuthorized
                                    ? iRelocTheme.amber
                                    : iRelocTheme.onSurfaceVariant
                            )
                        }
                    }
                }
                .tint(iRelocTheme.routeGreen)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                rowDivider

                HStack(spacing: 12) {
                    SettingsIconBadge(systemName: "clock.arrow.circlepath", color: iRelocTheme.primary)
                    Text(strings.tr("settings.refresh_countdown.title"))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurface)
                    Spacer(minLength: 4)
                    Menu {
                        ForEach(RefreshCountdownPreset.allCases) { preset in
                            Button {
                                viewModel.refreshCountdownPreset = preset
                            } label: {
                                Label(preset.title(in: strings), systemImage: viewModel.refreshCountdownPreset == preset ? "checkmark" : "")
                            }
                        }
                    } label: {
                        menuPickerLabel(viewModel.refreshCountdownPreset.title(in: strings))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                rowDivider

                Button {
                    iRelocTheme.hapticLight()
                    showProxyRulesSheet = true
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "shield.lefthalf.filled", color: iRelocTheme.tertiary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(strings.tr("settings.proxy_rules.title"))
                                .font(.subheadline)
                                .foregroundStyle(iRelocTheme.onSurface)
                            Text(strings.tr("settings.proxy_rules.subtitle"))
                                .font(.caption)
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                rowDivider

                HStack(spacing: 12) {
                    SettingsIconBadge(
                        systemName: "bolt.fill",
                        color: viewModel.isAlwaysLocationAuthorized ? iRelocTheme.tertiary : iRelocTheme.amberSolid
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(strings.tr("settings.background_mode.title"))
                            .font(.subheadline)
                            .foregroundStyle(iRelocTheme.onSurface)
                        Text(
                            viewModel.isAlwaysLocationAuthorized
                                ? strings.tr("settings.background_mode.always")
                                : strings.tr("settings.background_mode.upgrade_hint")
                        )
                        .font(.caption)
                        .foregroundStyle(viewModel.isAlwaysLocationAuthorized ? iRelocTheme.onSurfaceVariant : iRelocTheme.amber)
                    }
                    Spacer(minLength: 4)
                    if !viewModel.isAlwaysLocationAuthorized {
                        Button(strings.tr("settings.background_mode.action")) {
                            viewModel.openAppSettings()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iRelocTheme.primary)
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            sectionFooter(strings.tr("settings.background_mode.footer"))
        }
    }

    // MARK: - Section 2: Shortcuts

    private var shortcutsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(strings.tr("settings.section.shortcuts"))

            VStack(spacing: 0) {
                shortcutInfoRow(
                    icon: "location.north.fill",
                    color: iRelocTheme.primary,
                    title: strings.tr("intent.start_favorite.title"),
                    subtitle: strings.tr("settings.shortcuts.start_summary")
                )
                rowDivider
                shortcutInfoRow(
                    icon: "point.topleft.down.curvedto.point.bottomright.up",
                    color: iRelocTheme.tertiary,
                    title: strings.tr("intent.start_route.title"),
                    subtitle: strings.tr("settings.shortcuts.route_summary")
                )
                rowDivider
                shortcutInfoRow(
                    icon: "number",
                    color: iRelocTheme.primary,
                    title: strings.tr("intent.start_coord.title"),
                    subtitle: strings.tr("settings.shortcuts.coord_summary")
                )
                rowDivider
                shortcutInfoRow(
                    icon: "stop.circle.fill",
                    color: iRelocTheme.error,
                    title: strings.tr("intent.stop.title"),
                    subtitle: strings.tr("settings.shortcuts.stop_summary")
                )
                rowDivider

                Button {
                    if let url = URL(string: "shortcuts://") {
                        openURL(url)
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "square.stack.3d.up.fill", color: iRelocTheme.primary)
                        Text(strings.tr("settings.shortcuts.open_app"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(iRelocTheme.primary)
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(iRelocTheme.primary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                rowDivider

                Button {
                    UIPasteboard.general.string = "prefs:root=Privacy&path=LOCATION"
                    iRelocTheme.hapticLight()
                    copiedPrefsURL = true
                    copiedPrefsTask?.cancel()
                    copiedPrefsTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        guard !Task.isCancelled else { return }
                        copiedPrefsURL = false
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "link", color: iRelocTheme.onSurfaceVariant)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(copiedPrefsURL ? strings.tr("settings.shortcuts.copied") : strings.tr("settings.shortcuts.copy_prefs_title"))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(copiedPrefsURL ? iRelocTheme.tertiary : iRelocTheme.primary)
                            Text("prefs:root=Privacy&path=LOCATION")
                                .font(.caption.monospaced())
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .lineLimit(1)
                                .environment(\.layoutDirection, .leftToRight)
                        }
                        Spacer()
                        Image(systemName: copiedPrefsURL ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(copiedPrefsURL ? iRelocTheme.tertiary : iRelocTheme.primary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            sectionFooter(strings.tr("settings.shortcuts.footer"))
        }
    }

    // MARK: - Section 3: Map & Appearance

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(strings.tr("settings.section.appearance"))

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    SettingsIconBadge(systemName: "globe", color: iRelocTheme.primary)
                    Text(strings.tr("settings.language"))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurface)
                    Spacer(minLength: 4)
                    Menu {
                        ForEach(AppLanguage.allCases) { lang in
                            Button {
                                viewModel.appLanguage = lang
                            } label: {
                                Label(lang.title(in: strings), systemImage: viewModel.appLanguage == lang ? "checkmark" : "")
                            }
                        }
                    } label: {
                        menuPickerLabel(viewModel.appLanguage.title(in: strings))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                rowDivider

                HStack(spacing: 12) {
                    SettingsIconBadge(systemName: "circle.lefthalf.filled", color: iRelocTheme.primary)
                    Text(strings.tr("settings.appearance"))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurface)
                    Spacer(minLength: 4)
                    Menu {
                        ForEach(AppAppearanceMode.allCases) { m in
                            Button {
                                viewModel.appearanceMode = m
                            } label: {
                                Label(m.title(in: strings), systemImage: viewModel.appearanceMode == m ? "checkmark" : "")
                            }
                        }
                    } label: {
                        menuPickerLabel(viewModel.appearanceMode.title(in: strings))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                rowDivider

                HStack(spacing: 12) {
                    SettingsIconBadge(systemName: "map", color: iRelocTheme.primary)
                    Text(strings.tr("settings.map_source"))
                        .font(.subheadline)
                        .foregroundStyle(iRelocTheme.onSurface)
                    Spacer(minLength: 4)
                    Menu {
                        ForEach(MapSource.allCases) { src in
                            Button {
                                viewModel.mapSource = src
                            } label: {
                                Label(src.title(in: strings), systemImage: viewModel.mapSource == src ? "checkmark" : "")
                            }
                        }
                    } label: {
                        menuPickerLabel(viewModel.mapSource.shortTitle(in: strings))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if viewModel.mapSource == .appleNative {
                    rowDivider

                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "square.3.layers.3d", color: iRelocTheme.primary)
                        Text(strings.tr("settings.apple_map_style"))
                            .font(.subheadline)
                            .foregroundStyle(iRelocTheme.onSurface)
                        Spacer(minLength: 4)
                        Menu {
                            ForEach(MapDisplayStyle.allCases) { s in
                                Button {
                                    viewModel.mapStyle = s
                                } label: {
                                    Label(s.title(in: strings), systemImage: viewModel.mapStyle == s ? "checkmark" : "")
                                }
                            }
                        } label: {
                            menuPickerLabel(viewModel.mapStyle.title(in: strings))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            sectionFooter(strings.tr("settings.appearance.footer"))
        }
    }

    // MARK: - Section 4: Backup & Migration

    private var backupSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(strings.tr("settings.section.backup"))

            VStack(spacing: 0) {
                Button {
                    iRelocTheme.hapticLight()
                    if let url = viewModel.exportBackupArchive() {
                        sharedFileItem = SharedFileItem(url: url)
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "square.and.arrow.up", color: iRelocTheme.primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(strings.tr("backup.action.export"))
                                .font(.subheadline)
                                .foregroundStyle(iRelocTheme.onSurface)
                            Text(strings.format("backup.export.summary", viewModel.favorites.count, viewModel.savedRoutes.count))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        }
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                rowDivider

                Button {
                    iRelocTheme.hapticLight()
                    iRelocDocumentPicker.present(kind: .backupOrGPX) { url in
                        Task { @MainActor in
                            if await viewModel.importDataFileAsync(from: url) {
                                iRelocTheme.hapticSuccess()
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "square.and.arrow.down", color: iRelocTheme.tertiary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(strings.tr("backup.action.import_any"))
                                .font(.subheadline)
                                .foregroundStyle(iRelocTheme.onSurface)
                            Text(strings.tr("backup.import.subtitle"))
                                .font(.caption)
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            sectionFooter(strings.tr("settings.backup.footer"))
        }
    }

    // MARK: - Section 5: About & Website

    private var aboutSection: some View {
        let websiteURL = RLIntegrityGuard.officialWebsiteURL()
        let websiteDisplay = RLIntegrityGuard.officialWebsiteDisplay()
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle(strings.tr("settings.section.about"))

            VStack(spacing: 0) {
                Button {
                    iRelocTheme.hapticLight()
                    if let url = websiteURL {
                        openURL(url)
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "globe", color: iRelocTheme.primary)
                        Text(strings.tr("settings.website.title"))
                            .font(.subheadline)
                            .foregroundStyle(iRelocTheme.onSurface)
                        Spacer(minLength: 4)
                        HStack(spacing: 4) {
                            Text(websiteDisplay)
                                .font(.subheadline.weight(.medium))
                                .environment(\.layoutDirection, .leftToRight)
                            Image(systemName: "arrow.up.forward")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(iRelocTheme.primary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                rowDivider

                Button {
                    guard !updateChecker.isChecking else { return }
                    iRelocTheme.hapticLight()
                    Task {
                        let result = await updateChecker.checkNow(strings: strings)
                        switch result {
                        case .updateAvailable(let release):
                            iRelocTheme.hapticSuccess()
                            presentedRelease = release
                        case .upToDate:
                            updateAlertTitle = strings.tr("settings.update.up_to_date_title")
                            updateAlertMessage = strings.format("settings.update.up_to_date_message", AppUpdateChecker.currentAppVersion)
                            showOpenReleasesInAlert = false
                            showUpdateAlert = true
                        case .noRelease:
                            updateAlertTitle = strings.tr("settings.update.error_title")
                            updateAlertMessage = strings.tr("settings.update.no_release")
                            showOpenReleasesInAlert = true
                            showUpdateAlert = true
                        case .failed(let message):
                            updateAlertTitle = strings.tr("settings.update.error_title")
                            updateAlertMessage = message
                            showOpenReleasesInAlert = true
                            showUpdateAlert = true
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "arrow.triangle.2.circlepath", color: iRelocTheme.tertiary)
                        Text(strings.tr("settings.update.title"))
                            .font(.subheadline)
                            .foregroundStyle(iRelocTheme.onSurface)
                        Spacer(minLength: 4)
                        if updateChecker.isChecking {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(strings.tr("settings.update.checking"))
                                    .font(.caption)
                                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            }
                        } else {
                            HStack(spacing: 6) {
                                Text(AppUpdateChecker.formattedVersionLabel)
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                    .environment(\.layoutDirection, .leftToRight)
                                Image(systemName: "chevron.forward")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(updateChecker.isChecking)
            }
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .onAppear {
            RLIntegrityGuard.attestAboutViewRendered(
                withWebsiteURL: websiteURL,
                displayDomain: websiteDisplay
            )
            viewModel.refreshIntegrityState()
        }
        .padding(.bottom, 16)
    }

    // MARK: - Helpers

    private var rowDivider: some View {
        Divider()
            .overlay(iRelocTheme.outlineVariant.opacity(0.35))
            .padding(.leading, 60)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.headline.weight(.semibold))
            .foregroundStyle(iRelocTheme.onSurface)
    }

    private func sectionFooter(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(iRelocTheme.onSurfaceVariant)
            .padding(.horizontal, 4)
    }

    private func menuPickerLabel(_ value: String) -> some View {
        HStack(spacing: 4) {
            Text(value)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(iRelocTheme.primary)
    }

    private func shortcutInfoRow(icon: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            SettingsIconBadge(systemName: icon, color: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurface)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
