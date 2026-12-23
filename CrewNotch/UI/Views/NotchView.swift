//
//  NotchView.swift
//  CrewNotch
//
//  The main dynamic island SwiftUI view with accurate notch shape
//

import AppKit
import CoreGraphics
import SwiftUI

// Corner radius constants
private let cornerRadiusInsets = (
    opened: (top: CGFloat(19), bottom: CGFloat(24)),
    closed: (top: CGFloat(6), bottom: CGFloat(14))
)

struct NotchView: View {
    @ObservedObject var viewModel: NotchViewModel
    @StateObject private var sessionMonitor = SessionMonitor()
    @StateObject private var activityCoordinator = NotchActivityCoordinator.shared
    @ObservedObject private var keepAwake = KeepAwakeController.shared
    @ObservedObject private var effects = NotchEffects.shared
    @State private var bounceScale: CGFloat = 1
    @ObservedObject private var usageMonitor = UsageMonitor.shared
    @AppStorage(AppearanceKeys.closedShowsWorking) private var closedShowsWorking = true
    @AppStorage(AppearanceKeys.closedShowsNotifications) private var closedShowsNotifications = true
    @AppStorage(AppearanceKeys.closedShowsUsage) private var closedShowsUsage = false
    @AppStorage(AppearanceKeys.idleNotch) private var idleNotch: IdleNotchBehavior = .hide
    @AppStorage("usagePercentMode") private var usagePercentMode: UsagePercentMode = .used
    @AppStorage(AppearanceKeys.accentMode) private var accent: AccentMode = .full
    @AppStorage("approveFromNotch") private var approveFromNotch = true
    @State private var previousPendingIds: Set<String> = []
    @State private var previousWaitingForInputIds: Set<String> = []
    // Keyed by sessionId, not stableId: the pid in stableId can change between
    // events of one session, which made a finished turn sound twice.
    @State private var waitingForInputTimestamps: [String: Date] = [:]  // sessionId -> when it entered waitingForInput
    @State private var isVisible: Bool = false
    @State private var isHovering: Bool = false

    @Namespace private var activityNamespace

    /// Whether any Claude session is currently processing or compacting
    private var isAnyProcessing: Bool {
        sessionMonitor.instances.contains { $0.phase == .processing || $0.phase == .compacting }
    }

    /// Whether any Claude session has a pending permission request
    private var hasPendingPermission: Bool {
        sessionMonitor.instances.contains { $0.phase.isWaitingForApproval }
    }

    /// Whether any Claude session is waiting for user input (done/ready state) within the display window
    private var hasWaitingForInput: Bool {
        let now = Date()
        let displayDuration: TimeInterval = 30  // Show checkmark for 30 seconds

        return sessionMonitor.instances.contains { session in
            guard session.phase == .waitingForInput else { return false }
            // Only show if within the 30-second display window
            if let enteredAt = waitingForInputTimestamps[session.sessionId] {
                return now.timeIntervalSince(enteredAt) < displayDuration
            }
            return false
        }
    }

    /// Overall crew state for the closed notch: needs you > working > just finished
    /// (filtered by the "While closed" settings)
    private var crewActivity: CrewActivity? {
        if hasPendingPermission && closedShowsNotifications { return .needsYou }
        if isAnyProcessing && closedShowsWorking { return .working }
        if hasWaitingForInput && closedShowsNotifications { return .finished }
        return nil
    }

    /// The first visible provider's limit closest to running out
    private var headlineUsage: (agent: AgentKind, limit: UsageLimit)? {
        guard AppSettings.showPlanUsage else { return nil }
        return UsagePreferences.apply(to: usageMonitor.providers)
            .lazy.compactMap { usage in usage.headline.map { (usage.agent, $0) } }.first
    }

    /// Quiet notch: nothing going on, but the user wants plan usage shown
    private var showsQuietUsage: Bool {
        crewActivity == nil && idleNotch == .showUsage && headlineUsage != nil
    }

    /// Whether the usage percentage appears beside the status in the closed notch
    private var showsClosedUsage: Bool {
        headlineUsage != nil && (showsQuietUsage || (closedShowsUsage && crewActivity != nil))
    }

