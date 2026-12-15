import CoreLocation
import SwiftUI
import UIKit

enum ManualCoordinateDatum: String, CaseIterable, Identifiable {
    case wgs84
    case gcj02
    case bd09

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .wgs84: return L10n.tr("manual.datum.wgs84.short")
        case .gcj02: return L10n.tr("manual.datum.gcj02.short")
        case .bd09: return L10n.tr("manual.datum.bd09.short")
        }
    }

    var helperText: String {
        switch self {
        case .wgs84: return L10n.tr("manual.footer.hint")
        case .gcj02: return L10n.tr("manual.footer.gcj02_hint")
        case .bd09: return L10n.tr("manual.footer.bd09_hint")
        }
    }

    func convert(_ coord: CLLocationCoordinate2D, to target: ManualCoordinateDatum) -> CLLocationCoordinate2D {
        if self == target { return coord }
        let wgs = toWGS84(coord)
        switch target {
        case .wgs84:
            return wgs
        case .gcj02:
            return CoordinateTransform.wgs84ToGCJ02(lat: wgs.latitude, lon: wgs.longitude)
        case .bd09:
            return CoordinateTransform.wgs84ToBD09(lat: wgs.latitude, lon: wgs.longitude)
        }
    }

    func toWGS84(_ coord: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        switch self {
        case .wgs84:
            return coord
        case .gcj02:
            return CoordinateTransform.gcj02ToWGS84(lat: coord.latitude, lon: coord.longitude)
        case .bd09:
            return CoordinateTransform.bd09ToWGS84(lat: coord.latitude, lon: coord.longitude)
        }
    }
}

struct ManualCoordinateSheet: View {
    private enum Field: Hashable {
        case lat, lon, alt, favorite
    }

    @ObservedObject var viewModel: iRelocViewModel
    let onApply: (CLLocationCoordinate2D) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?

    @State private var datum: ManualCoordinateDatum = .wgs84
    @State private var latText = ""
    @State private var lonText = ""
    @State private var altText = ""
    @State private var favoriteName = ""
    @State private var feedbackNotice: (message: String, isError: Bool)?
    @State private var isProgrammaticPairFill = false
    @State private var isResolvingPasteLink = false
    @State private var pasteLinkTask: Task<Void, Never>?

    private var parsedCoordinate: (lat: Double, lon: Double, alt: Double, autoAltitude: Bool)? {
        guard let lat = L10n.parseDouble(latText),
              let lon = L10n.parseDouble(lonText),
              lat.isFinite, lon.isFinite,
              (-90.0...90.0).contains(lat),
              (-180.0...180.0).contains(lon) else {
            return nil
        }
        let trimmedAlt = altText.trimmingCharacters(in: .whitespaces)
        if trimmedAlt.isEmpty {
            return (lat, lon, viewModel.inspectedLocation.altitude, true)
        }
        guard let alt = L10n.parseDouble(trimmedAlt), alt.isFinite, (-500.0...50_000.0).contains(alt) else {
            return nil
        }
        return (lat, lon, alt, false)
    }

    private var convertedPreviewText: String {
        guard let parsed = parsedCoordinate else { return "--" }
        let targetDatum: ManualCoordinateDatum = datum == .wgs84 ? .gcj02 : .wgs84
        let label = datum == .wgs84 ? "GCJ-02" : "WGS-84"
        let converted = datum.convert(
            CLLocationCoordinate2D(latitude: parsed.lat, longitude: parsed.lon),
            to: targetDatum
        )
        return String(format: "%@ ≈ %.4f, %.4f", label, converted.latitude, converted.longitude)
    }

    private var latHemisphereUnit: String {
        if let lat = L10n.parseDouble(latText), lat < 0 {
            return "°S"
        }
        return "°N"
    }

    private var lonHemisphereUnit: String {
        if let lon = L10n.parseDouble(lonText), lon < 0 {
            return "°W"
        }
        return "°E"
    }

