import CryptoKit
import Foundation

struct IPASigningProfile {
    let source: Data
    let teamID: String
    let applicationID: String
    let expiration: Date
    let devices: Set<String>
    let identities: Set<String>
    let entitlements: [String: Any]

    init?(source: Data, decoded: String, now: Date) {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: Data(decoded.utf8), options: [], format: nil
        ) as? [String: Any],
              let platforms = plist["Platform"] as? [String], platforms.contains("iOS"),
              let teamID = (plist["TeamIdentifier"] as? [String])?.first, !teamID.isEmpty,
              let entitlements = plist["Entitlements"] as? [String: Any],
              let applicationID = entitlements["application-identifier"] as? String,
              applicationID.contains("."),
              let expiration = plist["ExpirationDate"] as? Date, expiration > now,
              let provisionedDevices = plist["ProvisionedDevices"] as? [String], !provisionedDevices.isEmpty,
              let certificates = plist["DeveloperCertificates"] as? [Data], !certificates.isEmpty
        else { return nil }
        self.source = source
        self.teamID = teamID
        self.applicationID = applicationID
        self.expiration = expiration
        self.devices = Set(provisionedDevices.map { $0.uppercased() })
        // security find-identity and codesign identify certificates by their SHA-1 fingerprint.
        self.identities = Set(certificates.map { certificate in
            Insecure.SHA1.hash(data: certificate).map { String(format: "%02X", $0) }.joined()
        })
        self.entitlements = entitlements
    }

    func signingEntitlements(bundleID: String, original: [String: Any]) -> [String: Any]? {
        let prefix = applicationID.prefix(while: { $0 != "." })
        let fullID = "\(prefix).\(bundleID)"
        guard Self.authorizes(fullID, allowed: applicationID) else { return nil }

        var result = original
        // These values describe the new signature and provisioning environment.
        result["application-identifier"] = fullID
        result["com.apple.developer.team-identifier"] = teamID
        result["get-task-allow"] = entitlements["get-task-allow"]
        result.removeValue(forKey: "beta-reports-active")
        if let groups = original["keychain-access-groups"] as? [String],
           let oldID = original["application-identifier"] as? String {
            result["keychain-access-groups"] = groups.map { $0 == oldID ? fullID : $0 }
        }
        if original["aps-environment"] != nil, let environment = entitlements["aps-environment"] {
            result["aps-environment"] = environment
        }

        for (key, value) in result {
            // The full app ID and team have already been validated above.
            if key == "application-identifier" || key == "com.apple.developer.team-identifier" { continue }
            guard let allowed = entitlements[key] else { return nil }
            if key == "com.apple.developer.associated-domains" {
                guard Self.authorizesDomains(value, allowed: allowed) else { return nil }
            } else if !Self.authorizes(value, allowed: allowed) {
                return nil
            }
        }
        return result
    }

    private static func authorizesDomains(_ value: Any, allowed: Any) -> Bool {
        guard let domains = value as? [String] else { return false }
        let patterns = (allowed as? [String]) ?? (allowed as? String).map { [$0] } ?? []
        // A wildcard inside a claimed domain (applinks:*.example.com) is part
        // of the service declaration. Only the profile supplies the allowlist.
        return domains.allSatisfy { domain in
            patterns.contains { pattern in
                pattern == domain || (pattern.hasSuffix("*") && domain.hasPrefix(pattern.dropLast()))
            }
        }
    }

    private static func authorizes(_ value: Any, allowed: Any) -> Bool {
        switch (value, allowed) {
        case let (value as String, pattern as String):
            return !value.contains("*") && (pattern == value
                || (pattern.hasSuffix("*") && value.hasPrefix(pattern.dropLast())))
        case let (values as [Any], patterns as [Any]):
            return values.allSatisfy { value in patterns.contains { authorizes(value, allowed: $0) } }
        case let (values as [String: Any], patterns as [String: Any]):
            return values.allSatisfy { key, value in
                patterns[key].map { authorizes(value, allowed: $0) } ?? false
            }
        case let (value as NSObject, pattern as NSObject):
            return value.isEqual(pattern)
        default:
            return false
        }
    }
}
