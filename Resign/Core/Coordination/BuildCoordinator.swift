import Foundation

/// One execution request. Device availability is discovered during execution,
/// rather than supplied as a potentially stale GUI or worker snapshot.
struct BuildRequest: Sendable {
    let project: iOSProject
    let settings: AppSettings
    let source: ExecutionSource
    /// Test hook: overrides the retry policy derived from settings so unit
    /// tests can use zero-interval retries.
    var retryPolicyOverride: RetryPolicy?
    /// An explicit target chosen by a one-off push from the GUI.
    var deviceOverride: [String]?
    var ipaExportURL: URL?

    init(
        project: iOSProject,
        settings: AppSettings,
        source: ExecutionSource,
        retryPolicyOverride: RetryPolicy? = nil,
        deviceOverride: [String]? = nil,
        ipaExportURL: URL? = nil
    ) {
        self.project = project
        self.settings = settings
        self.source = source
        self.retryPolicyOverride = retryPolicyOverride
        self.deviceOverride = deviceOverride
        self.ipaExportURL = ipaExportURL
    }
}

struct BuildResult: Sendable {
    let success: Bool
    var output: String
    var failedDeviceUDIDs: [String] = []
    var cancelled: Bool = false
    /// True when the run never started because the cross-process lock was held.
    var lockBlocked: Bool = false
    var deviceOutcomes: [DeviceInstallOutcome] = []
    /// 本次解析/生成出来的主 .app 产物路径（安装失败时也可能存在）。
    var builtAppPath: String? = nil
    /// 构建方式（完整/增量），来自缓存决策。
    var buildMode: BuildMode? = nil

    var isPartialSuccess: Bool {
        !cancelled && deviceOutcomes.contains { $0.success } && deviceOutcomes.contains { !$0.success }
    }

    var requiresXcodeSignIn: Bool {
        !success && !cancelled && FailureClassifier.requiresXcodeSignIn(output)
    }

    var completionSummary: String {
        if cancelled { return "已取消" }
        if isPartialSuccess { return "部分成功：\(deviceOutcomes.filter(\.success).count)/\(deviceOutcomes.count) 台设备安装成功" }
        return success ? "已完成" : "执行失败"
    }

    static func cancelledResult(output: String = "任务已取消") -> BuildResult {
        BuildResult(success: false, output: output, cancelled: true)
    }
}

/// The ONLY build engine. The GUI and the scheduled worker both execute
/// through this coordinator, so device selection, product resolution, cache
/// decisions, retry policy, failure classification, derived-data handling and
/// the cross-process build lock exist exactly once.
///
/// 构建缓存（v1.6）：
/// - 工作区（DerivedData）默认**保留**，位于 Application Support，Xcode 自行
///   增量编译——源码未变化时编译阶段被完全跳过；
/// - 每次构建前清空本配置的产物目录（*.app），强制 xcodebuild 重建产物并
///   **重跑签名阶段**——这是免费签名 7 天有效期得以刷新的保证（直接重装
///   旧签名 .app 不会刷新 profile 有效期，因此不做产物级复用）；
/// - 指纹/决策/元数据见 ProjectFingerprintService 与 BuildCacheManager。
struct BuildCoordinator: Sendable {
    let runner: ProcessRunning
    var derivedDataRoot: URL = AppPaths.buildWorkspacesDirectory
    /// Cross-process lock guarding the build area. Both entry points share it.
    var buildLockPath: String = AppPaths.buildLockURL.path
    /// Where macOS projects get installed (injectable for tests).
    var macInstallDirectory: URL = URL(fileURLWithPath: "/Applications", isDirectory: true)
    /// 构建缓存元数据目录（injectable for tests）。
    var buildCacheDirectory: URL = AppPaths.buildCacheDirectory
    /// 本机 provisioning profile 存储目录（injectable for tests；nil = 系统默认）。
    var provisioningProfilesDirectories: [URL]? = nil
    var deviceDiscovery: DeviceDiscovering? = nil

