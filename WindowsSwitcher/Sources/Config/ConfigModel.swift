import Foundation

enum AppTheme: String, Codable, Equatable, CaseIterable {
    case light, dark, auto
}

/// 应用界面语言偏好。
///
/// system 保持 macOS 首选语言行为；其余选项只影响 WindowsSwitcher 的本地化资源。
enum AppLanguage: String, Codable, Equatable, CaseIterable {
    case system
    case zhHans
    case en

    var localizationIdentifier: String? {
        switch self {
        case .system: nil
        case .zhHans: "zh-Hans"
        case .en: "en"
        }
    }
}

enum SortOrder: String, Codable, Equatable, CaseIterable {
    case recent, appName, windowTitle, appGroup
}

enum PreviewSize: String, Codable, Equatable, CaseIterable {
    case small = "小"
    case medium = "中"
    case large = "大"

    // 预览窗口尺寸
    var dimensions: (width: CGFloat, height: CGFloat) {
        switch self {
        case .small: return (80, 45)
        case .medium: return (114, 64)
        case .large: return (160, 90)
        }
    }

    // 窗口项整体尺寸
    var itemDimensions: (width: CGFloat, height: CGFloat) {
        switch self {
        case .small: return (100, 90)
        case .medium: return (130, 110)
        case .large: return (180, 150)
        }
    }
}

struct HotKeyConfig: Codable, Equatable {
    var switchKeyCode: UInt32 = 48       // Tab
    var switchModifiers: UInt32 = 2048   // Option (optionKey = 2048)
    var reverseSwitchModifiers: UInt32 = 2560 // Option+Shift (2048 + 512)
    var appSwitchKeyCode: UInt32 = 50    // ` (Grave)
    var appSwitchModifiers: UInt32 = 2048 // Option
    var appSwitchReverseKeyCode: UInt32 = 50  // ` (Grave)
    var appSwitchReverseModifiers: UInt32 = 2560 // Option+Shift
    var appSwitchEnabled: Bool = true    // 是否启用同应用窗口切换快捷键
    var windowLayout: WindowLayoutHotKeyConfig = WindowLayoutHotKeyConfig()

    private enum CodingKeys: String, CodingKey {
        case switchKeyCode, switchModifiers, reverseSwitchModifiers
        case appSwitchKeyCode, appSwitchModifiers, appSwitchReverseKeyCode
        case appSwitchReverseModifiers, appSwitchEnabled, windowLayout
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switchKeyCode = try container.decodeIfPresent(UInt32.self, forKey: .switchKeyCode) ?? 48
        switchModifiers = try container.decodeIfPresent(UInt32.self, forKey: .switchModifiers) ?? 2048
        reverseSwitchModifiers = try container.decodeIfPresent(UInt32.self, forKey: .reverseSwitchModifiers) ?? 2560
        appSwitchKeyCode = try container.decodeIfPresent(UInt32.self, forKey: .appSwitchKeyCode) ?? 50
        appSwitchModifiers = try container.decodeIfPresent(UInt32.self, forKey: .appSwitchModifiers) ?? 2048
        appSwitchReverseKeyCode = try container.decodeIfPresent(UInt32.self, forKey: .appSwitchReverseKeyCode) ?? 50
        appSwitchReverseModifiers = try container.decodeIfPresent(UInt32.self, forKey: .appSwitchReverseModifiers) ?? 2560
        appSwitchEnabled = try container.decodeIfPresent(Bool.self, forKey: .appSwitchEnabled) ?? true
        windowLayout = try container.decodeIfPresent(WindowLayoutHotKeyConfig.self, forKey: .windowLayout) ?? .init()
    }
}

/// 状态栏图标风格。
///
/// monochrome（默认）使用 SF Symbol 模板图像，自动适配菜单栏明暗；
/// colorful 绘制应用图标原样的彩色样式。
enum StatusBarIconStyle: String, Codable, Equatable, CaseIterable {
    case monochrome
    case colorful
}

struct AppearanceConfig: Codable, Equatable {
    var panelOpacity: Double = 0.95
    var panelCornerRadius: Double = 12
    var previewWidth: Double = 640
    var previewHeight: Double = 360
    var previewSize: PreviewSize = .medium  // 预览窗口大小
    var switcherColumns: Int = 0  // 切换器每行列数，0表示自动计算
    var theme: AppTheme = .auto
    var language: AppLanguage = .system
    var statusBarIconStyle: StatusBarIconStyle = .monochrome  // 状态栏图标：黑白色（默认）/彩色

