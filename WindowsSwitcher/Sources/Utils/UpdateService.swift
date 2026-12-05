import Foundation
import AppKit

/// Gitee Release API 响应模型
struct GiteeRelease: Codable {
    let tagName: String?         // 标签名，如 "v0.0.75"
    let name: String?            // 发布名称
    let body: String?            // 发布说明
    let htmlUrl: String?         // 页面地址
    let assets: [GiteeAsset]?    // 下载资源列表

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlUrl = "html_url"
        case assets
    }

    /// 用于测试的初始化方法
    init(tagName: String?, name: String?, body: String?, htmlUrl: String?, assets: [GiteeAsset]?) {
        self.tagName = tagName
        self.name = name
        self.body = body
        self.htmlUrl = htmlUrl
        self.assets = assets
    }
}

/// Gitee 资源模型
struct GiteeAsset: Codable {
    let name: String?                // 文件名
    let browserDownloadUrl: String?  // 下载地址

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadUrl = "browser_download_url"
    }

    /// 用于测试的初始化方法
    init(name: String?, browserDownloadUrl: String?) {
        self.name = name
        self.browserDownloadUrl = browserDownloadUrl
    }
}

/// 版本信息模型
struct VersionInfo {
    let version: String           // 版本号，如 "0.0.75"
    let buildNumber: Int          // 构建号（从版本号解析）
    let downloadURL: String       // 下载地址
    let releaseNotes: String?     // 更新说明
    let minSystemVersion: String? // 最低系统版本要求

    /// 直接初始化
    init(version: String, buildNumber: Int, downloadURL: String, releaseNotes: String?, minSystemVersion: String?) {
        self.version = version
        self.buildNumber = buildNumber
        self.downloadURL = downloadURL
        self.releaseNotes = releaseNotes
        self.minSystemVersion = minSystemVersion
    }

    /// 从 Gitee Release 创建
    init?(from giteeRelease: GiteeRelease) {
        // 必须有 tag_name
        guard let tagName = giteeRelease.tagName else { return nil }

        // 解析版本号（去掉 "v" 前缀）
        var versionString = tagName
        if versionString.hasPrefix("v") {
            versionString = String(versionString.dropFirst())
        }

        self.version = versionString

        // 从版本号解析构建号（取最后一部分）
        let parts = versionString.split(separator: ".")
        self.buildNumber = parts.last.flatMap { Int($0) } ?? 0

        // 获取下载地址（优先 DMG）
        if let assets = giteeRelease.assets {
            if let dmgAsset = assets.first(where: { $0.name?.hasSuffix(".dmg") ?? false }),
               let downloadUrl = dmgAsset.browserDownloadUrl {
                self.downloadURL = downloadUrl
            } else if let zipAsset = assets.first(where: { $0.name?.hasSuffix(".zip") ?? false }),
                      let downloadUrl = zipAsset.browserDownloadUrl {
                self.downloadURL = downloadUrl
            } else if let firstAsset = assets.first,
                      let downloadUrl = firstAsset.browserDownloadUrl {
                self.downloadURL = downloadUrl
            } else {
                // 没有资源，使用页面地址
                self.downloadURL = giteeRelease.htmlUrl ?? "https://gitee.com/sampou/WindowsSwitcher/releases"
            }
        } else {
            self.downloadURL = giteeRelease.htmlUrl ?? "https://gitee.com/sampou/WindowsSwitcher/releases"
        }

        self.releaseNotes = giteeRelease.body
        self.minSystemVersion = nil
    }
}

/// 版本检查服务
class UpdateService: ObservableObject {
    static let shared = UpdateService()

    @Published var isChecking = false
    @Published var latestVersion: VersionInfo?
    @Published var updateAvailable = false
    @Published var errorMessage: String?

    private let config = ConfigManager.shared
    private var autoCheckTimer: Timer?
    private var dailyCheckTimer: Timer?
    /// 限流恢复后的自动重试定时器（一次性）
    private var rateLimitRetryTimer: Timer?

    // MARK: - 检查频率控制

    /// 最小检查间隔（4 小时），防止频繁检查触发 API 限制
    private let minCheckInterval: TimeInterval = 4 * 60 * 60