    func execute(
        _ request: BuildRequest,
        onProgress: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> BuildResult {
        let project = request.project
        if Task.isCancelled { return .cancelledResult() }

        // Cross-process lock: the GUI and the LaunchAgent worker share the same
        // workspace directories and both mutate the cache metadata. Without the
        // lock they can tear each other down.
        let lock = FileLock(path: buildLockPath)
        guard lock.acquire() else {
            return BuildResult(
                success: false,
                output: "已有 Resign 任务正在运行（构建锁被占用）。为避免与另一个执行实例互相踩踏构建目录，本次已跳过。",
                lockBlocked: true
            )
        }
        defer { lock.release() }

        let profileRefresh = (project.platform == .ios || project.isIPA)
            ? ProvisioningProfileService.Refresh(
                directories: provisioningProfilesDirectories ?? ProvisioningProfileService.defaultDirectories
            )
            : nil
        // The lock also protects recovery so GUI and Worker do not restore
        // profiles that another Resign run is still using for renewal.
        let recovery = profileRefresh?.finish(restoring: true)
        if let recovery, !recovery.errors.isEmpty {
            return BuildResult(success: false, output: recovery.log)
        }
        var result = await executeLocked(
            request, profileRefresh: profileRefresh, initialOutput: recovery?.log ?? "", onProgress: onProgress
        )
        if let profileRefresh {
            result.output += profileRefresh.finish(restoring: !result.success).log
        }
        return result
    }

    private func executeLocked(
        _ request: BuildRequest,
        profileRefresh: ProvisioningProfileService.Refresh?,
        initialOutput: String,
        onProgress: @escaping @Sendable (String) -> Void
    ) async -> BuildResult {
        let project = request.project
        if let validationError = XcodeToolchain.validate(xcodePath: request.settings.xcodePath) {
            return BuildResult(success: false, output: initialOutput + validationError)
        }
        guard project.isIPA || !project.scheme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return BuildResult(success: false, output: initialOutput + "错误：项目尚未选择 Scheme")
        }
        guard FileManager.default.fileExists(atPath: project.projectPath) else {
            return BuildResult(success: false, output: initialOutput + "错误：项目路径不存在：\(project.projectPath)")
        }
        guard request.ipaExportURL == nil || project.isIPA else {
            return BuildResult(success: false, output: initialOutput + "仅 IPA 项目支持导出签名 IPA。")
        }

        let discovery = deviceDiscovery ?? DeviceService(runner: runner)
        let requestedDevices = request.deviceOverride ?? project.deviceUDIDs
        var fullOutput = initialOutput
        let installsOnDevice = project.isIPA || project.platform == .ios
        let retry = request.retryPolicyOverride ?? RetryPolicy(settings: request.settings)
        var onlineTargets: [String] = []
        if request.ipaExportURL == nil, installsOnDevice {
            let stage = ExecutionStage("设备预检", onProgress: onProgress)
            fullOutput += stage.startedLog
            let freshDevices = await discovery.listDevices(xcodePath: request.settings.xcodePath)
            fullOutput += stage.finish()
            if Task.isCancelled { return .cancelledResult(output: fullOutput) }
            let targets = DeviceSelection.resolveDeviceUDIDs(projectUDIDs: requestedDevices, availableDevices: freshDevices)
            let available = Set(freshDevices.filter(\.isAvailable).map(\.udid))
            onlineTargets = targets.filter(available.contains)
            guard !onlineTargets.isEmpty else {
                let reason = "未找到可用的目标设备；请连接、解锁并信任此电脑后重试。"
                let outcomes = targets.map { id in
                    DeviceInstallOutcome(udid: id, success: false, attempts: 0, output: reason,
                        deviceName: freshDevices.first { $0.udid == id }?.name, failureReason: reason)
                }
                return BuildResult(success: false, output: fullOutput + "\n错误：\(reason)",
                                   failedDeviceUDIDs: targets, deviceOutcomes: outcomes)
            }
        }

        if project.isIPA {
            return await executeIPA(
                request, output: fullOutput,
                profileDevices: request.ipaExportURL == nil ? onlineTargets : requestedDevices,
                requestedDevices: requestedDevices.isEmpty ? onlineTargets : requestedDevices,
                discovery: discovery, retry: retry, onProgress: onProgress
            )
        }

        // Build the local working tree exactly as it is, including local edits.
        // Source synchronization belongs to the user, not the signing workflow.
        fullOutput += "\n源码：使用当前本地工作区，不执行 Git 操作。\n"

        // ── 缓存决策（GUI 与 Worker 共用同一逻辑）──
        let fingerprintStage = ExecutionStage("计算构建指纹", onProgress: onProgress)
        fullOutput += fingerprintStage.startedLog
        var fingerprint: String?
        do {
            fingerprint = try await Task.detached(priority: .userInitiated) {
                try ProjectFingerprintService.fingerprint(of: project)
            }.value
        } catch {
            fingerprint = nil
        }

        fullOutput += fingerprintStage.finish()
        let versionStage = ExecutionStage("工具链检查", onProgress: onProgress)
        fullOutput += versionStage.startedLog
        let versionResult = await runner.run(
            XcodeToolchain.xcodebuildPath(xcodePath: request.settings.xcodePath),
            arguments: ["-version"],
            environment: XcodeToolchain.environment(xcodePath: request.settings.xcodePath)
        )
        fullOutput += versionStage.finish()
        if Task.isCancelled { return .cancelledResult(output: fullOutput) }
        guard versionResult.exitCode == 0 else {
            return BuildResult(success: false, output: fullOutput + versionResult.combined)
        }
        let xcodeVersion = versionResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        let workspace = derivedDataRoot.appendingPathComponent(project.id.uuidString, isDirectory: true)
        let reusedExistingWorkspace = FileManager.default.fileExists(atPath: workspace.path)
        let cachedMetadata = BuildCacheManager.loadMetadata(for: project.id, directory: buildCacheDirectory)
        let decision: BuildCacheDecision
        if let fingerprint {
            decision = BuildCacheManager.decide(
                project: project,
                currentFingerprint: fingerprint,
                xcodeVersion: xcodeVersion,
                workspaceExists: reusedExistingWorkspace,
                directory: buildCacheDirectory
            )
        } else {
            decision = .incrementalChangedBuild(reason: "项目指纹计算失败，按增量构建处理（保留工作区）")
        }
        fullOutput += "=== CACHE ===\n\(decision.logDescription)\n"

        do {
            try Self.prepareWorkspace(workspace, root: derivedDataRoot, clear: decision.clearsWorkspace)
        } catch {
            return BuildResult(success: false, output: fullOutput + "\n错误：无法准备构建工作区：\(error.localizedDescription)")
        }

        let executor = BuildExecutor(runner: runner, buildTimeout: TimeInterval(request.settings.normalized().buildTimeoutMinutes * 60))
        let baseArguments = BuildExecutor.baseArguments(for: project, derivedDataPath: workspace.path)

        let settingsStage = ExecutionStage("解析构建设置", onProgress: onProgress)
        fullOutput += settingsStage.startedLog
        let settingsResult = await executor.showBuildSettings(arguments: baseArguments, xcodePath: request.settings.xcodePath)
        fullOutput += settingsStage.finish()
        if Task.isCancelled { return .cancelledResult(output: fullOutput) }
        if settingsResult.timedOut { return BuildResult(success: false, output: fullOutput + settingsResult.combined) }
        let expectedProduct = ProductResolver.select(
            from: ProductResolver.candidates(fromBuildSettingsJSON: Data(settingsResult.stdout.utf8)),
            preferredNames: [project.scheme, project.projectName]
        )
        if settingsResult.exitCode != 0 {
            fullOutput += "=== BUILD SETTINGS ===\n\(settingsResult.combined)\n"
            if FailureClassifier.requiresXcodeSignIn(settingsResult.combined) {
                return BuildResult(success: false, output: fullOutput)
            }
        }

        if let profileRefresh,
           let bundleID = expectedProduct?.bundleIdentifier ?? cachedMetadata?.bundleIdentifier
                ?? Self.probableBundleIdentifier(project: project) {
            do {
                let staged = try profileRefresh.stage(bundleID: bundleID)
                if staged > 0 {
                    fullOutput += "已暂存 \(staged) 个旧描述文件，等待 Xcode 重新生成。\n"
                }
            } catch {
                fullOutput += "错误：无法暂存旧描述文件，已停止续签：\(error.localizedDescription)\n"
                return BuildResult(success: false, output: fullOutput)
            }
        }

        // 强制重建 .app 并重跑签名阶段，编译产物仍然复用。
        Self.clearProductsDirectory(workspace: workspace, configuration: project.configuration, platform: project.platform)

        var buildSucceeded = false
        var buildMode = decision.mode
        var fallbackPending = false
        var attempt = 0
        buildLoop: while attempt < retry.maxAttempts {
            let stage = ExecutionStage("编译与签名（第 \(attempt + 1) 次）", onProgress: onProgress)
            fullOutput += stage.startedLog
            let buildResult = await executor.build(arguments: baseArguments, xcodePath: request.settings.xcodePath)
            fullOutput += stage.finish()
            attempt += 1
            let buildOutput = buildResult.combined
            fullOutput += "=== BUILD \(attempt)/\(retry.maxAttempts) ===\n\(buildOutput)\n"

            if Task.isCancelled { return .cancelledResult(output: fullOutput + "\n任务已取消") }
            if buildResult.exitCode == 0 {
                buildSucceeded = true
                break
            }

            if buildResult.timedOut {
                fullOutput += "\n构建超过设定时限，本次停止自动重试，请检查阶段日志或调整构建超时。\n"
                break
            }

            // 增量工作区损坏（模块不兼容等特征错误）：转入独立的回退阶段，
            // 不消耗重试次数。确定性编译错误不会触发回退。
            if reusedExistingWorkspace, Self.containsWorkspaceCorruptionMarkers(buildOutput),
               !FailureClassifier.requiresXcodeSignIn(buildOutput) {
                fallbackPending = true
                break buildLoop
            }

            switch retry.decision(afterAttempt: attempt, failureClass: FailureClassifier.classify(buildOutput)) {
            case .retryAfter(let seconds):
                fullOutput += "\n检测到临时性构建错误，\(seconds) 秒后重试。\n"
                onProgress("等待 \(seconds) 秒后重试构建")
                do {
                    try await Task.sleep(for: .seconds(seconds))
                } catch {
                    return .cancelledResult(output: fullOutput + "\n任务已取消")
                }
            case .stop(let reason):
                fullOutput += "\n⚠️ \(reason)\n"
                break buildLoop
            }
        }

        // 独立的缓存损坏回退阶段：清除工作区后完整重建一次。
        // 不与 RetryPolicy 的重试次数混算——清了缓存就一定真的重建。
        if fallbackPending {
            buildMode = .cleanFallback
            fullOutput += "\n⚠️ 检测到增量构建工作区异常（模块缓存损坏等），已清除工作区并回退完整重建…\n"
            do {
                try Self.prepareWorkspace(workspace, root: derivedDataRoot, clear: true)
            } catch {
                fullOutput += "清除工作区失败：\(error.localizedDescription)\n"
            }
            let fallbackStage = ExecutionStage("缓存回退构建", onProgress: onProgress)
            fullOutput += fallbackStage.startedLog
            let fallbackResult = await executor.build(arguments: baseArguments, xcodePath: request.settings.xcodePath)
            fullOutput += fallbackStage.finish()
            fullOutput += "=== FALLBACK BUILD（清除工作区后完整重建） ===\n\(fallbackResult.combined)\n"
            buildSucceeded = fallbackResult.exitCode == 0
            if !buildSucceeded && !Task.isCancelled {
                fullOutput += "\n⚠️ 回退完整构建仍失败；工作区已是全新状态，请检查日志中的真实错误。\n"
            }
        }
        if Task.isCancelled { return .cancelledResult(output: fullOutput + "\n任务已取消") }
        guard buildSucceeded else {
            return BuildResult(success: false, output: fullOutput, buildMode: buildMode)
        }

        let appPath: String?
        if let expectedProduct, FileManager.default.fileExists(atPath: expectedProduct.path) {
            appPath = expectedProduct.path
        } else {
            appPath = ProductResolver.mainApp(
                in: Self.productsDirectory(
                    workspace: workspace,
                    configuration: project.configuration,
                    platform: project.platform
                ),
                preferredNames: [project.scheme, project.projectName]
            )
        }

        guard let appPath else {
            fullOutput += "\n错误：无法确定本次构建生成的主 .app，已停止安装以避免安装错误产物\n"
            return BuildResult(success: false, output: fullOutput, buildMode: buildMode)
        }
        fullOutput += "\n本次产物: \(appPath)\n"

        // 签名审计：嵌入 profile 的团队与有效期写进日志，续签是否真的刷新一目了然。
        if let info = Self.embeddedProfileInfo(appPath: appPath) {
            fullOutput += Self.signingExpirationLog(info.expiration, teamID: info.teamID)
        }

        // 构建成功：写入缓存元数据（best effort，失败只记日志不判失败）。
        if let fingerprint {
            do {
                try BuildCacheManager.saveMetadata(
                    BuildArtifactMetadata(
                        projectID: project.id,
                        fingerprint: fingerprint,
                        xcodeVersion: xcodeVersion,
                        builtAt: Date(),
                        scheme: project.scheme,
                        configuration: project.configuration,
                        platform: project.platform,
                        teamID: project.teamID,
                        projectPath: project.projectPath,
                        productName: URL(fileURLWithPath: appPath).lastPathComponent,
                        bundleIdentifier: Self.readBundleIdentifier(appPath: appPath),
                        buildSucceeded: true
                    ),
                    directory: buildCacheDirectory
                )
            } catch {
                fullOutput += "缓存元数据写入失败（不影响本次执行）：\(error.localizedDescription)\n"
            }
        }

        if !installsOnDevice {
            let installer = MacAppInstaller(
                runner: runner,
                applicationsDirectory: macInstallDirectory
            )
            let outcome = await installer.install(appPath: appPath)
            fullOutput += "\n=== INSTALL (macOS) ===\n\(outcome.output)\n"
            if Task.isCancelled { return .cancelledResult(output: fullOutput + "\n任务已取消") }
            return BuildResult(
                success: outcome.success,
                output: fullOutput,
                builtAppPath: appPath,
                buildMode: buildMode
            )
        }
        return await installOnDevices(
            appPath: appPath, reportedAppPath: appPath, output: fullOutput, buildMode: buildMode,
            requestedDevices: requestedDevices, settings: request.settings, discovery: discovery,
            retry: retry, onProgress: onProgress
        )
    }

