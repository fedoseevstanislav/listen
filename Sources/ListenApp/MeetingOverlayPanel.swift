import AppKit
import ListenCore
import Observation
import QuartzCore
import SwiftUI

extension MeetingOverlayDisplayMode {
    @MainActor
    init(model: AppModel) {
        if model.isQuitting {
            self = .hidden
        } else if model.isRecording, model.settings.callEndCountdownSurface == .floating {
            self = model.callEndCountdown == nil ? .recording : .recordingCountdown
        } else if !model.isRecording, model.prompt != nil, model.settings.callPromptSurface == .floating {
            self = .callPrompt
        } else {
            self = .hidden
        }
    }
}

@MainActor @Observable
private final class MeetingOverlayPresentation {
    var mode: MeetingOverlayDisplayMode = .hidden
    var dismissHovered = false
    var recordingHovered = false
    var recordingExpanded = false
}

@MainActor
private final class MeetingOverlayWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class OverlayHoverContainerView: NSView {
    var onHoverChanged: @MainActor (Bool) -> Void = { _ in }
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged(false)
    }
}

@MainActor
final class MeetingOverlayController: NSObject, NSWindowDelegate {
    private var panel: MeetingOverlayWindow?
    private let presentation = MeetingOverlayPresentation()
    private var draggedAnchor: NSPoint?
    private var positionedOrigin: NSPoint?
    // A frame animation can emit move notifications before it reaches the target.
    private var frameUpdate: UUID?
    private var hoverTask: Task<Void, Never>?
    private var dragTask: Task<Void, Never>?
    private var isPointerInside = false
    private var isDragging = false
    private var currentPrivacyMode = false

    func sync(with model: AppModel) {
        let next = MeetingOverlayDisplayMode(model: model)
        let previous = presentation.mode
        let privacy = model.recordingPrivacyMode
        guard next != previous || (next.showsRecording && privacy != currentPrivacyMode) else { return }
        guard next != .hidden else {
            hide()
            return
        }

        currentPrivacyMode = privacy
        if next != .recording || previous == .recordingCountdown {
            cancelHoverTask()
            presentation.recordingExpanded = false
        }

        let size = MeetingOverlayLayout.size(for: next, privacyMode: privacy, expanded: presentation.recordingExpanded)
        let panel = self.panel ?? makePanel(size: size, model: model)
        self.panel = panel
        presentation.mode = next
        presentation.dismissHovered = false
        if !previous.showsRecording {
            presentation.recordingHovered = false
            isPointerInside = false
        }

        position(panel, size: size, animate: previous.showsRecording && next.showsRecording)
        if !panel.isVisible { panel.orderFrontRegardless() }
        invalidateShadow(on: panel)
    }

    func hide() {
        cancelHoverTask()
        cancelDragTask()
        isPointerInside = false
        isDragging = false
        presentation.mode = .hidden
        presentation.recordingHovered = false
        presentation.recordingExpanded = false
        frameUpdate = nil
        panel?.delegate = nil
        panel?.close()
        panel?.contentView = nil
        panel = nil
        positionedOrigin = nil
    }

    func windowDidMove(_ notification: Notification) {
        guard let panel, panel.isVisible, frameUpdate == nil, panel.frame.origin != positionedOrigin,
              let screen = panel.screen ?? activeScreen else { return }
        if !isDragging, (NSEvent.pressedMouseButtons & 1) != 0 {
            beginDrag()
        }
        let frame = panel.frame
        position(panel, size: frame.size, anchor: NSPoint(x: frame.maxX, y: frame.maxY),
                 in: screen.visibleFrame)
        draggedAnchor = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
    }

    private var activeDragInProgress: Bool {
        if isDragging, (NSEvent.pressedMouseButtons & 1) == 0 {
            cancelDragTask()
            isDragging = false
        }
        return isDragging
    }