    private var headlineUsageText: String {
        guard let limit = headlineUsage?.limit else { return "" }
        let value = usagePercentMode == .used ? limit.usedPercent : 100 - limit.usedPercent
        return "\(Int(value.rounded()))%"
    }

    /// The session whose agent the closed notch shows: the one that matters most right now
    private var leadSession: SessionState? {
        let sessions = sessionMonitor.instances
        return sessions.first { $0.phase.isWaitingForApproval }
            ?? sessions.filter { $0.phase.isActive }.max { $0.lastActivity < $1.lastActivity }
            ?? sessions.filter { $0.phase == .waitingForInput }.max { $0.lastActivity < $1.lastActivity }
    }

    /// Agents that are working or need you, shown as a count next to the lead agent
    private var busyCount: Int {
        sessionMonitor.instances.filter { $0.phase.isActive || $0.phase.isWaitingForApproval }.count
    }

    /// The opened header: how many agents, then what most deserves a look
    private var crewSummary: (total: AttributedString, detail: String?, isRequest: Bool) {
        let sessions = sessionMonitor.instances
        guard !sessions.isEmpty else { return (AttributedString(localized: "No agents running"), nil, false) }
        // AttributedString applies the inflection; String(localized:) would show the markup
        let total = AttributedString(localized: "^[\(sessions.count) agent](inflect: true)")
        let needsYou = sessions.filter { $0.phase.isWaitingForApproval }.count
        if needsYou > 0 { return (total, String(localized: "\(needsYou) needs you"), true) }
        let working = sessions.filter { $0.phase.isActive }.count
        if working > 0 { return (total, String(localized: "\(working) working"), false) }
        let done = sessions.filter { $0.phase == .waitingForInput }.count
        if done > 0 { return (total, String(localized: "\(done) done"), false) }
        return (total, String(localized: "All quiet"), false)
    }

    // MARK: - Sizing

    private var closedNotchSize: CGSize {
        CGSize(
            width: viewModel.deviceNotchRect.width,
            height: viewModel.deviceNotchRect.height
        )
    }

    /// Extra width for expanding activities (like Dynamic Island)
    private var expansionWidth: CGFloat {
        guard showClosedActivity else { return 0 }
        return 2 * max(0, closedNotchSize.height - 12) + 20 + countBadgeWidth + usageWidth
    }

    /// Extra room on the right for the usage percentage
    private var usageWidth: CGFloat {
        showsClosedUsage ? 28 : 0
    }

    /// Extra room on the left for the "+N" badge when several agents are busy
    private var countBadgeWidth: CGFloat {
        busyCount > 1 ? 16 : 0
    }

    // Observed so a dragged size redraws the panel
    @AppStorage(AppearanceKeys.panelWidth) private var panelWidth: Double = 0
    @AppStorage(AppearanceKeys.panelHeight) private var panelHeight: Double = 0

    private var notchSize: CGSize {
        _ = (panelWidth, panelHeight)
        return switch viewModel.status {
        case .closed, .popping: closedNotchSize
        case .opened: viewModel.openedSize
        }
    }

    /// Width of the closed content (notch + any expansion)
    private var closedContentWidth: CGFloat {
        closedNotchSize.width + expansionWidth
    }

    // MARK: - Corner Radii

    private var topCornerRadius: CGFloat {
        viewModel.status == .opened
            ? cornerRadiusInsets.opened.top
            : cornerRadiusInsets.closed.top
    }

    private var bottomCornerRadius: CGFloat {
        viewModel.status == .opened
            ? cornerRadiusInsets.opened.bottom
            : cornerRadiusInsets.closed.bottom
    }