    private func executeIPA(
        _ request: BuildRequest,
        output: String,
        profileDevices: [String],
        requestedDevices: [String],
        discovery: DeviceDiscovering,
        retry: RetryPolicy,
        onProgress: @escaping @Sendable (String) -> Void
    ) async -> BuildResult {
        let project = request.project
        let settings = request.settings
        let fm = FileManager.default
        let workspace = fm.temporaryDirectory.appendingPathComponent("ResignIPA-\(UUID().uuidString)", isDirectory: true)
        let stage = ExecutionStage("IPA 解包与签名", onProgress: onProgress)
        var output = output + "\nIPA：\(project.projectPath)\n" + stage.startedLog
        let signer = IPASigner(
            runner: runner, xcodePath: settings.xcodePath,
            profileDirectories: provisioningProfilesDirectories ?? ProvisioningProfileService.ipaProfileDirectories,
            deadline: ContinuousClock.now.advanced(by: .seconds(settings.normalized().buildTimeoutMinutes * 60))
        )

        let app: IPASigner.SignedApp
        do {
            try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            return BuildResult(success: false, output: output + stage.finish() + "\n无法创建 IPA 工作目录：\(error.localizedDescription)")
        }
        defer { try? fm.removeItem(at: workspace) }
        do {
            app = try await signer.sign(project: project, workspace: workspace, deviceUDIDs: profileDevices)
        } catch {
            output += stage.finish()
            if Task.isCancelled { return .cancelledResult(output: output + "\n任务已取消") }
            return BuildResult(success: false, output: output + "\nIPA 签名失败：\(error.localizedDescription)")
        }
        output += stage.finish()
        output += "\n签名产物：\(app.url.lastPathComponent)\n"
        output += Self.signingExpirationLog(app.expiration, teamID: app.teamID)

        if let exportURL = request.ipaExportURL {
            let exportStage = ExecutionStage("导出签名 IPA", onProgress: onProgress)
            output += exportStage.startedLog
            do {
                try await signer.export(workspace: workspace, input: URL(fileURLWithPath: project.projectPath), to: exportURL)
                return BuildResult(success: true, output: output + exportStage.finish() + "\n已导出：\(exportURL.path)")
            } catch {
                output += exportStage.finish()
                if Task.isCancelled { return .cancelledResult(output: output + "\n任务已取消") }
                return BuildResult(success: false, output: output + "\nIPA 导出失败：\(error.localizedDescription)")
            }
        }

        return await installOnDevices(
            appPath: app.url.path, reportedAppPath: nil, output: output, buildMode: nil,
            requestedDevices: requestedDevices, settings: settings, discovery: discovery,
            retry: retry, onProgress: onProgress
        )
    }

