import SwiftUI
import UIKit

/// Sheet presenting safe anti-snapback proxy rules (gs-loc only, preserving Apple Maps) for Surge / Shadowrocket / Loon / Clash.
struct AntiSnapbackRulesSheet: View {
    @Environment(\.appStrings) private var strings
    @Environment(\.dismiss) private var dismiss
    @State private var selectedFormat: ProxyRuleFormat = .surge
    @State private var copiedToast = false
    @State private var copiedToastTask: Task<Void, Never>?
    @State private var sharedFileItem: SharedFileItem?
    @State private var exportError: String?

    var body: some View {
        ZStack {
            iRelocTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                stickyHeader

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        overviewCard
                        clientSwitcherSection
                        ruleSnippetSection
                        safetyChecklistSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                }

                stickyFooter
            }
        }
        .sheet(item: $sharedFileItem) { item in
            ActivityShareSheet(url: item.url)
        }
        .alert(strings.tr("common.alert.title"), isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button(strings.tr("common.ok"), role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    // MARK: - Sticky Header

    private var stickyHeader: some View {
        iRelocModalHeader(title: strings.tr("proxy_rules.title"), onDismiss: { dismiss() }) {
            MapHUDIconButton(systemName: "square.and.arrow.up") {
                exportCurrentRules()
            }
            .accessibilityLabel(strings.tr("proxy_rules.export_file_short"))
        }
    }

    // MARK: - Overview Card

    private var overviewCard: some View {
        HStack(alignment: .top, spacing: 12) {
            SettingsIconBadge(systemName: "lock.shield.fill", color: iRelocTheme.primary, size: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(strings.tr("proxy_rules.intro.title"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                Text(strings.tr("proxy_rules.intro.body"))
                    .font(.subheadline)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
            }
        }
        .irelocTonalCard(cornerRadius: 18, padding: 16)
    }

    // MARK: - Client Switcher

    private var clientSwitcherSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(strings.tr("proxy_rules.format.header"))
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                Spacer()
                Text(strings.tr("proxy_rules.format.label"))
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
            }

            HStack(spacing: 4) {
                ForEach(ProxyRuleFormat.allCases) { format in
                    let active = selectedFormat == format
                    Button {
                        iRelocTheme.hapticLight()
                        withAnimation(.easeInOut(duration: 0.15)) {
                            selectedFormat = format
                        }
                    } label: {
                        Text(shortFormatLabel(format))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                active ? iRelocTheme.surfaceLowest : Color.clear,
                                in: Capsule()
                            )
                            .shadow(color: active ? Color.black.opacity(0.06) : .clear, radius: 3, y: 1)
                            .foregroundStyle(active ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(4)
            .background(iRelocTheme.cardSurface, in: Capsule())
        }
    }

    // MARK: - Rule Snippet Card

    private var ruleSnippetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(strings.tr("proxy_rules.snippet.header"))
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                Spacer()

                Button {
                    exportCurrentRules()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption2.weight(.semibold))
                        Text(strings.tr("proxy_rules.export_file_short"))
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
                }
                .buttonStyle(.plain)

                Button {
                    copyCurrentRules()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedToast ? "checkmark" : "doc.on.doc")
                            .font(.caption2.weight(.semibold))
                        Text(copiedToast ? strings.tr("proxy_rules.copied") : strings.tr("proxy_rules.copy_short"))
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(copiedToast ? iRelocTheme.tertiary : iRelocTheme.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }

            Text(selectedFormat.content)
                .font(.caption.monospaced())
                .foregroundStyle(iRelocTheme.onSurface)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.layoutDirection, .leftToRight)
                .irelocTonalCard(cornerRadius: 18, padding: 16)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(iRelocTheme.outlineVariant.opacity(0.40), lineWidth: 0.8)
                )
        }
    }

    // MARK: - Safety Checklist

    private var safetyChecklistSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(strings.tr("proxy_rules.checklist.header"))
                .font(.headline.weight(.semibold))
                .foregroundStyle(iRelocTheme.onSurface)

            VStack(spacing: 0) {
                checklistRow(strings.tr("proxy_rules.checklist.tiles"))
                Divider().overlay(iRelocTheme.outlineVariant.opacity(0.35)).padding(.leading, 48)
                checklistRow(strings.tr("proxy_rules.checklist.search"))
                Divider().overlay(iRelocTheme.outlineVariant.opacity(0.35)).padding(.leading, 48)
                checklistRow(strings.tr("proxy_rules.checklist.block"))
            }
            .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            Text(strings.tr("proxy_rules.warning.footer"))
                .font(.caption)
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .padding(.horizontal, 4)
        }
    }

    private func checklistRow(_ title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(iRelocTheme.tertiary)
            Text(title)
                .font(.subheadline)
                .foregroundStyle(iRelocTheme.onSurface)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Sticky Footer

    private var stickyFooter: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(iRelocTheme.outlineVariant.opacity(0.4))
                .frame(height: 0.5)

            iRelocLiquidGlassButton(
                title: copiedToast
                    ? strings.tr("proxy_rules.copied")
                    : strings.format("proxy_rules.copy_client_cta", shortFormatLabel(selectedFormat)),
                systemImage: copiedToast ? "checkmark.circle.fill" : "doc.on.doc"
            ) {
                copyCurrentRules()
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(iRelocTheme.headerSurface)
        }
    }

    private func shortFormatLabel(_ format: ProxyRuleFormat) -> String {
        switch format {
        case .surge: return "Surge"
        case .shadowrocket: return "Shadowrocket"
        case .loon: return "Loon"
        case .clash: return "Clash"
        }
    }

    private func exportCurrentRules() {
        iRelocTheme.hapticLight()
        do {
            let url = try selectedFormat.writeTemporaryFile()
            sharedFileItem = SharedFileItem(url: url)
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func copyCurrentRules() {
        UIPasteboard.general.string = selectedFormat.content
        iRelocTheme.hapticSuccess()
        copiedToast = true
        copiedToastTask?.cancel()
        copiedToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            copiedToast = false
        }
    }
}
