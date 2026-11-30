import Foundation

enum GeminiBridge {
    static let usageURL = URL(string: "https://gemini.google.com/usage")!
    static let notificationName = Notification.Name("com.local.aiusagebar.gemini.updated")
    static let staleAfter: TimeInterval = 8 * 60
    private static let host = "com.local.aiusagebar.gemini"
    private static let origin = "chrome-extension://kockccfhpndonaanaaghedkmgndkklcl/"
    private static let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    private static let cacheDirectory = appSupport.appendingPathComponent("AI Usage Bar", isDirectory: true)
    private static let cacheURL = cacheDirectory.appendingPathComponent("gemini-usage.json")
    private static let manifestURL = appSupport.appendingPathComponent(
        "Google/Chrome/NativeMessagingHosts/\(host).json")

    private struct Quota: Codable {
        struct Window: Codable {
            let usedPercent: Double
            let resetLabel: String?

            var isValid: Bool {
                guard (0...100).contains(usedPercent) else { return false }
                guard let resetLabel else { return true }
                return (1...96).contains(resetLabel.utf16.count)
                    && resetLabel.rangeOfCharacter(from: .controlCharacters) == nil
            }

            func usageWindow(title: String) -> UsageWindow {
                UsageWindow(title: title, usedPercent: usedPercent, resetsAt: nil, resetLabel: resetLabel)
            }
        }

        let fiveHour: Window?
        let weekly: Window?

        var isValid: Bool {
            let windows = [fiveHour, weekly].compactMap { $0 }
            return !windows.isEmpty && windows.allSatisfy(\.isValid)
        }
    }

    private struct Cache: Codable {
        let quota: Quota
        let fetchedAt: Date
    }

    static func readUsage() -> UsageSnapshot? {
        guard let data = try? Data(contentsOf: cacheURL),
              let cache = try? JSONDecoder().decode(Cache.self, from: data),
              cache.quota.isValid else { return nil }
        return UsageSnapshot(fiveHour: cache.quota.fiveHour?.usageWindow(title: "5 小时"),
                             weekly: cache.quota.weekly?.usageWindow(title: "周限额"),
                             fetchedAt: cache.fetchedAt)
    }

    static func registerChromeHost(executable: URL) throws {
        let manifest: [String: Any] = [
            "name": host,
            "description": "AI Usage Bar Gemini quota receiver",
            "path": executable.resolvingSymlinksInPath().path,
            "type": "stdio",
            "allowed_origins": [origin]
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: manifestURL, options: .atomic)
    }

    static func handleChromeInvocation(arguments: [String]) -> Bool {
        guard let caller = arguments.dropFirst().first, caller.hasPrefix("chrome-extension://") else { return false }
        guard caller == origin || caller + "/" == origin else { return true }

        let input = FileHandle.standardInput
        let output = FileHandle.standardOutput
        do {
            if let header = try readExactly(4, from: input) {
                let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                if (1...4096).contains(size), let data = try readExactly(size, from: input) {
                    let quota = try JSONDecoder().decode(Quota.self, from: data)
                    if quota.isValid {
                        try save(quota)
                        try reply(ok: true, to: output)
                        return true
                    }
                }
            }
        } catch {
            // Chrome receives a generic failure without the quota payload or file paths.
        }
        try? reply(ok: false, to: output)
        return true
    }

    private static func save(_ quota: Quota) throws {
        let data = try JSONEncoder().encode(Cache(quota: quota, fetchedAt: Date()))
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: cacheURL, options: .atomic)
        DistributedNotificationCenter.default().postNotificationName(notificationName, object: nil,
                                                                       userInfo: nil, deliverImmediately: true)
    }

    private static func readExactly(_ count: Int, from input: FileHandle) throws -> Data? {
        var result = Data()
        while result.count < count {
            guard let chunk = try input.read(upToCount: count - result.count), !chunk.isEmpty else { return nil }
            result.append(chunk)
        }
        return result
    }

    private static func reply(ok: Bool, to output: FileHandle) throws {
        let payload = Data((ok ? "{\"ok\":true}" : "{\"ok\":false}").utf8)
        var size = UInt32(payload.count)
        var message = Data(bytes: &size, count: MemoryLayout<UInt32>.size)
        message.append(payload)
        try output.write(contentsOf: message)
    }
}
