import Foundation

struct IPASigner {
    let runner: ProcessRunning
    let xcodePath: String
    let profileDirectories: [URL]
    let deadline: ContinuousClock.Instant

    struct SignedApp {
        let url: URL
        let teamID: String
        let expiration: Date
    }

    struct SigningError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Code {
        let url: URL
        let executable: URL
        let bundleID: String?
    }

    private struct SigningBundle {
        let code: Code
        let bundleID: String
        let entitlements: [String: Any]
    }

    private struct Authorization {
        let profile: IPASigningProfile
        let entitlements: [String: Any]
    }

    func sign(project: iOSProject, workspace: URL, deviceUDIDs: [String]) async throws -> SignedApp {
        let input = URL(fileURLWithPath: project.projectPath)
        guard try input.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw SigningError("请选择一个本地 IPA 文件。")
        }
        let file = try FileHandle(forReadingFrom: input)
        defer { try? file.close() }
        guard try file.read(upToCount: 4) == Data([0x50, 0x4b, 0x03, 0x04]) else {
            throw SigningError("IPA 文件不是有效的 ZIP 归档。")
        }

        let archive = workspace.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
        // BSD tar rejects traversal and avoids following archive symlinks during extraction.
        try await run("/usr/bin/tar", [
            "-xf", input.path, "-C", archive.path, "--safe-writes", "--no-mac-metadata",
            "--no-xattrs", "--no-acls", "--no-fflags", "--no-same-owner", "--no-same-permissions"
        ], action: "解包 IPA")

        let app = try Self.mainApp(in: archive)
        let code = try Self.codeToSign(in: app)
        let bundles = try await inspect(code)
        let (identity, authorizations) = try await selectSigningMaterial(
            for: bundles, project: project, workspace: workspace, deviceUDIDs: deviceUDIDs
        )

