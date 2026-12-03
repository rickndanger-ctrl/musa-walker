import Foundation

struct MusaConfig: Codable {
    var role: String           // "conductor" or "client"
    var screenId: String       // e.g. "mini-1", "mini-2", "mini-3"
    var screens: [String]      // ordered left-to-right: ["mini-1", "mini-2", "mini-3"]
    var conductorHost: String  // Tailscale IP of Mini 1: "100.74.104.22"
    var syncPort: UInt16       // 47777
    var httpPort: UInt16       // 47778
    var walkSpeed: Double      // points per second (e.g. 170)
    var heightFraction: Double // fraction of screen height in overlay mode (0.28..0.82)
    var stageMode: Bool        // false = transparent overlay, true = solid studio stage
    var wakeWordEnabled: Bool? // per-device "Hey Musa" always-on listener toggle

    static var configURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/musa-walker", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }

    static func loadOrCreate() -> MusaConfig {
        let url = configURL
        if let data = try? Data(contentsOf: url),
           let cfg = try? JSONDecoder().decode(MusaConfig.self, from: data) {
            return cfg
        }
        let host = ProcessInfo.processInfo.hostName.lowercased()
        let isMini2 = host.contains("mini-2")
        let isNeo = host.contains("neo") || host == "mac.lan"
        let defaultScreen = isNeo ? "neo" : (isMini2 ? "mini-2" : "mini-1")
        let defaultRole = (defaultScreen == "mini-1") ? "conductor" : "client"

        let cfg = MusaConfig(
            role: defaultRole,
            screenId: defaultScreen,
            screens: ["mac-1", "mac-2", "mac-3"],
            conductorHost: "127.0.0.1",
            syncPort: 47777,
            httpPort: 47778,
            walkSpeed: 175.0,
            heightFraction: 0.45,
            stageMode: false
        )
        cfg.save()
        return cfg
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? data.write(to: MusaConfig.configURL)
        }
    }
}

enum MusaMode: String, Codable {
    case walking
    case activity
    case listening
    case talking
}

enum MusaActivity: String, Codable, CaseIterable {
    case none
    case cWalk
    case dustShoes
    case wave
    case doubleWave
    case stretch
    case shrug
    case bounceDance
    case calisthenics
    case squats
    case lookAround
    case nodAlong
    case watchCheck
}

struct SyncBroadcast: Codable {
    var globalX: Double
    var direction: Double      // +1.0 moving right, -1.0 moving left
    var mode: MusaMode
    var activity: MusaActivity
    var activityProgress: Double // 0.0 ... 1.0
    var activeCallScreen: String?
    var talkLevel: Double      // 0.0 ... 1.0
    var activeScreens: [ScreenSlot]
    var walkPhase: Double
    var isEnabled: Bool
}

struct ScreenSlot: Codable, Equatable {
    var screenId: String
    var width: Double
    var offsetX: Double
}

struct ClientReport: Codable {
    var type: String           // "register" | "call"
    var screenId: String
    var width: Double
    var callActive: Bool
    var talkLevel: Double
}
