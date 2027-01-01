import XCTest
@testable import Resign

/// End-to-end coordinator tests against a scripted ProcessRunner: verify that
/// ONE build engine produces the same arguments, product resolution, retry
/// decisions, cache behaviour, per-device install behaviour and lock
/// semantics for GUI and scheduled execution.
///
/// 每个 execute 的外部调用顺序（供 mock 队列排布）：
///   0. 本地源码指纹（不执行 Git，不同步源码）
///   1. xcodebuild -version（缓存决策）
///   2. xcodebuild -showBuildSettings
///   3. xcodebuild build（可重试/回退）
///   4. devicectl install（iOS）或 pgrep/codesign（macOS）
final class BuildCoordinatorTests: XCTestCase {
    private var projectRoot: URL!   // 指纹扫描范围（项目父目录）
    private var stateRoot: URL!     // 工作区/缓存（必须在指纹范围之外，否则元数据写入会干扰指纹）
    private var productsDir: URL!
    private var xcodePath: String!
    private var projectPath: String!
    private var cacheDirectory: URL!
    private var profileDirectory: URL!

    override func setUpWithError() throws {
        projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("coord-proj-\(UUID().uuidString)", isDirectory: true)
        stateRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("coord-state-\(UUID().uuidString)", isDirectory: true)
        productsDir = projectRoot.appendingPathComponent("products", isDirectory: true)
        try FileManager.default.createDirectory(at: productsDir, withIntermediateDirectories: true)

        // Fake toolchain so validation never depends on the host machine.
        let bin = projectRoot.appendingPathComponent("Xcode.app/Contents/Developer/usr/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let xcodebuild = bin.appendingPathComponent("xcodebuild")
        try Data("#!/bin/sh\n".utf8).write(to: xcodebuild)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xcodebuild.path)
        xcodePath = projectRoot.appendingPathComponent("Xcode.app").path

        projectPath = projectRoot.appendingPathComponent("Demo.xcodeproj").path
        try FileManager.default.createDirectory(atPath: projectPath, withIntermediateDirectories: true)

        cacheDirectory = stateRoot.appendingPathComponent("BuildCache", isDirectory: true)
        profileDirectory = stateRoot.appendingPathComponent("profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: projectRoot)
        try? FileManager.default.removeItem(at: stateRoot)
    }

    // MARK: - Helpers

    private func makeProject(
        scheme: String = "Demo",
        platform: ProjectPlatform = .ios,
        teamID: String? = nil,
        deviceUDIDs: [String] = []
    ) -> iOSProject {
        var project = iOSProject(name: "Demo", projectPath: projectPath, scheme: scheme)
        project.platform = platform
        project.teamID = teamID
        project.deviceUDIDs = deviceUDIDs
        return project
    }

    private func makeSettings() -> AppSettings {
        var settings = AppSettings()
        settings.xcodePath = xcodePath
        return settings
    }

    private func makeDevices() -> [iOSDevice] {
        [
            iOSDevice(udid: "D1", name: "iPhone 15", osVersion: "18.0", connectionType: "USB", isAvailable: true),
            iOSDevice(udid: "D2", name: "iPad Pro", osVersion: "18.0", connectionType: "WiFi", isAvailable: true)
        ]
    }

    @discardableResult
    private func createApp(_ name: String) -> URL {
        let url = productsDir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func buildSettingsJSON(targets: [(target: String, wrapper: String)], bundleID: String = "") -> ProcessResult {
        let payload: [[String: Any]] = targets.map { target in
            [
                "target": target.target,
                "buildSettings": [
                    "TARGET_BUILD_DIR": productsDir.path,
                    "WRAPPER_NAME": target.wrapper,
                    "PRODUCT_BUNDLE_IDENTIFIER": bundleID
                ]
            ]
        }
        let data = try! JSONSerialization.data(withJSONObject: payload)
        return makeProcessResult(exitCode: 0, stdout: String(data: data, encoding: .utf8)!)
    }

    private func makeCoordinator(
        runner: MockProcessRunner,
        derivedDataRoot: URL? = nil,
        lockPath: String? = nil
    ) -> BuildCoordinator {
        var coordinator = BuildCoordinator(runner: runner)
        coordinator.derivedDataRoot = derivedDataRoot ?? stateRoot.appendingPathComponent("derived", isDirectory: true)
        coordinator.buildLockPath = lockPath ?? stateRoot.appendingPathComponent("build.lock").path
        coordinator.buildCacheDirectory = cacheDirectory
        coordinator.provisioningProfilesDirectories = [profileDirectory]
        coordinator.deviceDiscovery = FixedDeviceDiscovery(devices: makeDevices())
        return coordinator
    }

    private func makeRequest(
        project: iOSProject,
        settings: AppSettings? = nil,
        retry: RetryPolicy? = nil,
        source: ExecutionSource = .manual
    ) -> BuildRequest {
        BuildRequest(
            project: project,
            settings: settings ?? makeSettings(),
            source: source,
            retryPolicyOverride: retry ?? RetryPolicy(maxAttempts: 3, intervalSeconds: 0)
        )
    }

    // MARK: - Happy path

    func testLocalProjectBuildsWithoutGitForManualAndScheduledRuns() async throws {
        let gitDirectory = projectRoot.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDirectory, withIntermediateDirectories: true)
        let head = gitDirectory.appendingPathComponent("HEAD")
        let source = projectRoot.appendingPathComponent("Source.swift")
        // Detached metadata, an unreachable remote and uncommitted edits must
        // not prevent building the local files or cause any Git invocation.
        try Data("local-detached-commit\n".utf8).write(to: head)
        try Data("[remote \"origin\"]\nurl = https://invalid.example/repository\n".utf8)
            .write(to: gitDirectory.appendingPathComponent("config"))
        try Data("let localEdit = true\n".utf8).write(to: source)
        createApp("Demo.app")
        for executionSource in [ExecutionSource.manual, .scheduled] {
            let runner = MockProcessRunner()
            runner.enqueueVersion()
            runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
            let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject(), source: executionSource))
            XCTAssertTrue(result.success, result.output)
            XCTAssertTrue(runner.calls(to: "git").isEmpty)
            XCTAssertTrue(result.output.contains("使用当前本地工作区"))
            XCTAssertEqual(runner.calls(to: "xcodebuild").filter { $0.arguments.last == "build" }.count, 1)
            XCTAssertEqual(try String(contentsOf: head), "local-detached-commit\n")
            XCTAssertEqual(try String(contentsOf: source), "let localEdit = true\n")
        }
    }

    func testFingerprintUsesCurrentLocalEditsWithoutSourceSynchronization() async throws {
        let source = projectRoot.appendingPathComponent("Source.swift")
        try Data("let version = 1\n".utf8).write(to: source)
        let project = makeProject()
        createApp("Demo.app")
        let oldFingerprint = try ProjectFingerprintService.fingerprint(of: project)
        try Data("let version = 2 // local edit\n".utf8).write(to: source)
        let runner = MockProcessRunner()
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: project))
        XCTAssertTrue(result.success, result.output)
        let metadata = try XCTUnwrap(BuildCacheManager.loadMetadata(for: project.id, directory: cacheDirectory))
        XCTAssertNotEqual(metadata.fingerprint, oldFingerprint)
        XCTAssertEqual(metadata.fingerprint, try ProjectFingerprintService.fingerprint(of: project))
        XCTAssertTrue(runner.calls(to: "git").isEmpty)
        XCTAssertEqual(try String(contentsOf: source), "let version = 2 // local edit\n")
    }

    func testAutoSelectionRefreshesAfterBuildAndUsesNewlyConnectedDevice() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        let devices = makeDevices()
        var coordinator = makeCoordinator(runner: runner)
        coordinator.deviceDiscovery = ScriptedDeviceDiscovery([[devices[0]], [devices[1]], [devices[1]]])
        let result = await coordinator.execute(makeRequest(project: makeProject()))
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(result.deviceOutcomes.map(\.udid), ["D2"])
        XCTAssertEqual(runner.calls(to: "xcrun").map { $0.arguments[5] }, ["D2"])
        XCTAssertTrue(result.output.contains("阶段开始：安装前刷新设备"))
        XCTAssertTrue(result.output.contains("阶段结束：编译与签名"))
    }

    func testOfflineExplicitSelectionNeverFallsBackToAnotherDevice() async {
        let runner = MockProcessRunner()
        var coordinator = makeCoordinator(runner: runner)
        coordinator.deviceDiscovery = FixedDeviceDiscovery(devices: [makeDevices()[1]])
        let result = await coordinator.execute(makeRequest(project: makeProject(deviceUDIDs: ["D1"])))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.failedDeviceUDIDs, ["D1"])
        XCTAssertEqual(result.deviceOutcomes.first?.attempts, 0)
        XCTAssertTrue(runner.recordedCalls.isEmpty)
    }

    func testIdlePairedPhonesReachSigningAndBothInstallsForManualAndScheduledRuns() async throws {
        for source in [ExecutionSource.manual, .scheduled] {
            let runner = MockProcessRunner()
            createApp("Demo.app")
            runner.enqueueVersion()
            runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
            var coordinator = makeCoordinator(runner: runner)
            coordinator.deviceDiscovery = FixedDeviceDiscovery(devices: DeviceService.parseDevices(json: try pairedIdleDevicesJSON()))
            let request = makeRequest(project: makeProject(deviceUDIDs: ["D1", "D2"]), source: source)
            let result = await coordinator.execute(request)
            XCTAssertTrue(result.success, result.output)
            XCTAssertEqual(runner.calls(to: "xcodebuild").filter { $0.arguments.last == "build" }.count, 1)
            XCTAssertEqual(runner.calls(to: "xcrun").map { $0.arguments[5] }, ["D1", "D2"])
            XCTAssertEqual(result.deviceOutcomes.map(\.attempts), [1, 1])
        }
    }

    func testDeviceDisconnectingDuringBuildProducesPartialSuccess() async {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        let devices = makeDevices()
        var coordinator = makeCoordinator(runner: runner)
        coordinator.deviceDiscovery = ScriptedDeviceDiscovery([devices, [devices[1]]])
        let result = await coordinator.execute(makeRequest(project: makeProject(deviceUDIDs: ["D1", "D2"])))
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.isPartialSuccess)
        XCTAssertTrue(result.completionSummary.contains("1/2"))
        XCTAssertEqual(result.deviceOutcomes.map(\.attempts), [0, 1])
        XCTAssertEqual(runner.calls(to: "xcrun").map { $0.arguments[5] }, ["D2"])
    }

    func testBuildTimeoutStopsWithoutRetryAndUsesConfiguredLimit() async {
        let runner = MockProcessRunner()
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(ProcessResult(exitCode: 124, stdout: "", stderr: "Process timed out after 180s", timedOut: true))
        var settings = makeSettings()
        settings.buildTimeoutMinutes = 3
        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject(), settings: settings))
        XCTAssertFalse(result.success)
        let builds = runner.calls(to: "xcodebuild").filter { $0.arguments.last == "build" }
        XCTAssertEqual(builds.count, 1)
        XCTAssertEqual(builds.first?.timeout, 180)
        XCTAssertTrue(result.output.contains("本次停止自动重试"))
    }

    func testHappyPathResolvesNamedProductAndInstallsAllDevices() async throws {
        let runner = MockProcessRunner()
        let appURL = createApp("Demo.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Widget", "Widget.app"), ("Demo", "Demo.app")]))

        let devices = makeDevices()
        let request = makeRequest(project: makeProject(deviceUDIDs: devices.map(\.udid)))
        let result = await makeCoordinator(runner: runner).execute(request)

        XCTAssertTrue(result.success)
        XCTAssertTrue(result.output.contains(appURL.path))
        XCTAssertEqual(result.failedDeviceUDIDs, [])
        XCTAssertEqual(result.builtAppPath, appURL.path, "产物路径必须结构化记录，供执行明细面板使用")
        XCTAssertEqual(result.buildMode, .cold, "首次执行应为冷启动构建")
        XCTAssertTrue(result.output.contains("=== CACHE ==="), "缓存决策必须写入日志")

        let deviceOutcomes = result.deviceOutcomes
        XCTAssertEqual(deviceOutcomes.map(\.attempts), [1, 1], "单次成功各尝试 1 次")

        let xcodebuildCalls = runner.calls(to: "xcodebuild")
        // -version + -showBuildSettings + build
        XCTAssertEqual(xcodebuildCalls.count, 3)
        XCTAssertTrue(xcodebuildCalls[0].arguments.contains("-version"))
        XCTAssertTrue(xcodebuildCalls[1].arguments.contains("-showBuildSettings"))
        XCTAssertTrue(xcodebuildCalls[2].arguments.contains("build"))
        XCTAssertTrue(
            xcodebuildCalls[1].arguments.contains("-derivedDataPath"),
            "必须使用受管 DerivedData 目录"
        )

        let installCalls = runner.calls(to: "xcrun")
        XCTAssertEqual(installCalls.count, 2, "两台设备各安装一次")
        XCTAssertTrue(installCalls.allSatisfy { $0.arguments.contains("devicectl") && $0.arguments.contains("install") })
    }

    func testTeamArgumentInjectedOnlyWhenSet() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))

        _ = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject(teamID: "ABCDE12345")))
        let buildCalls = runner.calls(to: "xcodebuild").filter { !$0.arguments.contains("-version") }
        XCTAssertTrue(buildCalls.allSatisfy { $0.arguments.contains("DEVELOPMENT_TEAM=ABCDE12345") })

        let plainRunner = MockProcessRunner()
        plainRunner.enqueueVersion()
        plainRunner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        _ = await makeCoordinator(runner: plainRunner).execute(makeRequest(project: makeProject()))
        XCTAssertFalse(
            plainRunner.calls(to: "xcodebuild").contains { $0.arguments.contains { $0.hasPrefix("DEVELOPMENT_TEAM") } }
        )
    }

    // MARK: - Product resolution safety

    func testAmbiguousProductsFailWithoutInstall() async throws {
        let runner = MockProcessRunner()
        createApp("Alpha.app")
        createApp("Beta.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Alpha", "Alpha.app"), ("Beta", "Beta.app")]))

        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject(scheme: "Demo")))

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("无法确定"))
        XCTAssertTrue(runner.calls(to: "xcrun").isEmpty, "产物不明确时绝不能安装")
    }

    func testSchemeNameMatchWinsOverExtensionLikeTargets() async throws {
        let runner = MockProcessRunner()
        createApp("DemoWidget.app")
        createApp("Demo.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("DemoWidget", "DemoWidget.app"), ("Demo", "Demo.app")]))

        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject(scheme: "Demo")))

        XCTAssertTrue(result.success)
        XCTAssertTrue(result.output.contains("Demo.app"))
        XCTAssertFalse(result.output.contains("DemoWidget.app/"), "不能安装扩展产物")
    }

    // MARK: - Retry decisions

    func testFatalBuildErrorStopsImmediately() async throws {
        let runner = MockProcessRunner()
        runner.enqueueVersion()
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "[]"))
        runner.enqueue(makeProcessResult(exitCode: 65, stderr: "error: No Account for Team \"XXXX\""))

        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject()))

        XCTAssertFalse(result.success)
        XCTAssertEqual(runner.calls(to: "xcodebuild").count, 3, "version + settings + 一次构建；fatal 不重试")
        XCTAssertTrue(runner.calls(to: "xcrun").isEmpty)
    }

    func testUnknownBuildErrorDoesNotRetry() async throws {
        let runner = MockProcessRunner()
        runner.enqueueVersion()
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "[]"))
        runner.enqueue(makeProcessResult(exitCode: 65, stderr: "error: Example.swift:12: type mismatch"))

        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject()))

        XCTAssertFalse(result.success)
        XCTAssertEqual(runner.calls(to: "xcodebuild").count, 3, "version + settings + 一次构建；unknown 不应自动重试")
    }

    func testTransientBuildErrorRetriesThenSucceeds() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 70, stderr: "The network connection was lost"))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        runner.enqueue(makeProcessResult(exitCode: 0))

        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject()))

        XCTAssertTrue(result.success)
        XCTAssertEqual(runner.calls(to: "xcodebuild").count, 4, "version + settings + 两次构建")
    }

    // MARK: - Multi-device install

    func testOnlyFailedDeviceIsRetried() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        // First round: D1 succeeds, D2 fails; second round retries only D2.
        runner.enqueue(makeProcessResult(exitCode: 0))
        runner.enqueue(makeProcessResult(exitCode: 1, stderr: "The network connection was lost"))
        runner.enqueue(makeProcessResult(exitCode: 0))

        let devices = makeDevices()
        let request = makeRequest(project: makeProject(deviceUDIDs: devices.map(\.udid)))
        let result = await makeCoordinator(runner: runner).execute(request)

        XCTAssertTrue(result.success)
        let installCalls = runner.calls(to: "xcrun")
        XCTAssertEqual(installCalls.count, 3, "D1 一次 + D2 两次；成功的设备绝不重装")
        let d1Calls = installCalls.filter { $0.arguments.contains("D1") }
        let d2Calls = installCalls.filter { $0.arguments.contains("D2") }
        XCTAssertEqual(d1Calls.count, 1)
        XCTAssertEqual(d2Calls.count, 2)
    }

    func testFatalInstallErrorStopsThatDeviceOnly() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        runner.enqueue(makeProcessResult(exitCode: 0))
        runner.enqueue(makeProcessResult(exitCode: 1, stderr: "0xe8008012 provisioning profile cannot be installed on this device"))

        let devices = makeDevices()
        let request = makeRequest(project: makeProject(deviceUDIDs: devices.map(\.udid)))
        let result = await makeCoordinator(runner: runner).execute(request)

        XCTAssertFalse(result.success)
        XCTAssertEqual(result.failedDeviceUDIDs, ["D2"])
        XCTAssertEqual(runner.calls(to: "xcrun").filter { $0.arguments.contains("D2") }.count, 1, "fatal 设备停止重试")
    }

    func testDeviceOverrideUsesFreshDiscoveryRatherThanProjectSelection() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        runner.enqueue(makeProcessResult(exitCode: 0))

        // A one-off push to D2 overrides the project's normal target D1.
        // Availability comes exclusively from execution-time discovery.
        var request = makeRequest(project: makeProject(deviceUDIDs: ["D1"]))
        request.deviceOverride = ["D2"]

        let result = await makeCoordinator(runner: runner).execute(request)

        XCTAssertTrue(result.success)
        let installCalls = runner.calls(to: "xcrun")
        XCTAssertEqual(installCalls.count, 1)
        XCTAssertTrue(installCalls[0].arguments.contains("D2"))
        XCTAssertFalse(installCalls[0].arguments.contains("D1"))
    }

    // MARK: - macOS platform

    func testMacOSProjectBuildsForMacAndInstallsIntoApplications() async throws {
        let runner = MockProcessRunner()
        let macApplications = stateRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: macApplications, withIntermediateDirectories: true)

        let macProducts = stateRoot.appendingPathComponent("macproducts", isDirectory: true)
        try FileManager.default.createDirectory(at: macProducts.appendingPathComponent("Demo.app/Contents/MacOS"), withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: macProducts.appendingPathComponent("Demo.app/Contents/MacOS/Demo"))

        runner.enqueueVersion()
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: String(
            data: try! JSONSerialization.data(withJSONObject: [[
                "target": "Demo",
                "buildSettings": [
                    "TARGET_BUILD_DIR": macProducts.path,
                    "WRAPPER_NAME": "Demo.app"
                ]
            ]]),
            encoding: .utf8)!
        ))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED")) // build
        runner.enqueue(makeProcessResult(exitCode: 1))                            // pgrep: not running
        // codesign verify uses the success default

        var coordinator = makeCoordinator(runner: runner)
        coordinator.macInstallDirectory = macApplications
        let result = await coordinator.execute(makeRequest(project: makeProject(platform: .macos)))

        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains("已安装到"))

        let xcodebuildCalls = runner.calls(to: "xcodebuild")
        XCTAssertEqual(xcodebuildCalls.count, 3)
        XCTAssertTrue(xcodebuildCalls[1].arguments.contains("platform=macOS"), "macOS 项目必须用 macOS destination")
        XCTAssertTrue(runner.calls(to: "xcrun").isEmpty, "macOS 项目不应调用 devicectl")

        let installed = macApplications.appendingPathComponent("Demo.app/Contents/MacOS/Demo")
        XCTAssertEqual(try? String(contentsOf: installed, encoding: .utf8), "binary")
    }

    func testMacOSInstallSignatureFailureKeepsExistingApp() async throws {
        let runner = MockProcessRunner()
        let macApplications = stateRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: macApplications.appendingPathComponent("Demo.app"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: macApplications.appendingPathComponent("Demo.app/marker"))

        // Built product exists so resolution succeeds and install proceeds.
        let macProducts = stateRoot.appendingPathComponent("macproducts", isDirectory: true)
        try FileManager.default.createDirectory(at: macProducts.appendingPathComponent("Demo.app"), withIntermediateDirectories: true)
        let settingsJSON = String(
            data: try! JSONSerialization.data(withJSONObject: [[
                "target": "Demo",
                "buildSettings": [
                    "TARGET_BUILD_DIR": macProducts.path,
                    "WRAPPER_NAME": "Demo.app"
                ]
            ]]),
            encoding: .utf8)!
        runner.enqueueVersion()
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: settingsJSON)) // build settings
        runner.enqueue(makeProcessResult(exitCode: 0))                       // build
        runner.enqueue(makeProcessResult(exitCode: 1))                       // pgrep: not running
        runner.enqueue(makeProcessResult(exitCode: 1, stderr: "invalid signature")) // codesign verify fails

        var coordinator = makeCoordinator(runner: runner)
        coordinator.macInstallDirectory = macApplications
        let result = await coordinator.execute(makeRequest(project: makeProject(platform: .macos)))

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("签名校验失败"))
        XCTAssertEqual(
            try? String(contentsOf: macApplications.appendingPathComponent("Demo.app/marker"), encoding: .utf8),
            "old",
            "验签失败时现有安装必须原样保留"
        )
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: macApplications.path)
            .allSatisfy { !$0.hasPrefix(".") }, "暂存目录必须被清理")
    }

    // MARK: - Validation & lock

    func testMissingDevicesFailsWithoutBuild() async throws {
        let runner = MockProcessRunner()
        var coordinator = makeCoordinator(runner: runner)
        coordinator.deviceDiscovery = FixedDeviceDiscovery(devices: [])
        let result = await coordinator.execute(makeRequest(project: makeProject()))

        XCTAssertFalse(result.success)
        let probe = FileLock(path: stateRoot.appendingPathComponent("build.lock").path)
        probe.release()

        XCTAssertTrue(result.output.contains("未找到可用的目标设备"))
        XCTAssertTrue(runner.recordedCalls.isEmpty)
    }

    func testMissingSchemeFailsWithoutBuild() async throws {
        let runner = MockProcessRunner()
        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject(scheme: "")))

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("Scheme"))
        XCTAssertTrue(runner.recordedCalls.isEmpty)
    }

    func testLockHeldByOtherInstanceBlocksExecution() async throws {
        let lockPath = stateRoot.appendingPathComponent("shared-build.lock").path
        let holder = FileLock(path: lockPath)
        XCTAssertTrue(holder.acquire())
        defer { holder.release() }

        let runner = MockProcessRunner()
        let result = await makeCoordinator(runner: runner, lockPath: lockPath)
            .execute(makeRequest(project: makeProject()))

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.lockBlocked)
        XCTAssertTrue(result.output.contains("构建锁被占用"))
        XCTAssertTrue(runner.recordedCalls.isEmpty, "被锁挡下时不得执行任何外部命令")
    }

    // MARK: - Provisioning profile refresh

    private func prepareProfileRefresh(_ runner: MockProcessRunner) throws -> URL {
        let bundleID = "com.resign.test.demo"
        let plist: [String: Any] = [
            "Name": "old",
            "TeamIdentifier": ["OLDTEAM123"],
            "ExpirationDate": Date().addingTimeInterval(86_400),
            "Entitlements": ["application-identifier": "OLDTEAM123.\(bundleID)"]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
        let profile = profileDirectory.appendingPathComponent("old.mobileprovision")
        try (Data("cms".utf8) + data).write(to: profile)

        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")], bundleID: bundleID))
        return profile
    }

    func testSuccessfulRenewalStagesOldProfileBeforeSigningAndDiscardsItAfterInstallation() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        let profile = try prepareProfileRefresh(runner)
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED")) { _ in
            XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
        }
        runner.enqueue(makeProcessResult(exitCode: 0)) // D1

        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject(deviceUDIDs: ["D1"])))

        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains("已暂存 1 个旧描述文件"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
    }

    func testAccountFailureRestoresOriginalProfileAndStopsBeforeRetryOrInstall() async throws {
        let runner = MockProcessRunner()
        let profile = try prepareProfileRefresh(runner)
        let original = try Data(contentsOf: profile)
        runner.enqueue(makeProcessResult(exitCode: 65, stderr: """
        error: No Accounts: Add a new account in Accounts settings.
        error: No profiles for 'com.resign.test.demo' were found.
        """)) { _ in
            XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
        }

        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: makeProject()))

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.requiresXcodeSignIn)
        XCTAssertTrue(result.output.contains("已恢复 1 个仍有效的描述文件"))
        XCTAssertEqual(try Data(contentsOf: profile), original)
        XCTAssertEqual(runner.calls(to: "xcodebuild").filter { $0.arguments.last == "build" }.count, 1)
        XCTAssertTrue(runner.calls(to: "xcrun").isEmpty)
    }

    func testCancelledRenewalRestoresOriginalProfile() async throws {
        let runner = MockProcessRunner()
        let profile = try prepareProfileRefresh(runner)
        let original = try Data(contentsOf: profile)
        runner.enqueue(makeProcessResult(exitCode: 130)) { _ in
            XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let coordinator = makeCoordinator(runner: runner)
        let request = makeRequest(project: makeProject())

        let result = await Task { await coordinator.execute(request) }.value

        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(try Data(contentsOf: profile), original)
    }

    // MARK: - Signature audit

    func testEmbeddedProfileExpirationParsedFromMobileProvision() throws {
        // mobileprovision = CMS 前缀 + 明文 XML plist + 结尾填充。
        let expiration = Date(timeIntervalSince1970: 1_788_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>ExpirationDate</key><date>\(formatter.string(from: expiration))</date><key>TeamIdentifier</key><array><string>JUQXD87P93</string></array><key>Name</key><string>iOS Team Provisioning Profile</string></dict></plist>
        """
        let payload = Data("binary-cms-noise-prefix".utf8) + Data(xml.utf8) + Data("trailing-signature-bytes".utf8)
        let appDir = stateRoot.appendingPathComponent("audit-app/Demo.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try payload.write(to: appDir.appendingPathComponent("embedded.mobileprovision"))

        let parsed = try XCTUnwrap(
            BuildCoordinator.embeddedProfileInfo(appPath: appDir.path)
        )
        XCTAssertEqual(parsed.expiration.timeIntervalSince1970, expiration.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(parsed.teamID, "JUQXD87P93")

        // 无 profile 的 App 返回 nil，不影响执行。
        let bareDir = stateRoot.appendingPathComponent("audit-bare/Bar.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bareDir, withIntermediateDirectories: true)
        XCTAssertNil(BuildCoordinator.embeddedProfileInfo(appPath: bareDir.path))
    }

    // MARK: - Build cache

    func testUnchangedProjectReusesIncrementalWorkspaceWithoutDeletingIt() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        let project = makeProject(deviceUDIDs: makeDevices().map(\.udid))
        let request = makeRequest(project: project)
        let coordinator = makeCoordinator(runner: runner)
        let workspace = stateRoot.appendingPathComponent("derived/\(project.id.uuidString)", isDirectory: true)

        // ── 第一次执行：完整构建 ──
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        runner.enqueue(makeProcessResult(exitCode: 0)) // D1
        runner.enqueue(makeProcessResult(exitCode: 0)) // D2
        let first = await coordinator.execute(request)
        XCTAssertTrue(first.success, first.output)
        XCTAssertEqual(first.buildMode, .cold)

        // 工作区标记文件：如果第二次执行错误地清空工作区，标记会消失。
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try Data("marker".utf8).write(to: workspace.appendingPathComponent("cache.marker"))

        // ── 第二次执行：源码未变化 → 增量复用 ──
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        runner.enqueue(makeProcessResult(exitCode: 0)) // D1
        runner.enqueue(makeProcessResult(exitCode: 0)) // D2
        let second = await coordinator.execute(request)

        XCTAssertTrue(second.success, second.output)
        XCTAssertEqual(second.buildMode, .incrementalUnchanged, "指纹未变化时必须复用增量工作区")
        XCTAssertTrue(second.output.contains("项目未变化"))
        XCTAssertTrue(second.output.contains("=== CACHE ==="))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: workspace.appendingPathComponent("cache.marker").path),
            "增量复用绝不能清空工作区"
        )
        XCTAssertEqual(runner.calls(to: "xcodebuild").count, 6, "两次执行：各 version+settings+build")
    }

    func testProductsDirectoryClearedBeforeEveryBuildToForceSigningRefresh() async throws {
        let runner = MockProcessRunner()
        let project = makeProject(deviceUDIDs: ["D1"])
        let workspaceProducts = stateRoot
            .appendingPathComponent("derived/\(project.id.uuidString)/Build/Products/Debug-iphoneos", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceProducts.appendingPathComponent("Old.app"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspaceProducts.appendingPathComponent("Demo.app"), withIntermediateDirectories: true)

        let settingsJSON = String(
            data: try! JSONSerialization.data(withJSONObject: [[
                "target": "Demo",
                "buildSettings": [
                    "TARGET_BUILD_DIR": workspaceProducts.path,
                    "WRAPPER_NAME": "Demo.app"
                ]
            ]]),
            encoding: .utf8)!
        runner.enqueueVersion()
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: settingsJSON))
        // mock 的 build 调用模拟真实行为：重建被清空的产物
        runner.enqueue(
            makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"),
            sideEffect: { _ in
                try? FileManager.default.createDirectory(
                    at: workspaceProducts.appendingPathComponent("Demo.app"),
                    withIntermediateDirectories: true
                )
            }
        )
        runner.enqueue(makeProcessResult(exitCode: 0)) // D1

        let result = await makeCoordinator(runner: runner).execute(makeRequest(project: project))

        XCTAssertTrue(result.success, result.output)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: workspaceProducts.appendingPathComponent("Old.app").path),
            "产物目录必须在每次构建前清空，迫使 xcodebuild 重跑签名阶段（刷新免费签名有效期）"
        )
        XCTAssertEqual(result.builtAppPath, workspaceProducts.appendingPathComponent("Demo.app").path)
    }

    func testCorruptedWorkspaceFallsBackToCleanBuild() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        let project = makeProject(deviceUDIDs: makeDevices().map(\.udid))
        let request = makeRequest(project: project)
        let coordinator = makeCoordinator(runner: runner)
        let workspace = stateRoot.appendingPathComponent("derived/\(project.id.uuidString)", isDirectory: true)

        // 第一次：成功建立缓存元数据。
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        runner.enqueue(makeProcessResult(exitCode: 0))
        runner.enqueue(makeProcessResult(exitCode: 0))
        _ = await coordinator.execute(request)

        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try Data("marker".utf8).write(to: workspace.appendingPathComponent("cache.marker"))

        // 第二次：增量工作区损坏（特征错误）→ 自动清除工作区回退完整构建。
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 65, stderr: "error: no such module 'Foo'"))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        runner.enqueue(makeProcessResult(exitCode: 0)) // D1
        runner.enqueue(makeProcessResult(exitCode: 0)) // D2
        let second = await coordinator.execute(request)

        XCTAssertTrue(second.success, second.output)
        XCTAssertEqual(second.buildMode, .cleanFallback, "回退阶段必须有独立语义")
        XCTAssertTrue(second.output.contains("回退完整重建"))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: workspace.appendingPathComponent("cache.marker").path),
            "回退 clean build 必须清除工作区"
        )
        // version+settings+build ×2 轮 + 回退后的 build = 3+2+1... 精确计数：
        // 第一轮 3 次，第二轮 version+settings+build+build = 4 次，共 7 次。
        XCTAssertEqual(runner.calls(to: "xcodebuild").count, 7)
    }

    func testInstallFailureOnCacheHitStillRecordsFailure() async throws {
        let runner = MockProcessRunner()
        createApp("Demo.app")
        let project = makeProject(deviceUDIDs: makeDevices().map(\.udid))
        let request = makeRequest(project: project)
        let coordinator = makeCoordinator(runner: runner)

        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        runner.enqueue(makeProcessResult(exitCode: 0))
        runner.enqueue(makeProcessResult(exitCode: 0))
        _ = await coordinator.execute(request)

        // 第二次缓存命中，构建成功但 D2 fatal 安装失败。
        runner.enqueueVersion()
        runner.enqueue(buildSettingsJSON(targets: [("Demo", "Demo.app")]))
        runner.enqueue(makeProcessResult(exitCode: 0, stdout: "BUILD SUCCEEDED"))
        runner.enqueue(makeProcessResult(exitCode: 0))
        runner.enqueue(makeProcessResult(exitCode: 1, stderr: "0xe8008012 provisioning profile cannot be installed"))
        let second = await coordinator.execute(request)

        XCTAssertEqual(second.buildMode, .incrementalUnchanged)
        XCTAssertFalse(second.success)
        XCTAssertEqual(second.failedDeviceUDIDs, ["D2"])
        // 缓存元数据不受安装失败影响（构建本身成功）。
        let metadata = BuildCacheManager.loadMetadata(for: project.id, directory: cacheDirectory)
        XCTAssertEqual(metadata?.buildSucceeded, true)
    }
}
