import SwiftUI
import AppKit

// MARK: - 安装状态枚举

/// 安装状态
enum InstallState: Equatable {
    case idle
    case preparing
    case backingUp
    case mounting
    case verifying
    case installing(progress: Double)
    case completed
    case failed(error: String)
    case rollback

    var message: String {
        switch self {
        case .idle:
            return L10n.text("准备安装")
        case .preparing:
            return L10n.text("准备中...")
        case .backingUp:
            return L10n.text("备份当前版本...")
        case .mounting:
            return L10n.text("挂载安装包...")
        case .verifying:
            return L10n.text("验证应用签名...")
        case .installing(let progress):
            return L10n.format("正在安装... %@%%", String(Int(progress * 100)))
        case .completed:
            return L10n.text("安装完成")
        case .failed(let error):
            return L10n.format("安装失败: %@", error)
        case .rollback:
            return L10n.text("正在回滚...")
        }
    }
}

// MARK: - 安装错误枚举

/// 安装错误
enum InstallError: Error, LocalizedError {
    case dmgNotFound
    case mountFailed(String)
    case signatureInvalid(String)
    case permissionDenied
    case installFailed(String)
    case backupFailed(String)
    case rollbackFailed(String)

    var errorDescription: String? {
        switch self {
        case .dmgNotFound:
            return L10n.text("安装包不存在")
        case .mountFailed(let message):
            return L10n.format("挂载失败: %@", message)
        case .signatureInvalid(let message):
            return L10n.format("签名验证失败: %@", message)
        case .permissionDenied:
            return L10n.text("权限被拒绝")
        case .installFailed(let message):
            return L10n.format("安装失败: %@", message)
        case .backupFailed(let message):
            return L10n.format("备份失败: %@", message)
        case .rollbackFailed(let message):
            return L10n.format("回滚失败: %@", message)
        }
    }
}

// MARK: - 静默安装器

/// 静默安装器
class SilentInstaller: ObservableObject {
    static let shared = SilentInstaller()

    @Published var state: InstallState = .idle
    @Published var progress: Double = 0

    private var backupPath: URL?
    private var mountPoint: String?

    private init() {}