    private func handleHoverChanged(inside: Bool) {
        isPointerInside = inside
        presentation.recordingHovered = inside
        cancelHoverTask()
        guard MeetingOverlayLayout.allowsHoverExpansion(mode: presentation.mode,
                                                        dragging: activeDragInProgress) else { return }

        if inside {
            guard !presentation.recordingExpanded else { return }
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(MeetingOverlayLayout.hoverEnterDelayMs))
                guard let self, !Task.isCancelled, self.isPointerInside,
                      MeetingOverlayLayout.allowsHoverExpansion(mode: self.presentation.mode,
                                                                dragging: self.activeDragInProgress) else { return }
                self.applyRecordingExpansion(true)
            }
        } else {
            guard presentation.recordingExpanded else { return }
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(MeetingOverlayLayout.hoverExitDelayMs))
                guard let self, !Task.isCancelled, !self.isPointerInside,
                      MeetingOverlayLayout.allowsHoverExpansion(mode: self.presentation.mode,
                                                                dragging: self.activeDragInProgress) else { return }
                self.applyRecordingExpansion(false)
            }
        }
    }

    private func beginDrag() {
        isDragging = true
        cancelHoverTask()
        guard dragTask == nil else { return }
        dragTask = Task { [weak self] in
            while !Task.isCancelled, (NSEvent.pressedMouseButtons & 1) != 0 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, !Task.isCancelled else { return }
            self.endDrag()
        }
    }

    private func endDrag() {
        cancelDragTask()
        guard isDragging else { return }
        isDragging = false
        if let panel, panel.isVisible {
            handleHoverChanged(inside: panel.frame.contains(NSEvent.mouseLocation))
        }
    }

    private func cancelDragTask() {
        dragTask?.cancel()
        dragTask = nil
    }

    private func applyRecordingExpansion(_ expanded: Bool) {
        guard presentation.recordingExpanded != expanded else { return }
        presentation.recordingExpanded = expanded
        guard let panel, panel.isVisible, presentation.mode == .recording else { return }
        let size = MeetingOverlayLayout.size(for: .recording, privacyMode: currentPrivacyMode, expanded: expanded)
        position(panel, size: size, animate: true)
        invalidateShadow(on: panel)
    }

    private func cancelHoverTask() {
        hoverTask?.cancel()
        hoverTask = nil
    }

    private var activeScreen: NSScreen? {
        screen(at: NSEvent.mouseLocation) ?? NSScreen.main
    }

    private func screen(at point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) }
    }

    private func position(_ panel: MeetingOverlayWindow, size: NSSize, animate: Bool) {
        let anchorScreen = draggedAnchor.flatMap { anchor in
            screen(at: NSPoint(x: anchor.x - 1, y: anchor.y - 1))
        }
        let currentScreen = panel.isVisible ? panel.screen : nil
        guard let screen = currentScreen ?? anchorScreen ?? activeScreen else {
            let origin = panel.isVisible ? NSPoint(x: panel.frame.maxX - size.width, y: panel.frame.maxY - size.height)
                : panel.frame.origin
            setFrame(NSRect(origin: origin, size: size), on: panel, animate: animate)
            return
        }
        let bounds = screen.visibleFrame
        let anchor = draggedAnchor ?? MeetingOverlayLayout.defaultAnchor(in: bounds)
        position(panel, size: size, anchor: anchor, in: bounds, animate: animate)
    }

    private func position(_ panel: MeetingOverlayWindow, size: NSSize, anchor: NSPoint, in bounds: NSRect,
                          animate: Bool = false) {
        let frame = MeetingOverlayLayout.frame(size: size,
                                               anchor: anchor,
                                               in: bounds,
                                               avoiding: DictationHUDController.frame(in: bounds))
        setFrame(frame, on: panel, animate: animate)
    }

    private func setFrame(_ frame: NSRect, on panel: MeetingOverlayWindow, animate: Bool) {
        let isInterrupting = frameUpdate != nil
        guard panel.frame != frame || isInterrupting else {
            positionedOrigin = frame.origin
            return
        }
        let update = UUID()
        frameUpdate = update
        let shouldAnimate = animate && panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate || isInterrupting {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = shouldAnimate ? 0.22 : 0
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            } completionHandler: { [weak self, weak panel] in
                Task { @MainActor in
                    guard let self, let panel, self.frameUpdate == update else { return }
                    self.positionedOrigin = panel.frame.origin
                    self.frameUpdate = nil
                    self.invalidateShadow(on: panel)
                }
            }
        } else {
            panel.setFrame(frame, display: true)
            positionedOrigin = panel.frame.origin
            frameUpdate = nil
            invalidateShadow(on: panel)
        }
    }

    private func invalidateShadow(on panel: MeetingOverlayWindow) {
        panel.invalidateShadow()
        DispatchQueue.main.async { [weak panel] in
            panel?.invalidateShadow()
        }
    }

    private func makePanel(size: NSSize, model: AppModel) -> MeetingOverlayWindow {
        let panel = MeetingOverlayWindow(contentRect: NSRect(origin: .zero, size: size),
                                         styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
        panel.ignoresMouseEvents = false
        panel.isReleasedWhenClosed = false

        let container = OverlayHoverContainerView(frame: NSRect(origin: .zero, size: size))
        container.onHoverChanged = { [weak self] inside in
            self?.handleHoverChanged(inside: inside)
        }

        let hostingView = NSHostingView(rootView: MeetingOverlayView(
            model: model,
            presentation: presentation,
            onDragStarted: { [weak self] in
                self?.beginDrag()
            }
        ))
        hostingView.sizingOptions = []
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)

        panel.contentView = container
        panel.delegate = self
        return panel
    }
}