        let entitlementsFile = workspace.appendingPathComponent("SigningEntitlements.plist")
        for item in code {
            var arguments = ["--force", "--sign", identity, "--timestamp=none", "--generate-entitlement-der"]
            if let authorization = authorizations[item.url] {
                let embedded = item.url.appendingPathComponent("embedded.mobileprovision")
                try authorization.profile.source.write(to: embedded, options: .atomic)
                let data = try PropertyListSerialization.data(
                    fromPropertyList: authorization.entitlements, format: .xml, options: 0
                )
                try data.write(to: entitlementsFile, options: .atomic)
                arguments += ["--entitlements", entitlementsFile.path]
            }
            try await run("/usr/bin/codesign", arguments + [item.url.path], action: "签名 \(item.url.lastPathComponent)")
        }
        try await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], action: "验证 IPA 签名")
        guard let teamID = authorizations[app]?.profile.teamID,
              let expiration = authorizations.values.map(\.profile.expiration).min()
        else { throw SigningError("主 App 缺少签名授权。") }
        return SignedApp(url: app, teamID: teamID, expiration: expiration)
    }

    func export(workspace: URL, input: URL, to output: URL) async throws {
        let resourceKey: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        let sourceID = try input.resourceValues(forKeys: resourceKey).fileResourceIdentifier
        let destinationID = try? output.resourceValues(forKeys: resourceKey).fileResourceIdentifier
        guard output.pathExtension.lowercased() == "ipa",
              input.resolvingSymlinksInPath().standardizedFileURL != output.resolvingSymlinksInPath().standardizedFileURL,
              sourceID?.isEqual(destinationID) != true
        else { throw SigningError("请使用不同于原始 IPA 的导出路径。") }

        let fm = FileManager.default
        let staging = output.deletingLastPathComponent().appendingPathComponent(".resign-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }

        let packaged = staging.appendingPathComponent("Signed.ipa")
        try await run("/usr/bin/ditto", [
            "-c", "-k", "--norsrc", workspace.appendingPathComponent("Archive").path, packaged.path
        ], action: "封装签名后的 IPA")
        try Task.checkCancellation()
        // The temporary ZIP is on the output volume, so publication is atomic.
        guard rename(packaged.path, output.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func mainApp(in archive: URL) throws -> URL {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var enumerationError: Error?
        guard let files = fm.enumerator(at: archive, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
            enumerationError = error
            return false
        }) else { throw SigningError("无法读取解包后的 IPA 内容。") }
        for case let url as URL in files {
            let info = try url.resourceValues(forKeys: keys)
            guard info.isSymbolicLink != true, info.isDirectory == true || info.isRegularFile == true else {
                throw SigningError("IPA 包含符号链接或特殊文件：\(url.lastPathComponent)。")
            }
        }
        if let enumerationError { throw enumerationError }

        let payload = archive.appendingPathComponent("Payload", isDirectory: true)
        guard try payload.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw SigningError("IPA 缺少 Payload 目录。")
        }
        let apps = try fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let app = apps.first,
              try app.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        else { throw SigningError("IPA 的 Payload 必须只有一个主 .app。") }
        let info = try bundleInfo(app)
        guard (info["CFBundleSupportedPlatforms"] as? [String])?.contains("iPhoneOS") == true
                || info["DTPlatformName"] as? String == "iphoneos"
        else { throw SigningError("IPA 的主 App 必须是 iOS/iPadOS 真机版本。") }
        return app
    }

    private static func codeToSign(in app: URL) throws -> [Code] {
        let fm = FileManager.default
        var enumerationError: Error?
        guard let files = fm.enumerator(at: app, includingPropertiesForKeys: [.isDirectoryKey], errorHandler: { _, error in
            enumerationError = error
            return false
        }) else { throw SigningError("无法读取 IPA 的主 App。") }
        var code = [try bundleCode(app, needsProfile: true)]
        for case let url as URL in files {
            let isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            switch (isDirectory, url.pathExtension) {
            case (true, "app"), (true, "appex"):
                code.append(try bundleCode(url, needsProfile: true))
            case (true, "framework"):
                code.append(try bundleCode(url, needsProfile: false))
            case (true, "bundle") where fm.fileExists(atPath: url.appendingPathComponent("Info.plist").path):
                if try bundleInfo(url)["CFBundleExecutable"] is String {
                    code.append(try bundleCode(url, needsProfile: false))
                }
            case (false, "dylib"):
                code.append(Code(url: url, executable: url, bundleID: nil))
            default:
                break
            }
        }
        if let enumerationError { throw enumerationError }
        return code.sorted { $0.url.pathComponents.count > $1.url.pathComponents.count }
    }

    private static func bundleCode(_ url: URL, needsProfile: Bool) throws -> Code {
        let info = try bundleInfo(url)
        let bundleID = info["CFBundleIdentifier"] as? String
        guard let name = info["CFBundleExecutable"] as? String, !name.isEmpty,
              name != ".", name != "..", !name.contains("/"),
              !needsProfile || bundleID?.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil
        else { throw SigningError("无法读取 \(url.lastPathComponent) 的可执行文件名或 Bundle ID。") }
        let executable = url.appendingPathComponent(name)
        guard try executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw SigningError("缺少可执行文件：\(url.lastPathComponent)/\(name)。")
        }
        return Code(url: url, executable: executable, bundleID: needsProfile ? bundleID : nil)
    }

    private static func bundleInfo(_ url: URL) throws -> [String: Any] {
        let infoURL = url.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw SigningError("无法读取 \(url.lastPathComponent) 的 Info.plist。") }
        return info
    }

    private func inspect(_ code: [Code]) async throws -> [SigningBundle] {
        var bundles: [SigningBundle] = []
        for item in code {
            let name = item.url.lastPathComponent
            let commands = try await run(
                XcodeToolchain.xcrunPath, ["otool", "-arch", "all", "-l", item.executable.path],
                action: "检查 \(name) 的可执行文件"
            )
            guard commands.contains("Load command") else { throw SigningError("\(name) 不是可签名的 Mach-O。") }
            guard commands.range(of: #"(?m)^\s*cryptid\s+(?!0\s*$)\d+"#, options: .regularExpression) == nil
            else { throw SigningError("\(name) 包含加密的可执行文件，无法重签。") }

            guard let bundleID = item.bundleID else { continue }
            let result = try await command("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", item.url.path])
            if result.exitCode != 0, !result.stderr.contains("code object is not signed at all") {
                throw SigningError("无法读取 \(name) 的原始签名权限：\(result.stderr)")
            }
            var entitlements: [String: Any] = [:]
            if !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let plist = try? PropertyListSerialization.propertyList(
                    from: Data(result.stdout.utf8), format: nil
                ) as? [String: Any] else { throw SigningError("\(name) 的原始签名权限格式无效。") }
                entitlements = plist
            }
            bundles.append(SigningBundle(code: item, bundleID: bundleID, entitlements: entitlements))
        }
        return bundles
    }

    private func selectSigningMaterial(
        for bundles: [SigningBundle], project: iOSProject, workspace: URL, deviceUDIDs: [String]
    ) async throws -> (String, [URL: Authorization]) {
        let identityOutput = try await run(
            "/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"], action: "读取钥匙串签名证书"
        )
        let identities = identityOutput.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[0].hasSuffix(")"),
                  fields[1].count == 40, fields[1].allSatisfy(\.isHexDigit) else { return nil }
            return fields[1].uppercased()
        }
        guard !identities.isEmpty else {
            throw SigningError("钥匙串中没有可用的签名证书及其私钥。")
        }

        let profiles = try await loadProfiles(project: project, workspace: workspace)
        let devices = Set(deviceUDIDs.map { $0.uppercased() })
        let team = project.teamID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let allowedProfiles = profiles.filter { profile in
            (team.isEmpty || team == profile.teamID) && devices.isSubset(of: profile.devices)
                && identities.contains(where: profile.identities.contains)
        }
        let candidates = try bundles.map { bundle -> [Authorization] in
            let matches = allowedProfiles.compactMap { profile -> Authorization? in
                guard let entitlements = profile.signingEntitlements(bundleID: bundle.bundleID, original: bundle.entitlements)
                else { return nil }
                return Authorization(profile: profile, entitlements: entitlements)
            }
            guard !matches.isEmpty else {
                throw SigningError("找不到适用于 \(bundle.bundleID) 的有效 Profile。请检查 Team、证书、目标设备注册和 App 权限。")
            }
            return matches
        }
        // The main app is last. Start with its freshest profiles and use its team and certificate
        // throughout the bundle, including frameworks and each independently provisioned extension.
        for main in candidates.last ?? [] {
            for identity in identities where main.profile.identities.contains(identity) {
                let matches = candidates.compactMap { options in
                    options.first { $0.profile.teamID == main.profile.teamID && $0.profile.identities.contains(identity) }
                }
                if matches.count == bundles.count {
                    return (identity, Dictionary(uniqueKeysWithValues: zip(bundles.map(\.code.url), matches)))
                }
            }
        }
        throw SigningError("主 App 和扩展需要由同一 Team 和同一证书授权的 Profile。")
    }

    private func loadProfiles(project: iOSProject, workspace: URL) async throws -> [IPASigningProfile] {
        let fm = FileManager.default
        let paths = project.ipaProfilePaths ?? profileDirectories.flatMap { directory in
            (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?
                .filter { $0.pathExtension.lowercased() == "mobileprovision" }.map(\.path) ?? []
        }
        let snapshot = workspace.appendingPathComponent("Profile.mobileprovision")
        var profiles: [IPASigningProfile] = []
        for path in Set(paths).sorted() {
            try Task.checkCancellation()
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                if project.ipaProfilePaths == nil { continue }
                throw SigningError("无法读取已选的 Profile：\(URL(fileURLWithPath: path).lastPathComponent)。")
            }
            try data.write(to: snapshot, options: .atomic)
            let result = try await command("/usr/bin/security", ["cms", "-D", "-i", snapshot.path])
            if result.exitCode == 0,
               let profile = IPASigningProfile(source: data, decoded: result.stdout, now: Date()) {
                profiles.append(profile)
            }
        }
        return profiles.sorted { $0.expiration > $1.expiration }
    }

    @discardableResult
    private func run(_ executable: String, _ arguments: [String], action: String) async throws -> String {
        let result = try await command(executable, arguments)
        guard result.exitCode == 0 else { throw SigningError("\(action)失败：\(result.combined)") }
        return result.stdout
    }

    private func command(_ executable: String, _ arguments: [String]) async throws -> ProcessResult {
        try Task.checkCancellation()
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        let timeoutError = SigningError("IPA 签名或导出超过设定时限，请检查 IPA 大小或调整构建超时。")
        guard seconds > 0 else { throw timeoutError }
        var environment = XcodeToolchain.environment(xcodePath: xcodePath)
        environment["LC_ALL"] = "C"
        let result = await runner.run(executable, arguments: arguments, environment: environment, timeout: seconds)
        try Task.checkCancellation()
        if result.timedOut { throw timeoutError }
        return result
    }
}