    private func installOnDevices(
        appPath: String,
        reportedAppPath: String?,
        output: String,
        buildMode: BuildMode?,
        requestedDevices: [String],
        settings: AppSettings,
        discovery: DeviceDiscovering,
        retry: RetryPolicy,
        onProgress: @escaping @Sendable (String) -> Void
    ) async -> BuildResult {
        var fullOutput = output
        let refreshStage = ExecutionStage("安装前刷新设备", onProgress: onProgress)
        fullOutput += refreshStage.startedLog
        let freshDevices = await discovery.listDevices(xcodePath: settings.xcodePath)
        fullOutput += refreshStage.finish()
        if Task.isCancelled { return .cancelledResult(output: fullOutput) }
        let deviceUDIDs = DeviceSelection.resolveDeviceUDIDs(projectUDIDs: requestedDevices, availableDevices: freshDevices)
        guard !deviceUDIDs.isEmpty else {
            return BuildResult(success: false, output: fullOutput + "\n自动选择未找到当前可用设备；产物已生成，未安装。", builtAppPath: reportedAppPath, buildMode: buildMode)
        }
        let installer = AppInstaller(runner: runner, deviceDiscovery: discovery,
                                     timeout: TimeInterval(settings.normalized().installTimeoutSeconds))
        let outcomes = await installer.install(
            appPath: appPath,
            deviceUDIDs: deviceUDIDs,
            xcodePath: settings.xcodePath,
            retry: retry,
            onProgress: onProgress
        )
        for outcome in outcomes {
            fullOutput += outcome.output
        }
        if Task.isCancelled {
            return BuildResult(success: false, output: fullOutput + "\n任务已取消", cancelled: true,
                               deviceOutcomes: outcomes, builtAppPath: reportedAppPath, buildMode: buildMode)
        }

        let failedUDIDs = outcomes.filter { !$0.success }.map(\.udid)
        return BuildResult(
            success: failedUDIDs.isEmpty,
            output: fullOutput,
            failedDeviceUDIDs: failedUDIDs,
            deviceOutcomes: outcomes,
            builtAppPath: reportedAppPath,
            buildMode: buildMode
        )
    }