    private enum CodingKeys: String, CodingKey {
        case panelOpacity, panelCornerRadius, previewWidth, previewHeight
        case previewSize, switcherColumns, theme, language, statusBarIconStyle
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        panelOpacity = try container.decodeIfPresent(Double.self, forKey: .panelOpacity) ?? 0.95
        panelCornerRadius = try container.decodeIfPresent(Double.self, forKey: .panelCornerRadius) ?? 12
        previewWidth = try container.decodeIfPresent(Double.self, forKey: .previewWidth) ?? 640
        previewHeight = try container.decodeIfPresent(Double.self, forKey: .previewHeight) ?? 360
        previewSize = try container.decodeIfPresent(PreviewSize.self, forKey: .previewSize) ?? .medium
        switcherColumns = try container.decodeIfPresent(Int.self, forKey: .switcherColumns) ?? 0
        theme = try container.decodeIfPresent(AppTheme.self, forKey: .theme) ?? .auto
        language = try container.decodeIfPresent(AppLanguage.self, forKey: .language) ?? .system
        statusBarIconStyle = try container.decodeIfPresent(StatusBarIconStyle.self, forKey: .statusBarIconStyle) ?? .monochrome
    }
}

struct BehaviorConfig: Codable, Equatable {
    var sortOrder: SortOrder = .recent
    var showOffScreenWindows: Bool = false  // 显示隐藏的窗口
    /// 显示已最小化的窗口（切换器与程序坞预览）
    var showMinimizedWindows: Bool = true
    var previewUpdateInterval: Double = 0.1
    var panelDisplayDelay: Double = 0.0
    var defaultSelectSecond: Bool = false  // 打开切换面板时默认选中第二个窗口
    var showBackgroundPreview: Bool = true  // 是否显示背景预览
    var launchAtLogin: Bool = false  // 开机自动启动

    init() {}

    /// 自定义解码：缺失字段回落到默认值。
    ///
    /// Swift 合成的 Decodable 对非可选字段要求键必须存在，
    /// 旧版本保存的配置文件会因此整体解码失败，
    /// ConfigManager 只能回退到默认配置，导致用户设置被重置。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sortOrder = try container.decodeIfPresent(SortOrder.self, forKey: .sortOrder) ?? .recent
        showOffScreenWindows = try container.decodeIfPresent(Bool.self, forKey: .showOffScreenWindows) ?? false
        showMinimizedWindows = try container.decodeIfPresent(Bool.self, forKey: .showMinimizedWindows) ?? true
        previewUpdateInterval = try container.decodeIfPresent(Double.self, forKey: .previewUpdateInterval) ?? 0.1
        panelDisplayDelay = try container.decodeIfPresent(Double.self, forKey: .panelDisplayDelay) ?? 0
        defaultSelectSecond = try container.decodeIfPresent(Bool.self, forKey: .defaultSelectSecond) ?? false
        showBackgroundPreview = try container.decodeIfPresent(Bool.self, forKey: .showBackgroundPreview) ?? true
        launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
    }
}

struct DockPreviewConfig: Codable, Equatable {
    var enabled: Bool = true                    // 是否启用 Dock 预览
    var hoverDelay: Double = 0.05              // 悬停触发延迟（秒）
    var hideDelay: Double = 0.1                // 鼠标移出后隐藏延迟（秒）
    var maxPreviewCount: Int = 4               // 最大预览窗口数量
    var previewWidth: Double = 104            // 预览图宽度
    var previewHeight: Double = 58             // 预览图高度（16:9）
    var showAnimation: Bool = true             // 是否显示动画
    var verticalSpacing: Double = 0            // 预览窗口与程序坞的垂直间距（像素），0 表示自动计算
    var horizontalSpacing: Double = 0          // 预览窗口与程序坞的水平间距（像素），0 表示自动计算
    var showAppIcon: Bool = true               // 是否显示应用图标

    private enum CodingKeys: String, CodingKey {
        case enabled, hoverDelay, hideDelay, maxPreviewCount
        case previewWidth, previewHeight, showAnimation
        case verticalSpacing, horizontalSpacing, showAppIcon
    }
}