    /// 执行静默安装
    /// - Parameters:
    ///   - fileURL: DMG 文件路径
    ///   - completion: 完成回调
    func install(from fileURL: URL, completion: @escaping (Result<Void, InstallError>) -> Void) {
        // 重置状态
        DispatchQueue.main.async {
            self.state = .preparing
            self.progress = 0
        }

        Logger.operation("静默安装", detail: "开始安装: \(fileURL.path)")

        // 在后台线程执行
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            do {
                // Step 1: 前置检查
                try self.preCheck(dmgPath: fileURL)

                // Step 2: 备份当前版本
                try self.backupCurrentVersion()

                // Step 3: 挂载 DMG
                let appPath = try self.mountDMG(dmgPath: fileURL)

                // Step 4: 验证签名
                try self.verifySignature(appPath: URL(fileURLWithPath: appPath))

                // Step 5: 安装应用
                try self.installApp(from: appPath)

                // Step 6: 完成
                DispatchQueue.main.async {
                    self.state = .completed
                    Logger.operation("静默安装", detail: "安装完成", result: "成功")
                    completion(.success(()))
                }

            } catch let error as InstallError {
                // 安装失败，尝试回滚
                self.handleFailure(error: error, completion: completion)
            } catch {
                // 其他错误
                let installError = InstallError.installFailed(error.localizedDescription)
                self.handleFailure(error: installError, completion: completion)
            }
        }
    }

    // MARK: - 私有方法

    /// 前置检查
    private func preCheck(dmgPath: URL) throws {
        DispatchQueue.main.async {
            self.state = .preparing
        }

        Logger.operation("静默安装", detail: "前置检查")

        // 检查 DMG 文件是否存在
        guard FileManager.default.fileExists(atPath: dmgPath.path) else {
            throw InstallError.dmgNotFound
        }

        // 检查磁盘空间（至少 500MB）
        let fileManager = FileManager.default
        if let attributes = try? fileManager.attributesOfFileSystem(forPath: "/"),
           let freeSize = attributes[.systemFreeSize] as? Int64 {
            let requiredSpace: Int64 = 500 * 1024 * 1024 // 500MB
            if freeSize < requiredSpace {
                throw InstallError.installFailed(L10n.text("磁盘空间不足，至少需要 500MB"))
            }
        }
    }

    /// 备份当前版本
    private func backupCurrentVersion() throws {
        DispatchQueue.main.async {
            self.state = .backingUp
        }

        Logger.operation("静默安装", detail: "备份当前版本")

        do {
            backupPath = try Self.backupApp()
        } catch {
            throw InstallError.backupFailed(error.localizedDescription)
        }
    }

    /// 挂载 DMG
    private func mountDMG(dmgPath: URL) throws -> String {
        DispatchQueue.main.async {
            self.state = .mounting
        }

        Logger.operation("静默安装", detail: "挂载 DMG")

        do {
            let result = try Self.mountDMGFile(dmgPath: dmgPath)
            mountPoint = result.mountPoint
            return result.appPath
        } catch {
            throw InstallError.mountFailed(error.localizedDescription)
        }
    }

    /// 验证签名
    private func verifySignature(appPath: URL) throws {
        DispatchQueue.main.async {
            self.state = .verifying
        }

        Logger.operation("静默安装", detail: "验证签名")

        do {
            try Self.verifyCodeSign(appPath: appPath)
        } catch {
            throw InstallError.signatureInvalid(error.localizedDescription)
        }
    }

    /// 安装应用（独立安装脚本 + 一次性管理员授权，Sparkle 同款模式）
    ///
    /// 之前的问题：AppleScript 第一条命令 killall 杀掉了正在执行安装的宿主进程自身，
    /// 导致 Swift 侧状态机中断、UI 消失、无人重启应用、DMG 与备份残留。
    /// 现改为：安装动作全部写入独立的临时 shell 脚本，由 osascript 一次性提权执行。
    /// 即使本进程被 killall 终止，脚本作为独立进程仍会完成复制、失败回滚并重新拉起应用。
    private func installApp(from sourcePath: String) throws {
        DispatchQueue.main.async {
            self.state = .installing(progress: 0)
        }

        Logger.operation("静默安装", detail: "生成并执行独立安装脚本")

        let targetPath = "/Applications/WindowsSwitcher.app"
        let installLogPath = Self.installLogPath.path
        let mountPath = mountPoint ?? ""
        let backupFilePath = backupPath?.path ?? ""

        let scriptContent = """
        #!/bin/bash
        LOG='\(installLogPath)'
        SRC='\(sourcePath)'
        MNT='\(mountPath)'
        BAK='\(backupFilePath)'
        APP='\(targetPath)'
        {
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] 开始静默安装: $SRC -> $APP"
        sleep 1
        killall WindowsSwitcher 2>/dev/null || true
        sleep 1
        if [ -d "$APP" ]; then
            xattr -cr "$APP" 2>/dev/null || true
            rm -rf "$APP"
        fi
        if ditto --noqtn --norsrc "$SRC" "$APP"; then
            chmod -R 755 "$APP/Contents/MacOS/" 2>/dev/null || true
            xattr -cr "$APP" 2>/dev/null || true
            hdiutil detach "$MNT" -force >/dev/null 2>&1 || true
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] 安装完成，重启应用"
            open -a "$APP"
        else
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] 复制失败，回滚备份: $BAK"
            rm -rf "$APP"
            cp -R "$BAK" "$APP"
            hdiutil detach "$MNT" -force >/dev/null 2>&1 || true
            open -a "$APP" 2>/dev/null || true
            exit 1
        fi
        } >> "$LOG" 2>&1
        exit 0
        """

        // 写入临时脚本并赋予执行权限
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowsSwitcher-install-\(UUID().uuidString).sh")
        do {
            try scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        } catch {
            Logger.operation("静默安装", detail: "生成安装脚本失败: \(error.localizedDescription)", result: "失败")
            throw InstallError.installFailed(L10n.format("生成安装脚本失败: %@", error.localizedDescription))
        }
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        // 一次性管理员授权执行脚本（只会弹出一次密码框）
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e",
            "do shell script \"bash '\(scriptURL.path)'\" with administrator privileges"
        ]

        let errorPipe = Pipe()
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            Logger.operation("静默安装", detail: "osascript 执行失败: \(error.localizedDescription)", result: "失败")
            throw InstallError.installFailed(L10n.format("执行安装脚本失败: %@", error.localizedDescription))
        }

        if process.terminationStatus != 0 {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorMessage = String(data: errorData, encoding: .utf8) ?? "未知错误"
            Logger.operation("静默安装", detail: "安装脚本失败: \(errorMessage)", result: "失败")

            // 用户取消授权：脚本尚未执行，系统未被改动，无需回滚
            if errorMessage.contains("User canceled") || errorMessage.contains("用户取消") {
                throw InstallError.permissionDenied
            }

            throw InstallError.installFailed(errorMessage)
        }

        // 更新进度（仅当宿主进程未被 killall 终止时才会走到这里，例如从非 /Applications 运行）
        DispatchQueue.main.async {
            self.state = .installing(progress: 1.0)
            self.progress = 1.0
        }

        // 验证安装是否成功
        if !FileManager.default.fileExists(atPath: targetPath) {
            throw InstallError.installFailed(L10n.text("应用未成功复制到 Applications 目录"))
        }

        Logger.operation("静默安装", detail: "应用复制完成")
    }

    /// 静默安装独立日志（与 operations.log 分离，便于端到端排查）
    static let installLogPath: URL = {
        let logsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("Logs/WindowsSwitcher")
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        return logsDir.appendingPathComponent("install.log")
    }()

    /// 处理安装失败
    ///
    /// 回滚策略：
    /// - 复制阶段失败：由安装脚本内部回滚（脚本持有备份路径，且不受宿主进程死亡影响）
    /// - 授权取消 / 复制前的失败：系统未被改动，无需回滚
    /// - 因此 Swift 侧不再执行 rm/cp 回滚（此前 NSAppleScript 在后台线程执行，违反
    ///   NSAppleScript 的主线程约束，回滚大概率静默失败），只负责卸载 DMG 与上报状态
    private func handleFailure(error: InstallError, completion: @escaping (Result<Void, InstallError>) -> Void) {
        Logger.operation("静默安装", detail: "安装失败: \(error.localizedDescription)", result: "失败")

        // 清理：卸载 DMG
        if let mountPoint = mountPoint {
            try? Self.unmountDMG(mountPath: mountPoint)
        }

        DispatchQueue.main.async {
            self.state = .failed(error: error.localizedDescription)
            completion(.failure(error))
        }
    }

    /// 清理资源
    func cleanup() {
        // 卸载 DMG
        if let mountPoint = mountPoint {
            try? Self.unmountDMG(mountPath: mountPoint)
            self.mountPoint = nil
        }
    }

    /// 清理过期备份（应用启动时调用）
    ///
    /// 此前备份只在安装成功路径之外的少数场景被清理，长期累积占用磁盘。
    /// 统一规则：保留最近 7 天内的备份，其余删除。
    static func cleanupOldBackups(olderThanDays days: Int = 7) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let backupDir = appSupport.appendingPathComponent("WindowsSwitcher/Backups")
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: backupDir.path),
              !contents.isEmpty else { return }

        let cutoff = Date().addingTimeInterval(-TimeInterval(days) * 86400)
        var removed = 0
        for name in contents {
            let url = backupDir.appendingPathComponent(name)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attrs[.modificationDate] as? Date,
                  modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: url)
            removed += 1
        }
        if removed > 0 {
            Logger.operation("应用备份", detail: "清理 \(days) 天前过期备份 \(removed) 个", result: "成功")
        }
    }

    // MARK: - 静态辅助方法

    /// 备份应用
    private static func backupApp() throws -> URL {
        let currentAppPath = Bundle.main.bundlePath

        Logger.operation("应用备份", detail: "开始备份: \(currentAppPath)")

        guard FileManager.default.fileExists(atPath: currentAppPath) else {
            throw InstallError.backupFailed(L10n.text("应用程序不存在"))
        }

        // 创建备份目录
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let backupDir = appSupport.appendingPathComponent("WindowsSwitcher/Backups")
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)

        // 生成备份文件名
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backupName = "WindowsSwitcher_\(version)_\(buildNumber)_\(timestamp).app"

        let backupPath = backupDir.appendingPathComponent(backupName)

        // 复制应用到备份目录
        do {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: currentAppPath), to: backupPath)
            Logger.operation("应用备份", detail: "备份成功: \(backupPath.path)", result: "成功")
            return backupPath
        } catch {
            Logger.operation("应用备份", detail: "备份失败: \(error.localizedDescription)", result: "失败")
            throw InstallError.backupFailed(error.localizedDescription)
        }
    }

    /// 挂载 DMG 文件
    private static func mountDMGFile(dmgPath: URL) throws -> (mountPoint: String, appPath: String) {
        Logger.operation("DMG挂载", detail: "开始挂载: \(dmgPath.path)")

        // 使用 hdiutil attach 挂载 DMG
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["attach", "-nobrowse", "-noautoopen", dmgPath.path]

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw InstallError.mountFailed(L10n.format("执行 hdiutil 失败: %@", error.localizedDescription))
        }

        guard process.terminationStatus == 0 else {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorMessage = String(data: errorData, encoding: .utf8) ?? "未知错误"
            Logger.operation("DMG挂载", detail: "挂载失败: \(errorMessage)", result: "失败")
            throw InstallError.mountFailed(errorMessage)
        }

        // 解析输出获取挂载点
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: outputData, encoding: .utf8) else {
            throw InstallError.mountFailed(L10n.text("无法解析挂载输出"))
        }

        Logger.operation("DMG挂载", detail: "hdiutil 输出: \(output)")

        // 解析输出找到挂载点（/Volumes/...）
        // hdiutil 输出格式类似：
        // /dev/disk2              Apple_HFS                       /Volumes/WindowsSwitcher
        let lines = output.components(separatedBy: "\n")
        var mountPoint: String?

        for line in lines {
            // 查找包含 /Volumes/ 的行
            if let range = line.range(of: "/Volumes/") {
                // 提取挂载点路径（可能后面还有空格，需要trim）
                let mountPath = String(line[range.lowerBound...]).trimmingCharacters(in: .whitespaces)
                if !mountPath.isEmpty {
                    mountPoint = mountPath
                    break
                }
            }
        }

        guard let mountPoint = mountPoint else {
            Logger.operation("DMG挂载", detail: "无法解析挂载点", result: "失败")
            throw InstallError.mountFailed(L10n.text("无法解析挂载点"))
        }

        Logger.operation("DMG挂载", detail: "解析到挂载点: \(mountPoint)")

        // 在挂载点中查找 .app 文件
        let fileManager = FileManager.default
        guard let contents = try? fileManager.contentsOfDirectory(atPath: mountPoint) else {
            Logger.operation("DMG挂载", detail: "无法读取挂载点内容: \(mountPoint)", result: "失败")
            throw InstallError.mountFailed(L10n.text("无法读取挂载点内容"))
        }

        Logger.operation("DMG挂载", detail: "挂载点内容: \(contents)")

        guard let appName = contents.first(where: { $0.hasSuffix(".app") }) else {
            throw InstallError.mountFailed(L10n.text("DMG 中未找到应用程序"))
        }

        let appPath = (mountPoint as NSString).appendingPathComponent(appName)
        Logger.operation("DMG挂载", detail: "挂载成功: \(mountPoint), app: \(appPath)", result: "成功")

        return (mountPoint, appPath)
    }

    /// 卸载 DMG
    private static func unmountDMG(mountPath: String) throws {
        Logger.operation("DMG卸载", detail: "开始卸载: \(mountPath)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["detach", mountPath, "-force"]

        let errorPipe = Pipe()
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            Logger.operation("DMG卸载", detail: "卸载异常: \(error.localizedDescription)", result: "警告")
            return
        }

        if process.terminationStatus != 0 {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorMessage = String(data: errorData, encoding: .utf8) ?? "未知错误"
            Logger.operation("DMG卸载", detail: "卸载失败: \(errorMessage)", result: "警告")
        } else {
            Logger.operation("DMG卸载", detail: "卸载成功", result: "成功")
        }
    }

    /// 验证应用签名
    private static func verifyCodeSign(appPath: URL) throws {
        Logger.operation("签名验证", detail: "开始验证: \(appPath.path)")

        // 检查应用是否存在
        guard FileManager.default.fileExists(atPath: appPath.path) else {
            throw InstallError.signatureInvalid(L10n.text("应用程序不存在"))
        }

        // 使用 codesign 验证签名
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "--deep", "--strict", "--verbose=2", appPath.path]

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw InstallError.signatureInvalid("执行 codesign 失败: \(error.localizedDescription)")
        }

        // 读取输出
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        let errorOutput = String(data: errorData, encoding: .utf8) ?? ""

        if process.terminationStatus != 0 {
            Logger.operation("签名验证", detail: "验证失败: \(errorOutput)", result: "失败")
            throw InstallError.signatureInvalid(errorOutput)
        }

        // 验证 Bundle Identifier
        let expectedBundleIdentifier = "com.moeasy.windowsswitcher"
        let plistPath = appPath.appendingPathComponent("Contents/Info.plist")
        guard let plistData = FileManager.default.contents(atPath: plistPath.path),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let bundleIdentifier = plist["CFBundleIdentifier"] as? String else {
            Logger.operation("签名验证", detail: "无法读取 Bundle Identifier", result: "失败")
            throw InstallError.signatureInvalid(L10n.text("无法读取 Bundle Identifier"))
        }

        guard bundleIdentifier == expectedBundleIdentifier else {
            Logger.operation("签名验证", detail: "Bundle Identifier 不匹配: \(bundleIdentifier)", result: "失败")
            throw InstallError.signatureInvalid(L10n.text("应用标识不匹配"))
        }

        Logger.operation("签名验证", detail: "验证通过", result: "成功")
    }
}

