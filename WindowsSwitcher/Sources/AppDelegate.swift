import AppKit
import SwiftUI
import Carbon
import Combine

// Carbon 修饰键常量（来自 Carbon HIToolbox/Events.h）
// 正确的值：cmdKey = 256, shiftKey = 512, optionKey = 2048, controlKey = 4096
private let carbonCmdKey: UInt32 = 256          // ⌘ Command (cmdKey = 1 << 8)
private let carbonShiftKey: UInt32 = 512        // ⇧ Shift (shiftKey = 1 << 9)
private let carbonOptionKey: UInt32 = 2048      // ⌥ Option (optionKey = 1 << 11)
private let carbonControlKey: UInt32 = 4096     // ⌃ Control (controlKey = 1 << 12)

/// 协调窗口销毁后的界面刷新与预览缓存清理。
///
/// 刷新动作在主线程同步发生，缓存清理通过独立任务异步执行，避免阻塞窗口列表更新。
final class WindowDestroyedEventCoordinator {
    private let previewCacheInvalidator: any PreviewCacheInvalidating

    init(previewCacheInvalidator: any PreviewCacheInvalidating) {
        self.previewCacheInvalidator = previewCacheInvalidator
    }

    /// 处理窗口销毁事件，并返回可供测试或调用方等待的缓存清理任务。
    @discardableResult
    @MainActor
    func handle(windowID: CGWindowID, refreshWindows: () -> Void) -> Task<Void, Never> {
        refreshWindows()
        let previewCacheInvalidator = previewCacheInvalidator
        return Task {
            await previewCacheInvalidator.invalidateCache(for: windowID)
        }
    }
}

/// 状态栏布局菜单项携带的不可变执行上下文。
///
/// 目标窗口直接绑定到菜单项，避免菜单关闭回调先清空共享状态而吞掉动作。
private final class WindowLayoutMenuActionContext: NSObject {
    let actionID: WindowLayoutActionID?
    let target: WindowModel

    init(actionID: WindowLayoutActionID?, target: WindowModel) {
        self.actionID = actionID
        self.target = target
    }
}

/// 状态栏窗口布局菜单的自定义行。
///
/// AppKit 原生快捷键列无法复用 SwiftUI 中的快捷键徽标样式，因此这里使用与
/// `WindowLayoutShortcutBadge` 相同的字体、尺寸、圆角和颜色，同时仍由对应的
/// `NSMenuItem` 保存 `keyEquivalent`，不影响菜单键盘响应。
private final class WindowLayoutStatusMenuItemView: NSView {
    private weak var menuItem: NSMenuItem?
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")
    private var pointerInside = false
    private var pointerTrackingArea: NSTrackingArea?

    init(menuItem: NSMenuItem, title: String, symbolName: String, chord: KeyChord?) {
        self.menuItem = menuItem
        super.init(frame: NSRect(x: 0, y: 0, width: 310, height: 32))

        wantsLayer = true

        iconView.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: title
        )?.withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
        iconView.imageScaling = .scaleProportionallyDown

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail

        shortcutLabel.stringValue = chord?.displayText ?? L10n.text("未设置")
        shortcutLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        shortcutLabel.alignment = .center
        shortcutLabel.lineBreakMode = .byClipping
        shortcutLabel.wantsLayer = true
        shortcutLabel.layer?.cornerRadius = 5

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(shortcutLabel)
        updateColors()

        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)
        setAccessibilityHelp(L10n.format("快捷键 %@", shortcutLabel.stringValue))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 310, height: 32)
    }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 12, y: 7, width: 22, height: 18)
        shortcutLabel.frame = NSRect(x: bounds.width - 100, y: 5, width: 88, height: 22)
        titleLabel.frame = NSRect(
            x: 44,
            y: 7,
            width: max(0, shortcutLabel.frame.minX - 54),
            height: 18
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTrackingArea { removeTrackingArea(pointerTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pointerTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        pointerInside = true
        updateColors()
    }

    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        updateColors()
    }

    /// 自定义菜单行的所有可见区域都由行本身接收鼠标事件。
    ///
    /// 否则文字、图标和快捷键标签可能成为命中视图，导致只有部分区域能执行菜单动作。
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)),
              let menuItem,
              menuItem.isEnabled,
              let action = menuItem.action else { return }
        menuItem.menu?.cancelTracking()
        NSApp.sendAction(action, to: menuItem.target, from: menuItem)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let isEnabled = menuItem?.isEnabled ?? false
        let isHighlighted = pointerInside && isEnabled
        layer?.backgroundColor = isHighlighted
            ? NSColor.selectedContentBackgroundColor.cgColor
            : NSColor.clear.cgColor
        titleLabel.textColor = isHighlighted
            ? .selectedMenuItemTextColor
            : (isEnabled ? .labelColor : .disabledControlTextColor)
        iconView.contentTintColor = isHighlighted
            ? .selectedMenuItemTextColor
            : (isEnabled ? .controlAccentColor : .disabledControlTextColor)
        shortcutLabel.textColor = isHighlighted
            ? .selectedMenuItemTextColor
            : (isEnabled ? .secondaryLabelColor : .disabledControlTextColor)
        shortcutLabel.layer?.backgroundColor = isHighlighted
            ? NSColor.white.withAlphaComponent(0.18).cgColor
            : NSColor.controlBackgroundColor.withAlphaComponent(0.72).cgColor
    }
}

/// 状态栏窗口布局子菜单的目标窗口标题行。
///
/// 固定宽度避免超长窗口标题撑大整个子菜单；完整标题通过悬停提示保留。
private final class WindowLayoutStatusMenuTargetView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")

    init(title: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 310, height: 28))
        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.toolTip = title
        addSubview(titleLabel)

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 310, height: 28)
    }

    override func layout() {
        super.layout()
        titleLabel.frame = NSRect(x: 12, y: 5, width: bounds.width - 24, height: 18)
    }
}