    var body: some View {
        ZStack {
            iRelocTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                stickyHeader

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 22) {
                        coordinatesSection
                        favoriteSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 18)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .onAppear {
            datum = .wgs84
            let loc = viewModel.inspectedLocation
            latText = String(format: "%.6f", loc.latitude)
            lonText = String(format: "%.6f", loc.longitude)
            altText = String(format: "%.1f", loc.altitude)
            feedbackNotice = nil
        }
        .onDisappear {
            pasteLinkTask?.cancel()
            pasteLinkTask = nil
        }
        .irelocOnChange(of: latText) { newValue in
            guard !isProgrammaticPairFill else {
                isProgrammaticPairFill = false
                return
            }
            feedbackNotice = nil
            if newValue.contains(",") || newValue.contains("，") || newValue.contains(where: { $0.isWhitespace }) {
                _ = parseAndFillCoordinatePair(newValue)
            }
        }
        .irelocOnChange(of: lonText) { _ in
            feedbackNotice = nil
        }
        .irelocOnChange(of: altText) { _ in
            feedbackNotice = nil
        }
    }

    private var stickyHeader: some View {
        let isValid = parsedCoordinate != nil
        return iRelocModalHeader(title: L10n.tr("manual.title"), onDismiss: { dismiss() }) {
            Button {
                applyCoordinates()
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isValid ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant.opacity(0.45))
                    .frame(width: 40, height: 40)
                    .background {
                        if isValid {
                            Circle()
                                .fill(.ultraThinMaterial)
                                .overlay(Circle().fill(iRelocTheme.liquidGlassFill))
                        } else {
                            Circle()
                                .fill(.regularMaterial)
                                .overlay(Circle().fill(iRelocTheme.pillGlassTint))
                        }
                    }
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isValid
                                    ? iRelocTheme.cobaltBlue.opacity(0.42)
                                    : iRelocTheme.outlineVariant.opacity(0.45),
                                lineWidth: 0.9
                            )
                    )
                    .shadow(
                        color: isValid ? iRelocTheme.cobaltBlue.opacity(0.10) : .clear,
                        radius: 6,
                        y: 2
                    )
                    .animation(.easeInOut(duration: 0.20), value: isValid)
            }
            .buttonStyle(.plain)
            .disabled(!isValid)
            .accessibilityLabel(L10n.tr("common.apply"))
        }
    }

    private var coordinatesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L10n.tr("manual.section.header"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)

                Spacer()

                HStack(spacing: 6) {
                    Button {
                        handleSmartPaste()
                    } label: {
                        HStack(spacing: 4) {
                            if isResolvingPasteLink {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "doc.on.clipboard")
                                    .font(.caption2.weight(.semibold))
                            }
                            Text(L10n.tr("manual.smart_paste"))
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(iRelocTheme.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background {
                            Capsule()
                                .fill(iRelocTheme.surfaceLowest.opacity(0.75))
                        }
                        .overlay(
                            Capsule()
                                .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isResolvingPasteLink)

                    Button {
                        swapLatAndLon()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.caption2.weight(.semibold))
                            Text(L10n.tr("manual.swap"))
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background {
                            Capsule()
                                .fill(iRelocTheme.surfaceLowest.opacity(0.75))
                        }
                        .overlay(
                            Capsule()
                                .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.tr("manual.swap"))
                }
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    ForEach(ManualCoordinateDatum.allCases) { item in
                        let selected = datum == item
                        Button {
                            selectDatum(item)
                        } label: {
                            Text(item.shortTitle)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background {
                                    if selected {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(iRelocTheme.surfaceLowest)
                                            .shadow(color: Color.black.opacity(0.06), radius: 2, y: 1)
                                    }
                                }
                                .foregroundStyle(selected ? iRelocTheme.onSurface : iRelocTheme.onSurfaceVariant)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(iRelocTheme.cardSurface)
                )
                .padding(8)

                Rectangle()
                    .fill(iRelocTheme.outlineVariant.opacity(0.35))
                    .frame(height: 0.5)

                coordinateInputRow(
                    label: L10n.tr("manual.lat.label"),
                    placeholder: L10n.tr("manual.lat.smart_placeholder"),
                    text: $latText,
                    unit: latHemisphereUnit,
                    field: .lat
                )

                Rectangle()
                    .fill(iRelocTheme.outlineVariant.opacity(0.35))
                    .frame(height: 0.5)

                coordinateInputRow(
                    label: L10n.tr("manual.lon.label"),
                    placeholder: L10n.tr("manual.lon.range_placeholder"),
                    text: $lonText,
                    unit: lonHemisphereUnit,
                    field: .lon
                )

                Rectangle()
                    .fill(iRelocTheme.outlineVariant.opacity(0.35))
                    .frame(height: 0.5)

                coordinateInputRow(
                    label: L10n.tr("manual.alt.label"),
                    placeholder: L10n.tr("manual.alt.auto_placeholder"),
                    text: $altText,
                    unit: "m",
                    field: .alt
                )
            }
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(iRelocTheme.surfaceLowest)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
            )
            .shadow(color: Color.black.opacity(0.04), radius: 6, y: 2)

            VStack(alignment: .leading, spacing: 8) {
                Text(datum.helperText)
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)

                validationStatusChip
            }
            .padding(.horizontal, 4)
        }
    }

    private func coordinateInputRow(
        label: String,
        placeholder: String,
        text: Binding<String>,
        unit: String,
        field: Field
    ) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .frame(width: 48, alignment: .leading)

            TextField(placeholder, text: text)
                .font(.subheadline.monospaced().monospacedDigit())
                .foregroundStyle(iRelocTheme.onSurface)
                .keyboardType(.numbersAndPunctuation)
                .environment(\.layoutDirection, .leftToRight)
                .focused($focusedField, equals: field)

            Text(unit)
                .font(.caption.weight(.medium))
                .foregroundStyle(iRelocTheme.onSurfaceVariant)

            if !text.wrappedValue.isEmpty {
                Button {
                    text.wrappedValue = ""
                    focusedField = field
                    feedbackNotice = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        .frame(width: 24, height: 24)
                        .background(iRelocTheme.cardSurface, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var validationStatusChip: some View {
        let hasError: Bool
        let message: String
        if let notice = feedbackNotice {
            hasError = notice.isError
            message = notice.message
        } else if parsedCoordinate != nil {
            hasError = false
            message = L10n.tr("manual.valid.ok")
        } else {
            hasError = true
            message = L10n.tr("manual.valid.invalid")
        }

        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: hasError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(hasError ? iRelocTheme.crimson : iRelocTheme.routeGreen)
                Text(message)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurface)
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            Text(convertedPreviewText)
                .font(.caption.monospaced().monospacedDigit())
                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                .environment(\.layoutDirection, .leftToRight)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(iRelocTheme.cardSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(iRelocTheme.outlineVariant.opacity(0.40), lineWidth: 0.8)
        )
    }

    private var favoriteSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.tr("manual.favorite.header"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                Spacer()
                Text(L10n.tr("manual.favorite.auto_hint"))
                    .font(.caption)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
            }
            .padding(.horizontal, 4)

            HStack(spacing: 12) {
                Image(systemName: "bookmark.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(iRelocTheme.primary)

                TextField(L10n.tr("manual.favorite.example_placeholder"), text: $favoriteName)
                    .font(.subheadline)
                    .foregroundStyle(iRelocTheme.onSurface)
                    .focused($focusedField, equals: .favorite)

                if !favoriteName.isEmpty {
                    Button {
                        favoriteName = ""
                        focusedField = .favorite
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            .frame(width: 24, height: 24)
                            .background(iRelocTheme.cardSurface, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(iRelocTheme.surfaceLowest)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.85)
            )
            .shadow(color: Color.black.opacity(0.04), radius: 6, y: 2)
        }
    }

    private func selectDatum(_ nextDatum: ManualCoordinateDatum) {
        guard nextDatum != datum else { return }
        iRelocTheme.hapticLight()
        if let lat = L10n.parseDouble(latText),
           let lon = L10n.parseDouble(lonText),
           lat.isFinite, lon.isFinite,
           (-90.0...90.0).contains(lat),
           (-180.0...180.0).contains(lon) {
            let converted = datum.convert(
                CLLocationCoordinate2D(latitude: lat, longitude: lon),
                to: nextDatum
            )
            let newLat = String(format: "%.6f", converted.latitude)
            let newLon = String(format: "%.6f", converted.longitude)
            isProgrammaticPairFill = (newLat != latText)
            latText = newLat
            lonText = newLon
        }
        withAnimation(.easeInOut(duration: 0.16)) {
            datum = nextDatum
        }
        feedbackNotice = nil
    }

    private func swapLatAndLon() {
        iRelocTheme.hapticLight()
        let prevLat = latText
        let newLat = lonText
        isProgrammaticPairFill = (newLat != latText)
        latText = newLat
        lonText = prevLat
        feedbackNotice = nil
    }

    private func handleSmartPaste() {
        guard let raw = UIPasteboard.general.string else {
            iRelocTheme.hapticLight()
            feedbackNotice = (L10n.tr("manual.valid.clipboard_empty"), true)
            return
        }
        if let linkURL = MapShareLinkResolver.extractSupportedURL(from: raw) {
            if let direct = MapShareLinkResolver.parseDirect(url: linkURL) {
                applyResolvedMapLinkResult(direct)
                return
            }
            pasteLinkTask?.cancel()
            isResolvingPasteLink = true
            feedbackNotice = (L10n.tr("search.map_link.resolving"), false)
            pasteLinkTask = Task { @MainActor in
                defer { isResolvingPasteLink = false }
                let resolution = await MapShareLinkResolver.resolve(text: raw)
                guard !Task.isCancelled else { return }
                if case .place(let result) = resolution {
                    applyResolvedMapLinkResult(result)
                } else {
                    iRelocTheme.hapticLight()
                    feedbackNotice = (L10n.tr("search.map_link.error"), true)
                }
            }
            return
        }
        if parseAndFillCoordinatePair(raw) {
            iRelocTheme.hapticSuccess()
            feedbackNotice = (L10n.tr("manual.valid.pasted"), false)
        } else {
            iRelocTheme.hapticLight()
            feedbackNotice = (L10n.tr("manual.valid.clipboard_empty"), true)
        }
    }

    private func applyResolvedMapLinkResult(_ result: PlaceSearchResult) {
        let converted = ManualCoordinateDatum.wgs84.convert(result.coordinate, to: datum)
        let newLat = String(format: "%.6f", converted.latitude)
        isProgrammaticPairFill = (newLat != latText)
        latText = newLat
        lonText = String(format: "%.6f", converted.longitude)
        if favoriteName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !result.name.isEmpty,
           !result.name.contains(",") {
            favoriteName = result.name
        }
        iRelocTheme.hapticSuccess()
        feedbackNotice = (L10n.tr("manual.valid.pasted"), false)
    }

    private func parseAndFillCoordinatePair(_ raw: String) -> Bool {
        let normalized = L10n.normalizeNumericString(raw)
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "،", with: ",")
        let nsRange = NSRange(normalized.startIndex..., in: normalized)
        let pattern = #"([NSEWnsew])?\s*([+-]?\d+(?:\.\d+)?)\s*(?:°|deg)?\s*([NSEWnsew])?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return false
        }
        let matches = regex.matches(in: normalized, range: nsRange)
        struct ParsedToken {
            var value: Double
            var hemisphere: Character?
        }
        var tokens: [ParsedToken] = []
        tokens.reserveCapacity(matches.count)
        for match in matches {
            guard let numRange = Range(match.range(at: 2), in: normalized),
                  let val = Double(normalized[numRange]),
                  val.isFinite else {
                continue
            }
            let prefixChar = Range(match.range(at: 1), in: normalized).flatMap { normalized[$0].uppercased().first }
            let suffixChar = Range(match.range(at: 3), in: normalized).flatMap { normalized[$0].uppercased().first }
            let hemi = suffixChar ?? prefixChar
            var signed = val
            if hemi == "S" || hemi == "W" {
                signed = -abs(val)
            } else if hemi == "N" || hemi == "E" {
                signed = abs(val)
            }
            tokens.append(ParsedToken(value: signed, hemisphere: hemi))
        }
        guard tokens.count >= 2 else { return false }

        var a = tokens[0].value
        var b = tokens[1].value
        let h0 = tokens[0].hemisphere
        let h1 = tokens[1].hemisphere
        let firstIsLon = (h0 == "E" || h0 == "W") && (h1 == "N" || h1 == "S" || h1 == nil)
        let secondIsLat = (h1 == "N" || h1 == "S") && (h0 == "E" || h0 == "W" || h0 == nil)
        if firstIsLon || secondIsLat || (h0 == nil && h1 == nil && abs(a) > 90.0 && abs(b) <= 90.0) {
            swap(&a, &b)
        }
        guard (-90.0...90.0).contains(a), (-180.0...180.0).contains(b) else {
            return false
        }

        let newLat = String(format: "%.6f", a)
        isProgrammaticPairFill = (newLat != latText)
        latText = newLat
        lonText = String(format: "%.6f", b)
        if tokens.count >= 3, (-500.0...50_000.0).contains(tokens[2].value) {
            altText = String(format: "%.1f", tokens[2].value)
        }
        return true
    }

    private func applyCoordinates() {
        guard let parsed = parsedCoordinate else { return }
        iRelocTheme.hapticMedium()
        let wgs = datum.toWGS84(CLLocationCoordinate2D(latitude: parsed.lat, longitude: parsed.lon))
        let trimmedName = favoriteName.trimmingCharacters(in: .whitespaces)
        if viewModel.controlMode == .route && !viewModel.isRouteSessionActive {
            if viewModel.routeCreationMode == .freehand {
                onApply(viewModel.toMapCoordinate(wgs))
            } else {
                let wpName = trimmedName.isEmpty
                    ? String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
                    : trimmedName
                viewModel.addRouteWaypointWGS(
                    RoutePoint(latitude: wgs.latitude, longitude: wgs.longitude, altitude: parsed.alt),
                    name: wpName
                )
                if let last = viewModel.routeMapWaypointCoordinates.last {
                    onApply(last)
                }
            }
            if !trimmedName.isEmpty {
                let fav = FavoriteLocation(
                    name: trimmedName,
                    latitude: wgs.latitude,
                    longitude: wgs.longitude,
                    altitude: parsed.alt
                )
                viewModel.favorites.insert(fav, at: 0)
                viewModel.store.saveFavorites(viewModel.favorites)
                iRelocAppShortcuts.updateAppShortcutParameters()
            }
        } else if viewModel.isJoystickSessionActive || viewModel.isRouteSessionActive {
            onApply(viewModel.toMapCoordinate(wgs))
        } else {
            viewModel.selectWGSLocation(
                TargetLocation(latitude: wgs.latitude, longitude: wgs.longitude, altitude: parsed.alt),
                name: trimmedName.isEmpty ? nil : trimmedName,
                resolveAltitude: parsed.autoAltitude
            )
            if !trimmedName.isEmpty {
                viewModel.saveCurrentAsFavorite(name: trimmedName)
            }
            onApply(viewModel.pendingMapCoordinate ?? viewModel.activeMapCoordinate)
        }
        dismiss()
    }
}

struct SharedFileItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