@MainActor
private struct MeetingOverlayView: View {
    let model: AppModel
    let presentation: MeetingOverlayPresentation
    let onDragStarted: @MainActor () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch presentation.mode {
            case .hidden:
                EmptyView()
            case .callPrompt:
                callPrompt
            case .recording, .recordingCountdown:
                recordingOverlay
            }
        }
        .allowsWindowActivationEvents()
    }

    private var callPrompt: some View {
        let shape = RoundedRectangle(cornerRadius: ListenTokens.overlayRadius, style: .continuous)
        let isPrivate = model.privacyMode
        return HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(ListenTokens.recordCoral)
                .frame(width: 28, height: 28)
                .background(ListenTokens.recordCoralSoft,
                            in: RoundedRectangle(cornerRadius: ListenTokens.overlayActionRadius, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.promptTitle ?? "Call detected")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(ListenTokens.inkPrimary)
                    .lineLimit(1)
                Text(model.prompt?.event != nil ? "Calendar meeting" : "Start transcribing this call")
                    .font(.system(size: 11))
                    .foregroundStyle(ListenTokens.inkSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                Task { await model.startMeeting(from: model.prompt?.event) }
            } label: {
                Group {
                    if isPrivate {
                        Label("Record", systemImage: "lock.fill")
                    } else {
                        Text("Record")
                    }
                }
                .modifier(OverlayActionLabel(ink: isPrivate ? ListenTokens.privacyIndigo : .white,
                                             fill: isPrivate ? ListenTokens.privacyFill : ListenTokens.recordCoral,
                                             height: 26))
            }
            .accessibilityLabel(isPrivate ? "Record Private Meeting" : "Record")
            .disabled(!model.canStartRecording)
            Button {
                Task { await model.dismissPrompt() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(ListenTokens.inkSecondary)
                    .frame(width: 22, height: 22)
                    .background(ListenTokens.well.opacity(presentation.dismissHovered ? 1 : 0), in: Circle())
                    .contentShape(Circle())
            }
            .onHover { presentation.dismissHovered = $0 }
            .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion,
                                              opacityOnly: true), value: presentation.dismissHovered)
            .accessibilityLabel("Dismiss")
            .help("Dismiss")
            .disabled(model.changingRecording)
        }
        .buttonStyle(TactileButtonStyle(compact: true))
        .padding(ListenTokens.overlayInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            shape.fill(.clear)
                .contentShape(shape)
                .gesture(WindowDragGesture())
                .accessibilityHidden(true)
        }
        .modifier(ListenGlassSurface(shape: shape, isPrivate: isPrivate, material: .ultraThin, showsShadow: false))
        .clipShape(shape)
        .animation(ListenMotion.animation(ListenMotion.glide, reduceMotion: reduceMotion), value: isPrivate)
    }

    private var recordingOverlay: some View {
        let showsCountdown = presentation.mode == .recordingCountdown
        let showsControls = presentation.mode == .recording && presentation.recordingExpanded
        let isExpanded = showsCountdown || showsControls
        let isPrivate = model.recordingPrivacyMode
        let isPaused = model.isPaused
        let shape = RoundedRectangle(cornerRadius: ListenTokens.overlayRadius, style: .continuous)

        return Group {
            if isExpanded {
                VStack(spacing: MeetingOverlayLayout.rowSpacing) {
                    expandedHeaderRow(showsCountdown: showsCountdown, isPaused: isPaused, isPrivate: isPrivate)
                        .frame(height: MeetingOverlayLayout.statusRowHeight)
                    if showsCountdown {
                        countdownActionsRow
                            .frame(height: MeetingOverlayLayout.actionRowHeight)
                            .transition(.opacity)
                    } else {
                        liveControlsRow(isPaused: isPaused)
                            .frame(height: MeetingOverlayLayout.actionRowHeight)
                            .transition(.opacity)
                    }
                }
                .padding(ListenTokens.overlayInset)
            } else {
                restingRecordingPill(isPaused: isPaused, isPrivate: isPrivate)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Color.clear
                .modifier(ListenGlassSurface(shape: shape, isPrivate: isPrivate, material: .ultraThin,
                                             showsShadow: false))
                .overlay {
                    shape.strokeBorder(
                        isPaused ? ListenTokens.statusWarn.opacity(0.32)
                            : .white.opacity(!isExpanded && presentation.recordingHovered ? 0.18 : 0),
                        lineWidth: 1
                    )
                }
        }
        .clipShape(shape)
        .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion,
                                          opacityOnly: true), value: isExpanded)
        .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion,
                                          opacityOnly: true), value: showsCountdown)
        .animation(ListenMotion.animation(ListenMotion.micro, reduceMotion: reduceMotion,
                                          opacityOnly: true), value: isPaused)
    }

    private func restingRecordingPill(isPaused: Bool, isPrivate: Bool) -> some View {
        let elapsed = elapsedTimestamp(model.recordingElapsedSec)
        return statusReadout(elapsed: elapsed, isPaused: isPaused, isPrivate: isPrivate)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                DragOrClickSurface(onClick: model.openActiveRecordingInWorkspace, onDragStarted: onDragStarted)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isPrivate ? "Open private meeting notes" : "Open Listen notes")
            .accessibilityValue(Text(isPaused ? "Paused, \(elapsed)" : elapsed))
            .accessibilityAction { model.openActiveRecordingInWorkspace() }
            .help("Drag to move · Click to open Listen notes")
    }

    private func expandedHeaderRow(showsCountdown: Bool, isPaused: Bool, isPrivate: Bool) -> some View {
        let elapsed = elapsedTimestamp(model.recordingElapsedSec)
        return HStack(spacing: 6) {
            if showsCountdown, let countdown = model.callEndCountdown {
                HStack(spacing: 0) {
                    Text(countdown.appName)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(" ended · \(countdown.secondsRemaining)s")
                        .lineLimit(1)
                        .fixedSize()
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(ListenTokens.inkSecondary)
            } else {
                HStack(spacing: 3) {
                    Text("Notes")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ListenTokens.inkSecondary)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(ListenTokens.inkTertiary)
                }
                .lineLimit(1)
                .fixedSize()
            }
            Spacer(minLength: 4)
            statusReadout(elapsed: elapsed, isPaused: isPaused, isPrivate: isPrivate)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            DragOrClickSurface(onClick: model.openActiveRecordingInWorkspace, onDragStarted: onDragStarted)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(isPrivate ? "Open private meeting notes" : "Open Listen notes")
        .accessibilityValue(Text(isPaused ? "Paused, \(elapsed)" : elapsed))
        .accessibilityAction { model.openActiveRecordingInWorkspace() }
        .help("Drag to move · Click to open Listen notes")
    }

    private func statusReadout(elapsed: String, isPaused: Bool, isPrivate: Bool) -> some View {
        HStack(spacing: 5) {
            Group {
                if isPaused {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(ListenTokens.statusWarn)
                        .accessibilityHidden(true)
                } else {
                    RecordingWaveform(model: model, compact: true)
                }
            }
            .frame(width: 18)
            if isPrivate {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(ListenTokens.privacyIndigo)
            }
            Text(elapsed)
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(isPaused ? ListenTokens.inkSecondary : ListenTokens.inkPrimary)
                .lineLimit(1)
                .fixedSize()
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(ListenMotion.animation(ListenMotion.timer, reduceMotion: reduceMotion), value: elapsed)
        }
    }

    private func liveControlsRow(isPaused: Bool) -> some View {
        let pauseShape = RoundedRectangle(cornerRadius: ListenTokens.overlayActionRadius, style: .continuous)
        let stopShape = RoundedRectangle(cornerRadius: ListenTokens.overlayActionRadius, style: .continuous)
        return HStack(spacing: 5) {
            Button {
                Task { await model.toggleRecordingPause() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(isPaused ? "Resume" : "Pause")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(isPaused ? ListenTokens.statusWarn : ListenTokens.inkPrimary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(isPaused ? ListenTokens.statusWarn.opacity(0.14) : ListenTokens.well, in: pauseShape)
                .contentShape(pauseShape)
            }
            .disabled(!model.canToggleRecordingPause)
            .accessibilityLabel(isPaused ? "Resume recording" : "Pause recording")
            .help(model.changingRecording ? "Wait for the recording change to finish"
                  : isPaused ? "Resume recording in this meeting" : "Pause capture without ending the meeting")

            Button {
                Task { await model.toggleRecording() }
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(ListenTokens.recordCoral)
                    .frame(width: 28)
                    .frame(maxHeight: .infinity)
                    .background(ListenTokens.recordCoralSoft, in: stopShape)
                    .contentShape(stopShape)
            }
            .disabled(!model.canToggleRecording)
            .accessibilityLabel("Stop recording")
            .help(model.stopRecordingHelp)
        }
        .buttonStyle(TactileButtonStyle(compact: true))
    }

    private var countdownActionsRow: some View {
        HStack(spacing: 5) {
            Button(action: model.keepRecordingAfterCallEnd) {
                Text("Keep")
                    .modifier(OverlayActionLabel(ink: ListenTokens.inkPrimary,
                                                 fill: ListenTokens.well,
                                                 height: MeetingOverlayLayout.actionRowHeight,
                                                 fillsWidth: true))
            }
            Button(action: model.stopNowAfterCallEnd) {
                Text("Stop")
                    .modifier(OverlayActionLabel(ink: .white,
                                                 fill: ListenTokens.recordCoral,
                                                 height: MeetingOverlayLayout.actionRowHeight,
                                                 fillsWidth: true))
            }
        }
        .buttonStyle(TactileButtonStyle(compact: true))
        .disabled(model.changingRecording || model.callEndCountdown == nil)
    }
}

private struct OverlayActionLabel: ViewModifier {
    let ink: Color
    let fill: Color
    var height: CGFloat = MeetingOverlayLayout.actionRowHeight
    var fillsWidth = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ListenTokens.overlayActionRadius, style: .continuous)
        return content
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(ink)
            .lineLimit(1)
            .padding(.horizontal, fillsWidth ? 6 : 10)
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .frame(height: height)
            .background(fill, in: shape)
            .contentShape(shape)
    }
}

