import SwiftUI
import MeMeetCore

struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var contentAreaWidth: CGFloat = 888

    private var hasListColumn: Bool {
        appState.selectedSection == .dictations || appState.selectedSection == .meetings
    }

    private var toolbarSearchWidth: CGFloat {
        let preferred: CGFloat = 300
        guard hasListColumn else { return preferred }
        let minimumGapFromList: CGFloat = 14
        let maxWithoutOverlap = contentAreaWidth - 2 * (MeMeetTheme.listColumnWidth + minimumGapFromList)
        return max(150, min(preferred, floor(maxWithoutOverlap)))
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $appState.columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 214, ideal: 232, max: 260)
                .background(MeMeetTheme.sidebarBg.ignoresSafeArea())
        } detail: {
            contentArea
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { contentAreaWidth = proxy.size.width }
                            .onChange(of: proxy.size.width) { _, newWidth in
                                if abs(contentAreaWidth - newWidth) >= 1 {
                                    contentAreaWidth = newWidth
                                }
                            }
                    }
                )
                .background(MeMeetTheme.detailBg.ignoresSafeArea())
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItem(placement: .principal) {
                ToolbarSearchTriggerPill(
                    placeholder: appState.tr("Search meetings, dictations, terms…", ru: "Поиск созвонов, диктовок, терминов…"),
                    query: appState.searchQuery,
                    shortcutBadge: "⌘K",
                    height: 34,
                    onTap: {
                        appState.openSearchPopup()
                    }
                )
                .frame(width: toolbarSearchWidth, height: 34)
            }
        }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .overlay {
            if appState.isSearchPopupPresented {
                SpotlightSearchOverlay(appState: appState)
                    .transition(.opacity.combined(with: .scale(scale: 0.985, anchor: .top)))
                    .zIndex(50)
            }
        }
        .animation(.easeOut(duration: 0.14), value: appState.isSearchPopupPresented)
        .background(MeMeetTheme.detailBg)
        .background(WindowTitlebarConfigurator())
        .sheet(isPresented: $appState.showOnboardingWindow) {
            OnboardingView(appState: appState, onFinish: {
                appState.showOnboardingWindow = false
            })
        }
        .sheet(isPresented: Bindable(appState.modelAndUpdateStore).showUpdateSheet) {
            if let release = appState.modelAndUpdateStore.availableRelease {
                UpdateAvailableSheet(appState: appState, release: release) {
                    appState.modelAndUpdateStore.showUpdateSheet = false
                }
            }
        }
    }

    // MARK: - Left Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Primary Record button + Import Audio button (matching reference layout)
            HStack(spacing: 8) {
                Button {
                    if appState.selectedSection == .dictations && !appState.isMeetingRecording {
                        appState.toggleDictation()
                    } else {
                        appState.toggleMeetingRecording()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: isPrimaryRecording ? "stop.circle.fill" : "record.circle")
                            .font(.system(size: 14, weight: .semibold))
                        Text(recordButtonTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        Capsule()
                            .fill(isPrimaryRecording ? MeMeetTheme.recordRed : MeMeetTheme.recordGreen)
                    )
                }
                .buttonStyle(.plain)
                .disabled(appState.dictationPhase == .finalizing)

                Button {
                    appState.importAndTranscribeAudioFile()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.06))
                            .overlay(Circle().stroke(MeMeetTheme.border, lineWidth: 1))
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textPrimary)
                    }
                    .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .help(appState.tr("Import audio file (.wav / .m4a / .mp3)", ru: "Импортировать аудиофайл (.wav / .m4a / .mp3)"))
            }
            .padding(.top, 6)

            // Main Navigation
            VStack(spacing: 3) {
                ForEach(SidebarSection.allCases) { section in
                    sidebarItem(section)
                }

                // Opens standalone floating Settings window
                Button {
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 13))
                            .foregroundStyle(MeMeetTheme.textSecondary)
                            .frame(width: 18)
                        Text(appState.tr("Settings", ru: "Настройки"))
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.85))
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7.5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)

            Spacer()

            if let release = appState.modelAndUpdateStore.availableRelease {
                Button {
                    appState.modelAndUpdateStore.showUpdateSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(appState.tr(
                            "Update \(release.tagName) available",
                            ru: "Обновление \(release.tagName)"
                        ))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }
                    .foregroundStyle(MeMeetTheme.recordGreen)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6.5)
                    .background(
                        Capsule()
                            .fill(MeMeetTheme.recordGreen.opacity(0.13))
                            .overlay(
                                Capsule().stroke(MeMeetTheme.recordGreen.opacity(0.32), lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .help(appState.tr("View release notes & download", ru: "Посмотреть изменения и скачать"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(MeMeetTheme.sidebarBg)
    }

    private var isPrimaryRecording: Bool {
        appState.isMeetingRecording || appState.dictationPhase == .recording
    }

    private var recordButtonTitle: String {
        if appState.isMeetingRecording { return appState.tr("Stop Meeting", ru: "Стоп созвон") }
        switch appState.dictationPhase {
        case .idle:
            return appState.selectedSection == .dictations
                ? appState.tr("Record", ru: "Запись")
                : appState.tr("Record Call", ru: "Записать созвон")
        case .recording:
            return appState.tr("Stop", ru: "Стоп")
        case .finalizing:
            return appState.tr("Finishing…", ru: "Завершение…")
        }
    }

    private func sidebarItem(_ section: SidebarSection) -> some View {
        let isSelected = appState.selectedSection == section
        return Button {
            appState.selectedSection = section
        } label: {
            HStack(spacing: 10) {
                Image(systemName: section.icon)
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? .white : MeMeetTheme.textSecondary)
                    .frame(width: 18)

                Text(section.title(for: appState.appLanguage))
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .white : MeMeetTheme.textPrimary.opacity(0.85))

                if section == .meetings && appState.isMeetingRecording {
                    Circle()
                        .fill(MeMeetTheme.recordRed)
                        .frame(width: 7, height: 7)
                }

                Spacer()

                if let count = badgeCount(for: section), count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isSelected ? .white.opacity(0.85) : MeMeetTheme.textMuted)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? MeMeetTheme.selectedRowBg : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func badgeCount(for section: SidebarSection) -> Int? {
        switch section {
        case .dictations: return appState.dictations.count
        case .meetings: return appState.meetings.count
        case .people: return appState.speakerProfiles.count
        case .dictionary: return appState.unifiedDictionaryEntries.count
        }
    }

    // MARK: - Main Content Area

    @ViewBuilder
    private var contentArea: some View {
        switch appState.selectedSection {
        case .dictations:
            HStack(spacing: 0) {
                DictationListView(appState: appState)
                    .frame(width: MeMeetTheme.listColumnWidth)
                    .background(MeMeetTheme.listBg)

                Rectangle()
                    .fill(MeMeetTheme.border)
                    .frame(width: 1)

                DictationDetailView(appState: appState)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MeMeetTheme.detailBg)
            }
        case .meetings:
            MeetingsWorkspaceView(appState: appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MeMeetTheme.detailBg)
        case .people:
            PeopleView(appState: appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MeMeetTheme.detailBg)
        case .dictionary:
            DictionaryView(appState: appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MeMeetTheme.detailBg)
        }
    }
}

// MARK: - AppKit-Backed Toolbar Search Trigger Pill

/// Native AppKit-backed clickable search trigger hosted in the transparent macOS window toolbar.
/// Guarantees reliable first-click activation (never swallowed by window titlebar dragging)
/// and opens the Spotlight search overlay on tap.
private struct ToolbarSearchTriggerPill: NSViewRepresentable {
    let placeholder: String
    let query: String
    let shortcutBadge: String
    let height: CGFloat
    let onTap: () -> Void

    func makeNSView(context: Context) -> ToolbarSearchTriggerNSView {
        let view = ToolbarSearchTriggerNSView(preferredHeight: height)
        view.onTap = onTap
        view.sync(placeholder: placeholder, query: query, shortcutBadge: shortcutBadge)
        return view
    }

    func updateNSView(_ nsView: ToolbarSearchTriggerNSView, context: Context) {
        nsView.onTap = onTap
        nsView.sync(placeholder: placeholder, query: query, shortcutBadge: shortcutBadge)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ToolbarSearchTriggerNSView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 280, height: height)
    }
}

private final class ToolbarSearchTriggerNSView: NSView {
    var onTap: (() -> Void)?

    private let preferredHeight: CGFloat
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(preferredHeight: CGFloat) {
        self.preferredHeight = preferredHeight
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: preferredHeight))
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        wantsLayer = true
        layer?.cornerRadius = preferredHeight / 2.0
        layer?.masksToBounds = true
        updateAppearance()

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        let symConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        iconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(symConfig)
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.48)
        addSubview(iconView)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addSubview(label)

        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 4.5
        badgeContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.07).cgColor
        addSubview(badgeContainer)

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        badgeLabel.textColor = NSColor.white.withAlphaComponent(0.48)
        badgeLabel.alignment = .center
        badgeContainer.addSubview(badgeLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: badgeContainer.leadingAnchor, constant: -8),

            badgeContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            badgeContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            badgeContainer.heightAnchor.constraint(equalToConstant: 19),

            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 6),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -6),
            badgeLabel.centerYAnchor.constraint(equalTo: badgeContainer.centerYAnchor)
        ])
    }

    func sync(placeholder: String, query: String, shortcutBadge: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            label.stringValue = placeholder
            label.textColor = NSColor.white.withAlphaComponent(0.44)
            iconView.contentTintColor = NSColor.white.withAlphaComponent(0.48)
        } else {
            label.stringValue = trimmed
            label.textColor = NSColor.white.withAlphaComponent(0.92)
            iconView.contentTintColor = NSColor(srgbRed: 0.23, green: 0.51, blue: 0.96, alpha: 1.0)
        }
        badgeLabel.stringValue = shortcutBadge
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
        NSCursor.pointingHand.push()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
        NSCursor.pop()
    }

    override func mouseDown(with event: NSEvent) {
        onTap?()
    }

    private func updateAppearance() {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.09 : 0.055).cgColor
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.18 : 0.11).cgColor
    }
}