    // MARK: - Workspace & products

    /// 准备工作区：默认只创建不删除（Xcode 增量构建依赖工作区保留）；
    /// 仅在显式失效（缓存损坏回退、手动清理）时 clear == true。
    static func prepareWorkspace(_ directory: URL, root: URL, clear: Bool) throws {
        let rootPrefix = root.standardizedFileURL.path + "/"
        let target = directory.standardizedFileURL.path
        guard target.hasPrefix(rootPrefix), target.count > rootPrefix.count else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if clear, FileManager.default.fileExists(atPath: target) {
            try FileManager.default.removeItem(atPath: target)
        }
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
    }

    static func productsDirectory(workspace: URL, configuration: String, platform: ProjectPlatform) -> URL {
        workspace
            .appendingPathComponent("Build/Products", isDirectory: true)
            .appendingPathComponent(
                platform == .macos ? configuration : "\(configuration)-iphoneos",
                isDirectory: true
            )
    }

    /// 清空本配置的产物目录中的 .app：产物缺失会迫使 xcodebuild 重跑
    /// 资源组装与签名阶段（刷新 provisioning profile），而对象文件等
    /// 编译缓存位于 Intermediates，不受影响。
    static func clearProductsDirectory(workspace: URL, configuration: String, platform: ProjectPlatform) {
        let products = productsDirectory(workspace: workspace, configuration: configuration, platform: platform)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: products,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        for url in files where url.pathExtension == "app" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 增量工作区损坏的典型特征（用于回退 clean build 判断）。
    static let workspaceCorruptionMarkers = [
        "no such module",
        "module compiled with",
        "precompiled header",
        "pch file",
        "unable to load standard library",
        "build input file cannot be found",
        "object file was built with a different version",
        "failed to build module"
    ]

    static func containsWorkspaceCorruptionMarkers(_ output: String) -> Bool {
        let text = output.lowercased()
        return workspaceCorruptionMarkers.contains { text.contains($0) }
    }

    /// 读取 App 的 bundle identifier（iOS: Foo.app/Info.plist；macOS: Contents/Info.plist）。
    static func readBundleIdentifier(appPath: String) -> String? {
        let candidates = [
            URL(fileURLWithPath: appPath).appendingPathComponent("Info.plist"),
            URL(fileURLWithPath: appPath).appendingPathComponent("Contents/Info.plist")
        ]
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let bundleID = plist["CFBundleIdentifier"] as? String, !bundleID.isEmpty
            else { continue }
            return bundleID
        }
        return nil
    }

