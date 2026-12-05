import SwiftUI
import AppKit
import Combine

// MARK: - DockPreviewManager (Shared Instance)
/// 程序坞预览管理器 - 单例，复用 PreviewGenerator，优化性能
class DockPreviewManager: ObservableObject {
    static let shared = DockPreviewManager()

    @Published var isPreviewVisible: Bool = false
    @Published var previewItems: [DockPreviewItem] = []
    @Published var currentDockPosition: DockPosition = .bottom
    @Published var hoveredIndex: Int?
    @Published var previewImages: [CGWindowID: NSImage] = [:]
    @Published var iconCenter: CGPoint?
    @Published var previewWindowFrame: CGRect = .zero  // 预览窗口的屏幕位置
    @Published var largePreviewItem: DockPreviewItem?  // 悬停时显示的大预览项目
    @Published var largePreviewFrame: CGRect = .zero    // 大预览窗口的 frame
    @Published var isLargePreviewVisible: Bool = false // 大预览窗口是否可见

    /// 默认实例只用于应用尚未完成依赖装配前；启动后由 AppDelegate 注入切换器的实例。
    private(set) var previewGenerator = PreviewGenerator()

    // 大预览窗口尺寸
    var largePreviewWidth: CGFloat = 600
    var largePreviewHeight: CGFloat = 400  // 3:2 比例，更大更清晰

    private let eventMonitor = DockEventMonitor()
    private var cancellables = Set<AnyCancellable>()
    private var mouseCheckTimer: Timer?

    private init() {
        setupBindings()
    }

    /// 程序坞预览与窗口切换器必须使用同一个预览生成器，才能共享全分辨率截图缓存和失效策略。
    func configure(previewGenerator: PreviewGenerator) {
        guard self.previewGenerator !== previewGenerator else { return }
        self.previewGenerator = previewGenerator
    }

    func start() {
        eventMonitor.startMonitoring()
    }

    func stop() {
        eventMonitor.stopMonitoring()
        mouseCheckTimer?.invalidate()
        mouseCheckTimer = nil
        previewTask?.cancel()
        previewTask = nil
        previewGeneration &+= 1
        previewImages.removeAll()
        previewItems.removeAll()
        hoveredIndex = nil
        isPreviewVisible = false
    }

    /// 同步获取当前悬停图标的中心位置（用于面板定位）
    func getCurrentIconCenter() -> CGPoint? {
        // 优先使用已设置的 hoveredIconInfo
        if let iconInfo = eventMonitor.hoveredIconInfo {
            Logger.debug("[DockManager] 使用 hoveredIconInfo: \(iconInfo.center)")
            return iconInfo.center
        }
        // 否则通过当前鼠标位置获取
        let mouseLocation = eventMonitor.mouseLocation
        if let iconInfo = eventMonitor.getDockIconInfoAtLocation(mouseLocation) {
            Logger.debug("[DockManager] 通过鼠标位置获取: \(iconInfo.center)")
            return iconInfo.center
        }
        Logger.warning("[DockManager] 无法获取图标位置")
        return nil
    }