// MARK: - 下载进度视图

/// 下载进度视图
struct UpdateDownloadView: View {
    @ObservedObject private var downloadManager = UpdateDownloadManager.shared
    @ObservedObject private var updateService = UpdateService.shared
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // 顶部区域
            VStack(spacing: 16) {
                // 应用图标
                Image(nsImage: NSApplication.shared.applicationIconImage ?? NSImage())
                    .resizable()
                    .frame(width: 56, height: 56)
                    .shadow(color: .black.opacity(0.1), radius: 6, x: 0, y: 3)

                Text(L10n.text("正在下载更新"))
                    .font(.system(size: 18, weight: .semibold))

                if let version = updateService.latestVersion?.version {
                    Text("v\(version)")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 24)
            .padding(.bottom, 20)

            Divider()
                .padding(.horizontal, 24)

            // 下载进度区域
            VStack(spacing: 16) {
                // 状态文本
                Text(downloadManager.statusMessage)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)

                // 进度条
                VStack(spacing: 8) {
                    GeometryReader { geometry in
                        ZAlignment(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.secondary.opacity(0.2))
                                .frame(height: 8)

                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.blue)
                                .frame(width: geometry.size.width * downloadManager.progress, height: 8)
                        }
                    }
                    .frame(height: 8)

                    HStack {
                        Text("\(Int(downloadManager.progress * 100))%")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.blue)

