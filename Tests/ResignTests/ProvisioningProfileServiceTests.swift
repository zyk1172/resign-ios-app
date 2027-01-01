import XCTest
@testable import Resign

final class ProvisioningProfileServiceTests: XCTestCase {
    private var rootDirectory: URL!
    private var storeDirectory: URL!
    private var otherDirectory: URL!

    override func setUpWithError() throws {
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("profile-refresh-\(UUID().uuidString)", isDirectory: true)
        storeDirectory = rootDirectory.appendingPathComponent("profiles", isDirectory: true)
        otherDirectory = rootDirectory.appendingPathComponent("other-profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    @discardableResult
    private func writeProfile(
        named name: String,
        in directory: URL,
        teamID: String = "9KXSB4HR69",
        appID: String = "9KXSB4HR69.com.example.demo",
        expiration: String = "2099-01-01T00:00:00Z"
    ) throws -> URL {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>Name</key><string>iOS Team Provisioning Profile: \(appID)</string>
        <key>TeamIdentifier</key><array><string>\(teamID)</string></array>
        <key>ExpirationDate</key><date>\(expiration)</date>
        <key>Entitlements</key><dict><key>application-identifier</key><string>\(appID)</string></dict>
        </dict></plist>
        """
        let payload = Data("cms-noise".utf8) + Data(xml.utf8) + Data("sig".utf8)
        let url = directory.appendingPathComponent("\(name).mobileprovision")
        try payload.write(to: url)
        return url
    }

    func testParseExtractsTeamAppIDAndExpiration() throws {
        try writeProfile(named: "p1", in: storeDirectory)
        let profiles = ProvisioningProfileService.storedProfiles(directory: storeDirectory)
        XCTAssertEqual(profiles.count, 1)
        XCTAssertEqual(profiles.first?.teamID, "9KXSB4HR69")
        XCTAssertEqual(profiles.first?.applicationID, "9KXSB4HR69.com.example.demo")
        XCTAssertNotNil(profiles.first?.expirationDate)
    }

    func testSuccessfulRefreshReplacesStagedAppAndExtensionProfiles() throws {
        try writeProfile(named: "app", in: storeDirectory, appID: "9KXSB4HR69.com.example.demo")
        try writeProfile(named: "ext", in: storeDirectory, appID: "9KXSB4HR69.com.example.demo.Widget")
        try writeProfile(named: "other", in: storeDirectory, appID: "JUQXD87P93.com.other.app")
        try writeProfile(named: "legacy-app", in: otherDirectory)

        let refresh = ProvisioningProfileService.Refresh(directories: [storeDirectory, otherDirectory])
        XCTAssertEqual(try refresh.stage(bundleID: "com.example.demo"), 3)
        XCTAssertEqual(ProvisioningProfileService.storedProfiles(directory: storeDirectory).map(\.url.lastPathComponent),
                       ["other.mobileprovision"])
        XCTAssertTrue(ProvisioningProfileService.storedProfiles(directory: otherDirectory).isEmpty)

        let fresh = try writeProfile(named: "fresh", in: storeDirectory)
        XCTAssertTrue(refresh.finish(restoring: false).errors.isEmpty)
        XCTAssertEqual(refresh.finish(restoring: true).restored, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testInterruptedRefreshRestoresValidFilesWithoutOverwritingNewProfile() throws {
        let original = try writeProfile(named: "app", in: storeDirectory)
        let originalData = try Data(contentsOf: original)
        let extensionProfile = try writeProfile(named: "extension", in: otherDirectory,
                                                appID: "9KXSB4HR69.com.example.demo.Widget")
        let expired = try writeProfile(named: "expired", in: storeDirectory, expiration: "2000-01-01T00:00:00Z")
        let directories = [try XCTUnwrap(storeDirectory), try XCTUnwrap(otherDirectory)]

        XCTAssertEqual(try ProvisioningProfileService.Refresh(directories: directories).stage(bundleID: "com.example.demo"), 3)
        try writeProfile(named: "app", in: storeDirectory, expiration: "2099-06-01T00:00:00Z")
        let newData = try Data(contentsOf: original)
        let recovered = ProvisioningProfileService.Refresh(directories: directories).finish(restoring: true)

        XCTAssertTrue(recovered.errors.isEmpty)
        XCTAssertEqual(recovered.restored, 2)
        XCTAssertEqual(try Data(contentsOf: original), newData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extensionProfile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        let cache = ProvisioningProfileService.storedProfiles(directory: storeDirectory)
        XCTAssertEqual(try Set(cache.map { try Data(contentsOf: $0.url) }), [originalData, newData])
    }

    func testStageWithEmptyBundleIDIsNoOp() throws {
        try writeProfile(named: "app", in: storeDirectory)
        XCTAssertEqual(try ProvisioningProfileService.Refresh(directories: [storeDirectory]).stage(bundleID: ""), 0)
        XCTAssertEqual(ProvisioningProfileService.storedProfiles(directory: storeDirectory).count, 1)
    }

    func testGarbageFileIsSkippedWithoutFailure() throws {
        try Data("random bytes".utf8).write(to: storeDirectory.appendingPathComponent("broken.mobileprovision"))
        XCTAssertEqual(ProvisioningProfileService.storedProfiles(directory: storeDirectory).count, 0)
        XCTAssertEqual(try ProvisioningProfileService.Refresh(directories: [storeDirectory]).stage(bundleID: "x"), 0)
    }
}
