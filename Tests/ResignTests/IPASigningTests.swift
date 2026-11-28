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

    func testOfflineExportRequiresEveryConfiguredDevice() async throws {
        var project = try await makeProject()
        project.deviceUDIDs = ["D1", "D2"]
        let runner = TestRunner(profile: try makeProfile(devices: ["D1"]))
        let discovery = ScriptedDeviceDiscovery([])
        var coordinator = makeCoordinator(runner)
        coordinator.deviceDiscovery = discovery
        let output = root.appendingPathComponent("Offline.ipa")
        let result = await coordinator.execute(BuildRequest(project: project, settings: settings, source: .manual, ipaExportURL: output))
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("找不到适用于"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let calls = await discovery.calls
        XCTAssertEqual(calls, 0)
    }

    func testUntargetedExportFindsCommonDeviceAcrossProfiles() async throws {
        var project = try await makeProject()
        let widget = Self.bundleID + ".widget"
        project.ipaProfilePaths = [
            try profileFile("main", makeProfile(devices: ["D1", "D3"], app: Self.bundleID)),
            try profileFile("widget-new", makeProfile(devices: ["D2"], app: widget))
        ]
        let output = root.appendingPathComponent("Common.ipa")
        let coordinator = makeCoordinator(TestRunner())
        let disjoint = await coordinator.execute(BuildRequest(project: project, settings: settings, source: .manual, ipaExportURL: output))
        XCTAssertFalse(disjoint.success)
        XCTAssertTrue(disjoint.output.contains("共同授权"), disjoint.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))

        project.ipaProfilePaths?.append(try profileFile("widget-older", makeProfile(devices: ["D3"], app: widget, lifetime: 1_800)))
        let compatible = await coordinator.execute(BuildRequest(project: project, settings: settings, source: .manual, ipaExportURL: output))
        XCTAssertTrue(compatible.success, compatible.output)
    }

    func testExportPreservesOriginalAppIDUntilTeamIsExplicit() async throws {
        var project = try await makeProject(originalID: Self.team + "." + Self.bundleID)
        let otherTeam = "OTHER12345"
        let other = try profileFile("other", makeProfile(team: otherTeam, lifetime: 7_200))
        project.ipaProfilePaths = [other, try profileFile("original", makeProfile())]
        let output = root.appendingPathComponent("Identity.ipa")
        let coordinator = makeCoordinator(TestRunner())
        func export(_ project: iOSProject) async -> BuildResult {
            await coordinator.execute(BuildRequest(project: project, settings: settings, source: .manual, ipaExportURL: output))
        }

        let original = await export(project)
        XCTAssertTrue(original.success, original.output)
        XCTAssertTrue(original.output.contains("Team " + Self.team), original.output)
        let saved = try Data(contentsOf: output)
        project.ipaProfilePaths = [other]
        let automatic = await export(project)
        XCTAssertFalse(automatic.success)
        XCTAssertTrue(automatic.output.contains("改变原 App 的签名身份"), automatic.output)
        XCTAssertEqual(try Data(contentsOf: output), saved)

        project.teamID = otherTeam
        let changed = await export(project)
        XCTAssertTrue(changed.success, changed.output)
        XCTAssertTrue(changed.output.contains("Team " + otherTeam), changed.output)
    }

    func testAssociatedDomainsWildcardIsScopedToDomainEntitlement() throws {
        let key = "com.apple.developer.associated-domains"
        let claim = ["applinks:*.example.com"]
        for grant: Any in ["*", ["*"], claim] as [Any] {
            let profile = try XCTUnwrap(IPASigningProfile(source: Data(), decoded: try makeProfile(domainGrant: grant), now: Date()))
            let result = profile.signingEntitlements(bundleID: Self.bundleID, original: [key: claim])
            XCTAssertEqual(result?[key] as? [String], claim)
            XCTAssertNil(profile.signingEntitlements(bundleID: Self.bundleID, original: ["keychain-access-groups": [Self.team + ".*"]]))
        }
        let limited = try XCTUnwrap(IPASigningProfile(source: Data(), decoded: try makeProfile(domainGrant: ["applinks:example.org"]), now: Date()))
        XCTAssertNil(limited.signingEntitlements(bundleID: Self.bundleID, original: [key: claim]))
    }

    func testExtractionEnforcesByteAndEntryLimitsAndCleansPartialOutput() async throws {
        let source = root.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        for name in ["甲", "乙"] {
            try Data(repeating: 65, count: 100).write(to: source.appendingPathComponent(name))
        }
        let input = root.appendingPathComponent("Small.ipa")
        try await runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", source.path, input.path])
        let output = root.appendingPathComponent("Extracted")
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        for (archive, reason) in [(IPAArchive(maxBytes: 199), "展开大小"), (IPAArchive(maxEntries: 1), "数量")] {
            XCTAssertThrowsError(try archive.extract(input, to: output, deadline: deadline)) {
                XCTAssertTrue($0.localizedDescription.contains(reason), $0.localizedDescription)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
        try IPAArchive(maxBytes: 200, maxEntries: 2).extract(input, to: output, deadline: deadline)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path).sorted(), ["甲", "乙"].sorted())
    }

    private func makeDevice(_ udid: String) -> iOSDevice {
        iOSDevice(udid: udid, name: "Phone \(udid)", osVersion: "18", connectionType: "USB", isAvailable: true)
    }

    private func makeCoordinator(_ runner: TestRunner) -> BuildCoordinator {
        BuildCoordinator(runner: runner, buildLockPath: root.appendingPathComponent("lock").path)
    }

    private func makeProject(originalID: String? = nil) async throws -> iOSProject {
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

        if let originalID {
            let claim = root.appendingPathComponent("Original.plist")
            try plistData(["application-identifier": originalID]).write(to: claim)
            try await runTool("/usr/bin/codesign", ["--force", "--sign", "-", "--entitlements", claim.path, app.path])
        }

        let input = root.appendingPathComponent("Fixture.IPA")
        try await runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", archive.path, input.path])
        let profile = root.appendingPathComponent("Fixture.mobileprovision")
        try Self.certificate.write(to: profile)
        return iOSProject(name: "Fixture", projectPath: input.path, ipaProfilePaths: [profile.path])
    }

    private func makeProfile(devices: [String] = ["D1"], team: String = IPASigningTests.team,
                             app: String = "*", lifetime: TimeInterval = 3_600,
                             domainGrant: Any? = nil) throws -> String {
        var grants: [String: Any] = [
            "application-identifier": "\(team).\(app)", "get-task-allow": true,
            "keychain-access-groups": ["\(team).*"]
        ]
        grants["com.apple.developer.associated-domains"] = domainGrant
        let data = try plistData([
            "Platform": ["iOS"], "TeamIdentifier": [team],
            "ProvisionedDevices": devices, "ExpirationDate": Date().addingTimeInterval(lifetime),
            "DeveloperCertificates": [Self.certificate], "Entitlements": grants
        ])
        return String(decoding: data, as: UTF8.self)
    }

    private func profileFile(_ name: String, _ decoded: String) throws -> String {
        let url = root.appendingPathComponent(name).appendingPathExtension("mobileprovision")
        try Data(decoded.utf8).write(to: url)
        return url.path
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
        let profile: String?
        private(set) var signedPaths: [String] = []
        private(set) var installedDevices: [String] = []

        init(profile: String? = nil) { self.profile = profile }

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
                if let profile { return makeProcessResult(exitCode: 0, stdout: profile) }
                guard let path = arguments.last, let decoded = try? String(contentsOfFile: path, encoding: .utf8) else {
                    return makeProcessResult(exitCode: 1)
                }
                return makeProcessResult(exitCode: 0, stdout: decoded)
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