                        Spacer()

                        if downloadManager.downloadSpeed > 0 {
                            Text(downloadManager.formattedSpeed)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // 文件大小信息
                if downloadManager.totalBytes > 0 {
                    HStack {
                        Text("\(downloadManager.formattedDownloaded) / \(downloadManager.formattedTotal)")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
            }
            .padding(24)

            Divider()
                .padding(.horizontal, 24)

            // 底部按钮
            HStack(spacing: 16) {
                if downloadManager.isDownloading {
                    Button(L10n.text("取消下载")) {
                        downloadManager.cancelDownload()
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                } else if downloadManager.isPaused {
                    Button(L10n.text("继续下载")) {
                        downloadManager.resumeDownload()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)

                    Button(L10n.text("取消")) {
                        downloadManager.cancelDownload()
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                } else if downloadManager.isCompleted {
                    Button(L10n.text("安装更新")) {
                        downloadManager.installUpdate()
                        onDismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)

                    Button(L10n.text("稍后安装")) {
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                } else if downloadManager.hasError {
                    Button(L10n.text("重试")) {
                        downloadManager.startDownload()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)

                    Button(L10n.text("取消")) {
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                } else {
                    Button(L10n.text("开始下载")) {
                        downloadManager.startDownload()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)

                    Button(L10n.text("稍后提醒")) {
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(24)
        }
        .frame(width: 400)
        .environment(\.locale, L10n.locale)
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            if !downloadManager.isDownloading && !downloadManager.isCompleted {
                downloadManager.startDownload()
            }
        }
    }
}

// MARK: - ZAlignment 辅助结构

/// 自定义 ZStack 对齐辅助
struct ZAlignment: Layout {
    var alignment: Alignment = .leading

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let first = subviews.first else { return .zero }
        return first.sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(proposal)
            let x: CGFloat
            switch alignment.horizontal {
            case .leading: x = bounds.minX
            case .trailing: x = bounds.maxX - size.width
            default: x = bounds.midX - size.width / 2
            }
            subview.place(at: CGPoint(x: x, y: bounds.midY - size.height / 2), proposal: proposal)
        }
    }
}

// MARK: - 下载窗口控制器

/// 下载窗口控制器
class UpdateDownloadWindowController: NSWindowController, NSWindowDelegate {
    private var hostingView: NSHostingView<UpdateDownloadView>?
    private var onDismissHandler: (() -> Void)?

    convenience init(onDismiss: @escaping () -> Void) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        window.title = L10n.text("下载更新")
        window.center()
        window.isReleasedWhenClosed = false

        self.init(window: window)
        self.onDismissHandler = onDismiss
        window.delegate = self

        let view = UpdateDownloadView(onDismiss: { [weak self] in
            self?.closeWindow()
        })
        hostingView = NSHostingView(rootView: view)
        window.contentView = hostingView
    }

    func show() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closeWindow() {
        if UpdateDownloadManager.shared.isDownloading {
            UpdateDownloadManager.shared.pauseDownload()
        }
        window?.close()
        // close() 已触发 windowWillClose 并消费回调；此处仅在窗口未真正关闭时兜底
        onDismissHandler?()
    }

    func windowWillClose(_ notification: Notification) {
        if UpdateDownloadManager.shared.isDownloading {
            UpdateDownloadManager.shared.pauseDownload()
        }
        // 只消费一次：递归触发 windowWillClose 时回调已为 nil，直接返回
        let handler = onDismissHandler
        onDismissHandler = nil
        handler?()
    }
}

// MARK: - 下载管理器

/// 下载管理器
class UpdateDownloadManager: NSObject, ObservableObject {
    static let shared = UpdateDownloadManager()

    @Published var progress: Double = 0
    @Published var statusMessage: String = L10n.text("准备下载...")
    @Published var downloadSpeed: Int64 = 0
    @Published var downloadedBytes: Int64 = 0
    @Published var totalBytes: Int64 = 0
    @Published var isDownloading: Bool = false
    @Published var isPaused: Bool = false
    @Published var isCompleted: Bool = false
    @Published var hasError: Bool = false
    @Published var errorMessage: String?

    private var downloadTask: URLSessionDownloadTask?
    private var resumeData: Data?
    private var session: URLSession!
    private var _localFileURL: URL?

    /// 下载文件路径（公开访问）
    var localFileURL: URL? { _localFileURL }

    private var speedTimer: Timer?
    private var previousBytes: Int64 = 0

    private override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 3600
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    // MARK: - 格式化显示

    var formattedSpeed: String {
        ByteCountFormatter.string(fromByteCount: downloadSpeed, countStyle: .file) + "/s"
    }

    var formattedDownloaded: String {
        ByteCountFormatter.string(fromByteCount: downloadedBytes, countStyle: .file)
    }

    var formattedTotal: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    // MARK: - 下载操作

    /// 开始下载
    func startDownload() {
        guard let versionInfo = UpdateService.shared.latestVersion else {
            Logger.operation("下载更新", detail: "没有版本信息", result: "失败")
            errorMessage = L10n.text("没有可用的更新")
            hasError = true
            return
        }

        guard let url = URL(string: versionInfo.downloadURL) else {
            Logger.operation("下载更新", detail: "下载地址无效", result: "失败")
            errorMessage = L10n.text("下载地址无效")
            hasError = true
            return
        }

        Logger.operation("下载更新", detail: "开始下载: \(url.absoluteString)")
        resetState()
        isDownloading = true
        statusMessage = L10n.text("正在连接服务器...")

        if let resumeData = resumeData {
            downloadTask = session.downloadTask(withResumeData: resumeData)
            Logger.operation("下载更新", detail: "使用断点续传")
        } else {
            downloadTask = session.downloadTask(with: url)
        }

        downloadTask?.resume()
        startSpeedCalculator()
    }

    /// 暂停下载
    func pauseDownload() {
        downloadTask?.cancel(byProducingResumeData: { [weak self] data in
            DispatchQueue.main.async {
                self?.resumeData = data
                self?.isPaused = true
                self?.isDownloading = false
                self?.statusMessage = L10n.text("下载已暂停")
                self?.stopSpeedCalculator()
                Logger.operation("下载更新", detail: "暂停下载，已保存断点")
            }
        })
    }

    /// 继续下载
    func resumeDownload() {
        guard resumeData != nil else {
            startDownload()
            return
        }

        Logger.operation("下载更新", detail: "继续下载")
        resetState()
        isDownloading = true
        statusMessage = L10n.text("继续下载...")

        downloadTask = session.downloadTask(withResumeData: resumeData!)
        downloadTask?.resume()
        startSpeedCalculator()
    }

    /// 取消下载
    func cancelDownload() {
        downloadTask?.cancel()
        resumeData = nil
        stopSpeedCalculator()
        resetState()
        cleanupTempFile()
        Logger.operation("下载更新", detail: "取消下载")
    }

    /// 安装更新
    func installUpdate() {
        guard let fileURL = _localFileURL else {
            Logger.operation("安装更新", detail: "没有下载文件", result: "失败")
            return
        }

        // 弹出确认对话框：安装需要关闭当前应用
        let alert = NSAlert()
        alert.messageText = L10n.text("安装更新")
        alert.informativeText = L10n.text("安装需要关闭当前应用，安装完成后将自动重启。是否继续？")
        alert.addButton(withTitle: L10n.text("确定"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.alertStyle = .informational

        guard alert.runModal() == .alertFirstButtonReturn else {
            Logger.operation("安装更新", detail: "用户取消安装")
            return
        }

        // 检查是否启用静默安装
        if ConfigManager.shared.config.update.silentInstallEnabled {
            // 静默安装：发送通知显示安装进度窗口
            Logger.operation("安装更新", detail: "启动静默安装")
            NotificationCenter.default.post(name: .showInstallProgress, object: nil)

            // 静默安装完成后临时 DMG 同样不再需要，延迟清理（与手动路径一致）
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.cleanupTempFile()
            }
        } else {
            // 手动安装：打开 DMG
            Logger.operation("安装更新", detail: "打开文件: \(fileURL.path)")
            NSWorkspace.shared.open(fileURL)

            // 延迟删除临时文件
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.cleanupTempFile()
            }
        }
    }

    // MARK: - 私有方法

    private func resetState() {
        progress = 0
        downloadedBytes = 0
        totalBytes = 0
        downloadSpeed = 0
        isDownloading = false
        isPaused = false
        isCompleted = false
        hasError = false
        errorMessage = nil
    }

    private func startSpeedCalculator() {
        previousBytes = downloadedBytes
        speedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let currentBytes = self.downloadedBytes
            self.downloadSpeed = currentBytes - self.previousBytes
            self.previousBytes = currentBytes
        }
    }

    private func stopSpeedCalculator() {
        speedTimer?.invalidate()
        speedTimer = nil
        downloadSpeed = 0
    }

    private func cleanupTempFile() {
        guard let url = _localFileURL else { return }
        try? FileManager.default.removeItem(at: url)
        _localFileURL = nil
        Logger.operation("清理临时文件", detail: url.path)
    }
}

// MARK: - URLSessionDownloadDelegate

extension UpdateDownloadManager: URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        stopSpeedCalculator()

        // 移动到临时目录
        let tempDir = FileManager.default.temporaryDirectory
        let fileName = "WindowsSwitcher_Update.dmg"
        let destinationURL = tempDir.appendingPathComponent(fileName)

        do {
            // 如果目标文件存在，先删除
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }

            try FileManager.default.moveItem(at: location, to: destinationURL)
            self._localFileURL = destinationURL

            DispatchQueue.main.async {
                self.isDownloading = false
                self.isCompleted = true
                self.progress = 1.0
                self.statusMessage = L10n.text("下载完成")
                Logger.operation("下载更新", detail: "下载完成: \(destinationURL.path)", result: "成功")
            }
        } catch {
            DispatchQueue.main.async {
                self.isDownloading = false
                self.hasError = true
                self.errorMessage = L10n.format("保存文件失败: %@", error.localizedDescription)
                Logger.operation("下载更新", detail: "保存失败: \(error.localizedDescription)", result: "失败")
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        DispatchQueue.main.async {
            self.downloadedBytes = totalBytesWritten
            self.totalBytes = totalBytesExpectedToWrite

            if totalBytesExpectedToWrite > 0 {
                self.progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            }

            let downloaded = ByteCountFormatter.string(fromByteCount: totalBytesWritten, countStyle: .file)
            self.statusMessage = L10n.format("已下载 %@", downloaded)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        DispatchQueue.main.async {
            self.downloadedBytes = fileOffset
            self.totalBytes = expectedTotalBytes
            Logger.operation("下载更新", detail: "断点续传从 \(fileOffset) 字节开始")
        }
    }
}

// MARK: - URLSessionTaskDelegate

extension UpdateDownloadManager: URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error else { return }

        stopSpeedCalculator()

        // 检查是否可以恢复
        if let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            self.resumeData = resumeData
            DispatchQueue.main.async {
                self.isDownloading = false
                self.isPaused = true
                self.statusMessage = L10n.text("下载中断，可继续")
                Logger.operation("下载更新", detail: "下载中断，已保存断点")
            }
        } else {
            DispatchQueue.main.async {
                self.isDownloading = false
                self.hasError = true
                self.errorMessage = L10n.format("下载失败: %@", error.localizedDescription)
                Logger.operation("下载更新", detail: "下载失败: \(error.localizedDescription)", result: "失败")
            }
        }
    }
}

