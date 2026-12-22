import AppKit
import Combine
import FinderSync
import ServiceManagement
import SwiftUI

private func localized(_ english: String, _ chinese: String) -> String {
    Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true ? chinese : english
}

private func summaryText(for summary: RepositorySummary) -> String {
    if !summary.hasChanges {
        return localized("Clean", "干净")
    }
    var parts: [String] = []
    if summary.conflict > 0 {
        parts.append(localized("\(summary.conflict) conflict", "\(summary.conflict) 冲突"))
    }
    if summary.modified > 0 {
        parts.append(localized("\(summary.modified) modified", "\(summary.modified) 已修改"))
    }
    let stagedTotal = summary.added + summary.staged
    if stagedTotal > 0 {
        parts.append(localized("\(stagedTotal) staged", "\(stagedTotal) 已暂存"))
    }
    if summary.untracked > 0 {
        parts.append(localized("\(summary.untracked) untracked", "\(summary.untracked) 未跟踪"))
    }
    return parts.joined(separator: localized(", ", "，"))
}

private enum PanelTab: Hashable, CaseIterable {
    case checklist
    case repositories
    case general
    case about

    var title: String {
        switch self {
        case .checklist: return localized("Checklist", "状态检查")
        case .repositories: return localized("Repositories", "仓库管理")
        case .general: return localized("General", "通用")
        case .about: return localized("About", "关于")
        }
    }

    var systemImage: String {
        switch self {
        case .checklist: return "checklist"
        case .repositories: return "folder"
        case .general: return "gearshape"
        case .about: return "info.circle"
        }
    }
}

@MainActor
private final class PanelState: ObservableObject {
    @Published var selectedTab: PanelTab = .checklist
}