    private var currentNotchShape: NotchShape {
        NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius
        )
    }

    // Animation springs
    private let openAnimation = Animation.spring(response: 0.42, dampingFraction: 0.8, blendDuration: 0)
    private let closeAnimation = Animation.spring(response: 0.45, dampingFraction: 1.0, blendDuration: 0)

    // MARK: - Body

    @AppStorage(AppearanceKeys.theme) private var theme: PanelTheme = .system
    @Environment(\.colorScheme) private var systemScheme

    private var panelScheme: ColorScheme { theme.colorScheme ?? systemScheme }

    var body: some View {
        ZStack(alignment: .top) {
            // Outer container does NOT receive hits - only the notch content does
            VStack(spacing: 0) {
                notchLayout
                    .frame(
                        maxWidth: viewModel.status == .opened ? notchSize.width : nil,
                        alignment: .top
                    )
                    .padding(
                        .horizontal,
                        viewModel.status == .opened
                            ? cornerRadiusInsets.opened.top
                            : cornerRadiusInsets.closed.bottom
                    )
                    .padding([.horizontal, .bottom], viewModel.status == .opened ? 12 : 0)
                    .background(PanelBackground(isOpened: viewModel.status == .opened))
                    .clipShape(currentNotchShape)
                    .overlay(alignment: .bottom) {
                        if viewModel.status == .opened, case .instances = viewModel.contentType {
                            PanelResizeHandle(viewModel: viewModel)
                        }
                    }
                    // Hit testing follows the panel as drawn, not an estimate of it
                    .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                        viewModel.renderedPanelSize = size
                    }
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(viewModel.status == .opened ? Color.canvas : .black)
                            .frame(height: 1)
                            .padding(.horizontal, topCornerRadius)
                    }
                    .overlay { NotchEffectsOverlay(effects: effects) }
                    // Lifted while it's held to be moved
                    .scaleEffect(viewModel.isRepositioning ? 1.06 : bounceScale, anchor: .top)
                    .animation(.spring(response: 0.25, dampingFraction: 0.7), value: viewModel.isRepositioning)
                    .shadow(
                        color: (viewModel.status == .opened || isHovering) ? .black.opacity(panelScheme == .light && viewModel.status == .opened ? 0.25 : 0.7) : .clear,
                        radius: 6
                    )
                    .frame(
                        maxWidth: viewModel.status == .opened ? notchSize.width : nil,
                        maxHeight: viewModel.status == .opened ? notchSize.height : nil,
                        alignment: .top
                    )
                    .animation(viewModel.status == .opened ? openAnimation : closeAnimation, value: viewModel.status)
                    .animation(openAnimation, value: notchSize) // Animate container size changes between content types
                    .animation(.smooth, value: activityCoordinator.expandingActivity)
                    .animation(.smooth, value: hasPendingPermission)
                    .animation(.smooth, value: hasWaitingForInput)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) {
                            isHovering = hovering
                        }
                    }
            }
        }
        .opacity(isVisible ? 1 : 0)
        .notchAnchored(at: viewModel.geometry.position, notchWidth: viewModel.deviceNotchRect.width)
        // The closed notch sits on the camera housing, so only the opened panel takes the theme
        .environment(\.colorScheme, viewModel.status == .opened ? panelScheme : .dark)
        // The notch is anchored to the hardware cutout, so it never mirrors
        .environment(\.layoutDirection, .leftToRight)
        .onAppear {
            sessionMonitor.startMonitoring()
            // On non-notched devices, keep visible so users have a target to interact with
            if !viewModel.hasPhysicalNotch {
                isVisible = true
            }
        }
        .onChange(of: viewModel.status) { oldStatus, newStatus in
            handleStatusChange(from: oldStatus, to: newStatus)
        }
        .onChange(of: effects.current) { _, effect in
            // Effects must be visible even when the notch would otherwise hide
            if effect != nil { isVisible = true } else { handleProcessingChange() }
        }
        .onChange(of: showsQuietUsage) { _, _ in handleProcessingChange() }
        .onChange(of: effects.bounceCount) { _, _ in
            let speed = NotchEffects.speed.multiplier
            withAnimation(.spring(response: 0.18 * speed, dampingFraction: 0.45)) { bounceScale = 1.08 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16 * speed) {
                withAnimation(.spring(response: 0.3 * speed, dampingFraction: 0.5)) { bounceScale = 1 }
            }
        }
        .onChange(of: sessionMonitor.pendingInstances) { _, sessions in
            handlePendingSessionsChange(sessions)
        }
        .onChange(of: sessionMonitor.instances) { _, instances in
            handleProcessingChange()
            handleWaitingForInputChange(instances)
        }
    }

    // MARK: - Notch Layout

    /// Whether to show the expanded closed state (processing, pending permission, or waiting for input)
    private var showClosedActivity: Bool {
        crewActivity != nil || showsQuietUsage
    }

    @ViewBuilder
    private var notchLayout: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row - always present, contains crab and spinner that persist across states
            headerRow
                .frame(height: max(24, closedNotchSize.height))

            // Main content only when opened
            if viewModel.status == .opened {
                contentView
                    .frame(width: notchSize.width - 24) // Fixed width to prevent reflow
                    .transition(
                        .asymmetric(
                            insertion: .scale(scale: 0.8, anchor: .top)
                                .combined(with: .opacity)
                                .animation(.smooth(duration: 0.35)),
                            removal: .opacity.animation(.easeOut(duration: 0.15))
                        )
                    )
            }
        }
    }

    // MARK: - Header Row (persists across states)

    @ViewBuilder
    private var headerRow: some View {
        HStack(spacing: 0) {
            // Left side - lead agent + optional busy count (visible when processing, pending, or waiting for input)
            if showClosedActivity, viewModel.status != .opened,
               let leadAgent = crewActivity != nil ? leadSession?.agent : headlineUsage?.agent {
                HStack(spacing: 3) {
                    AgentIcon(agent: leadAgent, size: 14)
                        .matchedGeometryEffect(id: "lead-agent", in: activityNamespace, isSource: showClosedActivity)

                    if busyCount > 1 && crewActivity != nil && viewModel.status != .opened {
                        Text("+\(busyCount - 1)")
                            .font(.system(size: 9, weight: .semibold, design: .rounded))
                            .foregroundColor(.ink.opacity(0.6))
                    }
                }
                .frame(width: viewModel.status == .opened ? nil : sideWidth + countBadgeWidth)
                .padding(.leading, viewModel.status == .opened ? 8 : 0)
            }

            // Center content
            if viewModel.status == .opened {
                // Opened: show header content
                openedHeaderContent
            } else if !showClosedActivity {
                // Closed without activity: empty space
                Rectangle()
                    .fill(.clear)
                    .frame(width: closedNotchSize.width - 20)
            } else {
                // Closed with activity: black spacer (with optional bounce)
                Rectangle()
                    .fill(.black)
                    .frame(width: closedNotchSize.width - cornerRadiusInsets.closed.top)
            }

            // Right side - unified status glyph for crew activity
            if showClosedActivity, viewModel.status != .opened {
                HStack(spacing: 4) {
                    if showsClosedUsage && viewModel.status != .opened {
                        Text(headlineUsageText)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(.ink.opacity(0.7))
                    }
                    if let activity = crewActivity {
                        NotchStatusGlyph(status: activity)
                            .id(activity)
                    }
                }
                    .matchedGeometryEffect(id: "status", in: activityNamespace, isSource: showClosedActivity)
                    .frame(width: viewModel.status == .opened ? 20 : sideWidth + usageWidth)
                    .padding(.trailing, viewModel.status == .opened ? 0 : 4)
            }
        }
        .frame(height: closedNotchSize.height)
    }

    private var sideWidth: CGFloat {
        max(0, closedNotchSize.height - 12) + 10
    }

    // MARK: - Opened Header Content

    /// Width of the opened header left of the camera housing (nil without one)
    private var roomLeftOfCamera: CGFloat? {
        viewModel.hasPhysicalNotch ? max(0, (notchSize.width - closedNotchSize.width) / 2 - 12) : nil
    }

    @ViewBuilder
    private var openedHeaderContent: some View {
        HStack(spacing: 12) {
            let summary = crewSummary
            HStack(spacing: 8) {
                if approveFromNotch {
                    // Its glyph, not its frame, lines up with the rows below
                    AutoApproveButton()
                        .padding(.horizontal, -5)
                }
                let detail = summary.detail.map {
                    Text($0)
                        .fontWeight(.medium)
                        .foregroundColor(summary.isRequest ? accent.attentionColor : .ink.opacity(0.5))
                }
                // In a narrow panel the count gives way, so the status stays clear of the camera
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text(summary.total)
                            .fontWeight(.semibold)
                            .foregroundColor(.ink.opacity(0.9))
                        detail
                    }
                    detail
                }
            }
            .font(.system(size: 12))
            .monospacedDigit()
            .lineLimit(1)
            .padding(.leading, 8)
            .frame(maxWidth: roomLeftOfCamera, alignment: .leading)

            Spacer()

            Button {
                viewModel.notchClose()
                AppWindows.showTokenHistory()
            } label: {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.ink.opacity(0.5))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Token history")

            KeepAwakeButton(controller: keepAwake)

            // Settings
            Button {
                viewModel.notchClose()
                AppWindows.showSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.ink.opacity(0.5))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .help("Settings")
            .buttonStyle(.plain)
        }
    }

    // MARK: - Content View (Opened State)

    @ViewBuilder
    private var contentView: some View {
        Group {
            switch viewModel.contentType {
            case .instances:
                SessionListView(
                    sessionMonitor: sessionMonitor,
                    viewModel: viewModel
                )
            case .banner(let session):
                FinishedBanner(session: session) {
                    viewModel.notchClose()
                    Task { await SessionFocuser.focus(session) }
                }
            case .notice(let notice):
                NoticeBanner(notice: notice) {
                    viewModel.contentType = .instances
                }
            case .chat(let session):
                ChatView(
                    sessionId: session.sessionId,
                    initialSession: session,
                    sessionMonitor: sessionMonitor,
                    viewModel: viewModel
                )
                // Force a fresh ChatView when switching sessions — otherwise
                // @State (history, session, scroll position) leaks from the
                // previous session and the view shows the wrong conversation.
                // Keyed on sessionId only (not the whole SessionState) so
                // per-event updates still reuse the view.
                .id(session.sessionId)
            }
        }
        .frame(width: notchSize.width - 24) // Fixed width to prevent text reflow
    }

    // MARK: - Event Handlers

    private func handleProcessingChange() {
        if isAnyProcessing || hasPendingPermission {
            // Show claude activity when processing or waiting for permission
            activityCoordinator.showActivity(type: .claude)
            isVisible = true
        } else if hasWaitingForInput || showsQuietUsage {
            // Keep visible for waiting-for-input (or the quiet usage notch) without the spinner
            activityCoordinator.hideActivity()
            isVisible = true
        } else {
            // Hide activity when done
            activityCoordinator.hideActivity()

            // Delay hiding the notch until animation completes
            // Don't hide on non-notched devices - users need a visible target
            if viewModel.status == .closed && viewModel.hasPhysicalNotch {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    if !isAnyProcessing && !hasPendingPermission && !hasWaitingForInput && !showsQuietUsage && viewModel.status == .closed {
                        isVisible = false
                    }
                }
            }
        }
    }

    private func handleStatusChange(from oldStatus: NotchStatus, to newStatus: NotchStatus) {
        if newStatus == .opened && oldStatus != .opened {
            effects.play(.open)
        }
        switch newStatus {
        case .opened, .popping:
            isVisible = true
            // Clear waiting-for-input timestamps only when manually opened (user acknowledged)
            if viewModel.openReason == .click || viewModel.openReason == .hover || viewModel.openReason == .keyboard {
                waitingForInputTimestamps.removeAll()
            }
        case .closed:
            // Don't hide on non-notched devices - users need a visible target
            guard viewModel.hasPhysicalNotch else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                if viewModel.status == .closed && !isAnyProcessing && !hasPendingPermission && !hasWaitingForInput && !showsQuietUsage && !activityCoordinator.expandingActivity.show {
                    isVisible = false
                }
            }
        }
    }

    /// One sound per new request (keyed by the request, so a second approval
    /// in the same session is announced too)
    private func handlePendingSessionsChange(_ sessions: [SessionState]) {
        let currentIds = Set(sessions.compactMap { $0.pendingToolId })
        let newPendingIds = currentIds.subtracting(previousPendingIds)

        if !newPendingIds.isEmpty {
            effects.play(.needsYou)
            let isQuestion = sessions.contains { $0.pendingToolId.map(newPendingIds.contains) == true && $0.pendingToolName == "AskUserQuestion" }
            AppSettings.play(isQuestion ? AppSettings.questionSound : AppSettings.attentionSound)
            if AppSettings.openNotchOnRequest &&
               viewModel.status == .closed &&
               !TerminalVisibilityDetector.isTerminalVisibleOnCurrentSpace() {
                viewModel.notchOpen(reason: .notification)
            }
        }

        previousPendingIds = currentIds
    }

    private func handleWaitingForInputChange(_ instances: [SessionState]) {
        // Get sessions that are now waiting for input
        let waitingForInputSessions = instances.filter { $0.phase == .waitingForInput }
        let currentIds = Set(waitingForInputSessions.map { $0.sessionId })
        let newWaitingIds = currentIds.subtracting(previousWaitingForInputIds)

        // Track timestamps for newly waiting sessions
        let now = Date()
        for session in waitingForInputSessions where newWaitingIds.contains(session.sessionId) {
            waitingForInputTimestamps[session.sessionId] = now
        }

        // Clean up timestamps for sessions no longer waiting
        let staleIds = Set(waitingForInputTimestamps.keys).subtracting(currentIds)
        for staleId in staleIds {
            waitingForInputTimestamps.removeValue(forKey: staleId)
        }

        // Bounce the notch when a session newly enters waitingForInput state
        if !newWaitingIds.isEmpty {
            // Get the sessions that just entered waitingForInput
            let newlyWaitingSessions = waitingForInputSessions.filter { newWaitingIds.contains($0.sessionId) }

            // Sound and banner only for sessions the user isn't already looking at
            Task {
                guard await shouldPlayNotificationSound(for: newlyWaitingSessions) else { return }
                AppSettings.play(AppSettings.notificationSound)
                if AppSettings.showFinishedBanner, let session = newlyWaitingSessions.first {
                    viewModel.showBanner(for: session)
                }
            }

            effects.play(.finished)

            // Schedule hiding the checkmark after 30 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [self] in
                // Trigger a UI update to re-evaluate hasWaitingForInput
                handleProcessingChange()
            }
        }

        previousWaitingForInputIds = currentIds
    }

    /// Determine if notification sound should play for the given sessions
    /// Returns true if ANY session is not actively focused
    private func shouldPlayNotificationSound(for sessions: [SessionState]) async -> Bool {
        for session in sessions where !(await SessionFocuser.isFocused(session)) {
            return true
        }

        return false
    }
}

