import CryptoKit
import XCTest
@testable import Resign

final class IPASigningTests: XCTestCase {
    private static let bundleID = "com.example.resignfixture"
    private static let team = "FIXTURE123"
    private static let certificate = Data("Fixture certificate".utf8)
    private var root: URL!
    private var settings = AppSettings()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("resign-ipa-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let candidates = [
            ProcessInfo.processInfo.environment["RESIGN_XCODE_PATH"],
            "/Applications/Xcode.app",
            "/Applications/Xcode-beta.app"
        ].compactMap { $0 }
        settings.xcodePath = try XCTUnwrap(candidates.first { XcodeToolchain.validate(xcodePath: $0) == nil })
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testExportsSignedNestedAppWithoutDevicesAndKeepsOriginalIPA() async throws {
        var project = try await makeProject()
        project.ipaProfilePaths = nil
        let original = try Data(contentsOf: URL(fileURLWithPath: project.projectPath))
        let output = root.appendingPathComponent("Signed.ipa")
        let runner = TestRunner(profile: try makeProfile())
        let discovery = ScriptedDeviceDiscovery([])
        var coordinator = makeCoordinator(runner)
        coordinator.provisioningProfilesDirectories = [root]
        coordinator.deviceDiscovery = discovery

        let result = await coordinator.execute(BuildRequest(
            project: project, settings: settings, source: .manual, ipaExportURL: output
        ))

        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains("签名有效期至"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: project.projectPath)), original)
        let deviceChecks = await discovery.calls
        XCTAssertEqual(deviceChecks, 0)
        let signedPaths = await runner.signedPaths
        let signedNames = signedPaths.map { URL(fileURLWithPath: $0).lastPathComponent }
        XCTAssertEqual(signedNames.last, "Fixture.app")
        XCTAssertEqual(Set(signedNames.dropLast()), ["Widget.appex", "Support.framework"])
        XCTAssertTrue(signedPaths.allSatisfy { !FileManager.default.fileExists(atPath: $0) })

        let unzipped = root.appendingPathComponent("Unzipped")
        try FileManager.default.createDirectory(at: unzipped, withIntermediateDirectories: false)
        try await runTool("/usr/bin/tar", ["-xf", output.path, "-C", unzipped.path])
        let app = unzipped.appendingPathComponent("Payload/Fixture.app")
        try await runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        for (bundle, id) in [(app, Self.bundleID), (app.appendingPathComponent("PlugIns/Widget.appex"), Self.bundleID + ".widget")] {
            XCTAssertEqual(try Data(contentsOf: bundle.appendingPathComponent("embedded.mobileprovision")), Self.certificate)
            let entitlements = try await runTool("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", bundle.path])
            XCTAssertTrue(entitlements.contains("\(Self.team).\(id)</string>"))
        }
    }

    func testScheduledRequestInstallsOnlyOnThePreflightDevice() async throws {
        let project = try await makeProject()
        let runner = TestRunner(profile: try makeProfile())
        var coordinator = makeCoordinator(runner)
        let first = makeDevice("D1")
        let second = makeDevice("D2")
        coordinator.deviceDiscovery = ScriptedDeviceDiscovery([[first], [second, first], [second, first]])
        let result = await coordinator.execute(BuildRequest(project: project, settings: settings, source: .scheduled))

        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(result.deviceOutcomes.map(\.udid), ["D1"])
        let installedDevices = await runner.installedDevices
        XCTAssertEqual(installedDevices, ["D1"])
    }

    func testProfileWithoutDeviceAuthorizationStopsBeforeSigning() async throws {
        let project = try await makeProject()
        let runner = TestRunner(profile: try makeProfile(devices: ["D2"]))
        var coordinator = makeCoordinator(runner)
        coordinator.deviceDiscovery = FixedDeviceDiscovery(devices: [makeDevice("D1")])
        let result = await coordinator.execute(BuildRequest(project: project, settings: settings, source: .manual))

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("找不到适用于"), result.output)
        let signedPaths = await runner.signedPaths
        let installedDevices = await runner.installedDevices
        XCTAssertTrue(signedPaths.isEmpty)
        XCTAssertTrue(installedDevices.isEmpty)
    }

    func testRefusesToOverwriteInputThroughAFileAlias() async throws {
        let project = try await makeProject()
        let input = URL(fileURLWithPath: project.projectPath)
        let alias = root.appendingPathComponent("Alias.ipa")
        try FileManager.default.linkItem(at: input, to: alias)
        let original = try Data(contentsOf: input)
        let runner = TestRunner(profile: try makeProfile())
        let result = await makeCoordinator(runner).execute(BuildRequest(
            project: project, settings: settings, source: .manual, ipaExportURL: alias
        ))

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("不同于原始 IPA"), result.output)
        XCTAssertEqual(try Data(contentsOf: alias), original)
    }

    func testProfileKeepsSharedKeychainGroupsSubjectToAuthorization() throws {
        let decoded = try makeProfile()
        let profile = try XCTUnwrap(IPASigningProfile(source: Self.certificate, decoded: decoded, now: Date()))
        let originalID = "OLDTEAM123.\(Self.bundleID)"
        let entitlements = try XCTUnwrap(profile.signingEntitlements(bundleID: Self.bundleID, original: [
            "application-identifier": originalID,
            "keychain-access-groups": [originalID]
        ]))
        XCTAssertEqual(entitlements["keychain-access-groups"] as? [String], ["\(Self.team).\(Self.bundleID)"])
        XCTAssertNil(profile.signingEntitlements(bundleID: Self.bundleID, original: [
            "application-identifier": originalID,
            "keychain-access-groups": [originalID, "OLDTEAM123.shared"]
        ]))
    }

    private func makeDevice(_ udid: String) -> iOSDevice {
        iOSDevice(udid: udid, name: "Phone \(udid)", osVersion: "18", connectionType: "USB", isAvailable: true)
    }

    private func makeCoordinator(_ runner: TestRunner) -> BuildCoordinator {
        BuildCoordinator(runner: runner, buildLockPath: root.appendingPathComponent("lock").path)
    }

    private func makeProject() async throws -> iOSProject {
        let archive = root.appendingPathComponent("Archive")
        let app = archive.appendingPathComponent("Payload/Fixture.app")
        let widget = app.appendingPathComponent("PlugIns/Widget.appex")
        let framework = app.appendingPathComponent("Frameworks/Support.framework")
        try FileManager.default.createDirectory(at: widget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("main.c")
        try Data("int main(void) { return 0; }".utf8).write(to: source)
        let binary = app.appendingPathComponent("Fixture")
        try await runTool("/usr/bin/xcrun", ["--sdk", "iphoneos", "clang", "-arch", "arm64",
            "-miphoneos-version-min=17.0", source.path, "-o", binary.path])
        try FileManager.default.copyItem(at: binary, to: widget.appendingPathComponent("Widget"))
        try await runTool("/usr/bin/xcrun", ["--sdk", "iphoneos", "clang", "-arch", "arm64",
            "-miphoneos-version-min=17.0", "-dynamiclib", source.path, "-o", framework.appendingPathComponent("Support").path])
        for (bundle, executable, id, type) in [
            (app, "Fixture", Self.bundleID, "APPL"),
            (widget, "Widget", Self.bundleID + ".widget", "XPC!"),
            (framework, "Support", Self.bundleID + ".support", "FMWK")
        ] {
            try plistData([
                "CFBundleExecutable": executable, "CFBundleIdentifier": id, "CFBundlePackageType": type,
                "CFBundleSupportedPlatforms": ["iPhoneOS"], "CFBundleVersion": "1"
            ]).write(to: bundle.appendingPathComponent("Info.plist"))
        }

        let input = root.appendingPathComponent("Fixture.IPA")
        try await runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", archive.path, input.path])
        let profile = root.appendingPathComponent("Fixture.mobileprovision")
        try Self.certificate.write(to: profile)
        return iOSProject(name: "Fixture", projectPath: input.path, ipaProfilePaths: [profile.path])
    }

    private func makeProfile(devices: [String] = ["D1"]) throws -> String {
        let data = try plistData([
            "Platform": ["iOS"], "TeamIdentifier": [Self.team],
            "ProvisionedDevices": devices, "ExpirationDate": Date().addingTimeInterval(3_600),
            "DeveloperCertificates": [Self.certificate],
            "Entitlements": [
                "application-identifier": "\(Self.team).*", "get-task-allow": true,
                "keychain-access-groups": ["\(Self.team).*"]
            ]
        ])
        return String(decoding: data, as: UTF8.self)
    }

    private func plistData(_ dict: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    @discardableResult
    private func runTool(_ executable: String, _ arguments: [String]) async throws -> String {
        let result = await FoundationProcessRunner().run(
            executable, arguments: arguments, environment: XcodeToolchain.environment(xcodePath: settings.xcodePath)
        )
        XCTAssertEqual(result.exitCode, 0, result.combined)
        return result.stdout
    }

    /// Substitute the proof of authorization and device handoff. Use real archive tools,
    /// Mach-O inspection and ad-hoc codesign so the test works without a developer account.
    private actor TestRunner: ProcessRunning {
        let profile: String
        private(set) var signedPaths: [String] = []
        private(set) var installedDevices: [String] = []

        init(profile: String) { self.profile = profile }

        func run(_ executable: String, arguments: [String], environment: [String: String], currentDirectory: String?) async -> ProcessResult {
            await run(executable, arguments: arguments, environment: environment, currentDirectory: currentDirectory, timeout: 120)
        }

        func run(_ executable: String, arguments: [String], environment: [String: String], currentDirectory: String?, timeout: TimeInterval) async -> ProcessResult {
            var arguments = arguments
            switch (executable, arguments.first) {
            case ("/usr/bin/security", "find-identity"):
                let hash = Insecure.SHA1.hash(data: IPASigningTests.certificate).map { String(format: "%02X", $0) }.joined()
                return makeProcessResult(exitCode: 0, stdout: "  1) \(hash) \"Fixture\"\n")
            case ("/usr/bin/security", "cms"):
                return makeProcessResult(exitCode: 0, stdout: profile)
            case ("/usr/bin/codesign", "--force"):
                arguments[2] = "-"
                signedPaths.append(arguments[arguments.count - 1])
            case ("/usr/bin/xcrun", "devicectl"):
                installedDevices.append(arguments[5])
                return makeProcessResult(exitCode: FileManager.default.fileExists(atPath: arguments[6]) ? 0 : 1)
            default:
                break
            }
            return await FoundationProcessRunner().run(
                executable, arguments: arguments, environment: environment, currentDirectory: currentDirectory, timeout: timeout
            )
        }
    }
}