@main
struct GitDotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let monitor = Monitor(onChange: { SnapshotStore.shared.publish($0) })
    private lazy var conflictMonitor = BadgeConflictMonitor(monitor: monitor)
    private lazy var checklistMonitor = ChecklistMonitor(monitor: monitor, conflictMonitor: conflictMonitor)
    private let panelState = PanelState()
    private var statusItem: NSStatusItem?
    private var panelWindow: NSWindow?
    private var mainMenu: NSMenu?
    private var windowsMenu: NSMenu?
    private var errorSubscription: AnyCancellable?
    private var screenObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?

    private static let preferredPanelContentSize = NSSize(width: 640, height: 400)

    func applicationWillTerminate(_ notification: Notification) {
        SnapshotStore.shared.stop()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setFill()
            for x in [2, 10] {
                for y in [2, 10] {
                    NSBezierPath(ovalIn: NSRect(x: x, y: y, width: 6, height: 6)).fill()
                }
            }
            return true
        }
        image.isTemplate = true
        if let button = item.button {
            button.image = image
            button.setAccessibilityLabel("GitDot")
            button.toolTip = "GitDot — See what changed."
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let window = self.panelWindow else { return }
                self.applyFixedPanelSize(to: window, on: window.screen ?? Self.activeScreen(), center: false)
            }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.installMainMenu()
            }
        }

        startGitDotIPC(monitor: monitor)
        monitor.start()
        conflictMonitor.start()
        checklistMonitor.start()
        errorSubscription = monitor.$errorMessage.compactMap { $0 }.receive(on: RunLoop.main).sink { [weak self] message in
            self?.monitor.clearError()
            let alert = NSAlert()
            alert.messageText = "GitDot"
            alert.informativeText = message
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "presentedFinderGuide"), !FIFinderSyncController.isExtensionEnabled {
            defaults.set(true, forKey: "presentedFinderGuide")
            DispatchQueue.main.async { self.presentGuide() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openManagementPanel()
        return true
    }

    private func installMainMenu() {
        if let existing = mainMenu {
            if NSApp.mainMenu !== existing {
                NSApp.mainMenu = existing
            }
            if let windowsMenu, NSApp.windowsMenu !== windowsMenu {
                NSApp.windowsMenu = windowsMenu
            }
            return
        }

        let bar = NSMenu()

        // Application menu ("GitDot")
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "GitDot")
        let aboutItem = NSMenuItem(
            title: localized("About GitDot", "关于 GitDot"),
            action: #selector(openAboutTab),
            keyEquivalent: ""
        )
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())

        let hideItem = NSMenuItem(
            title: localized("Hide GitDot", "隐藏 GitDot"),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        hideItem.target = NSApp
        appMenu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(
            title: localized("Hide Others", "隐藏其他"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        hideOthersItem.target = NSApp
        appMenu.addItem(hideOthersItem)

        let showAllItem = NSMenuItem(
            title: localized("Show All", "全部显示"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        showAllItem.target = NSApp
        appMenu.addItem(showAllItem)
        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: localized("Quit GitDot", "退出 GitDot"),
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        bar.addItem(appMenuItem)

        // Edit menu so standard keyboard editing (Cut/Copy/Paste/Select All) works in text fields
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: localized("Edit", "编辑"))
        editMenu.addItem(withTitle: localized("Undo", "撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: localized("Redo", "重做"), action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: localized("Cut", "剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: localized("Copy", "拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: localized("Paste", "粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: localized("Select All", "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        bar.addItem(editMenuItem)

        // Window menu (Close / Minimize; no Zoom since the panel is fixed-size)
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: localized("Window", "窗口"))
        windowMenu.addItem(withTitle: localized("Close", "关闭"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: localized("Minimize", "最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        bar.addItem(windowMenuItem)

        mainMenu = bar
        windowsMenu = windowMenu
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windowMenu
    }

    private func presentGuide() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = localized("Show Git badges in Finder", "在 Finder 中显示 Git 角标")
        alert.informativeText = localized(
            "Enable GitDot under Finder Extensions in System Settings, then add a repository or project folder from the Management Panel.",
            "在系统设置的「Finder 扩展」中启用 GitDot，再通过管理面板添加仓库或项目父目录。")
        alert.addButton(withTitle: localized("Open Extension Settings", "打开扩展设置"))
        alert.addButton(withTitle: localized("Later", "稍后"))
        if alert.runModal() == .alertFirstButtonReturn { enableExtension() }
    }

    @objc private func enableExtension() {
        FIFinderSyncController.showExtensionManagementInterface()
    }

    private func chooseFolder(parent: Bool) {
        let panel = NSOpenPanel()
        panel.title = parent ? localized("Add project parent folder", "添加项目父目录") : localized("Add individual repository", "添加单独仓库")
        panel.prompt = localized("Add", "添加")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        if parent { monitor.addParent(folder) } else { monitor.addRepository(folder) }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func openAboutTab() {
        let alreadyVisible = panelWindow?.isVisible == true && panelWindow?.isMiniaturized != true
        showManagementPanel(tab: .about, centerOnActiveScreen: !alreadyVisible)
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || event?.type == .rightMouseDown
            || (event?.modifierFlags.contains(.control) == true
                && (event?.type == .leftMouseUp || event?.type == .leftMouseDown))
        if isRightClick {
            showStatusContextMenu()
        } else {
            openManagementPanel()
        }
    }

    private func showStatusContextMenu() {
        guard let button = statusItem?.button else { return }
        let menu = NSMenu(title: "GitDot")
        menu.autoenablesItems = false
        let quitItem = NSMenuItem(
            title: "Quit GitDot",
            action: #selector(quit),
            keyEquivalent: ""
        )
        quitItem.target = self
        menu.addItem(quitItem)
        let origin = NSPoint(x: 0, y: button.isFlipped ? button.bounds.height + 4 : -4)
        button.highlight(true)
        menu.popUp(positioning: nil, at: origin, in: button)
        button.highlight(false)
    }

    private func openManagementPanel() {
        let alreadyVisible = panelWindow?.isVisible == true && panelWindow?.isMiniaturized != true
        showManagementPanel(centerOnActiveScreen: !alreadyVisible)
    }

    private static func activeScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        if let screenWithMouse = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return screenWithMouse
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func applyFixedPanelSize(to window: NSWindow, on targetScreen: NSScreen?, center: Bool) {
        let screen = targetScreen ?? window.screen ?? Self.activeScreen()
        let preferred = Self.preferredPanelContentSize
        let preferredFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: preferred)).size
        let chromeWidth = preferredFrame.width - preferred.width
        let chromeHeight = preferredFrame.height - preferred.height

        var targetContent = preferred
        if let visible = screen?.visibleFrame {
            let maxFrameWidth = max(360, floor(visible.width - 24))
            let maxFrameHeight = max(280, floor(visible.height - 24))
            targetContent = NSSize(
                width: min(preferred.width, max(320, maxFrameWidth - chromeWidth)),
                height: min(preferred.height, max(240, maxFrameHeight - chromeHeight))
            )
        }
        let targetFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContent)).size
        window.minSize = targetFrameSize
        window.maxSize = targetFrameSize
        window.setContentSize(targetContent)

        if let visible = screen?.visibleFrame {
            var frame = window.frame
            if center {
                frame.origin.x = floor(visible.minX + (visible.width - frame.width) / 2)
                frame.origin.y = floor(visible.minY + (visible.height - frame.height) / 2)
            }
            frame.origin.x = min(max(frame.origin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
            frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
            window.setFrame(frame, display: true)
        } else if center {
            window.center()
        }
    }

    private func showManagementPanel(tab: PanelTab? = nil, centerOnActiveScreen: Bool = true) {
        if let tab {
            panelState.selectedTab = tab
        }
        checklistMonitor.recheck()
        installMainMenu()
        let wasAccessory = NSApp.activationPolicy() != .regular
        if wasAccessory {
            NSApp.setActivationPolicy(.regular)
        }

        if panelWindow == nil {
            let view = ManagementPanelView(
                monitor: monitor,
                checklistMonitor: checklistMonitor,
                panelState: panelState,
                chooseFolder: chooseFolder,
                openExtensionSettings: enableExtension
            )
            let hostingController = NSHostingController(rootView: view)
            hostingController.sizingOptions = []
            let window = NSWindow(contentViewController: hostingController)
            window.title = localized("GitDot", "GitDot 管理面板")
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.collectionBehavior = [.moveToActiveSpace]
            window.standardWindowButton(.zoomButton)?.isEnabled = false
            window.isReleasedWhenClosed = false
            window.delegate = self
            panelWindow = window
        }

        guard let window = panelWindow else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        let targetScreen = centerOnActiveScreen ? Self.activeScreen() : (window.screen ?? Self.activeScreen())
        applyFixedPanelSize(to: window, on: targetScreen, center: centerOnActiveScreen)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if wasAccessory {
            // Re-assert activation once the .accessory -> .regular policy transition settles so the top-left app menu bar is immediately interactive.
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        false
    }

    func windowWillClose(_ notification: Notification) {
        guard let closedWindow = notification.object as? NSWindow, closedWindow === panelWindow else { return }
        closedWindow.makeFirstResponder(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let stillOpen = self.panelWindow?.isVisible == true || self.panelWindow?.isMiniaturized == true
            if !stillOpen && NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}

private struct ManagementPanelView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var checklistMonitor: ChecklistMonitor
    @ObservedObject var panelState: PanelState
    let chooseFolder: (Bool) -> Void
    let openExtensionSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            Group {
                switch panelState.selectedTab {
                case .checklist:
                    ChecklistTabView(
                        checklistMonitor: checklistMonitor,
                        openExtensionSettings: openExtensionSettings,
                        openRepositoriesTab: { panelState.selectedTab = .repositories }
                    )
                case .repositories:
                    RepositoriesTabView(
                        monitor: monitor,
                        chooseFolder: chooseFolder
                    )
                case .general:
                    GeneralTabView(monitor: monitor)
                case .about:
                    AboutTabView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            checklistMonitor.recheck()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            checklistMonitor.recheck()
        }
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(PanelTab.allCases, id: \.self) { tab in
                let selected = panelState.selectedTab == tab
                Button {
                    panelState.selectedTab = tab
                    if tab == .checklist { checklistMonitor.recheck() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.systemImage)
                        Text(tab.title)
                        if tab == .checklist && checklistMonitor.report.failedCount > 0 {
                            Text("\(checklistMonitor.report.failedCount)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(.red))
                        }
                    }
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private enum PanelSpacing {
    static let outerHorizontal: CGFloat = 18
    static let outerVertical: CGFloat = 14
    static let sectionSpacing: CGFloat = 12
    static let sectionHeaderGap: CGFloat = 10
    static let cardPaddingHorizontal: CGFloat = 14
    static let cardPaddingVertical: CGFloat = 9
    static let checklistRowPaddingVertical: CGFloat = 13
    static let cardCornerRadius: CGFloat = 10
}

private struct PanelCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: PanelSpacing.cardCornerRadius, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: PanelSpacing.cardCornerRadius, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
        )
    }
}

private struct PanelSection<HeaderTrailing: View, Content: View>: View {
    let title: String
    @ViewBuilder let headerTrailing: () -> HeaderTrailing
    @ViewBuilder let content: () -> Content

    init(
        _ title: String,
        @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.headerTrailing = headerTrailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PanelSpacing.sectionHeaderGap) {
            HStack(alignment: .center, spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                headerTrailing()
            }
            .padding(.horizontal, 2)
            content()
        }
    }
}

private struct ChecklistTabView: View {
    @ObservedObject var checklistMonitor: ChecklistMonitor
    let openExtensionSettings: () -> Void
    let openRepositoriesTab: () -> Void

    var body: some View {
        ScrollView {
            PanelSection(checklistTitle) {
                PanelCard {
                    ForEach(Array(checklistMonitor.report.items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Divider()
                                .padding(.leading, PanelSpacing.cardPaddingHorizontal)
                        }
                        checklistRow(item)
                            .padding(.horizontal, PanelSpacing.cardPaddingHorizontal)
                            .padding(.vertical, PanelSpacing.checklistRowPaddingVertical)
                    }
                }
            }
            .padding(.horizontal, PanelSpacing.outerHorizontal)
            .padding(.vertical, PanelSpacing.outerVertical)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var checklistTitle: String {
        let report = checklistMonitor.report
        if report.failedCount > 0 {
            return localized("\(report.failedCount) item(s) need attention", "\(report.failedCount) 项需要注意")
        }
        if report.items.contains(where: { $0.kind == .badgeNotBlocked(.checking) }) {
            return localized("Checking Finder…", "正在检查 Finder…")
        }
        if report.items.contains(where: { $0.kind == .badgeNotBlocked(.submitted) }) {
            return localized("Check in Finder", "到 Finder 看一眼")
        }
        if report.hasPendingCheck {
            return localized("Waiting for a monitored folder in Finder", "等待在 Finder 打开受监控的文件夹")
        }
        return localized("Finder connection is working", "Finder 连接正常")
    }

    @ViewBuilder
    private func checklistRow(_ item: ChecklistItem) -> some View {
        let pending = item.kind == .badgeNotBlocked(.pending) || item.kind == .badgeNotBlocked(.checking)
        let submitted = item.kind == .badgeNotBlocked(.submitted)
        let symbol = submitted ? "eye" : (pending ? "clock" : (item.passed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
        let color: Color = submitted ? .blue : (pending ? .secondary : (item.passed ? .green : .orange))
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .font(.title3)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                switch item.kind {
                case .finderExtension(let enabled):
                    Text(enabled ? localized("Finder badge permission · Enabled", "Finder 角标权限 · 已开启")
                                 : localized("Finder badges are disabled", "Finder 角标未开启"))
                        .font(.body.weight(.medium))
                    if enabled {
                        Text(localized("macOS allows GitDot to show badges in Finder.", "macOS 已允许 GitDot 在 Finder 中显示角标。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(localized(
                            "Enable GitDot Finder to show Git status next to files. In System Settings, go to General → Login Items & Extensions → Finder.",
                            "开启 GitDot Finder 后，才能在文件旁显示 Git 状态。路径：系统设置 → 通用 → 登录项与扩展 → Finder。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        Button(localized("Open Extension Settings", "打开扩展设置"), action: openExtensionSettings)
                            .controlSize(.small)
                            .padding(.top, 2)
                    }

                case .gitAvailable(let version):
                    Text(localized("Git available", "Git 可用"))
                        .font(.body.weight(.medium))
                    if let version {
                        Text(version)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(localized(
                            "System Git (/usr/bin/git) was not found. Install Apple Command Line Tools by running `xcode-select --install` in Terminal.",
                            "未找到系统 Git（/usr/bin/git）。请在终端运行 xcode-select --install 安装 Apple 命令行开发者工具。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                case .watchDirectories(let repoCount, let parentCount):
                    Text(item.passed ? localized("Monitoring enabled", "已启用监控")
                                     : localized("Monitoring not enabled", "监控未启用"))
                        .font(.body.weight(.medium))
                    if item.passed {
                        if repoCount > 0 {
                            Text(repoCount == 1
                                 ? localized("1 active repository", "正在监控 1 个仓库")
                                 : localized("\(repoCount) active repositories", "正在监控 \(repoCount) 个仓库"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(parentCount == 1
                                 ? localized("1 parent folder (0 repositories found)", "1 个项目父目录（暂未发现仓库）")
                                 : localized("\(parentCount) parent folders (0 repositories found)", "\(parentCount) 个项目父目录（暂未发现仓库）"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(localized(
                            "Add a project folder or repository, or resume monitoring an existing one.",
                            "添加项目父目录或仓库，或恢复已暂停的监控。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        Button(localized("Open Repositories", "前往仓库管理"), action: openRepositoriesTab)
                            .controlSize(.small)
                            .padding(.top, 2)
                    }

                case .badgeNotBlocked(.pending):
                    Text(localized("Badge display check", "角标显示检查"))
                        .font(.body.weight(.medium))
                    Text(localized(
                        "Open a monitored repository or a configured project folder in Finder. GitDot checks automatically.",
                        "在 Finder 打开仓库或已添加的项目父目录，GitDot 会自动检查。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                case .badgeNotBlocked(.checking):
                    Text(localized("Checking badge display…", "正在检查角标…"))
                        .font(.body.weight(.medium))

                case .badgeNotBlocked(.submitted):
                    Text(localized("Check in Finder", "到 Finder 看一眼"))
                        .font(.body.weight(.medium))
                    Text(localized(
                        "Look for Git status dots next to file names.",
                        "看看文件名旁有没有 Git 状态小点。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                case .badgeNotBlocked(.ok):
                    Text(localized("Finder connection is working", "Finder 连接正常"))
                        .font(.body.weight(.medium))
                    Text(localized(
                        "Look next to file names in Finder to confirm the badges are visible.",
                        "请看 Finder 文件名旁有没有 Git 状态小点，GitDot 无法自动确认它是否显示。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                case .badgeNotBlocked(.badgesMayBeBlocked(let conflictingExtensions)):
                    Text(localized("Badges may not be visible", "角标可能未显示"))
                        .font(.body.weight(.medium))
                    Text(localized(
                        "If there are no Git status dots next to files, recheck first. If they are still missing, check other Finder extensions.",
                        "如果文件名旁没有 Git 状态小点，先重新检测；仍然没有，再检查其他 Finder 扩展。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    if !conflictingExtensions.isEmpty {
                        let names = conflictingExtensions.joined(separator: ", ")
                        Text(localized("Other enabled extensions: \(names)", "其他已开启的扩展：\(names)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Button(localized("Recheck", "重新检测")) { checklistMonitor.recheck() }
                            .controlSize(.small)
                        Button(localized("Open Extension Settings", "打开扩展设置"), action: openExtensionSettings)
                            .controlSize(.small)
                        Button(localized("Restart Finder", "重启 Finder")) { checklistMonitor.restartFinder() }
                            .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
            }
        }
    }
}

private struct RepositoriesTabView: View {
    @ObservedObject var monitor: Monitor
    let chooseFolder: (Bool) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PanelSpacing.sectionSpacing) {
                PanelSection(localized("Project parent folders", "项目父目录")) {
                    addSectionButton(tooltip: localized("Add project parent folder", "添加项目父目录")) {
                        chooseFolder(true)
                    }
                } content: {
                    PanelCard {
                        if monitor.parents.isEmpty {
                            Text(localized(
                                "No project parent folders configured. Add a parent folder to auto-discover repositories inside it.",
                                "尚未配置项目父目录。添加项目父目录可自动发现其中的仓库。"
                            ))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, PanelSpacing.cardPaddingHorizontal)
                            .padding(.vertical, PanelSpacing.cardPaddingVertical)
                        } else {
                            ForEach(Array(monitor.parents.enumerated()), id: \.element) { index, path in
                                if index > 0 {
                                    Divider()
                                        .padding(.leading, PanelSpacing.cardPaddingHorizontal)
                                }
                                parentRow(path)
                                    .padding(.horizontal, PanelSpacing.cardPaddingHorizontal)
                                    .padding(.vertical, PanelSpacing.cardPaddingVertical)
                            }
                        }
                    }
                }

                PanelSection(localized("Individual repositories", "单独仓库")) {
                    addSectionButton(tooltip: localized("Add individual repository", "添加单独仓库")) {
                        chooseFolder(false)
                    }
                } content: {
                    PanelCard {
                        if monitor.manualRepositories.isEmpty {
                            Text(localized(
                                "No individual repositories added. Repositories inside enabled parent folders are tracked automatically.",
                                "未单独添加仓库。已启用父目录下的仓库会自动跟踪。"
                            ))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, PanelSpacing.cardPaddingHorizontal)
                            .padding(.vertical, PanelSpacing.cardPaddingVertical)
                        } else {
                            ForEach(Array(monitor.manualRepositories.enumerated()), id: \.element) { index, path in
                                if index > 0 {
                                    Divider()
                                        .padding(.leading, PanelSpacing.cardPaddingHorizontal)
                                }
                                repositoryRow(path)
                                    .padding(.horizontal, PanelSpacing.cardPaddingHorizontal)
                                    .padding(.vertical, PanelSpacing.cardPaddingVertical)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, PanelSpacing.outerHorizontal)
            .padding(.vertical, PanelSpacing.outerVertical)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func addSectionButton(tooltip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .padding(.trailing, PanelSpacing.cardPaddingHorizontal - 2)
        .help(tooltip)
        .accessibilityLabel(tooltip)
    }

    private func parentRow(_ path: String) -> some View {
        let isEnabled = !monitor.disabledParents.contains(path)
        let isUnreadable = isEnabled && monitor.unreadablePaths.contains(path)
        let shortPath = GitEngine.abbreviateHomePath(path)

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(.body.weight(.medium))
                    .foregroundStyle(isEnabled ? .primary : .secondary)
                Text(shortPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isUnreadable {
                    noAccessBanner(for: path)
                }
            }
            .help(path)
            Spacer()
            rowControls(
                name: URL(fileURLWithPath: path).lastPathComponent,
                isEnabled: isEnabled,
                onToggle: { monitor.setParentEnabled(path, enabled: $0) },
                onRemove: { monitor.removeParent(path) }
            )
        }
    }

    private func repositoryRow(_ path: String) -> some View {
        let isEnabled = !monitor.disabledRepositories.contains(path)
        let isUnreadable = isEnabled && monitor.unreadablePaths.contains(path)
        let summary = monitor.summaries[path]
        let shortPath = GitEngine.abbreviateHomePath(path)

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(.body.weight(.medium))
                    .foregroundStyle(isEnabled ? .primary : .secondary)
                Text(shortPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isUnreadable {
                    noAccessBanner(for: path)
                } else if !isEnabled {
                    Text(localized("Paused, no badges", "已暂停，不显示角标"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let summary {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(summary.hasChanges ? Color.secondary : Color.green)
                            .frame(width: 7, height: 7)
                        Text(summaryText(for: summary))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(localized("Scanning…", "扫描中…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .help(path)
            Spacer()
            rowControls(
                name: URL(fileURLWithPath: path).lastPathComponent,
                isEnabled: isEnabled,
                onToggle: { monitor.setRepositoryEnabled(path, enabled: $0) },
                onRemove: { monitor.removeRepository(path) }
            )
        }
    }

    private func noAccessBanner(for path: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(localized("Cannot read this folder: no access", "无法读取此文件夹：无访问权限"))
                .font(.caption)
                .foregroundStyle(.orange)
            HStack(spacing: 8) {
                Button(localized("Open Privacy Settings", "打开隐私设置")) {
                    ChecklistMonitor.openPrivacySettings()
                }
                .controlSize(.small)
                Button(localized("Retry", "重试")) {
                    monitor.rescan(path: path)
                }
                .controlSize(.small)
            }
        }
        .padding(.top, 2)
    }

    private func rowControls(name: String, isEnabled: Bool,
                             onToggle: @escaping (Bool) -> Void,
                             onRemove: @escaping () -> Void) -> some View {
        let removeLabel = localized("Remove \(name) from monitoring", "从监控列表移除 \(name)")
        return HStack(alignment: .center, spacing: 8) {
            Toggle(localized("Monitor \(name)", "监控 \(name)"),
                   isOn: Binding(get: { isEnabled }, set: onToggle))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .help(isEnabled ? localized("Pause monitoring", "暂停监控")
                                : localized("Resume monitoring", "恢复监控"))
            Button(action: onRemove) {
                Image(systemName: "minus.circle")
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(removeLabel)
            .accessibilityLabel(removeLabel)
        }
    }
}

private struct GeneralTabView: View {
    @ObservedObject var monitor: Monitor
    @AppStorage("showClean") private var showClean = true
    @AppStorage("showIgnored") private var showIgnored = true
    @AppStorage("showDirectories") private var showDirectories = true
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var depthText: String
    @FocusState private var depthFieldFocused: Bool

    init(monitor: Monitor) {
        self.monitor = monitor
        _depthText = State(initialValue: "\(monitor.discoveryMaxDepth)")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PanelSpacing.sectionSpacing) {
                PanelSection(localized("Discovery", "自动发现")) {
                    PanelCard {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(localized("Scan depth", "扫描深度"))
                                Spacer()
                                TextField(
                                    "",
                                    text: $depthText,
                                    prompt: Text("\(GitEngine.minDiscoveryMaxDepth)-\(GitEngine.maxDiscoveryMaxDepth)")
                                )
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 40)
                                .focused($depthFieldFocused)
                                .onSubmit {
                                    commitDepth()
                                }
                                Text(localized("levels", "层"))
                                    .foregroundStyle(.secondary)
                            }
                            Text(localized(
                                "Max subfolder levels to search for repositories (1-10, default \(GitEngine.defaultDiscoveryMaxDepth)); rescans on change.",
                                "向下搜索 Git 仓库的最大层数（1-10，默认 \(GitEngine.defaultDiscoveryMaxDepth)），修改后自动重新扫描"
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, PanelSpacing.cardPaddingHorizontal)
                        .padding(.vertical, PanelSpacing.cardPaddingVertical)
                    }
                }

                PanelSection(localized("Startup", "启动")) {
                    PanelCard {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(localized("Launch at login", "登录时启动"))
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                                    set: changeLoginItem
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                            }
                            if loginStatus == .requiresApproval {
                                Button(localized("Approve in Login Items…", "在登录项中批准…")) {
                                    SMAppService.openSystemSettingsLoginItems()
                                }
                                .controlSize(.small)
                            }
                            if let loginError {
                                Text(loginError)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, PanelSpacing.cardPaddingHorizontal)
                        .padding(.vertical, PanelSpacing.cardPaddingVertical)
                    }
                }

                PanelSection(localized("Finder badges", "Finder 角标")) {
                    PanelCard {
                        BadgeToggleRow(
                            title: localized("Show unchanged files", "显示未修改文件角标"),
                            detail: localized(
                                "Show a green check on unchanged tracked files.",
                                "为未修改的已跟踪文件显示绿色对勾。"
                            ),
                            isOn: $showClean
                        )
                        Divider()
                            .padding(.leading, PanelSpacing.cardPaddingHorizontal)
                        BadgeToggleRow(
                            title: localized("Show ignored files", "显示已忽略文件角标"),
                            detail: localized(
                                "Show a gray dash on ignored files and folders.",
                                "为已忽略的文件和文件夹显示灰色横杠。"
                            ),
                            isOn: $showIgnored
                        )
                        Divider()
                            .padding(.leading, PanelSpacing.cardPaddingHorizontal)
                        BadgeToggleRow(
                            title: localized("Show folder status", "显示目录聚合角标"),
                            detail: localized(
                                "Show the highest-priority change inside each folder.",
                                "显示文件夹内优先级最高的文件状态。"
                            ),
                            isOn: $showDirectories
                        )
                    }
                }
            }
            .padding(.horizontal, PanelSpacing.outerHorizontal)
            .padding(.vertical, PanelSpacing.outerVertical)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onAppear {
            depthText = "\(monitor.discoveryMaxDepth)"
        }
        .onDisappear {
            commitDepth()
        }
        .onChange(of: depthFieldFocused) { _, focused in
            if !focused {
                commitDepth()
            }
        }
        .onChange(of: monitor.discoveryMaxDepth) { _, newValue in
            if !depthFieldFocused {
                depthText = "\(newValue)"
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
        .onChange(of: [showClean, showIgnored, showDirectories]) {
            NotificationCenter.default.post(name: Notification.Name("GitDotBadgePreferencesChanged"), object: nil)
        }
    }

    private func commitDepth() {
        let resolved = GitEngine.parseDiscoveryMaxDepth(depthText, fallback: monitor.discoveryMaxDepth)
        depthText = "\(resolved)"
        if resolved != monitor.discoveryMaxDepth {
            monitor.setDiscoveryMaxDepth(resolved)
        }
    }

    private func changeLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch { loginError = error.localizedDescription }
        loginStatus = SMAppService.mainApp.status
    }
}

private struct BadgeToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityHidden(true)
            Spacer()
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityHint(detail)
        }
        .padding(.horizontal, PanelSpacing.cardPaddingHorizontal)
        .padding(.vertical, 5)
    }
}

private struct AboutTabView: View {
    private var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "GitDot"
    }

    private var versionString: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.6"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "7"
        return localized("Version \(short) (\(build))", "版本 \(short) (\(build))")
    }

    private var copyright: String {
        Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String
            ?? "Copyright © 2026 GitDot contributors"
    }

    var body: some View {
        VStack(spacing: PanelSpacing.sectionSpacing) {
            Spacer()
            if let icon = NSImage(named: NSImage.applicationIconName) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 64, height: 64)
            }
            VStack(spacing: 4) {
                Text(appName)
                    .font(.title2.weight(.semibold))
                Text(versionString)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(localized(
                "See what changed. Lightweight, strictly read-only Git status badges directly in macOS Finder.",
                "See what changed. 轻量、严格只读的 macOS Finder 原生 Git 状态角标工具。"
            ))
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 380)

            VStack(spacing: 4) {
                Text(localized("License: MIT License", "开源协议：MIT License"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(copyright)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.top, 2)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, PanelSpacing.outerHorizontal)
        .padding(.vertical, PanelSpacing.outerVertical)
    }
}