    /// 每日检查时间（小时，24 小时制）
    private let dailyCheckHour: Int = 10  // 上午 10 点

    /// 上次检查时间（存储在 UserDefaults）
    private var lastCheckTime: Date? {
        get { UserDefaults.standard.object(forKey: "UpdateService.lastCheckTime") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "UpdateService.lastCheckTime") }
    }

    /// 距离下次可检查的时间
    var timeUntilNextCheck: TimeInterval {
        guard let last = lastCheckTime else { return 0 }
        let elapsed = Date().timeIntervalSince(last)
        return max(0, minCheckInterval - elapsed)
    }

    /// 是否可以检查（距离上次检查超过最小间隔）
    var canCheck: Bool {
        guard let last = lastCheckTime else { return true }
        return Date().timeIntervalSince(last) >= minCheckInterval
    }

    private init() {}

    // MARK: - 当前版本信息

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    var currentBuildNumber: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    // MARK: - 版本比较

    /// 比较版本号，返回 true 表示有新版本
    func isNewVersionAvailable(_ latest: VersionInfo) -> Bool {
        // 先比较构建号
        if latest.buildNumber > currentBuildNumber {
            return true
        }

        // 再比较版本号
        let currentParts = currentVersion.split(separator: ".").compactMap { Int($0) }
        let latestParts = latest.version.split(separator: ".").compactMap { Int($0) }

        for i in 0..<max(currentParts.count, latestParts.count) {
            let current = i < currentParts.count ? currentParts[i] : 0
            let latestVal = i < latestParts.count ? latestParts[i] : 0

            if latestVal > current {
                return true
            } else if latestVal < current {
                return false
            }
        }

        return false
    }

    // MARK: - 检查更新

    /// 限流错误（携带恢复剩余秒数）
    private struct RateLimitError: Error { let resetSeconds: Int? }
    /// HTTP 状态码错误
    private struct HTTPStatusError: Error { let statusCode: Int }
    /// URL 无效
    private struct InvalidURLError: Error {}

    /// 更新源（url + 是否 GitHub）
    private var primarySource: (url: String, isGitHub: Bool) {
        (config.config.update.apiURL, true)
    }

    /// 备用源（Gitee，公有仓库无需 Token）
    private var fallbackSource: (url: String, isGitHub: Bool)? {
        let url = config.config.update.giteeApiURL
        guard !url.isEmpty, url != primarySource.url else { return nil }
        return (url, false)
    }

    // ETag / 响应体缓存（按源 URL 区分，存 UserDefaults）

    private func etag(for url: String) -> String? {
        UserDefaults.standard.string(forKey: "UpdateService.etag." + url)
    }

    private func setEtag(_ value: String?, for url: String) {
        let key = "UpdateService.etag." + url
        if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
    }

    private func cachedData(for url: String) -> Data? {
        UserDefaults.standard.data(forKey: "UpdateService.cache." + url)
    }

    private func setCachedData(_ data: Data?, for url: String) {
        let key = "UpdateService.cache." + url
        if let data { UserDefaults.standard.set(data, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// 解析限流恢复剩余秒数（GitHub X-RateLimit-Reset 为 Unix 时间戳）
    private static func rateLimitResetSeconds(_ http: HTTPURLResponse) -> Int? {
        guard let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset"),
              let epoch = Double(reset) else { return nil }
        return max(0, Int(epoch - Date().timeIntervalSince1970))
    }

    /// 从单个源获取最新 Release；200 时保存 ETag 与响应体供下次条件请求
    private func fetchRelease(urlString: String, isGitHub: Bool) async throws -> GiteeRelease {
        guard let url = URL(string: urlString) else { throw InvalidURLError() }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        if isGitHub, !config.config.update.githubToken.isEmpty {
            request.setValue("Bearer \(config.config.update.githubToken)", forHTTPHeaderField: "Authorization")
            Logger.operation("版本检查", detail: "使用 GitHub Token")
        }
        request.setValue(isGitHub ? "application/vnd.github.v3+json" : "application/json",
                         forHTTPHeaderField: "Accept")

        // 条件请求：携带上次响应的 ETag；GitHub 对 304 响应不计入主限流配额
        if let etag = self.etag(for: urlString) {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            Logger.operation("版本检查", detail: "携带 ETag 条件请求")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HTTPStatusError(statusCode: -1) }
        Logger.operation("版本检查", detail: "\(urlString) HTTP 状态码: \(http.statusCode)")

        switch http.statusCode {
        case 304:
            // 内容未变化：使用缓存结果，不消耗限流配额
            guard let cached = cachedData(for: urlString) else { throw HTTPStatusError(statusCode: 304) }
            Logger.operation("版本检查", detail: "内容未变化（304），使用缓存结果")
            return try JSONDecoder().decode(GiteeRelease.self, from: cached)
        case 200:
            let release = try JSONDecoder().decode(GiteeRelease.self, from: data)
            if let etag = http.value(forHTTPHeaderField: "ETag") {
                setEtag(etag, for: urlString)
            }
            setCachedData(data, for: urlString)
            return release
        case 403, 429:
            throw RateLimitError(resetSeconds: Self.rateLimitResetSeconds(http))
        default:
            throw HTTPStatusError(statusCode: http.statusCode)
        }
    }

    /// 检查是否有新版本（GitHub 主源失败或限流时自动回退 Gitee 备源）
    @MainActor
    func checkForUpdate() async {
        // 如果已经在检查中，直接返回
        if isChecking {
            Logger.operation("版本检查", detail: "已在检查中，跳过")
            return
        }

        // 检查频率限制
        if !canCheck {
            let remaining = timeUntilNextCheck
            let remainingMinutes = Int(remaining / 60)
            Logger.operation("版本检查", detail: "检查间隔不足，还需等待 \(remainingMinutes) 分钟")
            return
        }

        // 记录检查时间
        lastCheckTime = Date()

        // 首次挂起前设置状态，让并发入口共用同一个检查。
        isChecking = true
        errorMessage = nil

        Logger.operation("版本检查", detail: "当前版本: \(currentVersion), build: \(currentBuildNumber)")

        var sources = [primarySource]
        if let fallback = fallbackSource {
            sources.append(fallback)
        }
        Logger.operation("版本检查", detail: "开始检查, 主源: \(primarySource.url), 备源: \(fallbackSource?.url ?? "无")")

        var lastErrorText: String?
        var rateLimitResetSeconds: Int?
        for source in sources {
            do {
                let release = try await fetchRelease(urlString: source.url, isGitHub: source.isGitHub)
                Logger.operation("版本检查", detail: "API 返回版本: \(release.tagName ?? "nil")")

                guard let versionInfo = VersionInfo(from: release) else {
                    Logger.operation("版本检查", detail: "解析版本信息失败", result: "失败")
                    lastErrorText = L10n.text("无法解析版本信息")
                    continue
                }

                let hasUpdate = isNewVersionAvailable(versionInfo)
                Logger.operation("版本检查", detail: "有新版本: \(hasUpdate)", result: hasUpdate ? "是" : "否")

                latestVersion = versionInfo
                updateAvailable = hasUpdate
                isChecking = false
                return
            } catch let error as RateLimitError {
                // 限流：记录恢复时间（用于安排自动重试），并继续尝试备源
                if let seconds = error.resetSeconds {
                    rateLimitResetSeconds = max(rateLimitResetSeconds ?? 0, seconds)
                    lastErrorText = L10n.format("GitHub API 速率限制，约 %@ 分钟后自动重试", String(max(1, seconds / 60)))
                } else {
                    lastErrorText = L10n.text("GitHub API 速率限制，请稍后再试")
                }
                Logger.operation("版本检查", detail: "主源速率限制，尝试备源", result: "失败")
            } catch let error as HTTPStatusError {
                lastErrorText = L10n.format("服务器返回错误: HTTP %@", String(error.statusCode))
                Logger.operation("版本检查", detail: "HTTP 错误: \(error.statusCode)", result: "失败")
            } catch {
                lastErrorText = L10n.format("检查更新失败: %@", error.localizedDescription)
                Logger.operation("版本检查", detail: "检查失败: \(error.localizedDescription)", result: "失败")
            }
        }

        errorMessage = lastErrorText
        isChecking = false

        // 双源均失败且主源限流时，在限流恢复后自动重试（不计入检查频率限制）
        if let resetSeconds = rateLimitResetSeconds {
            scheduleRateLimitRetry(seconds: TimeInterval(resetSeconds + 60))
        }
    }

    /// 限流恢复后的自动重试（一次性，绕过最小检查间隔）
    private func scheduleRateLimitRetry(seconds: TimeInterval) {
        rateLimitRetryTimer?.invalidate()
        rateLimitRetryTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.forceCheckForUpdate()
                if self.updateAvailable {
                    NotificationCenter.default.post(name: .updateAvailable, object: nil)
                }
            }
        }
        Logger.operation("版本检查", detail: "将于约 \(Int(seconds / 60)) 分钟后（限流恢复）自动重试")
    }

    /// 检查更新并显示全局弹窗
    func checkForUpdateAndShowAlert() async {
        await checkForUpdate()

        // 如果有新版本，发送通知显示更新窗口
        if updateAvailable {
            await MainActor.run {
                NotificationCenter.default.post(name: .updateAvailable, object: nil)
            }
        }
    }

    // MARK: - 自动检查

    /// 启动自动检查（启动时检查 + 每日定时检查）
    func startAutoCheck() {
        stopAutoCheck()

        // 顺带清理过期备份（保留最近 7 天）
        SilentInstaller.cleanupOldBackups()

        // 启动时检查一次（会自动判断是否超过最小间隔）
        Task {
            await checkForUpdateAndShowAlert()
        }

        // 启动每日定时检查
        startDailyCheckTimer()
    }

    /// 停止自动检查
    func stopAutoCheck() {
        autoCheckTimer?.invalidate()
        autoCheckTimer = nil
        dailyCheckTimer?.invalidate()
        dailyCheckTimer = nil
        rateLimitRetryTimer?.invalidate()
        rateLimitRetryTimer = nil
    }

    /// 启动每日定时检查
    private func startDailyCheckTimer() {
        dailyCheckTimer?.invalidate()

        // 计算距离下次检查时间的时间间隔
        let now = Date()
        let calendar = Calendar.current

        // 今天的检查时间
        let todayCheckTime = calendar.date(bySettingHour: dailyCheckHour, minute: 0, second: 0, of: now) ?? now

        var nextCheckTime: Date
        if now < todayCheckTime {
            // 还没到今天的检查时间
            nextCheckTime = todayCheckTime
        } else {
            // 已经过了今天的检查时间，安排明天
            nextCheckTime = calendar.date(byAdding: .day, value: 1, to: todayCheckTime) ?? now.addingTimeInterval(86400)
        }

        let interval = nextCheckTime.timeIntervalSince(now)
        Logger.operation("版本检查", detail: "下次检查时间: \(nextCheckTime), 距今 \(Int(interval/3600)) 小时")

        dailyCheckTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task {
                await self?.checkForUpdateAndShowAlert()
            }
            // 重新安排明天的检查
            self?.startDailyCheckTimer()
        }
    }

    /// 强制检查（忽略频率限制）
    @MainActor
    func forceCheckForUpdate() async {
        guard !isChecking else { return }
        // 重置检查时间
        lastCheckTime = nil
        await checkForUpdate()
    }

    // MARK: - 下载和安装

    /// 下载更新
    func downloadUpdate(from url: URL) async -> URL? {
        do {
            let (localURL, _) = try await URLSession.shared.download(from: url)
            return localURL
        } catch {
            await MainActor.run {
                self.errorMessage = L10n.format("下载失败: %@", error.localizedDescription)
            }
            return nil
        }
    }

    /// 安装更新（打开 DMG 文件）
    func installUpdate(from fileURL: URL) {
        NSWorkspace.shared.open(fileURL)
    }

    /// 在浏览器中打开下载页面
    func openDownloadPage() {
        guard let url = latestVersion?.downloadURL,
              let downloadURL = URL(string: url) else {
            // 使用配置中的发布页面地址
            if let releasesURL = URL(string: config.config.update.releasesPageURL) {
                NSWorkspace.shared.open(releasesURL)
            }
            return
        }
        NSWorkspace.shared.open(downloadURL)
    }
}