    /// 预览面板当前所在的屏幕。
    ///
    /// 以悬停图标中心定位，多显示器下不能固定使用主屏；面板尺寸与位置都依赖该结果。
    var currentScreen: NSScreen? {
        if let center = iconCenter,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return screen
        }
        return NSScreen.main
    }

    private func setupBindings() {
        // 监听图标位置变化（先更新 iconCenter）
        eventMonitor.$hoveredIconInfo
            .sink { [weak self] iconInfo in
                self?.iconCenter = iconInfo?.center
            }
            .store(in: &cancellables)

        // 监听 Dock 图标悬停（在 iconCenter 更新后再处理）
        eventMonitor.$hoveredAppBundleID
            .removeDuplicates()
            .sink { [weak self] bundleID in
                self?.handleHoverChange(bundleID: bundleID)
            }
            .store(in: &cancellables)

        // 监听 Dock 位置变化
        eventMonitor.$dockPosition
            .assign(to: &$currentDockPosition)

        // 监听鼠标位置变化
        eventMonitor.$mouseLocation
            .sink { [weak self] location in
                self?.checkMouseInPreviewWindow(location)
            }
            .store(in: &cancellables)

        // 监听悬停索引变化，显示/隐藏大预览窗口
        $hoveredIndex
            .sink { [weak self] index in
                self?.handleHoveredIndexChange(index)
            }
            .store(in: &cancellables)
    }

    /// 处理悬停索引变化
    private func handleHoveredIndexChange(_ index: Int?) {
        if let index = index, index < previewItems.count {
            let item = previewItems[index]
            // 必须先更新尺寸再发布 largePreviewItem：发布会被 AppDelegate 同步消费，
            // showLargePreview 用 largePreviewWidth/Height 计算降级截图的目标尺寸，
            // 顺序颠倒会让首次悬停拿到旧的默认值（600×400），降级图被画得过小。
            calculateLargePreviewPosition(for: item, at: index)
            largePreviewItem = item
        } else {
            isLargePreviewVisible = false
            largePreviewItem = nil
        }
    }

    /// 计算大预览窗口的位置和尺寸 - 按照原窗口尺寸，不缩放
    private func calculateLargePreviewPosition(for item: DockPreviewItem, at index: Int) {
        guard let screen = NSScreen.main else { return }

        let screenFrame = screen.visibleFrame

        // 获取实际窗口的尺寸，原尺寸展示
        let windowFrame = item.windowModel.frame
        let previewWidth = windowFrame.width
        let previewHeight = windowFrame.height

        // 屏幕完全居中显示
        let x = screenFrame.midX - previewWidth / 2
        let y = screenFrame.midY - previewHeight / 2

        // 确保不超出屏幕边界
        let finalX = max(screenFrame.minX + 10, min(x, screenFrame.maxX - previewWidth - 10))
        let finalY = max(screenFrame.minY + 10, min(y, screenFrame.maxY - previewHeight - 10))

        largePreviewFrame = CGRect(x: finalX, y: finalY, width: previewWidth, height: previewHeight)

        // 更新大预览尺寸
        largePreviewWidth = previewWidth
        largePreviewHeight = previewHeight
    }

    /// 更新预览窗口的 frame（由 AppDelegate 调用）
    func updatePreviewWindowFrame(_ frame: CGRect) {
        previewWindowFrame = frame
    }

    /// 检查鼠标是否在预览窗口内
    private func checkMouseInPreviewWindow(_ location: CGPoint) {
        // 即使预览不可见也需要更新鼠标状态，避免 isMouseInPreviewWindow 卡在 true
        let expandedFrame = previewWindowFrame.insetBy(dx: -10, dy: -10)
        let isInPreview = isPreviewVisible && expandedFrame.contains(location)

        eventMonitor.isMouseInPreviewWindow = isInPreview

        guard isPreviewVisible else { return }

        if isInPreview {
            // 鼠标在预览窗口内，保持显示
            mouseCheckTimer?.invalidate()
        } else {
            // 鼠标离开预览窗口，检查是否在 Dock 区域
            // 使用与悬停检测同一套屏幕感知实现：固定用主屏会误判副屏上的 Dock 悬停
            let isInDockArea = eventMonitor.isLocationInDockArea(location)

            if !isInDockArea {
                // 也不在 Dock 区域，隐藏预览
                eventMonitor.startHideTimer()
            }
        }
    }

    private var previewGeneration: UInt64 = 0
    private var previewTask: Task<Void, Never>?

    private func handleHoverChange(bundleID: String?) {
        previewTask?.cancel()
        previewGeneration &+= 1
        previewImages.removeAll()
        // 通知 AppDelegate 让后台预取任务让出截图队列；同 bundle 重复进入可幂等。
        NotificationCenter.default.post(name: .dockPreviewHoverStarted, object: bundleID)
        guard let bundleID = bundleID else {
            hidePreview()
            return
        }

        // 强制同步获取图标中心位置（确保定位正确）
        // 优先从 eventMonitor 获取已设置的 hoveredIconInfo
        if let iconInfo = eventMonitor.hoveredIconInfo {
            self.iconCenter = iconInfo.center
        } else {
            // 如果 hoveredIconInfo 为 nil，尝试通过当前鼠标位置重新获取
            let mouseLocation = eventMonitor.mouseLocation
            if let iconInfo = eventMonitor.getDockIconInfoAtLocation(mouseLocation) {
                self.iconCenter = iconInfo.center
            }
        }

        // 获取当前应用窗口；查询期间避免在主线程执行可阻塞的强制刷新。
        // Dock 预览沿用 WindowManager 当前可见窗口语义，最小化窗口按设置决定是否显示。
        let allWindows = WindowManager.shared.dockPreviewWindows(forBundleID: bundleID)
        let matchingWindows = allWindows.filter { $0.bundleIdentifier == bundleID }

        // 最小化窗口是否显示由设置控制（默认显示，与原生 Dock 悬停网格一致）。
        // 最小化窗口没有可截图内容：预览图沿用缓存中的上一次截图，没有缓存时回退到应用图标。
        let showMinimized = ConfigManager.shared.config.behavior.showMinimizedWindows
        let windows = matchingWindows.filter { showMinimized || !$0.isMinimized }

        guard !windows.isEmpty else {
            hidePreview()
            return
        }

        // 程序坞预览只按创建时间排序（CGWindowID 升序，即最早创建的窗口在前），
        // 与切换面板的"最近使用优先"是两套独立规则。
        //
        // 不能跟随 MRU：用户点击某个窗口后该窗口的最近使用时间会被推到最前，
        // 下次悬停同一图标时顺序就变了，同一个缩略图会"跳位置"，
        // 让人无法建立"第一个就是刚才那个"的稳定直觉。
        let sortedWindows = DockPreviewManager.sortForDockPreview(windows)

        // 创建预览项 - 显示所有窗口，不再限制数量
        previewItems = sortedWindows.map { windowModel in
            var item = DockPreviewItem(windowModel: windowModel)
            item.previewGenerator = previewGenerator
            return item
        }

        // 后台补齐 AX 标题：后台应用的 CG 标题为空，卡片会失去可辨认的标识
        loadAXTitles(for: sortedWindows, generation: previewGeneration)

        // 先同步填充已有缓存，面板显示时立即有图；随后强制异步刷新为最新截图。
        previewImages = Dictionary(uniqueKeysWithValues: windows.compactMap { window in
            guard let cached = previewGenerator.getCachedPreviewSync(for: window) else { return nil }
            return (window.id, cached)
        })
        // #region debug-point dock-thumb-cachestate
        // 取证：缓存未命中的窗口会先显示占位图标，是"图片很小"的头号嫌疑
        Logger.operation("Dock 缩略图缓存状态",
            detail: windows.map { w in
                "ID \(w.id) 缓存=\(previewImages[w.id] != nil) 最小化=\(w.isMinimized) 隐藏=\(w.isHidden) 在屏=\(w.isOnScreen)"
            }.joined(separator: "; "),
            result: "共\(windows.count)窗 命中\(previewImages.count)")
        // 取证：卡片缩略图的 zoom 补偿依赖"截图像素宽高比 == 窗口 frame 宽高比"。
        // 两者一旦不一致（frame 陈旧或截图不是当前窗口状态），内容就会显示成小图/裁切。
        // 对照：像素比 vs frame 比 vs 画布比，偏差者即为小图窗口。
        let cardPreviewSize = ConfigManager.shared.config.appearance.previewSize.dimensions
        let canvasAspect = cardPreviewSize.width / cardPreviewSize.height
        Logger.operation("Dock 缩略图宽高比对照",
            detail: windows.compactMap { w -> String? in
                guard let img = previewImages[w.id],
                      let rep = img.representations.first else { return nil }
                let pixelAspect = Double(rep.pixelsWide) / Double(max(rep.pixelsHigh, 1))
                let frameAspect = Double(w.frame.width) / Double(max(w.frame.height, 1))
                let zoom = max(canvasAspect / frameAspect, frameAspect / canvasAspect)
                let deviation = abs(pixelAspect - frameAspect) / max(frameAspect, 0.001)
                return "ID \(w.id) 像素=\(rep.pixelsWide)x\(rep.pixelsHigh) 像素比=\(String(format: "%.3f", pixelAspect)) frame=\(Int(w.frame.width))x\(Int(w.frame.height)) frame比=\(String(format: "%.3f", frameAspect)) zoom=\(String(format: "%.2f", zoom)) 偏差=\(String(format: "%.1f%%", deviation * 100))"
            }.joined(separator: "; "),
            result: "画布比=\(String(format: "%.3f", canvasAspect))")
        // 取证：顺序 = CGWindowID 升序；同一应用两次悬停的"标题(ID)"序列若发生轮转，
        // 说明窗口被应用内部重建导致 ID 变化
        Logger.operation("Dock 预览窗口序列",
            detail: sortedWindows.map { "\($0.windowTitle)(ID \($0.id))" }.joined(separator: " → "),
            result: "bundle=\(bundleID) 共\(sortedWindows.count)窗")
        // #endregion
        preloadFirstPreviewAndShow(for: sortedWindows)
    }

    // 先加载第一个预览图，再显示面板
    private func preloadFirstPreviewAndShow(for windows: [WindowModel]) {
        let previewSize = ConfigManager.shared.config.appearance.previewSize.dimensions
        let size = CGSize(width: previewSize.width, height: previewSize.height)
        let generation = previewGeneration
        let bundleID = windows.first?.bundleIdentifier

        // 面板显示不再等待截图；先显示窗口卡片/占位图，截图异步补齐。
        showPreview()
        previewTask?.cancel()
        previewTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                for window in windows {
                    // 最小化窗口没有可截图内容：沿用缓存中的上一次截图，不做强制刷新，
                    // 避免用空白图覆盖掉缓存里的最后一帧。
                    // 这里必须 continue 而不是 return：return 会结束整个任务组，
                    // 排在最小化窗口之后的窗口将永远拿不到刷新后的缩略图，
                    // 卡片上显示的是旧截图（甚至属于另一个窗口的画面）。
                    guard !window.isMinimized else { continue }
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        let image = await self.previewGenerator.generateRealtimePreview(for: window, size: size)
                        // #region debug-point dock-thumb-capture
                        // 取证：截图失败会让占位图标一直停留在卡片上
                        if let image {
                            if let rep = image.representations.first {
                                Logger.debug("[dbg-thumb] win=\(window.id) 截图成功 pixels=\(rep.pixelsWide)x\(rep.pixelsHigh) logical=\(image.size)")
                            }
                        } else {
                            Logger.operation("Dock 缩略图截图失败", detail: "win=\(window.id) bundle=\(window.bundleIdentifier) size=\(size)",
                                             result: "nil，卡片保持占位图标")
                        }
                        // #endregion
                        guard !Task.isCancelled, image != nil else { return }
                        await MainActor.run {
                            guard self.previewGeneration == generation,
                                  self.previewItems.contains(where: { $0.id == window.id }),
                                  bundleID == self.previewItems.first?.windowModel.bundleIdentifier else { return }
                            self.previewImages[window.id] = image
                        }
                    }
                }
            }
        }
    }

    /// 后台补齐 AX 窗口标题。
    ///
    /// CG 标题只有应用处于前台时才有值，后台应用在程序坞预览里会显示成一排
    /// 没有标题的卡片——用户只能靠缩略图辨认，点到的窗口经常不是心里那个。
    /// AX 标题在后台依然可用（TRAE 的两个窗口分别是 "uniapp-model" 和
    /// "WindowsSwitcher"），补上标题后卡片才是一一对应的。
    private func loadAXTitles(for windows: [WindowModel], generation: UInt64) {
        guard !windows.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let manager = self else { return }
            let titles = WindowIdentity.axTitles(for: windows)
            await manager.applyAXTitles(titles, generation: generation)
        }
    }

    /// 主线程应用 AX 标题：预览项与卡片标题都要跟着更新。
    @MainActor
    private func applyAXTitles(_ titles: [CGWindowID: String], generation: UInt64) {
        guard previewGeneration == generation else { return }
        previewItems = previewItems.map { item in
            var updated = item
            updated.axTitle = titles[item.id]
            // CG 标题为空时（后台应用）用 AX 标题替换占位的应用名，
            // 卡片上才有"这是哪个窗口"的标识。
            updated.windowTitle = DockPreviewItem.displayTitle(
                cgTitle: item.windowModel.windowTitle,
                axTitle: titles[item.id],
                appName: item.appName
            )
            return updated
        }
        // 大预览跟随悬停项更新，避免标题与卡片不一致
        if let large = largePreviewItem,
           let updated = previewItems.first(where: { $0.id == large.id }) {
            largePreviewItem = updated
        }
    }

    private func showPreview() {
        guard !previewItems.isEmpty else {
            return
        }

        withAnimation(.easeOut(duration: 0.1)) {
            isPreviewVisible = true
        }
    }

    private func hidePreview() {
        withAnimation(.easeIn(duration: 0.08)) {
            isPreviewVisible = false
            hoveredIndex = nil
        }
        // 重置事件监听器状态，确保下次悬停能正常触发
        eventMonitor.resetState()
        // 保留预览图缓存，下次显示时可复用，减少闪烁
    }

    // 公开方法，供外部调用隐藏预览
    public func hidePreviewPanel() {
        hidePreview()
    }

    /// 程序坞预览的窗口排序规则：按持久化的"首次见到时间"升序（最旧在前）。
    ///
    /// 此前按 CGWindowID 升序近似"创建顺序"，但 CGWindowID 会被系统回收复用
    /// （实测 Finder 窗口的 ID 在 81947 与 40 之间漂移 90 秒后复原），顺序会自己变化。
    /// 现按身份键（bundleID + 标题）读取 WindowOrderStore 的 firstSeen 排序：
    /// - 与最近使用无关：点击窗口不会改变它下次出现的位置；
    /// - 重启后顺序不变（firstSeen 持久化）；
    /// - 无记录的窗口排在有记录的之后，彼此按 CGWindowID 升序（近似创建顺序）。
    static func sortForDockPreview(_ windows: [WindowModel]) -> [WindowModel] {
        let entries = WindowOrderStore.shared.load().entries
        // 位置跟随窗口：会话内粘性 firstSeen 优先于标题键记录。
        // 标题键记录在窗口标题变化时会"复活"旧记录（TRAE 切文件、浏览器导航），
        // 导致同一窗口在悬停之间跳位；粘性值以窗口 ID 为锚，标题变化不影响位置。
        let sessionFirstSeens = WindowManager.shared.dockSessionFirstSeenSnapshot()
        // #region debug-point dock-sort-evidence
        // 取证：排序时每个窗口实际读到的 firstSeen——定位"新窗口未排到最后"的决定性证据
        Logger.operation(
            "Dock 排序依据",
            detail: windows.map { w in
                let key = WindowIdentity.key(for: w)
                let sticky = sessionFirstSeens[w.id]
                let stored = entries[key]?.firstSeen
                let source = sticky != nil ? "粘性" : (stored != nil ? "标题键" : "无记录")
                let firstSeen = (sticky ?? stored).map {
                    DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .medium)
                } ?? "无记录"
                return "\(w.windowTitle)(ID \(w.id)) key=\(key) firstSeen=\(firstSeen) 来源=\(source)"
            }.joined(separator: " | "),
            result: "共\(windows.count)窗"
        )
        // #endregion
        return sortForDockPreview(windows, entries: entries, sessionFirstSeens: sessionFirstSeens)
    }

    /// 纯排序逻辑（注入记录，便于单元测试）。
    ///
    /// 每个窗口的生效 firstSeen：会话粘性值优先，其次标题键记录；
    /// 两者皆无视为新窗口，排在所有有记录的窗口之后。
    static func sortForDockPreview(
        _ windows: [WindowModel],
        entries: [String: WindowOrderStore.Entry],
        sessionFirstSeens: [CGWindowID: Date] = [:]
    ) -> [WindowModel] {
        func effectiveFirstSeen(_ window: WindowModel) -> Date? {
            sessionFirstSeens[window.id] ?? entries[WindowIdentity.key(for: window)]?.firstSeen
        }
        return windows.sorted { lhs, rhs in
            switch (effectiveFirstSeen(lhs), effectiveFirstSeen(rhs)) {
            case let (l?, r?):
                if l != r { return l < r }
                // 同一窗口（同名窗口并列）按 CGWindowID 稳定区分
                return lhs.id < rhs.id
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.id < rhs.id
            }
        }
    }

    func selectItem(_ item: DockPreviewItem) {
        // 预览项是悬停时的快照：点击前窗口可能已关闭，或 CGWindowID 已被系统回收给其他窗口。
        // 直接激活旧快照会命中另一个窗口，因此先按窗口 ID 重新解析实时窗口再激活。
        // AX 标题一并传入：后台应用的 CG 标题为空，只有 AX 标题能确认"还是那个窗口"。
        let target = WindowManager.shared.resolveWindowForActivation(
            item.windowModel,
            axTitle: item.axTitle
        )

        Logger.operation(
            "程序坞预览点击",
            detail: "\(item.appName) - \(item.windowTitle) (ID: \(item.windowModel.id), AX: \(item.axTitle ?? "-"))",
            result: target.map { "解析到 ID \($0.id)" } ?? "解析失败，不激活"
        )

        if let target {
            WindowManager.shared.activateWindow(target)
        } else {
            Logger.warning(
                "[DockManager] 预览窗口已失效，跳过激活: \(item.appName) - \(item.windowTitle) (ID: \(item.windowModel.id))"
            )
        }

        // 延迟隐藏预览（给窗口激活留出时间）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.hidePreview()
        }

        // 通知外部（如 AppDelegate）用户已选择窗口
        NotificationCenter.default.post(
            name: .dockPreviewWindowSelected,
            object: nil,
            userInfo: ["windowModel": item.windowModel]
        )
    }
}

