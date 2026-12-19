import SwiftUI

struct ReleaseUpdateSheet: View {
    @Environment(\.appStrings) private var strings
    let currentVersion: String
    let release: AppReleaseInfo
    let onDownload: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    private var formattedNotes: AttributedString? {
        guard !release.body.isEmpty else { return nil }
        return try? AttributedString(
            markdown: release.body,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
    }

    var body: some View {
        ZStack {
            iRelocTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                iRelocModalHeader(title: strings.tr("settings.update.available_title"), onDismiss: { dismiss() })

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(
                                systemName: "arrow.down.circle.fill",
                                color: iRelocTheme.tertiary,
                                size: 42
                            )
                            VStack(alignment: .leading, spacing: 4) {
                                Text({
                                    if let title = release.title, !title.isEmpty {
                                        return title
                                    }
                                    return "v\(release.version)"
                                }())
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(iRelocTheme.onSurface)
                                HStack(spacing: 6) {
                                    Text("v\(currentVersion) → v\(release.version)")
                                        .font(.caption.monospacedDigit().weight(.medium))
                                        .foregroundStyle(iRelocTheme.primary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(iRelocTheme.skyBlue.opacity(0.15), in: Capsule())
                                        .environment(\.layoutDirection, .leftToRight)

                                    if let sizeText = release.formattedFileSize {
                                        Text(sizeText)
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                    }

                                    if let dateText = release.formattedPublishedDate {
                                        Text(dateText)
                                            .font(.caption)
                                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                    }
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .irelocTonalCard(cornerRadius: 18, padding: 14)

                        VStack(alignment: .leading, spacing: 8) {
                            Text(strings.tr("settings.update.notes_header"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .padding(.horizontal, 4)

                            Group {
                                if let attributed = formattedNotes {
                                    Text(attributed)
                                } else if !release.body.isEmpty {
                                    Text(release.body)
                                } else {
                                    Text(strings.tr("settings.update.notes_empty"))
                                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                }
                            }
                            .font(.subheadline)
                            .foregroundStyle(iRelocTheme.onSurface)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .irelocTonalCard(cornerRadius: 18, padding: 14)
                        }

                        VStack(spacing: 10) {
                            Button {
                                iRelocTheme.hapticLight()
                                onDownload(release.releasePageURL)
                                dismiss()
                            } label: {
                                Label(strings.tr("settings.update.download"), systemImage: "arrow.up.forward.app")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(iRelocTheme.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            Button {
                                dismiss()
                            } label: {
                                Text(strings.tr("settings.update.later"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 18)
                }
            }
        }
    }
}