// MARK: - 安装进度视图

/// 安装进度视图
struct InstallProgressView: View {
    @ObservedObject private var installer = SilentInstaller.shared
    @ObservedObject private var updateService = UpdateService.shared
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // 顶部区域
            VStack(spacing: 16) {
                // 应用图标
                Image(nsImage: NSApplication.shared.applicationIconImage ?? NSImage())
                    .resizable()
                    .frame(width: 56, height: 56)
                    .shadow(color: .black.opacity(0.1), radius: 6, x: 0, y: 3)

                Text(L10n.text("正在安装更新"))
                    .font(.system(size: 18, weight: .semibold))

                if let version = updateService.latestVersion?.version {
                    Text("v\(version)")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 24)
            .padding(.bottom, 20)

            Divider()
                .padding(.horizontal, 24)

            // 进度区域
            VStack(spacing: 16) {
                // 状态文本
                Text(installer.state.message)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                // 进度条（安装阶段显示）
                if case .installing(let progress) = installer.state {
                    VStack(spacing: 8) {
                        GeometryReader { geometry in
                            ZAlignment(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.secondary.opacity(0.2))
                                    .frame(height: 8)

                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.blue)
                                    .frame(width: geometry.size.width * progress, height: 8)
                            }
                        }
                        .frame(height: 8)

                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.blue)
                    }
                }

                // 指示器
                switch installer.state {
                case .preparing, .backingUp, .mounting, .verifying:
                    ProgressView()
                        .scaleEffect(0.8)
                default:
                    EmptyView()
                }

                // 错误信息
                if case .failed(let error) = installer.state {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            }
            .padding(24)

            Divider()
                .padding(.horizontal, 24)

            // 底部按钮
            HStack(spacing: 16) {
                switch installer.state {
                case .completed:
                    Button(L10n.text("重启应用")) {
                        restartApp()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)

                    Button(L10n.text("稍后重启")) {
                        installer.cleanup()
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)

                case .failed:
                    Button(L10n.text("手动安装")) {
                        if let fileURL = UpdateDownloadManager.shared.localFileURL {
                            NSWorkspace.shared.open(fileURL)
                        }
                        onDismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)

                    Button(L10n.text("关闭")) {
                        installer.cleanup()
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)

                case .rollback:
                    Button(L10n.text("正在回滚...")) {}
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                        .disabled(true)

                default:
                    Button(L10n.text("取消")) {
                        installer.cleanup()
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                    .disabled(true)
                }
            }
            .padding(24)
        }
        .frame(width: 400)
        .environment(\.locale, L10n.locale)
        .background(Color(NSColor.windowBackgroundColor))
    }

    /// 重启应用
    private func restartApp() {
        installer.cleanup()

        // 获取新版本应用路径
        let appPath = "/Applications/WindowsSwitcher.app"

        // 使用 NSWorkspace 启动新版本
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath), configuration: config) { _, error in
            if let error = error {
                Logger.operation("重启应用", detail: "启动失败: \(error.localizedDescription)", result: "失败")
                // 如果启动失败，尝试用 open 命令
                DispatchQueue.main.async {
                    NSWorkspace.shared.open(URL(fileURLWithPath: appPath))
                }
            } else {
                Logger.operation("重启应用", detail: "启动成功", result: "成功")
            }

            // 退出当前应用
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NSApp.terminate(nil)
            }
        }
    }
}

// MARK: - 安装进度窗口控制器

/// 安装进度窗口控制器
class InstallProgressWindowController: NSWindowController, NSWindowDelegate {
    private var hostingView: NSHostingView<InstallProgressView>?
    private var onDismissHandler: (() -> Void)?

    convenience init(onDismiss: @escaping () -> Void) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        window.title = L10n.text("安装更新")
        window.center()
        window.isReleasedWhenClosed = false

        self.init(window: window)
        self.onDismissHandler = onDismiss
        window.delegate = self

        let view = InstallProgressView(onDismiss: { [weak self] in
            self?.closeWindow()
        })
        hostingView = NSHostingView(rootView: view)
        window.contentView = hostingView
    }

    func show() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closeWindow() {
        window?.close()
        // close() 已触发 windowWillClose 并消费回调；此处仅在窗口未真正关闭时兜底
        onDismissHandler?()
    }

    func windowWillClose(_ notification: Notification) {
        // 只消费一次：递归触发 windowWillClose 时回调已为 nil，直接返回
        let handler = onDismissHandler
        onDismissHandler = nil
        handler?()
    }
}