// MARK: - DockPreviewLayout
/// 程序坞预览面板的布局计算。
///
/// 面板尺寸必须由视图和 AppDelegate 共用同一套公式：两者各算一份时，
/// 窗口尺寸与 SwiftUI 内容尺寸不一致会被裁切，表现为内容偏移。
enum DockPreviewLayout {
    /// 行间距
    static let itemSpacing: CGFloat = 8
    /// 窗口项外部留白
    static let itemPadding: CGFloat = 8
    /// 最多显示的行数（超出后滚动）
    static let absoluteMaxRows: Int = 5
    /// 面板内容高度占屏幕高度的上限比例
    static let maxPanelHeightRatio: CGFloat = 0.6
    /// 滚动提示条高度
    static let scrollIndicatorHeight: CGFloat = 28

    struct Metrics: Equatable {
        /// 第一行显示的窗口数
        var columns: Int
        /// 总行数
        var rows: Int
        /// 是否需要滚动
        var needsScrolling: Bool
        /// 所有行的内容高度（含行间距，不含面板内边距）
        var rowsHeight: CGFloat
        /// 内容区域高度（含面板内边距）
        var actualContentHeight: CGFloat
        /// 滚动区域可视高度
        var contentHeight: CGFloat
        /// 面板宽度
        var panelWidth: CGFloat
        /// 面板总高度（含内边距与滚动提示）
        var totalHeight: CGFloat
    }