/// A grip on the panel's bottom edge: drag down or up for height, sideways
/// for width. Double-click returns to the automatic size.
private struct PanelResizeHandle: View {
    @ObservedObject var viewModel: NotchViewModel
    @AppStorage(AppearanceKeys.panelWidth) private var panelWidth: Double = 0
    @AppStorage(AppearanceKeys.panelHeight) private var panelHeight: Double = 0
    @State private var dragStart: CGSize?
    @State private var isHovered = false

    var body: some View {
        Capsule()
            .fill(Color.ink.opacity(isHovered || dragStart != nil ? 0.4 : 0.14))
            .frame(width: 36, height: 4)
            .frame(width: 96, height: 14)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .pointerStyle(.frameResize(position: .bottom))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStart ?? startSize
                        dragStart = start
                        // Both sides move by the drag (against a screen edge, the far side moves twice)
                        panelWidth = Double((start.width + value.translation.width * 2).clamped(to: viewModel.panelWidthRange))
                        panelHeight = Double((start.height + value.translation.height).clamped(to: viewModel.panelHeightRange))
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .onTapGesture(count: 2) {
                panelWidth = 0
                panelHeight = 0
            }
            .help("Drag to resize. Double-click to reset.")
            .animation(.easeOut(duration: 0.15), value: isHovered)
    }

    /// The size the drag starts from: the panel's current width and height,
    /// without the extra room a waiting request gets
    private var startSize: CGSize {
        let size = viewModel.openedSize
        return CGSize(width: size.width, height: size.height - (viewModel.showsRequest ? 260 : 0))
    }
}