    private static func signingExpirationLog(_ expiration: Date, teamID: String?) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.timeZone = TimeZone.current
        return "签名有效期至: \(formatter.string(from: expiration))（Team \(teamID ?? "未知团队")）\n"
    }

    /// 读取 iOS App 内嵌 provisioning profile 的过期时间。
    /// mobileprovision = CMS 包裹的明文 plist，直接按 XML 边界提取解析；
    /// 解析失败只返回 nil，不影响执行。
    struct EmbeddedProfileInfo: Sendable {
        let expiration: Date
        let teamID: String?
    }

    static func embeddedProfileInfo(appPath: String) -> EmbeddedProfileInfo? {
        let profileURL = URL(fileURLWithPath: appPath).appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: profileURL) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              start.lowerBound < end.upperBound
        else { return nil }
        let xml = String(text[start.lowerBound..<end.upperBound])
        guard let plist = try? PropertyListSerialization.propertyList(
            from: Data(xml.utf8), options: [], format: nil
        ) as? [String: Any] else { return nil }
        guard let expiration = plist["ExpirationDate"] as? Date else { return nil }
        return EmbeddedProfileInfo(
            expiration: expiration,
            teamID: (plist["TeamIdentifier"] as? [String])?.first
        )
    }

    /// 从 pbxproj 猜测 bundle identifier（仅当全工程只有一个取值时可信）。
    static func probableBundleIdentifier(project: iOSProject) -> String? {
        let pbxprojURL = URL(fileURLWithPath: project.projectPath)
            .appendingPathComponent("project.pbxproj")
        guard let text = try? String(contentsOf: pbxprojURL, encoding: .utf8) else { return nil }

        var values: Set<String> = []
        let marker = "PRODUCT_BUNDLE_IDENTIFIER"
        let chunks = text.components(separatedBy: marker).dropFirst()
        for chunk in chunks {
            let trimmed = chunk.drop(while: { $0 == " " || $0 == "\t" })
            guard trimmed.hasPrefix("=") else { continue }
            let rest = trimmed.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
            guard rest.hasPrefix("\""), rest.count > 1 else { continue }
            let inner = rest.dropFirst()
            guard let quote = inner.firstIndex(of: "\"") else { continue }
            let value = String(inner[inner.startIndex..<quote])
            if !value.isEmpty { values.insert(value) }
        }
        return values.count == 1 ? values.first : nil
    }
}