    static func metrics(
        itemCount: Int,
        itemWidth: CGFloat,
        itemHeight: CGFloat,
        panelPadding: CGFloat,
        itemsPerRow: Int,
        availableScreenHeight: CGFloat
    ) -> Metrics {
        let perRow = max(1, itemsPerRow)
        let columns = min(itemCount, perRow)
        let rows = itemCount > 0 ? (itemCount + perRow - 1) / perRow : 0

        let actualRowHeight = itemHeight + itemPadding * 2
        let contentRowsHeight: CGFloat = rows > 0
            ? CGFloat(rows) * actualRowHeight + CGFloat(rows - 1) * itemSpacing
            : 0
        // 内容区域高度（含面板内边距）
        let actualContentHeight = contentRowsHeight + panelPadding * 2

        let maxByRows = CGFloat(absoluteMaxRows) * actualRowHeight
            + CGFloat(absoluteMaxRows - 1) * itemSpacing
            + panelPadding * 2
        let maxByRatio = availableScreenHeight * maxPanelHeightRatio
        let maxContentHeight = min(maxByRatio, maxByRows)

        let needsScrolling = actualContentHeight > maxContentHeight
        let contentHeight = needsScrolling ? maxContentHeight : actualContentHeight
        let panelWidth = CGFloat(columns) * (itemWidth + itemPadding * 2) + panelPadding * 2
        let totalHeight = contentHeight + panelPadding * 2
            + (needsScrolling ? scrollIndicatorHeight : 0)

        return Metrics(
            columns: columns,
            rows: rows,
            needsScrolling: needsScrolling,
            rowsHeight: contentRowsHeight,
            actualContentHeight: actualContentHeight,
            contentHeight: contentHeight,
            panelWidth: panelWidth,
            totalHeight: totalHeight
        )
    }
}

// MARK: - DockPreviewPanelView
/// 程序坞预览面板主视图 - 与切换器面板样式一致
struct DockPreviewPanelView: View {
    @ObservedObject var manager: DockPreviewManager
    @ObservedObject private var configManager = ConfigManager.shared
    let onDismiss: () -> Void

    // 每行最多显示的窗口数量
    private var itemsPerRow: Int {
        configManager.config.dockPreview.maxPreviewCount
    }

    // 使用切换器的预览尺寸配置
    private var previewSize: PreviewSize {
        configManager.config.appearance.previewSize
    }

    private var itemWidth: CGFloat {
        previewSize.itemDimensions.width
    }

    private var itemHeight: CGFloat {
        previewSize.itemDimensions.height
    }

    private var previewWidth: CGFloat {
        previewSize.dimensions.width
    }

    private var previewHeight: CGFloat {
        previewSize.dimensions.height
    }

    // 间距
    private var itemSpacing: CGFloat { 8 }   // 行间距
    private var itemPadding: CGFloat { 8 }   // 窗口项外部 padding
    private var panelPadding: CGFloat { DesignTokens.Panel.padding }

    // MARK: - 滚动相关配置

    /// 面板布局参数（与 AppDelegate 创建/更新面板窗口时共用同一套计算）
    private var metrics: DockPreviewLayout.Metrics {
        DockPreviewLayout.metrics(
            itemCount: manager.previewItems.count,
            itemWidth: itemWidth,
            itemHeight: itemHeight,
            panelPadding: panelPadding,
            itemsPerRow: itemsPerRow,
            availableScreenHeight: availableScreenHeight
        )
    }

    /// 总行数
    private var totalRows: Int {
        metrics.rows
    }

    /// 获取屏幕可用高度（考虑 Dock 和菜单栏）
    private var availableScreenHeight: CGFloat {
        // 面板可能位于副屏，按悬停图标所在屏幕计算，避免用主屏高度限制副屏面板
        (manager.currentScreen ?? NSScreen.main)?.visibleFrame.height ?? 800
    }