/// 独立窗口布局面板。
///
/// 非激活面板默认不一定能成为键盘窗口，显式允许成为 key window 后，ESC 才能沿
/// responder chain 触发 `cancelOperation`。
private final class WindowLayoutActionPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var switchPanelWindow: NSWindow?
    private var actionPanelWindow: NSPanel?
    private var settingsWindow: NSWindow?  // 设置窗口引用
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var globalMouseMonitor: Any?   // 鼠标点击全局监听器
    private var globalEscKeyMonitor: Any?  // ESC 键全局监听器
    private let windowManager = WindowManager.shared
    private let previewGenerator = PreviewGenerator()
    private lazy var windowDestroyedEventCoordinator = WindowDestroyedEventCoordinator(
        previewCacheInvalidator: previewGenerator
    )
    private let filterEngine = FilterEngine()
    private let windowLayoutService = WindowLayoutService()
    private let configManager = ConfigManager.shared
    private let hotKeyManager = HotKeyManager()
    private var layoutHotKeysSuspended = false
    private var layoutFallbackLocalMonitor: Any?
    private var layoutFallbackGlobalMonitor: Any?
    private var actionPanelLocalEscapeMonitor: Any?
    private var actionPanelGlobalEscapeMonitor: Any?
    private var lastLayoutShortcutSignature: (keyCode: UInt32, modifiers: UInt32, time: Date)?
    private var frozenStatusMenuWindow: WindowModel?
    private var lastLayoutTarget: WindowModel?
    private var isPanelVisible = false
    private var lastHotKeyTime: Date = .distantPast
    private var switchPanelViewModel: SwitchPanelViewModel?
    private var dockPreviewWindow: NSWindow?
    private var dockPreviewCancellable: AnyCancellable?
    private var dockPreviewItemsCancellable: AnyCancellable?
    /// 已定位过的预览项 ID 序列，用于跳过"只更新标题"引发的重复定位
    private var dockPreviewLayoutSignature: [CGWindowID] = []
    private var dockPreviewHoverCancellable: AnyCancellable?
    private var largePreviewCancellable: AnyCancellable?
    private var selectedWindowCancellable: AnyCancellable?  // 监听选中窗口变化

    // 标记是否已完成延迟初始化
    private var deferredInitCompleted = false
    private var dockPreviewConfigCancellable: AnyCancellable?

    // 后台预取定时器：定期生成所有窗口预览并缓存，唤起切换器时直接命中
    private var previewPrefetchTimer: DispatchSourceTimer?

    // 监听切换器快捷键的修饰键状态
    private var wasSwitchModifierPressed = false  // 跟踪切换器快捷键修饰键状态
    private var panelShowTime: CFAbsoluteTime = 0  // 面板显示时间，用于忽略假释放事件
    private let ignoreReleaseDelay: CFAbsoluteTime = 0.15  // 忽略面板显示后 150ms 内的释放事件

    // 快速切换：按住组合键不放时延迟显示面板
    private var panelShowDelayTimer: Timer?
    private var pendingSwitchWindow: WindowModel?  // 待切换的窗口（用于快速切换）
    private var pendingSwitchReversed: Bool = false  // 是否反向切换

    // 版本更新提示窗口
    private var updateNotificationController: UpdateNotificationWindowController?
    // 安装进度窗口
    private var installProgressController: InstallProgressWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let startTime = CFAbsoluteTimeGetCurrent()
        Logger.info("=== Application starting ===")

        // === 第一阶段：核心初始化（必须同步完成）===

        // 确保作为菜单栏应用运行，不显示 Dock 图标
        NSApp.setActivationPolicy(.accessory)
        Logger.info("1. Activation policy set")

        // 同步开机启动状态
        LaunchAtLoginManager.shared.syncStatus()
        Logger.info("2. Launch at login synced")

        // 设置菜单栏
        setupMenuBar()
        Logger.info("3. MenuBar setup complete")

        // 注册信号处理器，捕获异常退出并恢复系统快捷键
        setupSignalHandlers()

        // 注册退出处理器，确保应用退出时恢复系统快捷键
        atexit_b {
            restoreAllSystemHotKeys()
        }

        let coreInitTime = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        Logger.info("=== Core init completed in \(coreInitTime)ms ===")

        // === 第二阶段：自动显示设置界面 ===
        showSettingsOnLaunch()

        // === 第三阶段：延迟初始化（非必要组件，后台执行）===
        // 旧版 window_activity_* 逐条记录一次性并入顺序快照（幂等，迁移后删除旧键）
        LegacyWindowActivityStore.migrateIntoOrderStore()
        // 清理过期的窗口顺序记录（超过保留期未出现的窗口）
        WindowOrderStore.shared.prune(olderThan: Date().addingTimeInterval(-WindowOrderStore.retentionInterval))
        // 周期性清理：长期不重启也能修剪过期记录
        scheduleOrderStorePruning()

        // 恢复上次保存的窗口顺序：程序重启/重装后切换器顺序保持不变
        WindowManager.shared.restorePersistedOrder()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.performDeferredInitialization()
        }
    }

    /// 周期性清理顺序快照的定时器
    private var orderPruneTimer: Timer?

    /// 每天修剪一次超过保留期的窗口顺序记录（启动时已执行过一轮）
    private func scheduleOrderStorePruning() {
        orderPruneTimer?.invalidate()
        orderPruneTimer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { _ in
            WindowOrderStore.shared.prune(olderThan: Date().addingTimeInterval(-WindowOrderStore.retentionInterval))
        }
    }

    /// 延迟初始化：加载非必要组件
    private func performDeferredInitialization() {
        guard !deferredInitCompleted else { return }
        deferredInitCompleted = true

        Logger.info("=== Starting deferred initialization ===")

        // 请求权限
        requestPermissions()
        Logger.info("4. Permissions requested")

        // 设置快捷键
        setupHotKeys()
        Logger.info("5. HotKeys setup complete")

        // Carbon 在部分系统组合键上可能不投递事件，增加 AppKit 监听作为容错通道。
        setupWindowLayoutHotKeyFallbackMonitors()
        Logger.info("5.0 Window layout hotkey fallback monitors setup complete")

        // 监听快捷键配置变化
        setupHotKeyChangeListener()
        Logger.info("5.1 HotKey change listener setup complete")

        // 监听 Option 键释放
        setupOptionKeyMonitor()
        Logger.info("6. Option key monitor setup complete")

        // 启动程序坞预览功能
        Logger.info("7. Calling setupDockPreview...")
        setupDockPreview()
        Logger.info("8. setupDockPreview complete")

        // 启动自动更新检查（如果已启用）
        setupAutoUpdateCheck()
        Logger.info("9. Auto update check setup complete")

        // 监听 DMG 挂载，检测新版本安装
        setupDMGMountMonitor()
        Logger.info("10. DMG mount monitor setup complete")

        // 启动后台预览预取（定期缓存所有窗口预览，唤起切换器时直接命中）
        startPreviewPrefetcher()
        Logger.info("11. Preview prefetcher started")

        Logger.info("=== Deferred initialization completed ===")
    }

    /// 后台预览预取任务；面板显示或新一轮交互开始时取消，避免占满截图队列。
    private var previewPrefetchTask: Task<Void, Never>?
    private var previewPrefetchGeneration: UInt64 = 0

    // MARK: - 后台预览预取
    /// 启动后台定时器，定期生成所有窗口预览并预热缓存
    /// 面板可见时跳过（面板有自己的实时加载逻辑），避免重复截图
    private func startPreviewPrefetcher() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 3, repeating: BackgroundPreviewPolicy.refreshInterval,
                       leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isPanelVisible else { return }
                self.startPreviewPrefetchTask()
            }
        }
        timer.resume()
        previewPrefetchTimer = timer
    }

    /// 启动一次后台预览预取；所有状态决策在 MainActor 上完成。
    @MainActor
    private func startPreviewPrefetchTask() {
        guard !isPanelVisible, !DockPreviewManager.shared.isPreviewVisible else { return }
        guard PermissionManager.shared.screenRecordingStatus.isAuthorized else { return }
        // 上轮尚未结束时复用任务，避免慢截图被定时器不断取消并重新排队。
        guard previewPrefetchTask == nil else { return }
        previewPrefetchGeneration &+= 1
        let generation = previewPrefetchGeneration
        let windows = windowManager.getAllWindows(forceRefresh: false)
        guard !windows.isEmpty else { return }
        let sizeConfig = ConfigManager.shared.config.appearance.previewSize.dimensions
        let previewSize = CGSize(width: sizeConfig.width, height: sizeConfig.height)
        let candidates = backgroundPreviewCandidates(from: windows)
        let thumbnails = BackgroundPreviewPolicy.thumbnails(from: candidates)
        let fullResolution = BackgroundPreviewPolicy.fullResolution(
            from: candidates, enabled: configManager.config.behavior.showBackgroundPreview
        )

        previewPrefetchTask = Task(priority: .background) { [weak self, previewGenerator] in
            await previewGenerator.prefetchPreviews(for: thumbnails, size: previewSize)
            guard !Task.isCancelled else { return }
            await previewGenerator.prefetchFullResolutionPreviews(for: fullResolution)
            await MainActor.run {
                guard let self else { return }
                guard self.previewPrefetchGeneration == generation else { return }
                self.previewPrefetchTask = nil
            }
        }
    }

    /// 取消后台预取，给切换器和 Dock 的交互截图让出队列。
    @MainActor
    private func cancelPreviewPrefetch() {
        previewPrefetchGeneration &+= 1
        previewPrefetchTask?.cancel()
        previewPrefetchTask = nil
    }

    /// 唤起切换器时，同步用缓存的预览图填充 viewModel（命中内存缓存瞬时完成，避免后面窗口空白）
    @MainActor
    private func prefillCachedPreviews(for windows: [WindowModel], viewModel: SwitchPanelViewModel) {
        let windowsToPrefill = SwitchPanelPreviewLoadPolicy.windowsToLoad(from: windows)
        var filled = 0
        for window in windowsToPrefill {
            // 直接查内存缓存，同步填充，面板显示前完成
            if let cached = previewGenerator.getCachedPreviewSync(for: window) {
                viewModel.previewImages[window.id] = cached
                filled += 1
            }
        }
        Logger.info("==> Prefilled \(filled)/\(windowsToPrefill.count) cached previews (sync)")
    }

    /// 设置自动更新检查
    private func setupAutoUpdateCheck() {
        // 监听自动检查更新通知
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleUpdateAvailable),
            name: .updateAvailable,
            object: nil
        )

        // 监听安装进度窗口显示通知
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleShowInstallProgress),
            name: .showInstallProgress,
            object: nil
        )

        if ConfigManager.shared.config.update.autoCheckEnabled {
            UpdateService.shared.startAutoCheck()
        } else {
            // 只有自动检查关闭时才手动检查一次
            checkForUpdateOnLaunch()
        }
    }

    /// 处理自动检查更新发现新版本的通知
    @objc private func handleUpdateAvailable() {
        Logger.operation("自动更新检查", detail: "发现新版本，显示更新提示")
        showUpdateNotification()
    }

    /// 处理显示安装进度窗口的通知
    @objc private func handleShowInstallProgress() {
        Logger.operation("静默安装", detail: "显示安装进度窗口")
        showInstallProgress()
    }

    // MARK: - DMG 挂载监听

    /// 监听 DMG 挂载，检测新版本安装
    private func setupDMGMountMonitor() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleVolumeDidMount(_:)),
            name: NSWorkspace.didMountNotification,
            object: nil
        )
    }

    @objc private func handleVolumeDidMount(_ notification: Notification) {
        guard let volumeURL = notification.userInfo?["NSDevicePath"] as? String else { return }

        // 检查挂载卷中是否包含 WindowsSwitcher.app
        let appPath = "\(volumeURL)/WindowsSwitcher.app"
        guard FileManager.default.fileExists(atPath: appPath) else { return }

        Logger.operation("DMG 挂载检测", detail: "检测到包含 WindowsSwitcher.app 的卷: \(volumeURL)")

        // 读取挂载卷中应用的版本号
        let dmgPlistPath = "\(appPath)/Contents/Info.plist"
        guard let dmgVersion = readVersionFromPlist(at: dmgPlistPath) else {
            Logger.operation("DMG 挂载检测", detail: "无法读取 DMG 中应用版本号")
            return
        }

        // 读取当前应用的版本号
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"

        Logger.operation("DMG 挂载检测", detail: "当前版本: \(currentVersion)(\(currentBuild)), DMG 版本: \(dmgVersion.version)(\(dmgVersion.build))")

        // 比较版本号：DMG 版本是否比当前版本新
        guard isDmgVersionNewer(dmgVersion: dmgVersion, currentVersion: currentVersion, currentBuild: currentBuild) else {
            Logger.operation("DMG 挂载检测", detail: "DMG 版本不比当前版本新，忽略")
            return
        }

        // 弹出提示：检测到新版本，是否关闭应用并安装
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.showDMGUpdateAlert(dmgAppPath: appPath, version: dmgVersion.version)
        }
    }

    /// 从 Info.plist 读取版本号
    private func readVersionFromPlist(at path: String) -> (version: String, build: String)? {
        guard let data = FileManager.default.contents(atPath: path),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        let version = plist["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = plist["CFBundleVersion"] as? String ?? "0"
        return (version, build)
    }

    /// 比较版本号
    private func isDmgVersionNewer(dmgVersion: (version: String, build: String), currentVersion: String, currentBuild: String) -> Bool {
        // 先比较构建号
        let dmgBuild = Int(dmgVersion.build) ?? 0
        let curBuild = Int(currentBuild) ?? 0
        if dmgBuild != curBuild {
            return dmgBuild > curBuild
        }
        // 构建号相同则比较版本号
        return dmgVersion.version.compare(currentVersion, options: .numeric) == .orderedDescending
    }

    /// 显示 DMG 更新提示
    private func showDMGUpdateAlert(dmgAppPath: String, version: String) {
        let alert = NSAlert()
        alert.messageText = L10n.format("检测到新版本 v%@", version)
        alert.informativeText = L10n.text("已检测到 WindowsSwitcher 安装包，需要关闭当前应用才能完成安装。关闭后将自动完成安装并重启。")
        alert.addButton(withTitle: L10n.text("关闭并安装"))
        alert.addButton(withTitle: L10n.text("稍后"))
        alert.alertStyle = .informational

        if alert.runModal() == .alertFirstButtonReturn {
            // 使用后台脚本执行：终止当前应用 → 复制新版本 → 启动新版本
            let targetPath = "/Applications/WindowsSwitcher.app"
            let script = """
            killall WindowsSwitcher 2>/dev/null; sleep 1; rm -rf '\(targetPath)'; cp -R '\(dmgAppPath)' '\(targetPath)'; sleep 0.5; open '\(targetPath)'
            """
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", script]
            try? process.run()
            NSApp.terminate(nil)
        }
    }

    /// 首次启动时检查版本更新
    private func checkForUpdateOnLaunch() {
        Logger.operation("启动更新检查", detail: "开始执行")
        Task {
            await UpdateService.shared.checkForUpdate()

            // 如果有新版本，显示更新提示
            Logger.operation("启动更新检查", detail: "检查完成, updateAvailable: \(UpdateService.shared.updateAvailable)")
            if UpdateService.shared.updateAvailable {
                await MainActor.run {
                    Logger.operation("启动更新检查", detail: "准备显示更新提示窗口")
                    showUpdateNotification()
                }
            }
        }
    }

    /// 显示版本更新提示窗口
    private func showUpdateNotification() {
        Logger.operation("更新提示", detail: "创建窗口控制器")
        updateNotificationController = UpdateNotificationWindowController { [weak self] in
            self?.updateNotificationController?.close()
            self?.updateNotificationController = nil
        }
        updateNotificationController?.show()
        Logger.operation("更新提示", detail: "窗口已显示")
    }

    /// 显示安装进度窗口
    private func showInstallProgress() {
        Logger.operation("安装进度", detail: "创建窗口控制器")
        installProgressController = InstallProgressWindowController { [weak self] in
            self?.installProgressController?.close()
            self?.installProgressController = nil
        }
        installProgressController?.show()

        // 开始静默安装
        if let fileURL = UpdateDownloadManager.shared.localFileURL {
            SilentInstaller.shared.install(from: fileURL) { result in
                switch result {
                case .success:
                    Logger.operation("静默安装", detail: "安装成功", result: "成功")
                case .failure(let error):
                    Logger.operation("静默安装", detail: "安装失败: \(error.localizedDescription)", result: "失败")
                }
            }
        }
    }

    /// 启动时自动显示设置界面
    private func showSettingsOnLaunch() {
        let defaults = UserDefaults.standard
        let firstLaunch = !defaults.bool(forKey: "hasShownInitialSettings")
        guard firstLaunch || !PermissionManager.shared.hasAllRequiredPermissions else { return }
        defaults.set(true, forKey: "hasShownInitialSettings")
        // 显示设置窗口
        DispatchQueue.main.async {
            self.openSettings()
        }
    }

    private var suppressedSystemHotKeys = Set<CGSSymbolicHotKey>()

    // 按当前配置和注册结果更新接管范围，保留未被使用的原生快捷键。
    private func disableSystemHotKeysIfNeeded() {
        let identifiers = Set(["switch", "reverseSwitch", "appSwitch", "appSwitchReverse"]
            .filter { hotKeyManager.isRegistered($0) })
        let required = NativeHotKeyPolicy.suppressedKeys(
            config: configManager.config.hotKeys,
            registeredIdentifiers: identifiers,
            accessibilityAuthorized: AXIsProcessTrusted()
        )
        for key in suppressedSystemHotKeys.subtracting(required) {
            CGSSymbolicHotKeyEnabled(key.rawValue, true)
        }
        for key in required.subtracting(suppressedSystemHotKeys) {
            CGSSymbolicHotKeyEnabled(key.rawValue, false)
        }
        suppressedSystemHotKeys = required
    }

    func applicationWillTerminate(_ notification: Notification) {
        Logger.info("=== Application terminating, restoring system hot keys ===")
        if let monitor = layoutFallbackLocalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = layoutFallbackGlobalMonitor { NSEvent.removeMonitor(monitor) }
        // 退出前保存窗口顺序，保证下次启动能恢复
        WindowManager.shared.flushWindowOrder()
        // 恢复系统快捷键
        restoreAllSystemHotKeys()
    }

    // 设置信号处理器，捕获异常退出信号并恢复系统快捷键
    private func setupSignalHandlers() {
        // 捕获 SIGTERM（优雅终止，如 kill -15）
        signal(SIGTERM) { _ in
            restoreAllSystemHotKeys()
            Logger.info("=== Caught SIGTERM, restored system hot keys ===")
            exit(0)
        }

        // 捕获 SIGINT（Ctrl+C 终止）
        signal(SIGINT) { _ in
            restoreAllSystemHotKeys()
            Logger.info("=== Caught SIGINT, restored system hot keys ===")
            exit(0)
        }

        // 捕获 SIGHUP（终端关闭）
        signal(SIGHUP) { _ in
            restoreAllSystemHotKeys()
            Logger.info("=== Caught SIGHUP, restored system hot keys ===")
            exit(0)
        }

        Logger.info("Signal handlers registered for cleanup on异常 exit")
    }

    // 启动程序坞预览功能
    private func setupDockPreview() {
        Logger.info(">>> setupDockPreview called")

        // 监听配置变化，动态启动/停止程序坞预览
        dockPreviewConfigCancellable = ConfigManager.shared.$config
            .map(\.dockPreview.enabled)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                if enabled {
                    self?.startDockPreview()
                } else {
                    self?.stopDockPreview()
                }
            }

        // 初始状态
        if ConfigManager.shared.config.dockPreview.enabled {
            startDockPreview()
        }
    }

    /// 启动程序坞预览
    private func startDockPreview() {
        Logger.info(">>> Starting Dock Preview...")

        // 程序坞大预览与切换器背景预览共用同一个全分辨率缓存。
        let dockPreviewManager = DockPreviewManager.shared
        dockPreviewManager.configure(previewGenerator: previewGenerator)
        dockPreviewManager.start()
        Logger.info("DockPreviewManager.start() called")

        // Dock 悬停进入预览时通知后台预取让出截图队列，避免与最新预览争抢。
        dockPreviewHoverCancellable = NotificationCenter.default.publisher(for: .dockPreviewHoverStarted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.cancelPreviewPrefetch()
                }
            }

        // 监听预览显示状态变化，创建/隐藏预览窗口
        dockPreviewCancellable = DockPreviewManager.shared.$isPreviewVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isVisible in
                if isVisible {
                    Task { @MainActor in
                        guard let self else { return }
                        self.cancelPreviewPrefetch()
                        self.showDockPreviewPanel()
                    }
                } else {
                    Task { @MainActor in
                        self?.hideDockPreviewPanel()
                        self?.hideLargePreview()
                    }
                }
            }

        // 悬停切换到另一个应用时，预览项内容会变化：
        // 面板必须跟随新的 Dock 图标重新定位并调整尺寸，否则面板会停留在上一个图标上方。
        dockPreviewItemsCancellable = DockPreviewManager.shared.$previewItems
            .receive(on: DispatchQueue.main)
            .sink { [weak self] items in
                Task { @MainActor [weak self] in
                    guard let self, DockPreviewManager.shared.isPreviewVisible else { return }
                    // 只在预览项本身发生变化时重新定位：
                    // 补齐 AX 标题也会重发 previewItems，此时窗口 ID 序列没变，
                    // 重复定位可能因为取不到图标位置而把面板挪到屏幕中央。
                    let signature = items.map(\.id)
                    guard signature != self.dockPreviewLayoutSignature else { return }
                    self.showDockPreviewPanel()
                }
            }

        // 监听大预览项目变化
        largePreviewCancellable = DockPreviewManager.shared.$largePreviewItem
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item in
                if let item = item {
                    self?.showLargePreview(for: item)
                } else {
                    self?.hideLargePreview()
                }
            }
    }

    /// 停止程序坞预览
    private func stopDockPreview() {
        Logger.info(">>> Stopping Dock Preview...")

        // 停止 DockPreviewManager
        DockPreviewManager.shared.stop()
        Logger.info("DockPreviewManager.stop() called")

        // 取消监听
        dockPreviewCancellable?.cancel()
        dockPreviewCancellable = nil
        dockPreviewItemsCancellable?.cancel()
        dockPreviewItemsCancellable = nil
        dockPreviewHoverCancellable?.cancel()
        dockPreviewHoverCancellable = nil
        largePreviewCancellable?.cancel()
        largePreviewCancellable = nil

        // 隐藏预览窗口（在主线程）
        Task { @MainActor in
            self.hideDockPreviewPanel()
        }
    }

    // MARK: - 大预览窗口
    private var largePreviewWindow: NSPanel?

    // 显示程序坞预览面板 - 精确定位在图标上方
    @MainActor
    private func showDockPreviewPanel() {
        // 检查预览项
        let items = DockPreviewManager.shared.previewItems
        guard !items.isEmpty else {
            return
        }

        if dockPreviewWindow == nil {
            createDockPreviewPanel()
        } else {
            // 面板已存在：悬停切换到另一个应用时必须重新定位与调整尺寸，
            // 否则面板会停留在上一个图标上方，用户点到的预览项与应用对不上。
            applyDockPreviewPanelLayout()
        }
        // 记录当前定位对应的预览项：只有预览项本身变化时才需要重新定位
        dockPreviewLayoutSignature = items.map(\.id)
    }

    /// 创建预览面板窗口；尺寸与位置统一由 applyDockPreviewPanelLayout 设置。
    @MainActor
    private func createDockPreviewPanel() {
        let dockPreviewView = DockPreviewPanelView(manager: DockPreviewManager.shared) { [weak self] in
            self?.hideDockPreviewPanel()
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu  // 高显示层级
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.acceptsMouseMovedEvents = true

        // 设置 SwiftUI 内容
        let hostingView = NSHostingView(rootView: dockPreviewView)
        hostingView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        panel.contentView = hostingView

        dockPreviewWindow = panel

        // 先按当前内容确定尺寸与位置，再显示，避免出现一帧错位。
        applyDockPreviewPanelLayout()

        // 添加淡入动画（200-300ms 平滑过渡）
        if ConfigManager.shared.config.dockPreview.showAnimation {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2  // 200ms 动画
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.orderFrontRegardless()
        }
    }

    /// 按当前预览内容更新面板尺寸与位置。
    ///
    /// 面板尺寸必须与 SwiftUI 内容使用同一套公式，否则内容会被裁切并与窗口错位。
    @MainActor
    private func applyDockPreviewPanelLayout() {
        guard let panel = dockPreviewWindow else { return }

        let items = DockPreviewManager.shared.previewItems
        guard !items.isEmpty else { return }

        // 获取配置
        let config = ConfigManager.shared.config.dockPreview
        let previewSize = ConfigManager.shared.config.appearance.previewSize
        let itemWidth = previewSize.itemDimensions.width
        let itemHeight = previewSize.itemDimensions.height
        let panelPadding: CGFloat = DesignTokens.Panel.padding

        // 获取屏幕信息：以图标中心所在屏幕为定位上下文，不能固定使用主屏。
        let iconCenter = DockPreviewManager.shared.getCurrentIconCenter()
        let targetScreen = iconCenter.flatMap { point in
            NSScreen.screens.first { $0.frame.contains(point) }
        } ?? NSScreen.main
        let screenFrame = targetScreen?.frame ?? .zero
        let dockPosition = DockPreviewManager.shared.currentDockPosition
        let dockFrame = DockGeometry.getDockFrame(on: targetScreen)

        // 与 SwiftUI 面板共用同一套布局计算
        let metrics = DockPreviewLayout.metrics(
            itemCount: items.count,
            itemWidth: itemWidth,
            itemHeight: itemHeight,
            panelPadding: panelPadding,
            itemsPerRow: config.maxPreviewCount,
            availableScreenHeight: (targetScreen ?? NSScreen.main)?.visibleFrame.height ?? 800
        )
        let panelWidth = metrics.panelWidth
        let panelHeight = metrics.totalHeight

        // 获取智能间距（如果用户设置了自定义值则使用自定义值，否则使用系统推荐的智能间距）
        let recommendedSpacing = DockGeometry.getRecommendedSpacing(on: targetScreen)

        let verticalSpacing = config.verticalSpacing > 0 ? CGFloat(config.verticalSpacing) : recommendedSpacing.vertical
        let horizontalSpacing = config.horizontalSpacing > 0 ? CGFloat(config.horizontalSpacing) : recommendedSpacing.horizontal

        // 计算面板位置
        var panelX: CGFloat
        var panelY: CGFloat

        // 同步获取图标中心位置（避免 Combine 发布延迟问题）
        if let iconCenter = DockPreviewManager.shared.getCurrentIconCenter() {
            // 精确模式：面板水平居中于图标
            panelX = iconCenter.x - panelWidth / 2
            Logger.debug("[Dock定位] 精确模式: iconCenter=\(iconCenter), panelWidth=\(panelWidth), panelX=\(panelX)")

            switch dockPosition {
            case .bottom:
                panelY = dockFrame.maxY + verticalSpacing
            case .top:
                panelY = dockFrame.minY - panelHeight - verticalSpacing
            case .left:
                panelX = dockFrame.maxX + horizontalSpacing
                panelY = iconCenter.y - panelHeight / 2
            case .right:
                panelX = dockFrame.minX - panelWidth - horizontalSpacing
                panelY = iconCenter.y - panelHeight / 2
            }
        } else {
            // 降级模式：使用 Dock frame 计算位置
            panelX = screenFrame.midX - panelWidth / 2

            switch dockPosition {
            case .bottom:
                panelY = dockFrame.maxY + verticalSpacing
            case .top:
                panelY = dockFrame.minY - panelHeight - verticalSpacing
            case .left:
                panelX = dockFrame.maxX + horizontalSpacing
                panelY = screenFrame.midY - panelHeight / 2
            case .right:
                panelX = dockFrame.minX - panelWidth - horizontalSpacing
                panelY = screenFrame.midY - panelHeight / 2
            }
        }

        // 以目标屏幕的绝对 visibleFrame 做边界限制，保留副屏/负坐标 origin。
        // 注意：需要确保不会把面板拉回到覆盖 Dock 的位置
        switch dockPosition {
        case .bottom:
            // Dock 在底部，面板位于 Dock 上方
            let minY = dockFrame.maxY + verticalSpacing
            panelX = max(screenFrame.minX + 5, min(panelX, screenFrame.maxX - panelWidth - 5))
            panelY = max(minY, min(panelY, screenFrame.maxY - panelHeight - 5))
        case .top:
            // Dock 在顶部，面板位于 Dock 下方
            let maxY = dockFrame.minY - panelHeight - verticalSpacing
            panelX = max(screenFrame.minX + 5, min(panelX, screenFrame.maxX - panelWidth - 5))
            panelY = min(max(5 + screenFrame.minY, panelY), maxY)
        case .left:
            // Dock 在左侧，面板位于 Dock 右侧
            let minX = dockFrame.maxX + horizontalSpacing
            panelX = max(minX, min(panelX, screenFrame.maxX - panelWidth - 5))
            panelY = max(screenFrame.minY + 5, min(panelY, screenFrame.maxY - panelHeight - 5))
        case .right:
            // Dock 在右侧，面板位于 Dock 左侧
            let maxX = dockFrame.minX - panelWidth - horizontalSpacing
            panelX = min(max(screenFrame.minX + 5, panelX), maxX)
            panelY = max(screenFrame.minY + 5, min(panelY, screenFrame.maxY - panelHeight - 5))
        }

        // 设置窗口位置与尺寸（与 SwiftUI 内容尺寸保持一致，避免裁切错位）
        panel.setFrame(
            NSRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight),
            display: true
        )
        if let hostingView = panel.contentView {
            hostingView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight)
        }

        // 更新预览窗口 frame 到 DockPreviewManager（用于鼠标位置检测）
        let panelFrame = CGRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight)
        DockPreviewManager.shared.updatePreviewWindowFrame(panelFrame)
    }

    // 隐藏程序坞预览面板
    @MainActor
    private func hideDockPreviewPanel() {
        // 面板销毁后重置定位签名：下次悬停必须重新创建并定位面板
        dockPreviewLayoutSignature = []
        guard let window = dockPreviewWindow else { return }

        // 立即置 nil 防止重复创建和动画回调丢失
        dockPreviewWindow = nil
        window.orderOut(nil)
    }

    // MARK: - 大预览窗口
    private func showLargePreview(for item: DockPreviewItem) {
        // 隐藏已有的大预览窗口
        hideLargePreview()

        let manager = DockPreviewManager.shared

        // 创建大预览视图
        let largePreviewView = LargeDockPreviewView(
            item: item,
            previewWidth: manager.largePreviewWidth,
            previewHeight: manager.largePreviewHeight,
            previewGenerator: manager.previewGenerator
        )

        // 获取屏幕尺寸，创建全屏面板
        guard let screen = NSScreen.main else { return }
        let screenFrame = screen.frame

        // 创建全屏面板
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: screenFrame.width, height: screenFrame.height),
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating  // 低于 popUpMenu，确保预览面板在上层
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        let hostingView = NSHostingView(rootView: largePreviewView)
        hostingView.frame = NSRect(x: 0, y: 0, width: screenFrame.width, height: screenFrame.height)
        panel.contentView = hostingView
        // 设置面板位置在屏幕左下角（macOS 坐标系原点）
        panel.setFrameOrigin(NSPoint(x: screenFrame.origin.x, y: screenFrame.origin.y))

        // 显示（带动画）
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        largePreviewWindow = panel
    }

    private func hideLargePreview() {
        guard let window = largePreviewWindow else { return }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.1
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        } completionHandler: {
            window.orderOut(nil)
        }

        largePreviewWindow = nil
    }

    // 监听切换器快捷键的修饰键释放 - 根据配置动态检测
    private func setupOptionKeyMonitor() {
        Logger.info("==> setupOptionKeyMonitor called")
        // 授权恢复可重复调用，先移除旧监听，防止一次松键触发多次激活。
        if let monitor = globalKeyMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = localKeyMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = globalMouseMonitor { NSEvent.removeMonitor(monitor) }
        globalKeyMonitor = nil
        localKeyMonitor = nil
        globalMouseMonitor = nil

        // 使用全局监听器捕获修饰键变化事件（即使面板显示时也能捕获）
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return }

            // 获取当前快捷键配置中的修饰键
            let switchModifiers = self.configManager.config.hotKeys.switchModifiers

            // 获取原始的 modifierFlags 原始值（用于调试）
            let rawFlags = event.modifierFlags.rawValue

            // 获取实际的 modifierFlags（排除设备无关标志）
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isCmdPressed = flags.contains(.command)
            let isOptionPressed = flags.contains(.option)
            let isShiftPressed = flags.contains(.shift)
            let isControlPressed = flags.contains(.control)

            // 检查是否有待切换的窗口（快速切换模式）
            if self.pendingSwitchWindow != nil {
                // 检查配置中的修饰键是否全部释放
                var allModifiersReleased = true
                if switchModifiers & carbonCmdKey != 0 && flags.contains(.command) { allModifiersReleased = false }
                if switchModifiers & carbonOptionKey != 0 && flags.contains(.option) { allModifiersReleased = false }
                if switchModifiers & carbonControlKey != 0 && flags.contains(.control) { allModifiersReleased = false }

                if allModifiersReleased {
                    // 快速切换：直接激活目标窗口
                    Logger.operation("快速切换", detail: "修饰键释放，执行快速切换")
                    self.performQuickSwitch()
                    return
                }
            }

            // 只有在面板可见时才处理后续逻辑
            guard self.isPanelVisible else {
                Logger.debug("Global flagsChanged ignored: panel not visible")
                return
            }

            // 详细日志：记录所有修饰键状态
            Logger.flagsChanged("Global: Cmd=\(isCmdPressed), Opt=\(isOptionPressed), Shift=\(isShiftPressed), Ctrl=\(isControlPressed), raw=0x\(String(rawFlags, radix: 16)), config=0x\(String(switchModifiers, radix: 16))")

            // 直接检查配置中的修饰键是否释放
            var allModifiersReleased = true

            // 检查 Cmd
            if switchModifiers & carbonCmdKey != 0 {
                if flags.contains(.command) {
                    allModifiersReleased = false
                }
            }
            // 检查 Option
            if switchModifiers & carbonOptionKey != 0 {
                if flags.contains(.option) {
                    allModifiersReleased = false
                }
            }
            // 检查 Control
            if switchModifiers & carbonControlKey != 0 {
                if flags.contains(.control) {
                    allModifiersReleased = false
                }
            }

            // 检测切换器修饰键释放：当所有配置的修饰键都释放时关闭切换器
            if self.wasSwitchModifierPressed && allModifiersReleased {
                // 检查是否在延迟时间内（忽略面板显示后的假释放事件）
                let timeSinceShow = CFAbsoluteTimeGetCurrent() - self.panelShowTime
                if timeSinceShow < self.ignoreReleaseDelay {
                    let delay = self.ignoreReleaseDelay - timeSinceShow
                    Logger.flagsChanged("Global: Ignoring early release (timeSinceShow=\(String(format: "%.3f", timeSinceShow))s), scheduling check after \(String(format: "%.3f", delay))s")
                    // 安排延迟后的检查
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.checkModifierStateAfterDelay()
                    }
                    return
                }

                Logger.modifierState("释放", detail: "allModifiersReleased=true")
                Logger.info("Global: ALL modifiers RELEASED! Calling activateSelectedAndHide()")
                Task { @MainActor in
                    self.activateSelectedAndHide()
                }
            } else if !allModifiersReleased {
                // 至少有一个修饰键仍然按下，更新状态，保持切换器打开
                self.wasSwitchModifierPressed = true
            }
        }

        // 同时使用本地监听器作为备份
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return event }

            // 只有在面板可见时才处理
            guard self.isPanelVisible else { return event }

            // 获取当前快捷键配置中的修饰键
            let switchModifiers = self.configManager.config.hotKeys.switchModifiers

            // 获取原始的 modifierFlags 原始值
            let rawFlags = event.modifierFlags.rawValue
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isCmdPressed = flags.contains(.command)
            let isOptionPressed = flags.contains(.option)
            let isShiftPressed = flags.contains(.shift)
            let isControlPressed = flags.contains(.control)

            // 详细日志：记录所有修饰键状态
            Logger.flagsChanged("Local: Cmd=\(isCmdPressed), Opt=\(isOptionPressed), Shift=\(isShiftPressed), Ctrl=\(isControlPressed), raw=0x\(String(rawFlags, radix: 16)), config=0x\(String(switchModifiers, radix: 16))")

            // 直接检查配置中的修饰键是否释放
            var allModifiersReleased = true

            // 检查 Cmd
            if switchModifiers & carbonCmdKey != 0 {
                if flags.contains(.command) {
                    allModifiersReleased = false
                }
            }
            // 检查 Option
            if switchModifiers & carbonOptionKey != 0 {
                if flags.contains(.option) {
                    allModifiersReleased = false
                }
            }
            // 检查 Control
            if switchModifiers & carbonControlKey != 0 {
                if flags.contains(.control) {
                    allModifiersReleased = false
                }
            }

            // 检测切换器修饰键释放：当所有配置的修饰键都释放时关闭切换器
            if self.wasSwitchModifierPressed && allModifiersReleased {
                // 检查是否在延迟时间内（忽略面板显示后的假释放事件）
                let timeSinceShow = CFAbsoluteTimeGetCurrent() - self.panelShowTime
                if timeSinceShow < self.ignoreReleaseDelay {
                    let delay = self.ignoreReleaseDelay - timeSinceShow
                    Logger.flagsChanged("Local: Ignoring early release (timeSinceShow=\(String(format: "%.3f", timeSinceShow))s), scheduling check after \(String(format: "%.3f", delay))s")
                    // 安排延迟后的检查
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.checkModifierStateAfterDelay()
                    }
                    return event
                }

                Logger.modifierState("释放", detail: "allModifiersReleased=true")
                Logger.info("Local: ALL modifiers RELEASED! Calling activateSelectedAndHide()")
                Task { @MainActor in
                    self.activateSelectedAndHide()
                }
            } else if !allModifiersReleased {
                // 至少有一个修饰键仍然按下，更新状态，保持切换器打开
                self.wasSwitchModifierPressed = true
            }

            return event
        }

        // 3. 添加全局鼠标点击监听 - 点击面板外区域关闭面板
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return }
            let mouseLocation = NSEvent.mouseLocation

            // 检查点击是否在切换面板窗口内
            if self.isPanelVisible, let panelWindow = self.switchPanelWindow {
                let panelFrame = panelWindow.frame

                // 如果点击在面板窗口内，不处理
                if panelFrame.contains(mouseLocation) {
                    Logger.debug("Mouse click inside panel, ignoring")
                    return
                }

                // 点击在面板外，关闭面板（但不激活任何窗口）
                Logger.info("Mouse click outside panel, hiding panel without activation")
                Task { @MainActor in
                    self.hideSwitchPanel()
                }
            }

            // 检查点击是否在程序坞预览窗口外
            if let dockPreview = self.dockPreviewWindow {
                let dockFrame = dockPreview.frame

                // 如果点击在预览窗口内，不处理
                if dockFrame.contains(mouseLocation) {
                    return
                }

                // 点击在预览窗口外，隐藏预览
                Task { @MainActor in
                    DockPreviewManager.shared.hidePreviewPanel()
                }
            }
        }

        Logger.info("==> setupOptionKeyMonitor completed, globalKeyMonitor=\(globalKeyMonitor != nil), localKeyMonitor=\(localKeyMonitor != nil), globalMouseMonitor=\(globalMouseMonitor != nil)")
    }

    /// 延迟后检查修饰键状态（用于处理面板显示后的假释放事件）
    private func checkModifierStateAfterDelay() {
        // 确保面板仍然可见
        guard isPanelVisible else {
            Logger.flagsChanged("DelayedCheck: Panel no longer visible, skipping")
            return
        }

        // 获取当前修饰键状态
        let currentFlags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let switchModifiers = configManager.config.hotKeys.switchModifiers

        Logger.flagsChanged("DelayedCheck: Checking modifier state after delay")

        // 检查配置的修饰键是否仍然按下
        var allModifiersReleased = true

        if switchModifiers & carbonCmdKey != 0 {
            if currentFlags.contains(.command) {
                allModifiersReleased = false
                Logger.flagsChanged("DelayedCheck: Cmd still pressed")
            }
        }
        if switchModifiers & carbonOptionKey != 0 {
            if currentFlags.contains(.option) {
                allModifiersReleased = false
                Logger.flagsChanged("DelayedCheck: Opt still pressed")
            }
        }
        if switchModifiers & carbonControlKey != 0 {
            if currentFlags.contains(.control) {
                allModifiersReleased = false
                Logger.flagsChanged("DelayedCheck: Ctrl still pressed")
            }
        }

        if allModifiersReleased && wasSwitchModifierPressed {
            Logger.info("DelayedCheck: All modifiers released, activating window")
            Task { @MainActor in
                self.activateSelectedAndHide()
            }
        } else {
            Logger.flagsChanged("DelayedCheck: Modifiers still pressed or wasSwitchModifierPressed=false, keeping panel open")
        }
    }

    // 将 Carbon 修饰键转换为 NSEvent.ModifierFlags（用于日志显示）
    private func carbonToCocoaModifiers(_ carbonModifiers: UInt32) -> String {
        var parts: [String] = []
        if carbonModifiers & carbonCmdKey != 0 { parts.append("⌘") }
        if carbonModifiers & carbonOptionKey != 0 { parts.append("⌥") }
        if carbonModifiers & carbonShiftKey != 0 { parts.append("⇧") }
        if carbonModifiers & carbonControlKey != 0 { parts.append("⌃") }
        return parts.isEmpty ? "无" : parts.joined()
    }

    // 检查配置的修饰键是否按下
    private func checkModifiersPressed(modifierFlags: NSEvent.ModifierFlags, carbonModifiers: UInt32) -> Bool {
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        var isPressed = true

        // 检查每个配置的修饰键
        if carbonModifiers & carbonCmdKey != 0 {
            isPressed = isPressed && flags.contains(.command)
        }
        if carbonModifiers & carbonOptionKey != 0 {
            isPressed = isPressed && flags.contains(.option)
        }
        if carbonModifiers & carbonShiftKey != 0 {
            isPressed = isPressed && flags.contains(.shift)
        }
        if carbonModifiers & carbonControlKey != 0 {
            isPressed = isPressed && flags.contains(.control)
        }

        return isPressed
    }

    /// 激活选中的窗口并隐藏面板（优化时序 - 并行执行）
    @MainActor
    private func activateSelectedAndHide() {
        Logger.info("=== activateSelectedAndHide called ===")
        guard let vm = switchPanelViewModel else {
            Logger.error("switchPanelViewModel is nil! Cannot activate window.")
            return
        }
        // 先隐藏面板（视觉即时响应），再做激活前的会话协调：
        // 同应用会话的 prepareSelectedWindowForActivation 会触发全量窗口枚举
        // （CGWindowList + AX 查询，可达几十至几百毫秒），不应阻塞 orderOut，
        // 否则松手后面板会迟滞才消失。会话结束推迟到协调完成后执行。
        hideSwitchPanelImmediately(keepSameAppSession: true)
        let target = vm.prepareSelectedWindowForActivation()
        vm.endSameAppSwitchSession()
        guard let target else { return }
        Logger.modifierState("释放")
        vm.activateWindowByID(target.id)
    }

    /// 立即隐藏切换面板（无动画，用于释放修饰键时）
    /// - Parameter keepSameAppSession: 为 true 时不结束同应用切换会话，
    ///   供“先隐藏后协调”路径在 orderOut 之后继续完成会话协调。
    @MainActor
    private func hideSwitchPanelImmediately(keepSameAppSession: Bool = false) {
        switchPanelViewModel?.stopPreviewLoading()
        Logger.panelState("隐藏", detail: "immediately, wasSwitchModifierPressed=\(wasSwitchModifierPressed)")
        if !keepSameAppSession {
            switchPanelViewModel?.endSameAppSwitchSession()
        }

        // 立即标记面板不可见
        isPanelVisible = false
        wasSwitchModifierPressed = false
        setWindowLayoutHotKeysSuspended(false)

        // 恢复焦点轮询
        windowManager.resumeFocusPolling()

        // 移除 ESC 键监听器
        removeEscKeyMonitor()

        // 移除选中窗口监听
        selectedWindowCancellable?.cancel()
        selectedWindowCancellable = nil

        // 隐藏背景预览窗口
        hideBackgroundPreview()

        // 立即隐藏面板（无动画）
        guard let panel = switchPanelWindow else { return }
        panel.orderOut(nil)
        switchPanelWindow = nil
        Logger.info("Switch panel hidden immediately")

        // 面板关闭后立即预取一次，刷新缓存以便下次快速唤起
        triggerPreviewPrefetch()
    }

    /// 旧接口保留为统一调度入口，避免调用方直接创建不可取消的后台任务。
    @MainActor
    private func triggerPreviewPrefetch() {
        guard !isPanelVisible else { return }
        startPreviewPrefetchTask()
    }

    /// 背景大图优先预热最近使用的窗口，和切换器的初始选择顺序保持一致。
    private func backgroundPreviewCandidates(from windows: [WindowModel]) -> [WindowModel] {
        WindowOrdering().sort(
            windows,
            by: .recent,
            activitySequence: windowManager.activitySequenceSnapshot()
        )
    }

    // MARK: - 快捷键注册
    private func setupHotKeys() {
        // 从配置读取快捷键设置
        let hotKeyConfig = configManager.config.hotKeys

        // 注销所有旧快捷键
        hotKeyManager.unregister("switch")
        hotKeyManager.unregister("reverseSwitch")
        hotKeyManager.unregister("appSwitch")
        hotKeyManager.unregister("appSwitchReverse")
        unregisterWindowLayoutHotKeys()

        // 切换器快捷键（可自定义）
        let switchKeyCode = hotKeyConfig.switchKeyCode
        let switchModifiers = hotKeyConfig.switchModifiers

        // 注册切换器快捷键：显示/下一个
        hotKeyManager.register(
            HotKey(keyCode: switchKeyCode, modifiers: switchModifiers, identifier: "switch")
        ) { [weak self] in
            guard let self else { return }
            let now = Date()
            guard now.timeIntervalSince(self.lastHotKeyTime) > 0.003 else { return }  // 3ms 节流
            self.lastHotKeyTime = now
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.isPanelVisible {
                    // 面板已显示，选中下一个窗口
                    NotificationCenter.default.post(name: .switchHotKeyPressed, object: nil)
                } else {
                    // 延迟显示面板，快速按放时直接切换窗口
                    self.startPanelShowDelay(reversed: false)
                }
            }
        }

        // 反向切换：Shift + 切换器快捷键
        hotKeyManager.register(
            HotKey(keyCode: switchKeyCode, modifiers: switchModifiers | UInt32(shiftKey), identifier: "reverseSwitch")
        ) { [weak self] in
            guard let self else { return }
            let now = Date()
            guard now.timeIntervalSince(self.lastHotKeyTime) > 0.003 else { return }  // 3ms 节流
            self.lastHotKeyTime = now
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.isPanelVisible {
                    // 面板已显示，选中上一个窗口
                    NotificationCenter.default.post(name: .reverseSwitchHotKeyPressed, object: nil)
                } else {
                    // 延迟显示面板，快速按放时直接切换窗口
                    self.startPanelShowDelay(reversed: true)
                }
            }
        }

        // 应用内切换快捷键（可自定义，可禁用）
        let appSwitchKeyCode = hotKeyConfig.appSwitchKeyCode
        let appSwitchModifiers = hotKeyConfig.appSwitchModifiers
        let appSwitchEnabled = hotKeyConfig.appSwitchEnabled

        if appSwitchEnabled {
            // 正向切换：Option+`
            hotKeyManager.register(
                HotKey(keyCode: appSwitchKeyCode, modifiers: appSwitchModifiers, identifier: "appSwitch")
            ) { [weak self] in
                guard let self else { return }
                Logger.info("=== AppSwitch hotkey pressed ===")
                DispatchQueue.main.async {
                    if self.isPanelVisible {
                        // 面板已显示，在当前应用内切换窗口
                        NotificationCenter.default.post(name: .appSwitchHotKeyPressed, object: nil)
                    } else {
                        // 面板未显示，显示面板并筛选当前应用的窗口；
                        // 显示后按应用内切换快捷键配置的修饰键做释放兜底校对
                        Task { @MainActor in self.showSwitchPanel(appSwitchMode: true,
                                                                  releaseCheckModifiers: hotKeyConfig.appSwitchModifiers) }
                    }
                }
            }

            // 反向切换：Option+Shift+`
            let appSwitchReverseKeyCode = hotKeyConfig.appSwitchReverseKeyCode
            let appSwitchReverseModifiers = hotKeyConfig.appSwitchReverseModifiers
            hotKeyManager.register(
                HotKey(keyCode: appSwitchReverseKeyCode, modifiers: appSwitchReverseModifiers, identifier: "appSwitchReverse")
            ) { [weak self] in
                guard let self else { return }
                Logger.info("=== AppSwitch Reverse hotkey pressed ===")
                DispatchQueue.main.async {
                    if self.isPanelVisible {
                        // 面板已显示，反向切换当前应用的窗口
                        NotificationCenter.default.post(name: .appSwitchReverseHotKeyPressed, object: nil)
                    } else {
                        // 面板未显示，显示面板并筛选当前应用的窗口（反向）；
                        // 显示后按应用内切换反向快捷键配置的修饰键做释放兜底校对
                        Task { @MainActor in self.showSwitchPanel(reversed: true,
                                                                  appSwitchMode: true,
                                                                  releaseCheckModifiers: hotKeyConfig.appSwitchReverseModifiers) }
                    }
                }
            }

            Logger.info("HotKeys registered: switch=\(HotKeyFormatter.format(keyCode: switchKeyCode, modifiers: switchModifiers)), appSwitch=\(HotKeyFormatter.format(keyCode: appSwitchKeyCode, modifiers: appSwitchModifiers)), appSwitchReverse=\(HotKeyFormatter.format(keyCode: appSwitchReverseKeyCode, modifiers: appSwitchReverseModifiers))")
        } else {
            Logger.info("HotKeys registered: switch=\(HotKeyFormatter.format(keyCode: switchKeyCode, modifiers: switchModifiers)), appSwitch=DISABLED")
        }

        registerWindowLayoutHotKeys(using: hotKeyConfig.windowLayout)
        disableSystemHotKeysIfNeeded()
    }

    /// 注销全部窗口布局全局快捷键。
    private func unregisterWindowLayoutHotKeys() {
        hotKeyManager.unregister("layout.openPanel")
        for action in WindowLayoutActionCatalog.actions {
            hotKeyManager.unregister("layout.\(action.id.rawValue)")
        }
    }

    /// 根据当前配置注册窗口布局全局快捷键。
    private func registerWindowLayoutHotKeys(using config: WindowLayoutHotKeyConfig) {
        guard config.isEnabled, !layoutHotKeysSuspended else { return }

        if let chord = config.openPanel {
            hotKeyManager.register(
                HotKey(keyCode: chord.keyCode, modifiers: chord.normalizedModifiers, identifier: "layout.openPanel")
            ) { [weak self] in
                DispatchQueue.main.async { self?.handleGlobalLayoutPanelShortcut(chord: chord) }
            }
        }

        for action in WindowLayoutActionCatalog.actions {
            guard let chord = config.chord(for: action.id) else { continue }
            hotKeyManager.register(
                HotKey(
                    keyCode: chord.keyCode,
                    modifiers: chord.normalizedModifiers,
                    identifier: "layout.\(action.id.rawValue)"
                )
            ) { [weak self] in
                DispatchQueue.main.async { self?.handleGlobalLayoutAction(action.id, chord: chord) }
            }
        }
    }

    /// 安装窗口布局快捷键的 AppKit 容错监听。
    private func setupWindowLayoutHotKeyFallbackMonitors() {
        if let monitor = layoutFallbackLocalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = layoutFallbackGlobalMonitor { NSEvent.removeMonitor(monitor) }

        layoutFallbackLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let handled = MainActor.assumeIsolated {
                self.handleWindowLayoutFallbackEvent(event, source: "local")
            }
            return handled ? nil : event
        }
        layoutFallbackGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            DispatchQueue.main.async {
                self?.handleWindowLayoutFallbackEvent(event, source: "global")
            }
        }
    }

    /// 通过 AppKit 监听匹配当前布局快捷键配置。
    @MainActor
    @discardableResult
    private func handleWindowLayoutFallbackEvent(_ event: NSEvent, source: String) -> Bool {
        let config = configManager.config.hotKeys.windowLayout
        guard config.isEnabled,
              !layoutHotKeysSuspended,
              !isPanelVisible,
              actionPanelWindow == nil,
              !event.isARepeat else { return false }

        if let chord = config.openPanel, chord.matches(event) {
            Logger.operation("窗口布局快捷键容错", detail: "来源=\(source), 动作=openPanel")
            handleGlobalLayoutPanelShortcut(chord: chord)
            return true
        }
        guard let action = WindowLayoutActionCatalog.actions.first(where: {
            config.chord(for: $0.id)?.matches(event) == true
        }), let chord = config.chord(for: action.id) else { return false }
        Logger.operation("窗口布局快捷键容错", detail: "来源=\(source), 动作=\(action.id.rawValue)")
        handleGlobalLayoutAction(action.id, chord: chord)
        return true
    }

    /// 临时暂停或恢复布局快捷键，避免面板和菜单上下文重复执行。
    private func setWindowLayoutHotKeysSuspended(_ suspended: Bool) {
        guard layoutHotKeysSuspended != suspended else { return }
        layoutHotKeysSuspended = suspended
        unregisterWindowLayoutHotKeys()
        if !suspended {
            registerWindowLayoutHotKeys(using: configManager.config.hotKeys.windowLayout)
        }
    }

    @MainActor
    private func handleGlobalLayoutPanelShortcut(chord: KeyChord) {
        guard shouldDeliverLayoutShortcut(chord) else { return }
        guard let target = currentLayoutTarget() else {
            Logger.warning("窗口布局面板：没有可用目标窗口")
            return
        }
        showActionPanel(for: target)
    }

    @MainActor
    private func handleGlobalLayoutAction(_ id: WindowLayoutActionID, chord: KeyChord) {
        guard shouldDeliverLayoutShortcut(chord) else { return }
        guard let action = WindowLayoutActionCatalog.action(for: id),
              let target = currentLayoutTarget() else {
            Logger.warning("窗口布局快捷键：动作或目标窗口不可用")
            return
        }
        let result = windowLayoutService.execute(action.command, for: target)
        Logger.operation("窗口布局快捷键", detail: "动作=\(id.rawValue), 结果=\(result)")
        if isPanelVisible {
            hideSwitchPanelImmediately()
        }
    }

    /// 合并 Carbon 与 AppKit 容错通道产生的同一次按键事件。
    @MainActor
    private func shouldDeliverLayoutShortcut(_ chord: KeyChord) -> Bool {
        let now = Date()
        if let last = lastLayoutShortcutSignature,
           last.keyCode == chord.keyCode,
           last.modifiers == chord.normalizedModifiers,
           now.timeIntervalSince(last.time) < 0.12 {
            return false
        }
        lastLayoutShortcutSignature = (chord.keyCode, chord.normalizedModifiers, now)
        return true
    }

    /// 在切换面板上下文中路由布局快捷键，并保证一次按键只执行一个动作。
    @MainActor
    private func handleWindowLayoutKeyEventInSwitcher(_ event: NSEvent) -> Bool {
        guard isPanelVisible,
              let target = switchPanelViewModel?.selectedWindow else { return false }

        let config = configManager.config.hotKeys.windowLayout
        let eventModifiers = KeyChord.carbonModifiers(from: event.modifierFlags)
        let isPlainL = event.keyCode == 37
            && (eventModifiers == 0 || eventModifiers == configManager.config.hotKeys.switchModifiers)
        let isConfiguredPanelShortcut = config.isEnabled && config.openPanel?.matches(event) == true
        if isPlainL || isConfiguredPanelShortcut {
            showActionPanel(for: target)
            return true
        }

        guard config.isEnabled,
              let action = WindowLayoutActionCatalog.actions.first(where: {
                  config.chord(for: $0.id)?.matches(event) == true
              }) else { return false }
        let result = windowLayoutService.execute(action.command, for: target)
        Logger.operation("切换器窗口布局", detail: "动作=\(action.id.rawValue), 结果=\(result)")
        hideSwitchPanelImmediately()
        return true
    }

    /// 解析布局操作目标；切换器可见时始终使用当前选中窗口。
    @MainActor
    private func currentLayoutTarget() -> WindowModel? {
        if isPanelVisible, let selected = switchPanelViewModel?.selectedWindow {
            lastLayoutTarget = selected
            return selected
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundleIdentifier = Bundle.main.bundleIdentifier
        let windows = windowManager.getAllWindows(forceRefresh: true).filter { window in
            window.isStandardWindow
                && window.ownerPID != ownPID
                && window.bundleIdentifier != ownBundleIdentifier
        }
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let frontmost = windows.first(where: { $0.ownerPID == pid }) {
            lastLayoutTarget = frontmost
            return frontmost
        }
        if let lastLayoutTarget,
           let current = windows.first(where: { $0.id == lastLayoutTarget.id }) {
            return current
        }
        // 设置窗口位于前台时，使用窗口活动排序中的最近外部标准窗口作为最后兜底。
        if let recentExternalWindow = windows.first {
            lastLayoutTarget = recentExternalWindow
            return recentExternalWindow
        }
        return nil
    }

    // MARK: - 快捷键变化监听
    private var hotKeyChangeObserver: NSObjectProtocol?

    private func setupHotKeyChangeListener() {
        // 监听快捷键配置变化
        hotKeyChangeObserver = NotificationCenter.default.addObserver(
            forName: .hotKeysDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Logger.info("=== HotKeys config changed, re-registering ===")
            self?.setupHotKeys()
        }
    }

    // MARK: - 菜单栏
    private var statusBarIconStyleObserver: NSObjectProtocol?

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            // 使用自定义图标，与应用图标风格一致
            button.image = loadStatusBarIcon()
            // 左键单击直接显示切换面板
            button.action = #selector(statusBarButtonClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.target = self
        }
        // 状态栏图标风格（黑白色/彩色）变化时立即刷新
        statusBarIconStyleObserver = NotificationCenter.default.addObserver(
            forName: .statusBarIconStyleDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.statusItem?.button?.image = self?.loadStatusBarIcon()
        }
    }

    /// 加载状态栏图标：黑白/彩色两种风格使用同一应用图标，形状一致仅颜色不同。
    private func loadStatusBarIcon() -> NSImage? {
        if let image = NSImage(named: "AppIcon") {
            let size = NSSize(width: 18, height: 18)
            let resizedImage = NSImage(size: size)
            resizedImage.lockFocus()
            image.draw(in: NSRect(origin: .zero, size: size))
            resizedImage.unlockFocus()
            // 黑白色（默认）：应用图标去色版本
            if configManager.config.appearance.statusBarIconStyle == .monochrome {
                return grayscaleImage(resizedImage) ?? resizedImage
            }
            return resizedImage
        }
        // 降级到 SF Symbols（黑白模式用模板图像适配菜单栏明暗）
        let symbol = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Window Switcher")
        symbol?.isTemplate = configManager.config.appearance.statusBarIconStyle == .monochrome
        return symbol
    }

    /// 将图像转换为灰度：保持形状与 alpha，仅去除色彩。
    private func grayscaleImage(_ image: NSImage) -> NSImage? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let graySpace = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
              let context = CGContext(
                  data: nil,
                  width: cgImage.width,
                  height: cgImage.height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: graySpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard let gray = context.makeImage() else { return nil }
        return NSImage(cgImage: gray, size: image.size)
    }

    @MainActor @objc private func statusBarButtonClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp {
            frozenStatusMenuWindow = currentLayoutTarget()
            setWindowLayoutHotKeysSuspended(true)
            let menu = NSMenu()
            menu.delegate = self
            let switchChord = KeyChord(
                keyCode: configManager.config.hotKeys.switchKeyCode,
                modifiers: configManager.config.hotKeys.switchModifiers
            )
            let showItem = NSMenuItem(
                title: L10n.text("显示切换器"),
                action: #selector(showSwitcherFromMenu),
                keyEquivalent: switchChord.menuKeyEquivalent ?? ""
            )
            showItem.target = self
            showItem.keyEquivalentModifierMask = switchChord.menuModifierMask
            showItem.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: L10n.text("显示切换器"))
            let layoutItem = NSMenuItem(title: L10n.text("窗口布局"), action: nil, keyEquivalent: "")
            layoutItem.image = NSImage(systemSymbolName: "rectangle.split.1x2", accessibilityDescription: L10n.text("窗口布局"))
            layoutItem.submenu = makeWindowLayoutMenu(target: frozenStatusMenuWindow)
            let settingsItem = NSMenuItem(title: L10n.text("设置"), action: #selector(openSettings), keyEquivalent: ",")
            settingsItem.target = self
            let quitItem = NSMenuItem(title: L10n.text("退出"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            menu.addItem(showItem)
            menu.addItem(layoutItem)
            menu.addItem(NSMenuItem.separator())
            menu.addItem(settingsItem)
            menu.addItem(NSMenuItem.separator())
            menu.addItem(quitItem)
            statusItem?.menu = menu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
        } else {
            showSwitcherFromMenu()
        }
    }

    /// 创建状态栏中的窗口布局子菜单。
    @MainActor
    private func makeWindowLayoutMenu(target: WindowModel?) -> NSMenu {
        let menu = NSMenu()
        let targetTitle = target.map {
            L10n.format(
                "目标：%@ — %@",
                $0.appName,
                $0.windowTitle.isEmpty ? L10n.text("未命名窗口") : $0.windowTitle
            )
        } ?? L10n.text("没有可用的目标窗口")
        let targetItem = NSMenuItem(title: targetTitle, action: nil, keyEquivalent: "")
        targetItem.isEnabled = false
        targetItem.view = WindowLayoutStatusMenuTargetView(title: targetTitle)
        menu.addItem(targetItem)
        menu.addItem(.separator())

        let config = configManager.config.hotKeys.windowLayout
        for (index, action) in WindowLayoutActionCatalog.actions.enumerated() {
            if index == 4 || index == 8 || index == 10 { menu.addItem(.separator()) }
            let chord = config.chord(for: action.id)
            let item = NSMenuItem(
                title: action.title,
                action: #selector(performLayoutActionFromMenu(_:)),
                keyEquivalent: chord?.menuKeyEquivalent ?? ""
            )
            item.target = self
            item.keyEquivalentModifierMask = chord?.menuModifierMask ?? []
            if let target {
                item.representedObject = WindowLayoutMenuActionContext(actionID: action.id, target: target)
            }
            item.isEnabled = target != nil
            item.image = NSImage(systemSymbolName: action.symbolName, accessibilityDescription: action.title)
            item.view = WindowLayoutStatusMenuItemView(
                menuItem: item,
                title: action.title,
                symbolName: action.symbolName,
                chord: chord
            )
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let openItem = NSMenuItem(
            title: L10n.text("打开布局面板"),
            action: #selector(openLayoutPanelFromMenu(_:)),
            keyEquivalent: config.openPanel?.menuKeyEquivalent ?? ""
        )
        openItem.target = self
        openItem.keyEquivalentModifierMask = config.openPanel?.menuModifierMask ?? []
        openItem.isEnabled = target != nil
        openItem.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: L10n.text("打开布局面板"))
        openItem.view = WindowLayoutStatusMenuItemView(
            menuItem: openItem,
            title: L10n.text("打开布局面板"),
            symbolName: "rectangle.on.rectangle",
            chord: config.openPanel
        )
        if let target {
            openItem.representedObject = WindowLayoutMenuActionContext(actionID: nil, target: target)
        }
        menu.addItem(openItem)
        let settingsItem = NSMenuItem(title: L10n.text("快捷键设置…"), action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        return menu
    }

    @MainActor @objc private func performLayoutActionFromMenu(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? WindowLayoutMenuActionContext,
              let id = context.actionID,
              let action = WindowLayoutActionCatalog.action(for: id) else {
            Logger.warning("状态栏窗口布局：菜单执行上下文已失效")
            return
        }
        let result = windowLayoutService.execute(action.command, for: context.target)
        Logger.operation("状态栏窗口布局", detail: "动作=\(id.rawValue), 结果=\(result)")
    }

    @MainActor @objc private func openLayoutPanelFromMenu(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? WindowLayoutMenuActionContext else {
            Logger.warning("状态栏布局面板：菜单执行上下文已失效")
            return
        }
        showActionPanel(for: context.target)
    }

    func menuDidClose(_ menu: NSMenu) {
        frozenStatusMenuWindow = nil
        if actionPanelWindow == nil {
            setWindowLayoutHotKeysSuspended(false)
        }
    }

    @objc private func showSwitcherFromMenu() {
        Task { @MainActor in self.showSwitchPanel() }
    }

    private func requestPermissions() {
        // 使用权限管理器检查状态
        let permissionManager = PermissionManager.shared

        // 初始检查权限状态
        permissionManager.checkAllPermissions()

        Logger.info("Permission check - Accessibility: \(permissionManager.accessibilityStatus.rawValue), Screen Recording: \(permissionManager.screenRecordingStatus.rawValue)")
        Logger.operation("权限状态", detail: "Accessibility=\(permissionManager.accessibilityStatus.rawValue), ScreenRecording=\(permissionManager.screenRecordingStatus.rawValue)")

        // 先调用 macOS 原生 API。旧版只打开设置页面，从未触发系统授权提示。
        let screenPermissionKey = "hasRequestedScreenPermission"
        let hasRequestedScreen = UserDefaults.standard.bool(forKey: screenPermissionKey)

        if permissionManager.screenRecordingStatus.isAuthorized {
            UserDefaults.standard.set(false, forKey: screenPermissionKey)
            Logger.info("Screen recording permission granted")
        } else {
            Logger.info("Requesting native screen recording permission")
            permissionManager.requestScreenRecordingPermission { [weak self] isAuthorized in
                guard let self else { return }
                if isAuthorized {
                    UserDefaults.standard.set(false, forKey: screenPermissionKey)
                    Logger.info("Screen recording permission granted after native request")
                    return
                }

                // 系统已拒绝或没有弹出原生提示时，保留设置页面兜底。
                guard !hasRequestedScreen else { return }
                self.showDetailedPermissionAlert(
                    for: "屏幕录制",
                    description: permissionManager.getScreenRecordingPermissionDescription(),
                    permissionKey: screenPermissionKey,
                    openSettingsAction: { permissionManager.openScreenRecordingSettings() }
                )
            }
        }

        // 辅助功能权限检查 - 只有在没有权限且未请求过时才提示
        let accessibilityPermissionKey = "hasRequestedAccessibilityPermission"
        let hasRequestedAccessibility = UserDefaults.standard.bool(forKey: accessibilityPermissionKey)

        if !permissionManager.accessibilityStatus.isAuthorized && !hasRequestedAccessibility {
            showDetailedPermissionAlert(
                for: "辅助功能",
                description: permissionManager.getAccessibilityPermissionDescription(),
                permissionKey: accessibilityPermissionKey,
                openSettingsAction: { permissionManager.openAccessibilitySettings() }
            )
        } else if permissionManager.accessibilityStatus.isAuthorized {
            UserDefaults.standard.set(false, forKey: accessibilityPermissionKey)
            Logger.info("Accessibility permission granted")
        }

        // 启动权限状态监测
        permissionManager.startMonitoring()

        // 监听权限变更通知
        setupPermissionChangeListener()

        // 更新菜单栏图标状态
        updateMenuBarIcon(hasPermissions: permissionManager.hasAllRequiredPermissions)
    }

    private func setupPermissionChangeListener() {
        NotificationCenter.default.addObserver(
            forName: .permissionStatusChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
            let pm = PermissionManager.shared
            let hasPermissions = pm.hasAllRequiredPermissions
            self?.updateMenuBarIcon(hasPermissions: hasPermissions)
            self?.disableSystemHotKeysIfNeeded()

            // 初次启动未授权时，系统监听器可能创建失败；授权后重建即可恢复使用。
            if pm.accessibilityStatus.isAuthorized {
                self?.setupOptionKeyMonitor()
                if self?.isPanelVisible == true { self?.setupEscKeyMonitor() }
                if ConfigManager.shared.config.dockPreview.enabled {
                    self?.stopDockPreview()
                    self?.startDockPreview()
                }
            } else {
                self?.stopDockPreview()
                self?.hideSwitchPanel()
            }
            if !pm.screenRecordingStatus.isAuthorized {
                self?.cancelPreviewPrefetch()
            }

            if hasPermissions {
                Logger.info("All permissions granted - UI updated")
            }
            }
        }
    }

    /// 显示详细的权限提示对话框
    private func showDetailedPermissionAlert(
        for permission: String,
        description: (title: String, description: String),
        permissionKey: String,
        openSettingsAction: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = L10n.format("需要%@权限", permission)
        alert.informativeText = description.description
        alert.alertStyle = .warning

        // 添加详细说明
        let infoText = L10n.text("请在系统设置中开启权限，以启用以下功能：\n• 窗口预览和切换\n• 快捷键响应\n• 程序坞预览\n\n点击“打开系统设置”前往授权，或点击“稍后”稍后再设置。")

        alert.informativeText = description.description + "\n\n" + infoText

        alert.addButton(withTitle: L10n.text("打开系统设置"))
        alert.addButton(withTitle: L10n.text("不再提示"))
        alert.addButton(withTitle: L10n.text("稍后"))

        let response = alert.runModal()

        switch response {
        case .alertFirstButtonReturn:
            // 用户点击"打开系统设置"
            UserDefaults.standard.set(true, forKey: permissionKey)
            openSettingsAction()
        case .alertSecondButtonReturn:
            // 用户点击"不再提示"
            UserDefaults.standard.set(true, forKey: permissionKey)
            Logger.info("User chose not to be prompted for \(permission) permission again")
        default:
            // 用户点击"稍后"，不改变状态
            break
        }
    }

    private func updateMenuBarIcon(hasPermissions: Bool) {
        if let image = loadStatusBarIcon() {
            // 权限缺失时降低透明度
            statusItem?.button?.alphaValue = hasPermissions ? 1.0 : 0.5
            statusItem?.button?.image = image
        }
    }

    @objc func openSettings() {
        // 如果设置窗口已存在，直接激活
        if let existingWindow = settingsWindow {
            NSApp.setActivationPolicy(.regular)
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        // 计算响应式窗口尺寸
        let windowSize = ResponsiveSize.settingsWindowSize()
        let minSize = ResponsiveSize.minWindowSize

        // 创建设置窗口
        let settingsView = SettingsView()
        let hostingController = NSHostingController(rootView: settingsView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = L10n.text("WindowsSwitcher 设置")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(windowSize)
        window.minSize = minSize
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false

        settingsWindow = window

        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }

        // 检查是否是设置窗口关闭
        if window === settingsWindow {
            NSApp.setActivationPolicy(.accessory)
            Logger.info("设置窗口已关闭，切换回 accessory 模式")
        }
    }

    // MARK: - 快速切换（延迟显示面板）
    /// 启动延迟显示面板的定时器
    /// 如果在延迟期间修饰键释放，直接切换窗口，不显示面板
    private func startPanelShowDelay(reversed: Bool) {
        Logger.operation("快速切换", detail: "startPanelShowDelay 被调用，reversed=\(reversed)")

        // 检查修饰键是否仍在按下
        let currentFlags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let rawFlags = NSEvent.modifierFlags.rawValue
        let switchModifiers = configManager.config.hotKeys.switchModifiers

        let isCmdPressed = currentFlags.contains(.command)
        let isOptionPressed = currentFlags.contains(.option)
        let isControlPressed = currentFlags.contains(.control)

        var modifiersPressed = false
        if switchModifiers & carbonCmdKey != 0 && isCmdPressed { modifiersPressed = true }
        if switchModifiers & carbonOptionKey != 0 && isOptionPressed { modifiersPressed = true }
        if switchModifiers & carbonControlKey != 0 && isControlPressed { modifiersPressed = true }

        Logger.operation("快速切换", detail: "修饰键状态: cmd=\(isCmdPressed), opt=\(isOptionPressed), ctrl=\(isControlPressed), config=0x\(String(switchModifiers, radix: 16)), raw=0x\(String(rawFlags, radix: 16))")

        // 如果修饰键已经释放，直接切换窗口
        if !modifiersPressed {
            Logger.operation("快速切换", detail: "修饰键已释放，直接切换")
            // 获取窗口列表（强制刷新，确保最新）
            let windows = windowManager.getAllWindows(forceRefresh: true)
            // 切换到下一个窗口（索引1），与正常切换逻辑一致
            if windows.count >= 2 {
                let targetIndex = reversed ? windows.count - 1 : 1
                DispatchQueue.main.async { [weak self] in
                    self?.windowManager.activateWindow(windows[targetIndex])
                }
            }
            return
        }

        // 取消之前的定时器
        cancelPanelShowDelay()

        // 获取窗口列表（强制刷新，确保最新）
        let windows = windowManager.getAllWindows(forceRefresh: true)
        Logger.operation("快速切换", detail: "获取到 \(windows.count) 个窗口")

        // 调试：打印 Chrome 窗口信息
        let chromeWindows = windows.filter { $0.bundleIdentifier.contains("chrome") || $0.appName.contains("Chrome") }
        Logger.operation("快速切换", detail: "Chrome窗口: \(chromeWindows.count)个, 标题: \(chromeWindows.prefix(3).map { $0.windowTitle.isEmpty ? "(空)" : $0.windowTitle })")

        guard windows.count >= 2 else {
            Logger.operation("快速切换", detail: "窗口数量不足，返回")
            return
        }

        // 快速切换：切换到下一个窗口（索引1），因为索引0是当前窗口
        // 反向切换：切换到最后一个窗口
        let targetIndex = reversed ? windows.count - 1 : 1
        pendingSwitchWindow = windows[targetIndex]
        pendingSwitchReversed = reversed

        Logger.operation("快速切换", detail: "启动延迟，targetIndex=\(targetIndex), window=\(windows[targetIndex].windowTitle)")

        // 从配置读取延迟时间，如果<=0则使用默认值
        let panelDisplayDelay = configManager.config.behavior.panelDisplayDelay
        let effectiveDelay = panelDisplayDelay > 0 ? panelDisplayDelay : 0.15  // 默认150ms
        Logger.operation("快速切换", detail: "panelDisplayDelay=\(panelDisplayDelay), effectiveDelay=\(effectiveDelay)")

        Logger.operation("快速切换", detail: "启动定时器，延迟\(effectiveDelay)秒")

        // 启动延迟定时器
        panelShowDelayTimer = Timer.scheduledTimer(withTimeInterval: effectiveDelay, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            // 延迟到期，显示面板；显示后按触发快捷键配置的修饰键做释放兜底校对
            self.pendingSwitchWindow = nil
            Task { @MainActor in
                self.showSwitchPanel(reversed: reversed,
                                     releaseCheckModifiers: switchModifiers)
            }
        }
    }

    /// 取消延迟显示面板
    private func cancelPanelShowDelay() {
        panelShowDelayTimer?.invalidate()
        panelShowDelayTimer = nil
        pendingSwitchWindow = nil
    }

    /// 执行快速切换（直接激活窗口，不显示面板）
    private func performQuickSwitch() {
        guard let window = pendingSwitchWindow else { return }
        Logger.operation("快速切换", detail: "直接激活窗口: \(window.windowTitle)")

        // 清理状态（先清理，避免重复触发）
        pendingSwitchWindow = nil
        cancelPanelShowDelay()

        // 在主线程激活窗口
        DispatchQueue.main.async { [weak self] in
            self?.windowManager.activateWindow(window)
        }
    }

    // MARK: - 切换面板
    /// - Parameter releaseCheckModifiers: 触发本次面板显示的快捷键所配置的修饰键集合
    ///   （来自 configManager，用户可自定义）。非 nil 时，面板显示完成后立即校对
    ///   该组修饰键的实时状态，若已全部释放则直接关闭面板（修复释放事件在显示
    ///   流水线中被丢弃的竞态）。菜单入口等无修饰键场景传 nil 跳过校对。
    @MainActor
    func showSwitchPanel(
        reversed: Bool = false,
        appSwitchMode: Bool = false,
        releaseCheckModifiers: UInt32? = nil
    ) {
        // 面板显示前取消后台预取，避免与交互截图争抢共享队列
        cancelPreviewPrefetch()
        // 刷新方向键布局 chord 缓存，供 CGEvent Tap 区分"面板导航"与"布局动作"
        refreshLayoutArrowChords()
        let startTime = CFAbsoluteTimeGetCurrent()

        // 在显示面板前先记录当前前台应用（因为显示面板后 frontmostApplication 会变成我们的面板）
        let previousFrontmostApp = NSWorkspace.shared.frontmostApplication
        let previousPID = previousFrontmostApp?.processIdentifier
        let previousBundleID = previousFrontmostApp?.bundleIdentifier

        // 操作日志：面板显示
        Logger.panelState("显示", detail: "reversed=\(reversed), appSwitchMode=\(appSwitchMode), 前台应用=\(previousBundleID ?? "unknown")")

        Logger.info("==> showSwitchPanel START (reversed=\(reversed), appSwitchMode=\(appSwitchMode))")
        Logger.info("==> Previous frontmost app: \(previousBundleID ?? "unknown"), PID: \(previousPID ?? -1)")

        guard !isPanelVisible else { return }
        isPanelVisible = true
        setWindowLayoutHotKeysSuspended(true)

        // 暂停轮询前同步记录真实焦点窗口，替代面板打开时伪造 lastActiveTime。
        if let previousPID {
            windowManager.recordFocusedWindowActivity(pid: previousPID)
        }

        // 暂停焦点轮询，避免窗口列表在切换过程中变化
        windowManager.pauseFocusPolling()

        // 初始化切换器修饰键状态为 true（假设用户正在按切换快捷键）
        // 然后在 flagsChanged 监听器中检测修饰键释放
        wasSwitchModifierPressed = true
        panelShowTime = CFAbsoluteTimeGetCurrent()  // 记录面板显示时间
        let switchModifiers = configManager.config.hotKeys.switchModifiers
        Logger.info("==> Panel shown, initialized wasSwitchModifierPressed = true, modifiers=\(carbonToCocoaModifiers(switchModifiers))")

        // 1. 先监听窗口变化，以便实时更新活跃时间
        windowManager.observeWindowChanges { [weak self] event in
            Task { @MainActor in
                switch event {
                case .windowStateChanged(let window):
                    Logger.debug("Window state changed: \(window.appName)")
                    // 窗口状态变化时刷新列表
                    self?.switchPanelViewModel?.refreshWindows()
                case .windowCreated(let window):
                    Logger.debug("Window created: \(window.appName) - \(window.windowTitle)")
                    Logger.windowCreated(
                        windowID: window.id,
                        appName: window.appName,
                        windowTitle: window.windowTitle,
                        bundleIdentifier: window.bundleIdentifier
                    )
                    self?.switchPanelViewModel?.refreshWindows()
                case .windowDestroyed(let windowID):
                    Logger.debug("Window destroyed: \(windowID)")
                    Logger.windowDestroyed(windowID: windowID)
                    guard let self else { return }
                    self.windowDestroyedEventCoordinator.handle(windowID: windowID) { [weak self] in
                        self?.switchPanelViewModel?.refreshWindows()
                    }
                }
            }
        }

        // 2. 实时获取所有窗口（强制刷新缓存，确保获取最新窗口）
        let t0 = CFAbsoluteTimeGetCurrent()
        windowManager.refreshCache()  // 强制刷新缓存，确保新窗口被包含
        var windows = windowManager.getAllWindows(forceRefresh: true)

        // getAllWindows 期间新应用的 AX 焦点可能尚未稳定；在窗口已入缓存后
        // 立即再协调一次精确焦点，并用最终活动序号重新排序，避免首次打开落后。
        if let previousPID {
            _ = windowManager.reconcileFocusedWindow(pid: previousPID)
            windows = windowManager.getAllWindows(forceRefresh: true)
        }
        Logger.info("==> getAllWindows: \((CFAbsoluteTimeGetCurrent() - t0)*1000)ms, count: \(windows.count)")

        // 调试：打印 Chrome 窗口数量
        let chromeWindows = windows.filter { $0.bundleIdentifier.contains("chrome") || $0.appName.contains("Chrome") }
        Logger.info("==> Chrome windows: \(chromeWindows.count), titles: \(chromeWindows.map { $0.windowTitle })")

        // 3. 如果是 appSwitchMode，只保留当前 Bundle Identifier 的窗口
        if appSwitchMode, let previousBundleID, !previousBundleID.isEmpty {
            windows = windows.filter { $0.bundleIdentifier == previousBundleID }
            // 聚焦窗口保留在列表中（全部显示），环绕导航由 VM 自动跳过它
            Logger.info("==> AppSwitchMode: filtered to \(windows.count) windows for \(previousBundleID)")
        }

        // 4. 按最近活跃时间排序
        let t1 = CFAbsoluteTimeGetCurrent()

        let sortedWindows = WindowOrdering().sort(
            windows,
            by: .recent,
            activitySequence: windowManager.activitySequenceSnapshot()
        )

        // 打印排序结果日志
        let first3 = sortedWindows.prefix(3).map { "\($0.appName):\($0.lastActiveTime.timeIntervalSinceNow)s" }
        Logger.info("==> sort result, first3: \(first3)")
        Logger.info("==> sort windows: \((CFAbsoluteTimeGetCurrent() - t1)*1000)ms")

        let t2 = CFAbsoluteTimeGetCurrent()
        let vm = SwitchPanelViewModel(
            windows: sortedWindows,
            windowManager: windowManager,
            previewGenerator: previewGenerator,
            filterEngine: filterEngine
        )
        Logger.info("==> SwitchPanelViewModel created: \((CFAbsoluteTimeGetCurrent() - t2)*1000)ms")

        let initialIndex = SwitchPanelViewModel.initialSelectionIndex(
            windowCount: sortedWindows.count,
            reversed: reversed,
            appSwitchMode: appSwitchMode,
            defaultSelectSecond: ConfigManager.shared.config.behavior.defaultSelectSecond
        )
        let initiallySelectedWindow = vm.selectWindow(at: initialIndex)

        if appSwitchMode, let previousBundleID, !previousBundleID.isEmpty {
            vm.beginSameAppSwitchSession(
                bundleIdentifier: previousBundleID,
                initialIndex: initialIndex
            )
        }
        Logger.info(
            "==> initial selection index: \(initialIndex), id: \(initiallySelectedWindow?.id ?? 0), " +
            "window: \(initiallySelectedWindow?.windowTitle ?? "none")"
        )

        // 保存 viewModel 引用，用于 Option 键释放时激活窗口
        self.switchPanelViewModel = vm

        let t3 = CFAbsoluteTimeGetCurrent()
        let view = SwitchPanelView(
            viewModel: vm,
            onOpenLayout: { [weak self] window in
                self?.showActionPanel(for: window)
            },
            onDismiss: { [weak self] in
                self?.hideSwitchPanel()
            }
        )
        Logger.info("==> SwitchPanelView created: \((CFAbsoluteTimeGetCurrent() - t3)*1000)ms")

        // 创建面板，使用较大尺寸以适应不同预览大小
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu  // 使用 popUpMenu 层级，比 floating 更高
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.ignoresMouseEvents = false  // 确保面板接收鼠标事件
        panel.acceptsMouseMovedEvents = true  // 确保面板接收鼠标移动事件（悬停）
        panel.hidesOnDeactivate = false  // 确保面板不会因为失去焦点而隐藏

        // 先创建 hostingView 并添加到面板
        let hostingView = NSHostingView(rootView: view)
        panel.contentView = hostingView
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true

        // 计算面板尺寸 - 自适应内容
        let previewSize = ConfigManager.shared.config.appearance.previewSize
        let itemWidth = previewSize.itemDimensions.width
        let itemHeight = previewSize.itemDimensions.height

        // 自适应列数：根据窗口数量动态计算
        let windowCount = sortedWindows.count
        let desiredSpacing: CGFloat = 16
        let panelPadding: CGFloat = 8  // 减小内边距

        // 根据窗口数量动态计算合适的列数
        let columnCount: Int
        if ConfigManager.shared.config.appearance.switcherColumns > 0 {
            columnCount = ConfigManager.shared.config.appearance.switcherColumns
        } else {
            let maxPanelWidth: CGFloat = 1400
            let maxPossibleColumns = Int((maxPanelWidth - panelPadding * 2 + desiredSpacing) / (itemWidth + desiredSpacing))
            columnCount = max(1, min(8, min(windowCount, maxPossibleColumns)))
        }

        // 获取屏幕尺寸
        let screenSize = NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080)

        // 计算内容所需尺寸（无额外空白）
        let contentWidth = CGFloat(columnCount) * (itemWidth + desiredSpacing) - desiredSpacing + panelPadding * 2

        // 最小面板尺寸
        let minWidth: CGFloat

        switch windowCount {
        case 1:
            minWidth = itemWidth + panelPadding * 2 + 8
        case 2:
            minWidth = itemWidth * 2 + desiredSpacing + panelPadding * 2 + 8
        case 3, 4:
            let cols = min(windowCount, columnCount)
            minWidth = itemWidth * CGFloat(cols) + desiredSpacing * CGFloat(cols - 1) + panelPadding * 2 + 8
        default:
            minWidth = 350
        }

        let maxWidth = screenSize.width * 0.9

        // 最终面板尺寸 - 完全贴合内容
        let panelWidth = min(max(contentWidth, minWidth), maxWidth)
        let panelHeight = SwitchPanelLayout.panelHeight(
            windowCount: windowCount,
            columnCount: columnCount,
            itemHeight: itemHeight,
            screenHeight: screenSize.height,
            toolbarAreaHeight: SwitchPanelView.toolbarAreaHeight
        )

        // 设置面板大小
        let newSize = NSSize(width: panelWidth, height: panelHeight)
        panel.setContentSize(newSize)

        // 手动计算居中位置
        if let screen = NSScreen.main {
            let screenFrame = screen.visibleFrame
            let origin = SwitchPanelLayout.centeredOrigin(panelSize: newSize, screenFrame: screenFrame)
            Logger.info("==> Panel position: x=\(origin.x), y=\(origin.y), screenFrame=\(screenFrame), panelSize=\(newSize)")
            panel.setFrameOrigin(origin)
        }

        // 先用后台缓存的预览图填充，避免后面窗口空白（命中缓存时瞬时显示）
        prefillCachedPreviews(for: sortedWindows, viewModel: vm)

        // 先加载第一个窗口的预览图，减少空白闪烁
        vm.refreshSelectedWindowPreview()

        // 显示背景预览窗口（在切换器面板之前）
        Logger.info("==> Initial selectedWindow: \(vm.selectedWindow?.appName ?? "nil"), selectedIndex: \(vm.selectedIndex)")
        showBackgroundPreview(for: vm.selectedWindow, screenFrame: NSScreen.main?.frame ?? .zero, panelFrame: panel.frame)

        // 显示切换器面板
        PanelAnimator.show(panel)
        switchPanelWindow = panel

        // 设置 ESC 键全局监听器
        setupEscKeyMonitor()

        let totalTime = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
        Logger.info("==> showSwitchPanel TOTAL: \(totalTime)ms, \(sortedWindows.count) windows")
        // 记录无窗口标题的性能证据，供只读采样工具统计；不包含热键等待或动画。
        Logger.operation("面板性能", detail: "showSwitchPanel TOTAL: \(totalTime)ms, \(sortedWindows.count) windows")

        // 继续异步加载其余窗口缩略图
        preloadRemainingPreviews(windows: sortedWindows, viewModel: vm)

        // 监听选中窗口变化，更新背景预览
        setupSelectedWindowObserver(for: vm)

        // 竞态兜底：修饰键释放事件可能落在「热键触发 → Task 调度 → 本函数前置段」的
        // 窗口内，被全局/本地监听器以“面板不可见”为由丢弃；此后系统不会再发
        // flagsChanged，面板将永久悬挂。显示完成后按触发快捷键实际配置的修饰键
        // （可自定义，不限定某一组）校对实时状态：若已全部释放，说明释放发生在
        // 显示流水线中，直接走关闭+激活路径。
        if let releaseCheckModifiers {
            if !checkModifiersPressed(modifierFlags: NSEvent.modifierFlags,
                                      carbonModifiers: releaseCheckModifiers) {
                Logger.flagsChanged("ShowTimeFallback: hotkey modifiers released during show pipeline (mask=0x\(String(releaseCheckModifiers, radix: 16))), closing panel")
                activateSelectedAndHide()
                return
            }
        }
    }

    // MARK: - 窗口布局 Action Panel

    /// 从切换面板进入独立布局面板，不激活原窗口。
    @MainActor
    private func showActionPanel(for window: WindowModel) {
        hideSwitchPanelImmediately()
        hideActionPanel()
        setWindowLayoutHotKeysSuspended(true)

        let targetScreen = NSScreen.screens.max { lhs, rhs in
            let leftIntersection = lhs.frame.intersection(window.frame)
            let rightIntersection = rhs.frame.intersection(window.frame)
            let leftArea = leftIntersection.width * leftIntersection.height
            let rightArea = rightIntersection.width * rightIntersection.height
            return leftArea < rightArea
        }
        let visibleScreenHeight = targetScreen?.visibleFrame.height ?? 720
        let panelHeight = ActionPanelLayoutMetrics.panelHeight(forVisibleScreenHeight: visibleScreenHeight)
        let panelSize = NSSize(width: ActionPanelLayoutMetrics.width, height: panelHeight)
        let view = ActionPanelView(
            window: window,
            layoutService: windowLayoutService,
            hotKeyConfig: configManager.config.hotKeys.windowLayout,
            panelHeight: panelHeight,
            onDismiss: { [weak self] in
                self?.hideActionPanel()
            }
        )

        let panel = WindowLayoutActionPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = false
        panel.level = .popUpMenu
        // 布局面板使用实体自适应背景，浅色模式为白色、深色模式为系统深色背景。
        panel.backgroundColor = .windowBackgroundColor
        panel.isOpaque = true
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(origin: .zero, size: panelSize)
        panel.contentView = hostingView
        panel.contentMinSize = panelSize
        panel.contentMaxSize = panelSize
        panel.setContentSize(panelSize)
        hostingView.layoutSubtreeIfNeeded()
        panel.center()
        actionPanelWindow = panel
        panel.onEscape = { [weak self, weak panel] in
            guard let self, self.actionPanelWindow === panel else { return }
            self.hideActionPanel()
        }
        panel.makeKeyAndOrderFront(nil)

        actionPanelLocalEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak panel] event in
            guard event.keyCode == 53,
                  let self,
                  self.actionPanelWindow === panel else { return event }
            self.hideActionPanel()
            return nil
        }
        actionPanelGlobalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self, weak panel] event in
            guard event.keyCode == 53 else { return }
            DispatchQueue.main.async {
                guard let self, self.actionPanelWindow === panel else { return }
                self.hideActionPanel()
            }
        }

        Logger.panelState(
            "布局面板显示",
            detail: "窗口ID=\(window.id), 应用=\(window.appName)"
        )
    }

    @MainActor
    private func hideActionPanel() {
        if let monitor = actionPanelLocalEscapeMonitor {
            NSEvent.removeMonitor(monitor)
            actionPanelLocalEscapeMonitor = nil
        }
        if let monitor = actionPanelGlobalEscapeMonitor {
            NSEvent.removeMonitor(monitor)
            actionPanelGlobalEscapeMonitor = nil
        }
        guard let panel = actionPanelWindow else { return }
        (panel as? WindowLayoutActionPanel)?.onEscape = nil
        panel.orderOut(nil)
        actionPanelWindow = nil
        setWindowLayoutHotKeysSuspended(false)
        Logger.panelState("布局面板隐藏")
    }

    // MARK: - 背景预览窗口
    private var backgroundPreviewWindow: NSPanel?

    @MainActor
    private func showBackgroundPreview(for window: WindowModel?, screenFrame: CGRect, panelFrame: CGRect) {
        // 检查是否启用背景预览
        guard ConfigManager.shared.config.behavior.showBackgroundPreview else { return }

        guard let window = window else { return }
        let cachedPreview = previewGenerator.getCachedFullResolutionPreviewSync(for: window)

        // 背景预览窗口覆盖整个屏幕
        let previewFrame = screenFrame

        let previewPanel = NSPanel(
            contentRect: previewFrame,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )

        previewPanel.isFloatingPanel = true
        previewPanel.level = .floating  // 浮动层级
        previewPanel.backgroundColor = .clear
        previewPanel.isOpaque = false
        previewPanel.hasShadow = false
        previewPanel.titleVisibility = .hidden
        previewPanel.titlebarAppearsTransparent = true
        previewPanel.ignoresMouseEvents = true
        previewPanel.hidesOnDeactivate = false
        previewPanel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        // 创建预览视图
        let previewView = BackgroundPreviewContainer(
            selectedWindow: window,
            cachedPreview: cachedPreview,
            previewGenerator: previewGenerator
        )
        let hostingView = NSHostingView(rootView: previewView)
        hostingView.frame = NSRect(origin: .zero, size: previewFrame.size)
        previewPanel.contentView = hostingView

        // 显示预览窗口
        previewPanel.orderFront(nil)
        backgroundPreviewWindow = previewPanel

        Logger.info("==> Background preview shown for: \(window.appName), frame: \(window.frame)")
    }

    @MainActor
    private func updateBackgroundPreview(for window: WindowModel?) {
        guard ConfigManager.shared.config.behavior.showBackgroundPreview else { return }
        guard let window = window else { return }
        let cachedPreview = previewGenerator.getCachedFullResolutionPreviewSync(for: window)

        Logger.info("==> Updating background preview for: \(window.appName), windowID: \(window.id)")

        // 更新预览内容 - 重新创建整个视图确保更新
        if let panel = backgroundPreviewWindow {
            let previewFrame = panel.frame
            let newView = BackgroundPreviewContainer(
                selectedWindow: window,
                cachedPreview: cachedPreview,
                previewGenerator: previewGenerator
            )
            let newHostingView = NSHostingView(rootView: newView)
            newHostingView.frame = NSRect(origin: .zero, size: previewFrame.size)
            panel.contentView = newHostingView
        }
    }

    @MainActor
    private func hideBackgroundPreview() {
        backgroundPreviewWindow?.orderOut(nil)
        backgroundPreviewWindow = nil
    }

    @MainActor
    private func setupSelectedWindowObserver(for vm: SwitchPanelViewModel) {
        // 取消之前的监听
        selectedWindowCancellable?.cancel()

        // 监听选中索引变化
        selectedWindowCancellable = vm.$selectedIndex
            .sink { [weak self] newIndex in
                Task { @MainActor in
                    guard let self = self else { return }
                    if let selectedWindow = vm.selectedWindow {
                        self.updateBackgroundPreview(for: selectedWindow)
                    }
                }
            }
    }

    // 先加载第一个窗口的预览图，减少空白闪烁
    private func preloadFirstPreview(for windows: [WindowModel], viewModel: SwitchPanelViewModel) {
        guard let firstWindow = windows.first else { return }

        let sizeConfig = ConfigManager.shared.config.appearance.previewSize.dimensions
        let previewSize = CGSize(width: sizeConfig.width, height: sizeConfig.height)

        // 同步加载第一个预览图
        Task {
            let startTime = CFAbsoluteTimeGetCurrent()
            if let image = await previewGenerator.generateRealtimePreview(for: firstWindow, size: previewSize) {
                await MainActor.run {
                    viewModel.previewImages[firstWindow.id] = image
                    Logger.info("==> First preview loaded in \((CFAbsoluteTimeGetCurrent() - startTime)*1000)ms")
                }
            }
        }
    }

    // 异步加载其余窗口缩略图
    private func preloadRemainingPreviews(windows: [WindowModel], viewModel: SwitchPanelViewModel) {
        guard windows.count > 1 else { return }

        let sizeConfig = ConfigManager.shared.config.appearance.previewSize.dimensions
        let previewSize = CGSize(width: sizeConfig.width, height: sizeConfig.height)

        // 异步加载剩余窗口的预览图
        Task {
            let startTime = CFAbsoluteTimeGetCurrent()
            let remainingWindows = Array(windows.dropFirst())
            let previewImages = await previewGenerator.generatePreviews(for: remainingWindows, size: previewSize)

            await MainActor.run {
                for (windowID, image) in previewImages {
                    viewModel.previewImages[windowID] = image
                }
                Logger.info("==> Remaining \(previewImages.count) previews loaded in \((CFAbsoluteTimeGetCurrent() - startTime)*1000)ms")
            }
        }
    }

    // 设置 ESC 键全局监听器
    private func setupEscKeyMonitor() {
        // 先移除旧的监听器
        removeEscKeyMonitor()

        Logger.operation("ESC监听器", detail: "开始设置")

        // 使用 CGEvent Tap 来捕获所有键盘事件（包括组合键如 Option+ESC）
        // 这是解决修饰键按住时 ESC 无法关闭面板的关键
        setupCGEventTapForESC()

        // 保留 NSEvent 监听器作为备用（处理方向键等）
        globalEscKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return }
            Logger.operation("全局键盘", detail: "keyCode=\(event.keyCode), isRepeat=\(event.isARepeat), isPanelVisible=\(self.isPanelVisible)")

            guard self.isPanelVisible else { return }

            // ESC 键已由 CGEvent Tap 处理，这里只处理方向键
            if event.keyCode == 53 {
                return
            }

            if MainActor.assumeIsolated({ self.handleWindowLayoutKeyEventInSwitcher(event) }) {
                return
            }

            // 处理方向键
            guard let vm = self.switchPanelViewModel else { return }
            switch event.specialKey {
            case .leftArrow:
                Logger.debug("==> Global left arrow")
                Task { @MainActor in
                    vm.selectPrevious()
                }
            case .rightArrow:
                Logger.debug("==> Global right arrow")
                Task { @MainActor in
                    vm.selectNext()
                }
            case .upArrow:
                Logger.debug("==> Global up arrow")
                Task { @MainActor in
                    vm.selectUp()
                }
            case .downArrow:
                Logger.debug("==> Global down arrow")
                Task { @MainActor in
                    vm.selectDown()
                }
            default:
                break
            }
        }

        if globalEscKeyMonitor != nil {
            Logger.operation("ESC监听器", detail: "全局监听器创建成功")
        } else {
            Logger.operation("ESC监听器", detail: "全局监听器创建失败")
        }

        // 同时使用本地监听器
        setupLocalEscKeyMonitor()
    }

    /// 使用 CGEvent Tap 监听 ESC 键（支持组合键）
    private func setupCGEventTapForESC() {
        // 检查辅助功能权限
        guard AXIsProcessTrusted() else {
            Logger.warning("ESC监听器: 缺少辅助功能权限，无法使用 CGEvent Tap")
            return
        }

        // 创建事件 tap
        let eventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(eventMask),
            callback: { proxy, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon = refcon else {
                    return Unmanaged.passUnretained(event)
                }

                let appDelegate = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()

                // 只处理 keyDown 事件
                if type == .keyDown {
                    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

                    // ESC 键的 keyCode 是 53
                    if keyCode == 53 && appDelegate.isPanelVisible {
                        Logger.operation("ESC按键", detail: "CGEvent Tap 捕获 ESC，关闭面板")
                        Task { @MainActor in
                            appDelegate.hideSwitchPanel()
                        }
                        // 返回 nil 阻止事件继续传递
                        return nil
                    }

                    // 面板可见时拦截方向键：NSEvent 全局监听器只能观察、无法消费，
                    // 方向键（尤其 Option+←/→）会漏给前台应用，浏览器中触发后退/前进，
                    // 表现为"切换后浏览器历史被改变"。布局快捷键的箭头 chord 仍放行。
                    if appDelegate.isPanelVisible,
                       PanelNavigationKeys.arrowKeyCodes.contains(Int(keyCode)) {
                        let carbonFlags = appDelegate.carbonModifiers(fromCGEventFlags: event.flags)
                        let isLayoutChord = appDelegate.layoutArrowChords.contains {
                            $0.keyCode == UInt32(keyCode) && $0.modifiers == carbonFlags
                        }
                        if !isLayoutChord {
                            Task { @MainActor in
                                appDelegate.handlePanelArrowNavigation(keyCode: Int(keyCode))
                            }
                            return nil
                        }
                    }
                }

                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Logger.error("ESC监听器: 无法创建 CGEvent Tap")
            return
        }

        escEventTap = tap

        // 创建 run loop source 并添加到当前 run loop
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        escRunLoopSource = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)

        // 启用 tap
        CGEvent.tapEnable(tap: tap, enable: true)

        Logger.operation("ESC监听器", detail: "CGEvent Tap 创建成功")
    }

    // 设置本地 ESC 键监听器
    private var localEscKeyMonitor: Any?

    // CGEvent Tap 用于捕获组合键（如 Option+ESC）
    private var escEventTap: CFMachPort?
    private var escRunLoopSource: CFRunLoopSource?

    /// 切换面板导航使用的方向键码（←/→/↑/↓）。
    private enum PanelNavigationKeys {
        static let arrowKeyCodes: Set<Int> = [123, 124, 125, 126]
    }

    /// 布局快捷键中绑定在方向键上的 chord（面板可见时需放行给监听器路径执行布局动作）。
    /// 在 showSwitchPanel 时刷新；chord 数量有限，直接用值比较。
    private var layoutArrowChords: [(keyCode: UInt32, modifiers: UInt32)] = []

    /// 刷新方向键布局 chord 缓存。
    @MainActor
    func refreshLayoutArrowChords() {
        let config = configManager.config.hotKeys.windowLayout
        guard config.isEnabled else {
            layoutArrowChords = []
            return
        }
        layoutArrowChords = WindowLayoutActionCatalog.actions.compactMap { action in
            guard let chord = config.chord(for: action.id),
                  PanelNavigationKeys.arrowKeyCodes.contains(Int(chord.keyCode)) else { return nil }
            return (chord.keyCode, chord.normalizedModifiers)
        }
    }

    /// CGEventFlags → Carbon 修饰键掩码（与 KeyChord.normalizedModifiers 同一套掩码位）。
    func carbonModifiers(fromCGEventFlags flags: CGEventFlags) -> UInt32 {
        var value: UInt32 = 0
        if flags.contains(.maskCommand) { value |= UInt32(cmdKey) }
        if flags.contains(.maskShift) { value |= UInt32(shiftKey) }
        if flags.contains(.maskAlternate) { value |= UInt32(optionKey) }
        if flags.contains(.maskControl) { value |= UInt32(controlKey) }
        return value
    }

    /// CGEvent Tap 拦截面板方向键后的动作分发，与监听器路径保持一致。
    @MainActor
    func handlePanelArrowNavigation(keyCode: Int) {
        guard isPanelVisible, let vm = switchPanelViewModel else { return }
        switch keyCode {
        case 123: vm.selectPrevious()
        case 124: vm.selectNext()
        case 125: vm.selectDown()   // kVK_DownArrow
        case 126: vm.selectUp()     // kVK_UpArrow
        default: break
        }
    }

    private func setupLocalEscKeyMonitor() {
        // 移除旧的本地监听器
        if let monitor = localEscKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localEscKeyMonitor = nil
        }

        localEscKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            Logger.operation("本地键盘", detail: "keyCode=\(event.keyCode), isRepeat=\(event.isARepeat), isPanelVisible=\(self.isPanelVisible)")

            guard self.isPanelVisible else { return event }

            // ESC 键的 keyCode 是 53
            if event.keyCode == 53 {
                Logger.operation("ESC按键", detail: "本地ESC按下，关闭面板")
                Task { @MainActor in
                    self.hideSwitchPanel()
                }
                return nil // 阻止事件继续传递
            }

            if MainActor.assumeIsolated({ self.handleWindowLayoutKeyEventInSwitcher(event) }) {
                return nil
            }

            // 处理方向键
            guard let vm = self.switchPanelViewModel else { return event }
            switch event.specialKey {
            case .leftArrow:
                Task { @MainActor in
                    vm.selectPrevious()
                }
            case .rightArrow:
                Task { @MainActor in
                    vm.selectNext()
                }
            case .upArrow:
                Task { @MainActor in
                    vm.selectUp()
                }
            case .downArrow:
                Task { @MainActor in
                    vm.selectDown()
                }
            default:
                return event
            }
            return nil // 阻止方向键事件继续传递
        }

        if localEscKeyMonitor != nil {
            Logger.operation("ESC监听器", detail: "本地监听器创建成功")
        }
    }

    // 移除 ESC 键监听器
    private func removeEscKeyMonitor() {
        if let monitor = globalEscKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalEscKeyMonitor = nil
        }
        if let monitor = localEscKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localEscKeyMonitor = nil
        }

        // 清理 CGEvent Tap
        if let tap = escEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            escEventTap = nil
        }
        if let source = escRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            escRunLoopSource = nil
        }
    }

    @MainActor
    func hideSwitchPanel() {
        switchPanelViewModel?.stopPreviewLoading()
        // 操作日志：面板隐藏
        Logger.panelState("隐藏", detail: "wasSwitchModifierPressed=\(wasSwitchModifierPressed)")
        switchPanelViewModel?.endSameAppSwitchSession()

        // 立即标记面板不可见，避免状态不一致
        isPanelVisible = false
        setWindowLayoutHotKeysSuspended(false)

        // 重置修饰键状态，避免重复触发
        wasSwitchModifierPressed = false

        // 恢复焦点轮询
        windowManager.resumeFocusPolling()

        // 移除 ESC 键监听器
        removeEscKeyMonitor()

        // 移除选中窗口监听
        selectedWindowCancellable?.cancel()
        selectedWindowCancellable = nil

        // 隐藏背景预览窗口
        hideBackgroundPreview()

        guard let panel = switchPanelWindow else { return }
        PanelAnimator.hide(panel) { [weak self] in
            self?.switchPanelWindow = nil
            Logger.info("Switch panel hidden")
        }
    }
}