/// 自定义解码放在扩展里：struct 体内定义 init(from:) 会移除合成的 memberwise 构造器，
/// 导致现有 `DockPreviewConfig(enabled:...)` 调用编译失败。
extension DockPreviewConfig {
    /// 缺失字段回落到默认值。
    ///
    /// 合成 Decodable 对非可选字段要求键必须存在；未来新增配置项时，
    /// 旧版本保存的配置会因此整体解码失败，用户设置被重置。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        hoverDelay = try container.decodeIfPresent(Double.self, forKey: .hoverDelay) ?? 0.05
        hideDelay = try container.decodeIfPresent(Double.self, forKey: .hideDelay) ?? 0.1
        maxPreviewCount = try container.decodeIfPresent(Int.self, forKey: .maxPreviewCount) ?? 4
        previewWidth = try container.decodeIfPresent(Double.self, forKey: .previewWidth) ?? 104
        previewHeight = try container.decodeIfPresent(Double.self, forKey: .previewHeight) ?? 58
        showAnimation = try container.decodeIfPresent(Bool.self, forKey: .showAnimation) ?? true
        verticalSpacing = try container.decodeIfPresent(Double.self, forKey: .verticalSpacing) ?? 0
        horizontalSpacing = try container.decodeIfPresent(Double.self, forKey: .horizontalSpacing) ?? 0
        showAppIcon = try container.decodeIfPresent(Bool.self, forKey: .showAppIcon) ?? true
    }
}

struct UpdateConfig: Codable, Equatable {
    var autoCheckEnabled: Bool = false         // 是否自动检查更新
    var autoDownloadEnabled: Bool = false      // 是否自动下载安装
    var silentInstallEnabled: Bool = false     // 是否启用静默安装
    var checkInterval: Double = 86400          // 检查间隔（秒），默认 24 小时
    var apiURL: String = "https://api.github.com/repos/sampou/WindowsSwitcher/releases/latest"  // 版本检查 API 地址
    var giteeApiURL: String = "https://gitee.com/api/v5/repos/sampou/WindowsSwitcher/releases/latest"  // 备用版本检查 API（GitHub 限流或失败时回退）
    var releasesPageURL: String = "https://github.com/sampou/WindowsSwitcher/releases"  // 发布页面地址
    var githubToken: String = ""               // GitHub Token（可选，用于提高 API 限制）

    private enum CodingKeys: String, CodingKey {
        case autoCheckEnabled, autoDownloadEnabled, silentInstallEnabled
        case checkInterval, apiURL, giteeApiURL, releasesPageURL, githubToken
    }
}

extension UpdateConfig {
    /// 缺失字段回落到默认值，保证旧配置可继续解码（同 DockPreviewConfig）。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        autoCheckEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoCheckEnabled) ?? false
        autoDownloadEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoDownloadEnabled) ?? false
        silentInstallEnabled = try container.decodeIfPresent(Bool.self, forKey: .silentInstallEnabled) ?? false
        checkInterval = try container.decodeIfPresent(Double.self, forKey: .checkInterval) ?? 86400
        apiURL = try container.decodeIfPresent(String.self, forKey: .apiURL)
            ?? "https://api.github.com/repos/sampou/WindowsSwitcher/releases/latest"
        giteeApiURL = try container.decodeIfPresent(String.self, forKey: .giteeApiURL)
            ?? "https://gitee.com/api/v5/repos/sampou/WindowsSwitcher/releases/latest"
        releasesPageURL = try container.decodeIfPresent(String.self, forKey: .releasesPageURL)
            ?? "https://github.com/sampou/WindowsSwitcher/releases"
        githubToken = try container.decodeIfPresent(String.self, forKey: .githubToken) ?? ""
    }
}

struct ConfigModel: Codable, Equatable {
    /// 配置 schema 版本。结构发生不兼容变更时递增，并在 ConfigManager 中做迁移。
    static let currentVersion = 1

    var hotKeys: HotKeyConfig = HotKeyConfig()
    var appearance: AppearanceConfig = AppearanceConfig()
    var behavior: BehaviorConfig = BehaviorConfig()
    var dockPreview: DockPreviewConfig = DockPreviewConfig()
    var update: UpdateConfig = UpdateConfig()

    private enum CodingKeys: String, CodingKey {
        case hotKeys, appearance, behavior, dockPreview, update
    }
}

extension ConfigModel {
    /// 缺失的顶层段落回落到默认值。
    ///
    /// 未来新增顶层段落时，旧版本保存的配置缺少该键，
    /// 合成 Decodable 会整体解码失败，导致用户全部设置被重置。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hotKeys = try container.decodeIfPresent(HotKeyConfig.self, forKey: .hotKeys) ?? HotKeyConfig()
        appearance = try container.decodeIfPresent(AppearanceConfig.self, forKey: .appearance) ?? AppearanceConfig()
        behavior = try container.decodeIfPresent(BehaviorConfig.self, forKey: .behavior) ?? BehaviorConfig()
        dockPreview = try container.decodeIfPresent(DockPreviewConfig.self, forKey: .dockPreview) ?? DockPreviewConfig()
        update = try container.decodeIfPresent(UpdateConfig.self, forKey: .update) ?? UpdateConfig()
    }
}