    /// 是否需要滚动（内容超出最大高度阈值）
    private var needsScrolling: Bool {
        metrics.needsScrolling
    }

    /// 显示区域高度（用于 ScrollView）
    private var displayHeight: CGFloat {
        metrics.contentHeight
    }

    /// 内容区域高度（用于滚动条计算总高度）
    private var actualContentHeight: CGFloat {
        metrics.actualContentHeight
    }

    /// 滚动指示器透明度（平滑过渡）
    @State private var scrollIndicatorOpacity: Double = 0

    /// 当前滚动位置
    @State private var scrollPosition: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            // 滚动区域
            GeometryReader { geometry in
                ZStack(alignment: .trailing) {
                    // 主滚动视图
                    ControllableScrollView(scrollPosition: $scrollPosition) { position in
                        // 滚动回调（可选，用于额外处理）
                    } content: {
                        VStack(spacing: itemSpacing) {
                            // 按行显示窗口
                            ForEach(0..<totalRows, id: \.self) { rowIndex in
                                rowView(for: rowIndex)
                                    .frame(height: itemHeight + itemPadding * 2)
                            }
                        }
                        .padding(.horizontal, panelPadding)
                        .padding(.vertical, panelPadding)
                    }
                    .frame(maxHeight: displayHeight)

                    // 自定义滚动条（支持拖动交互）
                    if needsScrolling {
                        ScrollBar(
                            totalHeight: actualContentHeight,
                            visibleHeight: geometry.size.height,
                            scrollPosition: scrollPosition,
                            opacity: scrollIndicatorOpacity,
                            onScroll: { targetPosition in
                                // 滚动条拖动时更新滚动位置
                                scrollPosition = targetPosition
                            }
                        )
                        .padding(.trailing, 4)
                        .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                    }
                }
                .onAppear {
                    updateScrollIndicatorOpacity()
                }
                .onChange(of: needsScrolling) { _ in
                    updateScrollIndicatorOpacity()
                }
            }
            .frame(height: displayHeight)

            // 滚动提示（仅当内容超出显示区域时显示）
            if needsScrolling {
                scrollIndicatorView
                    .transition(.opacity.animation(.easeInOut(duration: 0.2)))
            }
        }
        .frame(width: panelWidth, height: totalPanelHeight)
        .background(backgroundView)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Panel.cornerRadius))
        .shadow(
            color: .black.opacity(0.25),
            radius: DesignTokens.Panel.shadowRadius,
            x: 0,
            y: DesignTokens.Panel.shadowY
        )
        .animation(.easeInOut(duration: 0.2), value: totalRows)
    }

    /// 更新滚动条透明度（平滑动画）
    private func updateScrollIndicatorOpacity() {
        withAnimation(.easeInOut(duration: 0.25)) {
            scrollIndicatorOpacity = needsScrolling ? 1 : 0
        }
    }

    // 滚动提示视图
    private var scrollIndicatorView: some View {
        HStack(spacing: 4) {
            Image(systemName: "chevron.up")
                .font(.system(size: 10))
                .opacity(0.5)
            Text(L10n.text("滚动查看更多"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.down")
                .font(.system(size: 10))
                .opacity(0.5)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Color.black.opacity(0.05))
    }

    // 每行视图
    @ViewBuilder
    private func rowView(for rowIndex: Int) -> some View {
        let startIndex = rowIndex * itemsPerRow
        let endIndex = min(startIndex + itemsPerRow, manager.previewItems.count)
        let rowItems = Array(manager.previewItems[startIndex..<endIndex])

        HStack(spacing: 0) {
            ForEach(Array(rowItems.enumerated()), id: \.element.id) { index, item in
                let globalIndex = startIndex + index
                DockPreviewItemView(
                    item: item,
                    isHovered: manager.hoveredIndex == globalIndex,
                    previewWidth: previewWidth,
                    previewHeight: previewHeight,
                    itemWidth: itemWidth,
                    itemHeight: itemHeight,
                    cachedImage: manager.previewImages[item.id],
                    onTap: {
                        manager.selectItem(item)
                    },
                    onHover: { isHovered in
                        // 移出回调可能晚于移入回调到达，只有仍指向当前项时才清空，
                        // 否则大预览窗口会在条目间切换时闪退
                        if isHovered {
                            manager.hoveredIndex = globalIndex
                        } else if manager.hoveredIndex == globalIndex {
                            manager.hoveredIndex = nil
                        }
                    }
                )
                .padding(itemPadding)
            }
        }
    }

    // 面板宽度（自适应，基于实际窗口数量）
    private var panelWidth: CGFloat {
        metrics.panelWidth
    }

    // 总面板高度
    private var totalPanelHeight: CGFloat {
        metrics.totalHeight
    }

    private var backgroundView: some View {
        VisualEffectView(
            material: .hudWindow,
            blendingMode: .behindWindow
        )
    }
}

// MARK: - 自定义滚动条组件（支持拖动交互）
struct ScrollBar: View {
    let totalHeight: CGFloat
    let visibleHeight: CGFloat
    let scrollPosition: CGFloat
    let opacity: Double

    // 滚动回调
    var onScroll: ((CGFloat) -> Void)? = nil

    // 拖动状态
    @State private var isDragging: Bool = false
    @State private var dragStartY: CGFloat = 0
    @State private var dragStartScrollPosition: CGFloat = 0

    // 计算滚动条高度（最小 30pt，最大不超过可见区域的 80%）
    private var thumbHeight: CGFloat {
        guard totalHeight > 0 else { return 0 }
        let ratio = visibleHeight / totalHeight
        return max(30, min(visibleHeight * ratio, visibleHeight * 0.8))
    }

    // 计算滚动条位置
    private var thumbOffset: CGFloat {
        guard totalHeight > visibleHeight else { return 0 }
        let maxScrollOffset = totalHeight - visibleHeight
        let maxThumbOffset = visibleHeight - thumbHeight
        let scrollRatio = maxScrollOffset > 0 ? scrollPosition / maxScrollOffset : 0
        return min(maxThumbOffset, max(0, scrollRatio * maxThumbOffset))
    }

    var body: some View {
        GeometryReader { geometry in
            // 滚动条轨道（点击可快速跳转）
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.clear)
                .frame(width: 12)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    handleTrackTap(location: location, in: geometry.size.height)
                }
                .overlay(
                    // 滚动条滑块
                    RoundedRectangle(cornerRadius: 3)
                        .fill(isDragging ? Color.secondary.opacity(0.8) : Color.secondary.opacity(0.5 * opacity))
                        .frame(width: isDragging ? 6 : 4, height: thumbHeight)
                        .offset(y: thumbOffset)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    handleDragChanged(value: value, in: geometry.size.height)
                                }
                                .onEnded { _ in
                                    handleDragEnded()
                                }
                        )
                        .animation(.easeInOut(duration: 0.15), value: isDragging)
                        .padding(.trailing, 4)
                )
        }
        .frame(width: 16)
    }

    // 处理轨道点击（快速跳转）
    private func handleTrackTap(location: CGPoint, in trackHeight: CGFloat) {
        guard totalHeight > visibleHeight else { return }

        // 计算点击位置对应的目标滚动位置
        let clickRatio = location.y / trackHeight
        let maxScrollOffset = totalHeight - visibleHeight
        let targetScrollPosition = clickRatio * maxScrollOffset

        onScroll?(targetScrollPosition)
    }

    // 处理拖动开始
    private func handleDragChanged(value: DragGesture.Value, in trackHeight: CGFloat) {
        if !isDragging {
            isDragging = true
            dragStartY = value.startLocation.y
            dragStartScrollPosition = scrollPosition
        }

        guard totalHeight > visibleHeight else { return }

        // 计算拖动距离对应滚动距离
        let dragDelta = value.location.y - dragStartY
        let maxThumbOffset = trackHeight - thumbHeight
        let maxScrollOffset = totalHeight - visibleHeight

        // 将拖动距离转换为滚动距离
        let scrollDelta = maxThumbOffset > 0 ? (dragDelta / maxThumbOffset) * maxScrollOffset : 0
        let targetScrollPosition = max(0, min(maxScrollOffset, dragStartScrollPosition + scrollDelta))

        onScroll?(targetScrollPosition)
    }

    // 处理拖动结束
    private func handleDragEnded() {
        withAnimation(.easeOut(duration: 0.15)) {
            isDragging = false
        }
    }
}