private struct DragOrClickSurface: NSViewRepresentable {
    let onClick: @MainActor () -> Void
    let onDragStarted: @MainActor () -> Void

    func makeNSView(context: Context) -> DragOrClickView {
        DragOrClickView(frame: .zero)
    }

    func updateNSView(_ view: DragOrClickView, context: Context) {
        view.onClick = onClick
        view.onDragStarted = onDragStarted
    }
}

private final class DragOrClickView: NSView {
    var onClick: @MainActor () -> Void = {}
    var onDragStarted: @MainActor () -> Void = {}

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let start = NSEvent.mouseLocation
        var acceptedEvent: NSEvent.EventType?
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration,
                           mode: .eventTracking) { trackedEvent, stop in
            guard let trackedEvent else {
                stop.pointee = true
                return
            }
            let location = window.convertPoint(toScreen: trackedEvent.locationInWindow)
            let moved = hypot(location.x - start.x, location.y - start.y) >= 4
            if trackedEvent.type == .leftMouseUp {
                if !moved { acceptedEvent = .leftMouseUp }
                stop.pointee = true
            } else if moved {
                acceptedEvent = .leftMouseDragged
                stop.pointee = true
            }
        }

        if acceptedEvent == .leftMouseDragged {
            onDragStarted()
            window.performDrag(with: event)
        } else if acceptedEvent == .leftMouseUp {
            onClick()
        }
    }
}
