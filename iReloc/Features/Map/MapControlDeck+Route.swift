import GeoKit
import SwiftUI

extension MapControlDeck {
    var compactFreehandDrawingCard: some View {
        let hasDrawn = viewModel.plannedRoutePoints.count >= 2
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    hasDrawn
                        ? strings.format("route.freehand.drawn_distance", RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))
                        : strings.tr("route.freehand.drawing_title")
                )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(iRelocTheme.onSurface)
                    .monospacedDigit()
                    .lineLimit(1)
                Text(
                    hasDrawn
                        ? strings.tr("route.freehand.continue_subtitle")
                        : strings.tr("route.freehand.drawing_subtitle")
                )
                    .font(.caption2)
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if viewModel.canUndoFreehandRoute {
                routeMiniIconButton("arrow.uturn.backward", accessibilityLabel: strings.tr("accessibility.undo")) {
                    viewModel.undoLastRouteWaypoint()
                }
            }
            if hasDrawn {
                routeMiniIconButton("arrow.counterclockwise", accessibilityLabel: strings.tr("route.freehand.redraw")) {
                    viewModel.resetFreehandStrokeForRedraw()
                }
            }
            Button(hasDrawn ? strings.tr("route.freehand.done") : strings.tr("route.freehand.stop_draw")) {
                iRelocTheme.hapticLight()
                viewModel.cancelFreehandDrawing()
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                hasDrawn ? iRelocTheme.routeGreen.opacity(0.16) : iRelocTheme.cardSurface,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    hasDrawn ? iRelocTheme.routeGreen.opacity(0.35) : iRelocTheme.outlineVariant.opacity(0.55),
                    lineWidth: 0.85
                )
            )
            .foregroundStyle(hasDrawn ? iRelocTheme.tertiary : iRelocTheme.onSurface)
            .buttonStyle(.plain)
        }
        .irelocGlassCard(cornerRadius: 24, padding: 14)
    }

    // MARK: - Bottom Trajectory / Route Control Card

    @ViewBuilder
    var routeControlCard: some View {
        let cardInner = VStack(alignment: .leading, spacing: isBottomDeckCollapsed ? 10 : 12) {
            sheetGrabber

            if !isBottomDeckCollapsed {
                modeTogglePill

                if !viewModel.isRouteSessionActive {
                    // Sub-mode Switcher: Centered-Pill Underline Tabs (Road | Freehand)
                    HStack(spacing: 0) {
                        ForEach(RouteCreationMode.allCases) { mode in
                            let selected = viewModel.routeCreationMode == mode
                            Button {
                                iRelocTheme.hapticLight()
                                selectedWaypointIndex = nil
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    viewModel.routeCreationMode = mode
                                }
                            } label: {
                                VStack(spacing: 7) {
                                    HStack(spacing: 5) {
                                        Image(systemName: mode.systemImage)
                                            .font(.system(size: 13, weight: .semibold))
                                        Text(mode.title(in: strings))
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(selected ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)

                                    Capsule()
                                        .fill(iRelocTheme.cobaltBlue)
                                        .frame(width: 32, height: 2)
                                        .opacity(selected ? 1 : 0)
                                }
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(iRelocTheme.outlineVariant.opacity(0.40))
                            .frame(height: 0.5)
                    }
                }

                // Route Summary & Quick Actions
                HStack(alignment: .center, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill((viewModel.isRouteSessionActive ? iRelocTheme.routeGreen : iRelocTheme.skyBlue).opacity(0.15))
                            .frame(width: 36, height: 36)
                        if viewModel.isPlanningRoute {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: viewModel.isRouteSessionActive ? viewModel.routePreset.systemImage : viewModel.routeCreationMode.systemImage)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(viewModel.isRouteSessionActive ? iRelocTheme.tertiary : iRelocTheme.primary)
                        }
                    }

                    TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(routeHeaderTitle(progress: telemetry.trajectoryProgress))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(iRelocTheme.onSurface)
                                .lineLimit(1)
                            Text(routeHeaderSubtitle(progress: telemetry.trajectoryProgress))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    if !viewModel.isRouteSessionActive {
                        HStack(spacing: 6) {
                            if viewModel.plannedRoutePoints.count >= 2 && !viewModel.isPlanningRoute {
                                routeMiniIconButton(
                                    viewModel.activeSavedRouteID != nil ? "star.fill" : "star",
                                    tint: viewModel.activeSavedRouteID != nil ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant,
                                    accessibilityLabel: strings.tr("accessibility.save_route")
                                ) {
                                    saveRouteName = defaultRouteSaveName
                                    showSaveRouteAlert = true
                                }
                            }
                            if !viewModel.routeWaypoints.isEmpty || viewModel.plannedRoutePoints.count >= 2 {
                                routeMiniIconButton("arrow.uturn.backward", accessibilityLabel: strings.tr("accessibility.undo")) {
                                    selectedWaypointIndex = nil
                                    viewModel.undoLastRouteWaypoint()
                                }
                                Menu {
                                    if viewModel.plannedRoutePoints.count >= 2 || viewModel.routeWaypoints.count >= 2 {
                                        Button {
                                            iRelocTheme.hapticLight()
                                            selectedWaypointIndex = nil
                                            viewModel.reverseRouteWaypoints()
                                        } label: {
                                            Label(strings.tr("route.action.reverse"), systemImage: "arrow.up.arrow.down")
                                        }
                                    }
                                    if viewModel.plannedRoutePoints.count >= 2 && !viewModel.isPlanningRoute {
                                        Button {
                                            saveRouteName = defaultRouteSaveName
                                            showSaveRouteAlert = true
                                        } label: {
                                            Label(strings.tr("route.save.title"), systemImage: "star")
                                        }
                                        Button {
                                            if let url = viewModel.exportCurrentRouteToGPX(suggestedName: defaultRouteSaveName) {
                                                onShare(url)
                                            }
                                        } label: {
                                            Label(strings.tr("gpx.action.export"), systemImage: "square.and.arrow.up")
                                        }
                                    }
                                    Button {
                                        presentGPXImporter()
                                    } label: {
                                        Label(strings.tr("gpx.action.import"), systemImage: "square.and.arrow.down")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        iRelocTheme.hapticMedium()
                                        selectedWaypointIndex = nil
                                        viewModel.clearRoute()
                                    } label: {
                                        Label(strings.tr("common.clear"), systemImage: "trash")
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                        .frame(width: 32, height: 32)
                                        .background(iRelocTheme.cardSurface, in: Circle())
                                        .overlay(
                                            Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.8)
                                        )
                                }
                                .tint(iRelocTheme.onSurface)
                            }
                        }
                    }
                }

                if !viewModel.isRouteSessionActive {
                    if viewModel.routeCreationMode == .road {
                        routeWaypointListSection
                    } else {
                        routeFreehandStatusBox
                    }
                }

                if let notice = viewModel.routePlanningNotice, !viewModel.isRouteSessionActive {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(iRelocTheme.amberSolid)
                        Text(notice)
                            .font(.caption2)
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                            .lineLimit(2)
                    }
                }

                if viewModel.isRouteSessionActive, viewModel.trajectoryProgress != nil {
                    TelemetryObserved(telemetryStore: viewModel.telemetryStore) { telemetry in
                        if let prog = telemetry.trajectoryProgress {
                            VStack(alignment: .leading, spacing: 8) {
                                ProgressView(value: prog.progress)
                                    .tint(prog.isPaused ? iRelocTheme.amberSolid : iRelocTheme.routeGreen)

                                routeSpeedControlRow(liveSpeedMps: prog.currentSpeedMps)
                            }
                        }
                    }
                } else {
                    travelModeChipRow(selectedPreset: viewModel.routePreset) { preset in
                        viewModel.routePreset = preset
                    }

                    routeSpeedControlRow(liveSpeedMps: nil)

                    // Loop Mode Radio + Realistic Motion Pill
                    HStack(spacing: 6) {
                        ForEach(RouteLoopMode.allCases) { loop in
                            let selected = viewModel.routeLoopMode == loop
                            Button {
                                iRelocTheme.hapticLight()
                                viewModel.routeLoopMode = loop
                            } label: {
                                Text(loop.title(in: strings))
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5)
                                    .background(
                                        selected ? iRelocTheme.skyBlue.opacity(0.12) : Color.clear,
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(
                                            selected ? iRelocTheme.cobaltBlue : iRelocTheme.outlineVariant.opacity(0.60),
                                            lineWidth: 0.9
                                        )
                                    )
                                    .foregroundStyle(selected ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer(minLength: 4)

                        if let distMeters = viewModel.distanceFromRealLocationMeters {
                            distanceFromRealPill(distMeters)
                        }

                        Button {
                            iRelocTheme.hapticLight()
                            viewModel.routeRealisticMotionEnabled.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 10, weight: .bold))
                                Text(strings.tr("route.realistic.short"))
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                viewModel.routeRealisticMotionEnabled ? iRelocTheme.skyBlue.opacity(0.12) : iRelocTheme.cardSurface.opacity(0.6),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    viewModel.routeRealisticMotionEnabled ? iRelocTheme.cobaltBlue : iRelocTheme.outlineVariant.opacity(0.60),
                                    lineWidth: 0.9
                                )
                            )
                            .foregroundStyle(viewModel.routeRealisticMotionEnabled ? iRelocTheme.primary : iRelocTheme.onSurfaceVariant)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            sharedSessionStatusBanners(
                showDistantWarning: !isBottomDeckCollapsed && viewModel.plannedRoutePoints.count >= 2
            )

            let isPaused = viewModel.trajectoryProgress?.isPaused ?? false
            iRelocSessionActionContainer(isRunning: viewModel.isRouteSessionActive) {
                if viewModel.isRouteSessionActive {
                    iRelocLiquidGlassButton(
                        title: isPaused ? strings.tr("route.button.resume") : strings.tr("route.button.pause"),
                        systemImage: isPaused ? "play.fill" : "pause.fill"
                    ) {
                        viewModel.toggleTrajectoryPause()
                    }
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .opacity
                        )
                    )
                }
                iRelocLiquidGlassButton(
                    title: viewModel.isRouteSessionActive
                        ? strings.tr("map.button.stop_restore")
                        : (viewModel.routeCreationMode == .freehand
                            ? strings.tr("route.freehand.start_sim")
                            : strings.tr("route.button.start")),
                    systemImage: viewModel.isRouteSessionActive ? "stop.circle.fill" : "play.fill",
                    destructive: viewModel.isRouteSessionActive,
                    disabled: !viewModel.isRouteSessionActive && !viewModel.canStartRouteSession,
                    isBreathing: viewModel.isRouteSessionActive && !isPaused
                ) {
                    if viewModel.isRouteSessionActive {
                        showStopConfirm = true
                    } else {
                        viewModel.startRouteSession()
                    }
                }
            }
        }
        if verticalSizeClass == .compact && !isBottomDeckCollapsed {
            ScrollView(.vertical, showsIndicators: false) {
                cardInner
            }
            .frame(maxHeight: 240)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 16)
            .irelocGlassCard(cornerRadius: 28, padding: 0)
        } else {
            cardInner
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, isBottomDeckCollapsed ? 14 : 18)
                .irelocGlassCard(cornerRadius: 28, padding: 0)
                .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .gesture(bottomDeckDragGesture)
        }
    }

    // MARK: - Route Waypoint Nodes List & Freehand Status

    private var routeWaypointListSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(strings.tr("route.nodes.header"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)

                Spacer()

                Button {
                    selectedWaypointIndex = nil
                    onSearch(.addWaypoint)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(iRelocTheme.primary)
                        Text(strings.tr("route.nodes.add"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(iRelocTheme.onSurface)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    iRelocTheme.hapticLight()
                    presentGPXImporter()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(strings.tr("gpx.action.import_short"))
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(iRelocTheme.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(iRelocTheme.skyBlue.opacity(0.12), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(iRelocTheme.cobaltBlue.opacity(0.25), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
            }

            if viewModel.routeWaypoints.isEmpty {
                Button {
                    selectedWaypointIndex = nil
                    onSearch(.addWaypoint)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(iRelocTheme.primary)
                        Text(strings.tr("route.nodes.empty_hint"))
                            .font(.caption)
                            .foregroundStyle(iRelocTheme.onSurfaceVariant)
                        Spacer()
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(iRelocTheme.primary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(iRelocTheme.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                let rowsContent = VStack(spacing: 6) {
                    ForEach(Array(viewModel.routeWaypoints.enumerated()), id: \.element.id) { idx, wp in
                        waypointNodeRow(index: idx, waypoint: wp, total: viewModel.routeWaypoints.count)
                    }
                }
                if viewModel.routeWaypoints.count > 3 {
                    ScrollView(.vertical, showsIndicators: false) {
                        rowsContent
                    }
                    .frame(maxHeight: 146)
                } else {
                    rowsContent
                }
            }
        }
    }

    private func waypointNodeRow(index: Int, waypoint: RouteWaypoint, total: Int) -> some View {
        let isStart = index == 0
        let isEnd = total >= 2 && index == total - 1
        let dotColor: Color = isStart ? iRelocTheme.routeGreen : (isEnd ? iRelocTheme.cobaltBlue : iRelocTheme.routeCyan)
        let rolePrefix: String = {
            if isStart { return strings.tr("route.pin.start") }
            if isEnd { return strings.tr("route.pin.end") }
            return strings.format("route.pin.via", index)
        }()
        let isSelected = selectedWaypointIndex == index

        return HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 9, height: 9)

            Text("\(rolePrefix) · \(waypoint.name)")
                .font(.subheadline)
                .foregroundStyle(isSelected ? iRelocTheme.primary : iRelocTheme.onSurface)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            if total >= 2 {
                HStack(spacing: 0) {
                    if index > 0 {
                        Button {
                            iRelocTheme.hapticLight()
                            selectedWaypointIndex = nil
                            viewModel.moveRouteWaypoints(fromOffsets: IndexSet(integer: index), toOffset: index - 1)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .frame(width: 30, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(strings.tr("accessibility.move_up"))
                    }
                    if index < total - 1 {
                        Button {
                            iRelocTheme.hapticLight()
                            selectedWaypointIndex = nil
                            viewModel.moveRouteWaypoints(fromOffsets: IndexSet(integer: index), toOffset: index + 2)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(iRelocTheme.onSurfaceVariant)
                                .frame(width: 30, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(strings.tr("accessibility.move_down"))
                    }
                }
            }

            Button {
                iRelocTheme.hapticLight()
                if selectedWaypointIndex == index {
                    selectedWaypointIndex = nil
                }
                viewModel.removeRouteWaypoint(at: index)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(strings.tr("common.delete"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            isSelected ? iRelocTheme.skyBlue.opacity(0.14) : iRelocTheme.cardSurface,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isSelected ? iRelocTheme.cobaltBlue : Color.clear,
                    lineWidth: 1.2
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            iRelocTheme.hapticLight()
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedWaypointIndex = index
            }
            onSearch(.replaceWaypoint(index: index, currentName: waypoint.name))
        }
    }

    private var routeFreehandStatusBox: some View {
        let hasDrawn = viewModel.plannedRoutePoints.count >= 2 && !viewModel.isFreehandDrawing
        return HStack(spacing: 8) {
            Image(systemName: hasDrawn ? "checkmark.circle.fill" : "scribble.variable")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(hasDrawn ? iRelocTheme.routeGreen : iRelocTheme.primary)

            Text(
                hasDrawn
                    ? strings.tr("route.freehand.drawn_compact")
                    : strings.tr("route.freehand.empty_title")
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(iRelocTheme.onSurface)
            .lineLimit(1)

            Spacer(minLength: 4)

            if viewModel.canContinueFreehandRoute && !viewModel.isFreehandDrawing {
                Button {
                    iRelocTheme.hapticLight()
                    viewModel.beginFreehandDrawing(append: true)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "pencil")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(iRelocTheme.primary)
                        Text(strings.tr("route.freehand.continue"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(iRelocTheme.onSurface)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
            }

            Button {
                iRelocTheme.hapticLight()
                if viewModel.isFreehandDrawing {
                    viewModel.cancelFreehandDrawing()
                } else {
                    viewModel.beginFreehandDrawing(append: false)
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: viewModel.isFreehandDrawing ? "xmark" : (hasDrawn ? "arrow.counterclockwise" : "pencil"))
                        .font(.system(size: 10, weight: .semibold))
                    Text(
                        viewModel.isFreehandDrawing
                            ? strings.tr("route.freehand.stop_draw")
                            : (hasDrawn ? strings.tr("route.freehand.redraw") : strings.tr("route.freehand.start_draw"))
                    )
                    .font(.caption.weight(.medium))
                }
                .foregroundStyle(hasDrawn ? iRelocTheme.onSurfaceVariant : iRelocTheme.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(iRelocTheme.surfaceLowest, in: Capsule())
                .overlay(Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
        }
        .irelocTonalCard(cornerRadius: 16, padding: 12)
    }

    private func routeMiniIconButton(_ systemName: String, tint: Color = iRelocTheme.onSurfaceVariant, accessibilityLabel: String? = nil, action: @escaping () -> Void) -> some View {
        Button {
            iRelocTheme.hapticLight()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(iRelocTheme.cardSurface, in: Circle())
                .overlay(Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.50), lineWidth: 0.8))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel ?? systemName)
    }

    private func routeSpeedControlRow(liveSpeedMps: Double?) -> some View {
        let preset = viewModel.routePreset
        let isPaceMode = preset.usesPaceControl
        let displayValue: String = {
            if let liveMps = liveSpeedMps {
                return liveSpeedLabel(liveMps)
            }
            if isPaceMode, let pace = RouteGeometry.formatPacePerKm(viewModel.routeSpeedMps) {
                return pace
            }
            return RouteGeometry.formatSpeedKmh(viewModel.routeSpeedMps)
        }()
        let isExpanded = liveSpeedMps != nil || isRouteSpeedDrawerExpanded

        return VStack(spacing: 8) {
            HStack(spacing: 6) {
                if liveSpeedMps != nil {
                    Image(systemName: "speedometer")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iRelocTheme.tertiary)
                }
                Text(liveSpeedMps != nil ? strings.tr("route.speed.live_label") : strings.tr("route.pace.title_compact"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(iRelocTheme.onSurfaceVariant)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    iRelocTheme.hapticLight()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        isRouteSpeedDrawerExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(displayValue)
                            .font(.caption.monospaced().monospacedDigit())
                            .foregroundStyle(iRelocTheme.primary)
                            .lineLimit(1)
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(iRelocTheme.primary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(iRelocTheme.surfaceLowest, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(iRelocTheme.outlineVariant.opacity(0.60), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
            }

            if isExpanded {
                HStack(spacing: 8) {
                    routeSpeedStepButton(
                        systemName: "minus",
                        accessibilityLabel: strings.tr("accessibility.decrease_speed")
                    ) {
                        nudgeRouteSpeed(faster: false)
                    }
                    if isPaceMode {
                        Slider(
                            value: paceSliderBinding,
                            in: 0...(preset.paceRangeSecondsPerKm.upperBound - preset.paceRangeSecondsPerKm.lowerBound),
                            step: 5.0
                        )
                        .tint(iRelocTheme.cobaltBlue)
                    } else {
                        Slider(
                            value: kmhSliderBinding,
                            in: preset.speedRangeKmh,
                            step: preset.speedStepKmh
                        )
                        .tint(iRelocTheme.cobaltBlue)
                    }
                    routeSpeedStepButton(
                        systemName: "plus",
                        accessibilityLabel: strings.tr("accessibility.increase_speed")
                    ) {
                        nudgeRouteSpeed(faster: true)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .irelocTonalCard(cornerRadius: 18, padding: 12)
    }

    private func routeSpeedStepButton(systemName: String, accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        Button {
            iRelocTheme.hapticLight()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(iRelocTheme.onSurface)
                .frame(width: 24, height: 24)
                .background(iRelocTheme.surfaceLowest, in: Circle())
                .overlay(
                    Circle().strokeBorder(iRelocTheme.outlineVariant.opacity(0.55), lineWidth: 0.75)
                )
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    /// Inverted pace slider binding for walking/running: moving right increases speed (decreases s/km).
    private var paceSliderBinding: Binding<Double> {
        let range = viewModel.routePreset.paceRangeSecondsPerKm
        let span = range.upperBound - range.lowerBound
        return Binding<Double>(
            get: {
                let currentPace = 1000.0 / max(0.3, viewModel.routeSpeedMps)
                let clamped = min(range.upperBound, max(range.lowerBound, currentPace))
                return range.upperBound - clamped
            },
            set: { newSliderValue in
                let clampedSlider = min(span, max(0.0, newSliderValue))
                let targetPace = max(30.0, range.upperBound - clampedSlider)
                viewModel.routeSpeedMps = min(50.0, max(0.3, 1000.0 / targetPace))
            }
        )
    }

    /// Clamped km/h slider binding for cycling/driving.
    private var kmhSliderBinding: Binding<Double> {
        let range = viewModel.routePreset.speedRangeKmh
        return Binding<Double>(
            get: {
                let kmh = viewModel.routeSpeedMps * 3.6
                return min(range.upperBound, max(range.lowerBound, kmh))
            },
            set: { newKmh in
                viewModel.routeSpeedMps = min(50.0, max(0.3, newKmh / 3.6))
            }
        )
    }

    private func nudgeRouteSpeed(faster: Bool) {
        let preset = viewModel.routePreset
        if preset.usesPaceControl {
            let currentPaceSec = Int((1000.0 / max(0.3, viewModel.routeSpeedMps)).rounded())
            let nextPaceSec = faster
                ? max(60, currentPaceSec - 5)
                : min(1800, currentPaceSec + 5)
            viewModel.routeSpeedMps = min(50.0, max(0.3, 1000.0 / Double(nextPaceSec)))
        } else {
            let stepKmh: Double = preset == .driving ? 5.0 : 1.0
            let currentKmh = (viewModel.routeSpeedMps * 3.6).rounded()
            let nextKmh = faster
                ? min(180.0, currentKmh + stepKmh)
                : max(2.0, currentKmh - stepKmh)
            viewModel.routeSpeedMps = min(50.0, max(0.3, nextKmh / 3.6))
        }
    }

    private var defaultRouteSaveName: String {
        if let imported = viewModel.importedRouteTitle, !imported.isEmpty {
            return imported
        }
        if viewModel.isCurrentRouteFreehand {
            return "\(strings.tr("route.creation.freehand")) \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))"
        }
        if let first = viewModel.routeWaypoints.first?.name,
           let last = viewModel.routeWaypoints.last?.name,
           first != last {
            return "\(first) → \(last)"
        }
        return "\(viewModel.routePreset.title(in: strings)) \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))"
    }

    private func routeHeaderTitle(progress: TrajectoryProgress?) -> String {
        if viewModel.isRouteSessionActive, let prog = progress {
            if prog.isCompleted {
                return strings.tr("route.status.completed")
            } else if prog.isPaused {
                return strings.tr("route.status.paused")
            } else if prog.isWaitingForStartLock {
                return prog.cumulativeTraveledMeters > 1.0
                    ? strings.tr("route.status.waiting_relock")
                    : strings.tr("route.status.waiting_lock")
            } else if prog.isBriefStopping {
                return strings.tr("route.status.brief_stop")
            } else if let maxLaps = prog.targetLaps, viewModel.routeLoopMode != .once {
                return strings.format("route.status.moving_lap_goal", prog.lapCount, maxLaps)
            } else if viewModel.routeLoopMode != .once {
                return strings.format("route.status.moving_lap", prog.lapCount)
            } else {
                return strings.tr("route.status.moving")
            }
        }
        if viewModel.isPlanningRoute {
            return strings.tr("route.planning.calculating")
        }
        if viewModel.isFreehandDrawing {
            return strings.tr("route.freehand.drawing_title")
        }
        if viewModel.isCurrentRouteFreehand {
            if viewModel.plannedRoutePoints.count >= 2 {
                if let imported = viewModel.importedRouteTitle, !imported.isEmpty {
                    return "\(imported) · \(RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))"
                }
                let key = viewModel.routeLoopMode == .loop
                    ? "route.freehand.ready_loop_title"
                    : "route.freehand.ready_title"
                return strings.format(key, RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))
            }
            return strings.tr("route.freehand.empty_title")
        }
        switch viewModel.routeWaypoints.count {
        case 0:
            return strings.tr("route.planning.empty_title")
        case 1:
            return strings.tr("route.planning.need_end_title")
        default:
            return strings.format("route.planning.ready_title", RouteGeometry.formatDistance(viewModel.plannedRouteDistanceMeters))
        }
    }

    private func routeHeaderSubtitle(progress: TrajectoryProgress?) -> String {
        if viewModel.isRouteSessionActive, let prog = progress {
            let pct = Int((prog.progress * 100).rounded())
            let speedForETA = max(prog.currentSpeedMps, viewModel.routeSpeedMps)
            if let goalDist = prog.targetTotalDistanceMeters, goalDist > 0 {
                let traveled = RouteGeometry.formatDistance(prog.cumulativeTraveledMeters)
                let target = RouteGeometry.formatDistance(goalDist)
                let rem = max(0, goalDist - prog.cumulativeTraveledMeters)
                let eta = prog.isCompleted ? strings.tr("route.eta.done") : RouteGeometry.formatETA(seconds: rem / max(0.3, speedForETA))
                return "\(traveled) / \(target) · \(pct)% · ETA \(eta)"
            }
            let traveled = RouteGeometry.formatDistance(prog.traveledMeters)
            let total = RouteGeometry.formatDistance(prog.totalDistanceMeters)
            let remainingMeters = prog.isReversing ? prog.traveledMeters : max(0, prog.totalDistanceMeters - prog.traveledMeters)
            let eta = prog.isCompleted ? strings.tr("route.eta.done") : RouteGeometry.formatETA(seconds: remainingMeters / max(0.3, speedForETA))
            return "\(traveled) / \(total) · \(pct)% · ETA \(eta)"
        }
        if viewModel.isFreehandDrawing {
            return strings.tr("route.freehand.drawing_subtitle")
        }
        if viewModel.isCurrentRouteFreehand {
            if viewModel.plannedRoutePoints.count >= 2 {
                let eta = RouteGeometry.formatETA(seconds: viewModel.plannedRouteDistanceMeters / max(0.3, viewModel.routeSpeedMps))
                return strings.format("route.freehand.ready_subtitle", viewModel.routeLoopMode.title(in: strings), eta)
            }
            return strings.tr("route.freehand.empty_subtitle")
        }
        switch viewModel.routeWaypoints.count {
        case 0:
            return strings.tr("route.planning.empty_subtitle")
        case 1:
            return strings.format("route.planning.start_selected", viewModel.routeWaypoints[0].name)
        default:
            let eta = RouteGeometry.formatETA(seconds: viewModel.plannedRouteDistanceMeters / max(0.3, viewModel.routeSpeedMps))
            return strings.format("route.planning.ready_subtitle", viewModel.routeWaypoints.count, eta)
        }
    }

    private func liveSpeedLabel(_ mps: Double) -> String {
        let kmh = RouteGeometry.formatSpeedKmh(mps)
        if (viewModel.routePreset == .running || viewModel.routePreset == .walking),
           let pace = RouteGeometry.formatPacePerKm(mps) {
            return "\(kmh) · \(pace)"
        }
        return kmh
    }
}