// MARK: - 滚动视图包装器（支持滚动位置控制和追踪）
struct ControllableScrollView<Content: View>: NSViewRepresentable {
    let content: Content
    @Binding var scrollPosition: CGFloat
    var onScroll: ((CGFloat) -> Void)?

    init(scrollPosition: Binding<CGFloat>, onScroll: ((CGFloat) -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self._scrollPosition = scrollPosition
        self.onScroll = onScroll
        self.content = content()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        // 设置内容视图
        let hostingView = NSHostingView(rootView: content)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = hostingView

        // 监听滚动事件
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.boundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        context.coordinator.scrollView = scrollView

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        // 更新内容
        if let hostingView = scrollView.documentView as? NSHostingView<Content> {
            hostingView.rootView = content
        }

        // 检查是否需要程序化滚动（外部修改了 scrollPosition）
        let currentScrollY = scrollView.contentView.bounds.origin.y
        let targetScrollY = scrollPosition

        // 如果目标位置与当前位置不同，且差距超过阈值（避免浮点误差导致的循环）
        if abs(currentScrollY - targetScrollY) > 1.0 {
            // 标记为程序化滚动，防止触发 boundsDidChange 中的循环更新
            context.coordinator.isProgrammaticScroll = true
            let newOrigin = NSPoint(x: 0, y: max(0, targetScrollY))
            scrollView.contentView.scroll(to: newOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)

            // 延迟重置标志
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                context.coordinator.isProgrammaticScroll = false
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject {
        var parent: ControllableScrollView
        var scrollView: NSScrollView?
        var isProgrammaticScroll: Bool = false

        init(_ parent: ControllableScrollView) {
            self.parent = parent
        }

        @objc func boundsDidChange(_ notification: Notification) {
            // 如果是程序化滚动触发的，跳过更新以避免循环
            guard !isProgrammaticScroll else { return }

            guard let clipView = notification.object as? NSClipView else { return }
            let newScrollPosition = clipView.bounds.origin.y

            // 更新绑定的滚动位置
            DispatchQueue.main.async { [weak self] in
                self?.parent.scrollPosition = newScrollPosition
                self?.parent.onScroll?(newScrollPosition)
            }
        }
    }
}

// MARK: - Array Extension
extension Array {
    /// 将数组分割成指定大小的子数组
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

// MARK: - DockPreviewItemView
/// 程序坞预览项 - 与切换器窗口项样式一致
struct DockPreviewItemView: View {
    let item: DockPreviewItem
    let isHovered: Bool
    let previewWidth: CGFloat
    let previewHeight: CGFloat
    let itemWidth: CGFloat
    let itemHeight: CGFloat
    let cachedImage: NSImage?  // 预加载的缓存图片
    let onTap: () -> Void
    let onHover: (Bool) -> Void

    // 与切换器一致的图标尺寸
    private var iconSize: CGFloat { DesignTokens.WindowItem.iconSize }
    private var iconCornerRadius: CGFloat { DesignTokens.WindowItem.iconCornerRadius }

    // 是否显示应用图标
    private var showAppIcon: Bool { ConfigManager.shared.config.dockPreview.showAppIcon }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            // 预览图 - 与切换器一致
            previewContent
                .frame(width: previewWidth, height: previewHeight)
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.WindowItem.previewCornerRadius))

            // 应用信息 - 与切换器一致
            HStack(spacing: DesignTokens.Spacing.xs) {
                if showAppIcon {
                    Image(nsImage: item.appIcon)
                        .resizable()
                        .frame(width: iconSize, height: iconSize)
                        .clipShape(RoundedRectangle(cornerRadius: iconCornerRadius))
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.appName)
                        .font(.system(size: DesignTokens.WindowItem.titleFontSize, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.label)
                        .lineLimit(1)

                    if !item.windowTitle.isEmpty && item.windowTitle != item.appName {
                        Text(item.windowTitle)
                            .font(.system(size: DesignTokens.WindowItem.subtitleFontSize))
                            .foregroundStyle(DesignTokens.Colors.secondaryLabel)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(DesignTokens.Spacing.sm)
        .frame(width: itemWidth, height: itemHeight)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.windowItem)
                .fill(backgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.CornerRadius.windowItem)
                .strokeBorder(
                    isHovered ? DesignTokens.Colors.accent : Color.clear,
                    lineWidth: 2
                )
        )
        .scaleEffect(isHovered ? 1.03 : 1.0)
        .animation(.easeInOut(duration: 0.1), value: isHovered)
        .onTapGesture(perform: onTap)
        .onHover(perform: onHover)
    }

    @ViewBuilder
    private var previewContent: some View {
        ZStack {
            // 透明背景：窗口预览图按真实比例显示时不露出灰色填充边框
            RoundedRectangle(cornerRadius: DesignTokens.WindowItem.previewCornerRadius)
                .fill(Color.clear)

            // 优先显示 manager 的最新图片，其次显示当前预加载缓存，最后显示占位图标
            if let image = cachedImage {
                // 铺满整个预览框：截图画布是 16:9 且内容 aspect-fit 居中，透明边烘焙在像素里，
                // 单靠 .fill 无法放大内容。按窗口与画布的宽高比差放大后居中裁切，
                // 接近 16:9 的窗口几乎不受影响，竖长/方形窗口不再显示成"小图"。
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .scaleEffect(thumbnailZoom)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.WindowItem.previewCornerRadius))
            } else {
                Image(nsImage: item.appIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 28, height: 28)
                    .opacity(0.4)
            }

            // 最小化窗口标注：与切换器面板保持一致的角标样式
            if item.windowModel.isMinimized {
                VStack {
                    Spacer()
                    HStack {
                        Label(L10n.text("已最小化"), systemImage: "minus.circle.fill")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.5))
                            .clipShape(Capsule())
                            .padding(4)
                        Spacer()
                    }
                }
            }
        }
        // 铺满整个预览框：不再按窗口真实宽高比收缩绘制区。
        // 之前用 .aspectRatio(windowAspectRatio, .fit) 时，非 16:9 窗口的缩略图
        // 会明显小于卡片框（竖长窗口只占一半宽度），被感知为"图片很小"。
    }

    /// 缩略图放大倍数：截图画布固定 16:9，内容按窗口宽高比 aspect-fit 居中、透明边烘焙在像素里。
    /// 按窗口宽高比与画布宽高比的比值放大，居中裁切后内容正好铺满预览框。
    private var thumbnailZoom: CGFloat {
        let canvasAspect = previewWidth / previewHeight
        let width = item.windowModel.frame.width
        let height = item.windowModel.frame.height
        guard width > 0 && height > 0 else { return 1 }
        let windowAspect = width / height
        return max(canvasAspect / windowAspect, windowAspect / canvasAspect)
    }

    private var backgroundColor: Color {
        if isHovered {
            return DesignTokens.Colors.selectedBackground
        }
        return Color.clear
    }
}

