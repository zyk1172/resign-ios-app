import XCTest
@testable import Resign

/// Worker 退出码语义测试：
///   0 正常 / 1 构建/安装失败 / 2 无效调用 / 3 配置读取失败 / 4 结果落盘失败
/// 配置损坏时绝不允许"成功地什么都不做"（旧版 bug：exit 0 静默失败）。
final class ScheduledRunCoordinatorTests: XCTestCase {
    private var directory: URL!
    private var runner: MockProcessRunner!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("worker-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        runner = MockProcessRunner()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeCoordinator() -> ScheduledRunCoordinator {
        ScheduledRunCoordinator(configDirectory: directory, runner: runner)
    }

    func testCorruptedConfigExits3WithoutAnyExternalCall() async throws {
        try Data("this is not json {{{".utf8).write(to: directory.appendingPathComponent("config.json"))

        let code = await makeCoordinator().run()

        XCTAssertEqual(code, 3, "配置读取失败必须以 exit 3 中止，而不是当作空配置成功")
        XCTAssertTrue(runner.recordedCalls.isEmpty, "配置无效时不得调用任何外部命令")
    }

    func testEmptyConfigExits0() async throws {
        // 尚未配置过任何项目的全新安装：读取成功、无项目 → 正常结束。
        try Data("{\"schemaVersion\":2}".utf8).write(to: directory.appendingPathComponent("config.json"))

        let code = await makeCoordinator().run()

        XCTAssertEqual(code, 0)
        XCTAssertTrue(runner.recordedCalls.isEmpty, "无到期项目时不应触碰 xcodebuild/devicectl")
    }

    func testNotificationBodyPriorityPutsPersistenceFailureFirst() {
        // 评审 §16：落盘失败时绝不能显示"全部成功"。
        XCTAssertTrue(
            ScheduledRunCoordinator.notificationBody(persistenceFailed: true, executionFailed: false)
                .contains("保存失败")
        )
        XCTAssertTrue(
            ScheduledRunCoordinator.notificationBody(persistenceFailed: true, executionFailed: true)
                .contains("保存失败"), "落盘失败优先于执行失败"
        )
        XCTAssertTrue(
            ScheduledRunCoordinator.notificationBody(persistenceFailed: false, executionFailed: true)
                .contains("存在失败")
        )
        XCTAssertEqual(
            ScheduledRunCoordinator.notificationBody(persistenceFailed: false, executionFailed: false),
            "到期项目已全部构建并安装成功"
        )
    }

    func testExpiredXcodeLoginNotifiesOnceBeforeRunningNextProject() async throws {
        let xcode = directory.appendingPathComponent("Xcode.app", isDirectory: true)
        let bin = xcode.appendingPathComponent("Contents/Developer/usr/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let executable = bin.appendingPathComponent("xcodebuild")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let projectURL = directory.appendingPathComponent("Demo.xcodeproj", isDirectory: true)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        let projects = ["First", "Second"].map {
            iOSProject(name: $0, projectPath: projectURL.path, scheme: $0, isEnabled: true)
        }
        var settings = AppSettings()
        settings.xcodePath = xcode.path
        settings.buildCooldownSeconds = 0
        settings.preventSleep = false
        let config = ConfigStore(directory: directory)
        try config.saveSynchronously(PersistedState(projects: projects, settings: settings))

        let device = iOSDevice(udid: "D1", name: "Test", osVersion: "18.0", connectionType: "USB", isAvailable: true)
        var buildCoordinator = BuildCoordinator(runner: runner)
        buildCoordinator.deviceDiscovery = FixedDeviceDiscovery(devices: [device])
        buildCoordinator.buildLockPath = directory.appendingPathComponent("build.lock").path
        buildCoordinator.derivedDataRoot = directory.appendingPathComponent("derived")
        buildCoordinator.buildCacheDirectory = directory.appendingPathComponent("cache")
        buildCoordinator.provisioningProfilesDirectories = [directory.appendingPathComponent("profiles")]

        let signedOut = makeProcessResult(exitCode: 65, stderr: "error: No Accounts: Add a new account in Accounts settings.")
        runner.enqueueVersion()
        runner.enqueue(signedOut)
        runner.enqueue(makeProcessResult(exitCode: 0)) // osascript
        runner.enqueueVersion()
        runner.enqueue(signedOut)

        let code = await ScheduledRunCoordinator(
            configDirectory: directory, runner: runner, buildCoordinator: buildCoordinator
        ).run()

        XCTAssertEqual(code, WorkerExitCode.executionFailed.rawValue)
        XCTAssertEqual(runner.recordedCalls.map { URL(fileURLWithPath: $0.executable).lastPathComponent },
                       ["xcodebuild", "xcodebuild", "osascript", "xcodebuild", "xcodebuild"])
        XCTAssertTrue(runner.calls(to: "osascript").first?.arguments.last?.contains("重新登录") == true)
        XCTAssertEqual(config.load().state.logs.map(\.status), [.failed, .failed])
    }

    func testDisabledProjectIsNeverDue() async throws {
        let projectID = UUID()
        let config = """
        {"schemaVersion":2,"projects":[{"id":"\(projectID.uuidString)","name":"Idle","projectPath":"/tmp/Idle.xcodeproj","scheme":"Idle","isEnabled":false}],"settings":{},"executionStates":[],"logs":[]}
        """
        try Data(config.utf8).write(to: directory.appendingPathComponent("config.json"))

        let code = await makeCoordinator().run()

        XCTAssertEqual(code, 0)
        XCTAssertTrue(runner.recordedCalls.isEmpty)
    }
}
