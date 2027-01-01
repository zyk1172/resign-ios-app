import Foundation

/// 管理存储在 `~/Library/Developer/Xcode/UserData/Provisioning Profiles/`
/// 的本地 provisioning profile。
///
/// Xcode may reuse a valid cached profile instead of extending a free team's
/// seven-day validity. Move the project's profiles out of its search path
/// during renewal so they can be restored if the run does not complete.
enum ProvisioningProfileService {

    struct StoredProfile: Equatable, Sendable {
        var url: URL
        var name: String
        var teamID: String?
        var applicationID: String?
        var expirationDate: Date?
    }

    static var defaultDirectories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent("Library/Developer/Xcode/UserData/Provisioning Profiles", isDirectory: true)
        ]
    }

    static var ipaProfileDirectories: [URL] {
        defaultDirectories + [FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/MobileDevice/Provisioning Profiles", isDirectory: true)]
    }

    /// 解析目录内所有 profile（损坏/无法解析的文件跳过）。
    static func storedProfiles(directory: URL) -> [StoredProfile] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return files.compactMap { url in
            guard isProfileFile(url) else { return nil }
            return parse(url: url)
        }
    }

    private static func isProfileFile(_ url: URL) -> Bool {
        guard ["mobileprovision", "provisionprofile"].contains(url.pathExtension.lowercased()),
              let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return attributes.isRegularFile == true && attributes.isSymbolicLink != true
    }

    /// 解析单个 profile（mobileprovision = CMS 包裹的明文 XML plist）。
    static func parse(url: URL) -> StoredProfile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              start.lowerBound < end.upperBound
        else { return nil }
        let xml = String(text[start.lowerBound..<end.upperBound])
        guard let plist = try? PropertyListSerialization.propertyList(
            from: Data(xml.utf8), options: [], format: nil
        ) as? [String: Any] else { return nil }

        let entitlements = plist["Entitlements"] as? [String: Any]
        return StoredProfile(
            url: url,
            name: plist["Name"] as? String ?? "",
            teamID: (plist["TeamIdentifier"] as? [String])?.first,
            applicationID: entitlements?["application-identifier"] as? String,
            expirationDate: plist["ExpirationDate"] as? Date
        )
    }

    struct Refresh {
        let directories: [URL]

        struct Outcome {
            var restored = 0
            var errors: [String] = []

            var log: String {
                let recovery = restored > 0 ? "\n已恢复 \(restored) 个仍有效的描述文件。\n" : ""
                return recovery + errors.map { "\n描述文件暂存处理失败：\($0)\n" }.joined()
            }
        }

        /// The sibling directory stays on the same volume and is available
        /// for recovery after the GUI or worker is interrupted.
        private func backupDirectory(for directory: URL) -> URL {
            directory.deletingLastPathComponent().appendingPathComponent(
                ".Resign-\(directory.lastPathComponent)-refresh", isDirectory: true
            )
        }

        func stage(bundleID: String) throws -> Int {
            guard !bundleID.isEmpty else { return 0 }
            let files = FileManager.default
            var staged = 0
            for directory in directories {
                let matching = ProvisioningProfileService.storedProfiles(directory: directory).filter { profile in
                    guard let identifier = profile.applicationID,
                          let separator = identifier.firstIndex(of: "."),
                          profile.expirationDate != nil else { return false }
                    let appID = identifier[identifier.index(after: separator)...]
                    return appID == bundleID || appID.hasPrefix(bundleID + ".")
                }
                guard !matching.isEmpty else { continue }
                let backup = backupDirectory(for: directory)
                try files.createDirectory(
                    at: backup, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
                )
                for profile in matching {
                    let destination = backup.appendingPathComponent(profile.url.lastPathComponent)
                    try files.moveItem(at: profile.url, to: destination)
                    staged += 1
                }
            }
            return staged
        }

        func finish(restoring: Bool, now: Date = Date()) -> Outcome {
            let files = FileManager.default
            var outcome = Outcome()
            for directory in directories {
                let backup = backupDirectory(for: directory)
                guard files.fileExists(atPath: backup.path) else { continue }
                do {
                    let attributes = try backup.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard attributes.isDirectory == true, attributes.isSymbolicLink != true else {
                        outcome.errors.append("无法使用暂存目录 \(backup.path)")
                        continue
                    }
                    let pending = try files.contentsOfDirectory(
                        at: backup, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
                    )
                    for staged in pending {
                        guard ProvisioningProfileService.isProfileFile(staged),
                              let expiration = ProvisioningProfileService.parse(url: staged)?.expirationDate else {
                            outcome.errors.append("无法读取暂存描述文件 \(staged.path)")
                            continue
                        }
                        do {
                            if restoring, expiration > now {
                                try restore(staged, into: directory, files: files)
                                outcome.restored += 1
                            } else {
                                try files.removeItem(at: staged)
                            }
                        } catch {
                            outcome.errors.append("暂存描述文件 \(staged.path)：\(error.localizedDescription)")
                        }
                    }
                    if try files.contentsOfDirectory(atPath: backup.path).isEmpty {
                        try files.removeItem(at: backup)
                    }
                } catch {
                    outcome.errors.append("暂存目录 \(backup.path)：\(error.localizedDescription)")
                }
            }
            return outcome
        }

        private func restore(_ staged: URL, into directory: URL, files: FileManager) throws {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            var destination = directory.appendingPathComponent(staged.lastPathComponent)
            if files.fileExists(atPath: destination.path) {
                if files.contentsEqual(atPath: staged.path, andPath: destination.path) {
                    try files.removeItem(at: staged)
                    return
                }
                // Xcode may have populated the cache while the original was staged.
                destination = directory.appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension(staged.pathExtension)
            }
            try files.moveItem(at: staged, to: destination)
        }
    }
}