// MARK: - DockPreviewItem
struct DockPreviewItem: Identifiable {
    let id: CGWindowID
    let windowModel: WindowModel
    /// 卡片上显示的窗口标题：CG 标题为空时用 AX 标题补齐
    var windowTitle: String
    let appName: String
    let appIcon: NSImage

    /// AX 标题：后台应用的 CG 标题为空，AX 标题才是能区分同一应用多个窗口的身份标识
    var axTitle: String?

    // 共享的 PreviewGenerator 引用
    var previewGenerator: PreviewGenerator?

    init(windowModel: WindowModel) {
        self.id = windowModel.id
        self.windowModel = windowModel
        self.windowTitle = Self.displayTitle(
            cgTitle: windowModel.windowTitle,
            axTitle: nil,
            appName: windowModel.appName
        )
        self.appName = windowModel.appName
        self.appIcon = windowModel.appIcon
        self.axTitle = nil
        self.previewGenerator = nil
    }

    /// 卡片上显示的窗口标题。
    ///
    /// CG 标题只有应用处于前台时才有值，后台应用在程序坞预览里会退化成一个图标；
    /// AX 标题在后台依然可用，是区分同一应用多个窗口的唯一可靠标识。
    static func displayTitle(cgTitle: String, axTitle: String?, appName: String) -> String {
        if !cgTitle.isEmpty { return cgTitle }
        if let axTitle, !axTitle.isEmpty { return axTitle }
        return appName
    }
}

// MARK: - DockPosition
enum DockPosition {
    case top
    case bottom
    case left
    case right

    static func current() -> DockPosition {
        // 从系统获取 Dock 位置
        // 默认返回底部
        return .bottom
    }
}

// MARK: - DockGeometry
struct DockGeometry {
    /// 获取 Dock 的实际位置和尺寸；屏幕坐标包含 frame.origin。
    static func getDockFrame(on screen: NSScreen? = NSScreen.main) -> CGRect {
        guard let screen else {
            return CGRect(x: 0, y: 0, width: 800, height: 80)
        }

        let screenFrame = screen.frame
        let dockPosition = getDockPosition()
        let dockSize = getDockSize()

        switch dockPosition {
        case .bottom:
            return CGRect(
                x: screenFrame.minX,
                y: screenFrame.minY,
                width: screenFrame.width,
                height: dockSize
            )
        case .top:
            return CGRect(
                x: screenFrame.minX,
                y: screenFrame.maxY - dockSize,
                width: screenFrame.width,
                height: dockSize
            )
        case .left:
            return CGRect(
                x: screenFrame.minX,
                y: screenFrame.minY,
                width: dockSize,
                height: screenFrame.height
            )
        case .right:
            return CGRect(
                x: screenFrame.maxX - dockSize,
                y: screenFrame.minY,
                width: dockSize,
                height: screenFrame.height
            )
        }
    }

    /// 获取 Dock 位置
    static func getDockPosition() -> DockPosition {
        if let dockPlist = UserDefaults(suiteName: "com.apple.dock")?.dictionaryRepresentation() {
            let position = dockPlist["orientation"] as? String ?? "bottom"
            switch position {
            case "top": return .top
            case "left": return .left
            case "right": return .right
            default: return .bottom
            }
        }
        return .bottom
    }

    /// 获取 Dock 尺寸（高度或宽度）
    /// 返回 Dock 占据的屏幕区域大小，包含图标、边距和阴影
    static func getDockSize() -> CGFloat {
        let defaults = UserDefaults(suiteName: "com.apple.dock")

        // 获取图标大小设置（默认 48）
        let iconSize = defaults?.double(forKey: "size") ?? 48

        // 边距和阴影 - 适度增加以确保安全
        let topPadding: CGFloat = 8
        let bottomPadding: CGFloat = 8
        let shadowHeight: CGFloat = 5

        // 放大效果预留空间
        let magnification = defaults?.bool(forKey: "magnification") ?? false
        let magnificationBonus: CGFloat = magnification ? 8 : 0

        // 最近使用应用预留
        let showRecents = defaults?.bool(forKey: "show-recents") ?? false
        let recentsBonus: CGFloat = showRecents ? 4 : 0

        // 计算总高度
        let totalHeight = CGFloat(iconSize) + topPadding + bottomPadding + shadowHeight + magnificationBonus + recentsBonus

        // 确保合理的范围
        return max(70, min(140, totalHeight))
    }

    /// 获取推荐间距（基于目标屏幕分辨率和 Dock 大小）
    /// 返回预览窗口与 Dock 之间的安全间距，确保不遮挡程序坞
    static func getRecommendedSpacing(on screen: NSScreen? = NSScreen.main) -> (vertical: CGFloat, horizontal: CGFloat) {
        guard let screen else {
            return (vertical: 36, horizontal: 28)
        }

        let screenHeight = screen.frame.height

        // 基础间距：根据屏幕尺寸调整，确保不遮挡 Dock
        let baseSpacing: CGFloat
        if screenHeight < 900 {
            // 小屏幕（MacBook Air 13" 等）
            baseSpacing = 28
        } else if screenHeight < 1100 {
            // 中等屏幕（MacBook Pro 14", iMac 21.5" 等）
            baseSpacing = 32
        } else {
            // 大屏幕（iMac 27", Pro Display XDR 等）
            baseSpacing = 36
        }

        // 垂直间距：额外确保不遮挡 Dock
        let verticalSpacing = baseSpacing + 8

        // 水平间距：用于侧边 Dock
        let horizontalSpacing = baseSpacing

        return (vertical: verticalSpacing, horizontal: horizontalSpacing)
    }
}

// MARK: - 大预览窗口视图 - 复用窗口切换器的背景预览逻辑
struct LargeDockPreviewView: View {
    let item: DockPreviewItem
    let previewWidth: CGFloat
    let previewHeight: CGFloat
    let previewGenerator: PreviewGenerator?

    @State private var previewImage: NSImage?
    @State private var isLoading = true
    /// 显示瞬间实测的窗口边界。悬停时的 `windowModel.frame` 是快照，可能过时/偏小，
    /// 导致画面按旧尺寸绘制而整体缩小（0.0.234 回归）；实测边界保证预览 == 窗口实际尺寸。
    @State private var displayFrame: CGRect?

    var body: some View {
        // 完全参考切换器背景预览 BackgroundPreviewContainer 的布局方式
        ZStack {
            if let image = previewImage {
                // 优先用显示瞬间实测的窗口边界绘制；实测失败才退回悬停时的快照。
                let frame = displayFrame ?? item.windowModel.frame

                // 窗口的尺寸和位置
                let imgWidth = frame.width
                let imgHeight = frame.height
                let imgX = frame.origin.x
                let imgY = frame.origin.y

                ZStack {
                    Color.clear

                    Image(nsImage: image)
                        .resizable()
                        .frame(width: imgWidth, height: imgHeight)
                        .position(x: imgX + imgWidth / 2, y: imgY + imgHeight / 2)
                }
            } else if isLoading {
                ProgressView()
                    .scaleEffect(1.5)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .shadow(color: .black.opacity(0.3), radius: 20, x: 0, y: 10)
        .task(id: item.id, priority: .userInitiated) {
            refreshDisplayFrame()
            await refreshFullResolutionPreview(forceRefresh: false)

            // 鼠标停留在大预览上时仍持续刷新，避免只命中旧的全分辨率缓存。
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                refreshDisplayFrame()
                await refreshFullResolutionPreview(forceRefresh: true)
            }
        }
    }

    /// 显示前与每次刷新前实测窗口边界；与快照不一致时打日志取证。
    private func refreshDisplayFrame() {
        guard let fresh = WindowManager.currentBounds(of: item.id) else { return }
        let snapshot = item.windowModel.frame
        displayFrame = fresh
        if abs(fresh.width - snapshot.width) > 1 || abs(fresh.height - snapshot.height) > 1 {
            Logger.operation("大预览frame偏差",
                detail: "win=\(item.id) 快照=\(snapshot) 实测=\(fresh) 标题=\(item.windowModel.windowTitle)",
                result: "绘制采用实测边界")
        }
        Logger.debug("[dbg-large] win=\(item.id) 快照=\(snapshot) 实测=\(fresh)")
    }

    /// 先同步显示共享的全分辨率缓存，再以同一缓存源刷新，避免悬停时长期停留在旧图。
    private func refreshFullResolutionPreview(forceRefresh: Bool) async {
        guard let previewGenerator else {
            isLoading = false
            return
        }

        if let cached = previewGenerator.getCachedFullResolutionPreviewSync(for: item.windowModel) {
            previewImage = cached
            isLoading = false
            // #region debug-point large-preview-source
            Logger.debug("[dbg-large] win=\(item.id) 来源=全分辨率缓存 pixels=\(cached.size) frame=\(item.windowModel.frame)")
            // #endregion
        }

        if let image = await previewGenerator.generateFullResolutionPreview(
            for: item.windowModel,
            priority: .veryHigh,
            forceRefresh: forceRefresh || previewImage != nil
        ) {
            previewImage = image
            isLoading = false
            // #region debug-point large-preview-source
            Logger.operation("大预览图像源",
                detail: "win=\(item.id) 来源=实时截图 pixels=\(image.size) frame=\(item.windowModel.frame) 标题=\(item.windowModel.windowTitle)")
            // #endregion
        } else if previewImage == nil {
            // 全分辨率截图不可用时才降级到实时缩略图。
            // #region debug-point large-preview-source
            Logger.operation("大预览降级", detail: "win=\(item.id) frame=\(item.windowModel.frame)", result: "全分辨率截图失败，降级实时缩略图")
            // #endregion
            await loadRealTimePreview()
        }
    }

    private func loadRealTimePreview() async {
        let targetSize = CGSize(width: previewWidth * 2, height: previewHeight * 2)
        if let image = await previewGenerator?.generateRealtimePreview(
            for: item.windowModel,
            size: targetSize
        ) {
            await MainActor.run {
                self.previewImage = image
                self.isLoading = false
                // #region debug-point large-preview-source
                Logger.operation("大预览图像源",
                    detail: "win=\(item.id) 来源=降级缩略图 pixels=\(image.size) 绘制frame=\(item.windowModel.frame) target=\(targetSize)")
                // #endregion
            }
        } else {
            await MainActor.run {
                self.isLoading = false
            }
        }
    }
}

// MARK: - 实时预览窗口模型
struct RealtimePreviewModel: Identifiable {
    let id: CGWindowID
    let windowModel: WindowModel
    let previewGenerator: PreviewGenerator?

    init(windowModel: WindowModel, previewGenerator: PreviewGenerator?) {
        self.id = windowModel.id
        self.windowModel = windowModel
        self.previewGenerator = previewGenerator
    }
}

// MARK: - 实时预览视图（可被 Command+Tab 和 Dock 预览共用）
struct RealtimePreviewContainer: View {
    let windowModel: WindowModel
    let previewGenerator: PreviewGenerator?
    let targetSize: CGSize

    @State private var previewImage: NSImage?

    var body: some View {
        ZStack {
            if let image = previewImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(nsImage: windowModel.appIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .opacity(0.3)
            }
        }
        .onAppear {
            loadPreview()
        }
    }

    private func loadPreview() {
        Task(priority: .userInitiated) {
            if let image = await previewGenerator?.generateRealtimePreview(
                for: windowModel,
                size: targetSize
            ) {
                await MainActor.run {
                    self.previewImage = image
                }
            }
        }
    }
}

// MARK: - Preview
#if DEBUG
struct DockPreviewPanelView_Previews: PreviewProvider {
    static var previews: some View {
        // 简化预览，不依赖实际 Manager
        Text("DockPreviewPanel Preview")
            .frame(width: 400, height: 200)
            .background(Color.gray)
    }
}
#endif
