import Foundation
import Network

/// Coordinates Musa across Mini 1, Mini 2, and MacBook Neo over Tailscale using lightweight HTTP JSON sync.
/// Mini 1 runs as Conductor (port 47777). Mini 2 and Neo poll /sync at 20Hz via URLSession keep-alive.
/// Screens automatically join the runway when online and drop off cleanly after 2.5s if quit/asleep.
final class FleetSync {
    private let config: MusaConfig
    private let screenWidthProvider: () -> Double
    var onBroadcast: ((SyncBroadcast) -> Void)?

    // Conductor state
    private var listener: NWListener?
    private var peerInfo: [String: (width: Double, callActive: Bool, talkLevel: Double, lastSeen: Date)] = [:]
    private var conductorTimer: Timer?

    private var globalX: Double = 260.0
    private var direction: Double = 1.0
    private var walkPhase: Double = 0.0
    private var isEnabled: Bool = true
    private var lastTick: Date = Date()
    private var latestBroadcastData: Data = Data()

    // Intermittent idle activity scheduler (skip -> stop & do activity -> skip!)
    private var currentActivity: MusaActivity = .none
    private var activityElapsed: Double = 0.0
    private var activityDuration: Double = 6.5
    private var walkUntilNextActivity: Double = 9.0
    private var activityRotationIndex: Int = 0
    // C-Walking is Musa's main form of transportation; pauses are ONLY chill non-dance moves + iconic shoe dust-off!
    private let activityCycle: [MusaActivity] = [
        .dustShoes, .watchCheck, .wave, .dustShoes, .stretch, .shrug, .lookAround
    ]

    // Client state
    private var pollTimer: Timer?
    private var pollInFlight = false
    private var pollStartedAt: Date = .distantPast
    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.2
        cfg.timeoutIntervalForResource = 1.5
        cfg.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: cfg)
    }()

    private var localCallActive = false
    private var localTalkLevel: Double = 0.0

    private let netQueue = DispatchQueue(label: "musa.fleet.http")

    init(config: MusaConfig, screenWidthProvider: @escaping () -> Double) {
        self.config = config
        self.screenWidthProvider = screenWidthProvider
    }

    func start() {
        if config.role == "conductor" {
            startConductor()
        } else {
            startClient()
        }
    }

    func stop() {
        conductorTimer?.invalidate()
        pollTimer?.invalidate()
        listener?.cancel()
        urlSession.invalidateAndCancel()
    }

    func updateLocalCall(active: Bool, talkLevel: Double) {
        localCallActive = active
        localTalkLevel = talkLevel
        if config.role == "conductor" {
            peerInfo[config.screenId] = (screenWidthProvider(), active, talkLevel, Date())
        }
    }

    func toggleEnabled() {
        if config.role == "conductor" {
            isEnabled.toggle()
        } else {
            guard let url = URL(string: "http://\(config.conductorHost):\(config.syncPort)/toggle") else { return }
            urlSession.dataTask(with: url).resume()
        }
    }

    var currentEnabled: Bool { isEnabled }

    // MARK: - Conductor (Mini 1, port 47777)

    private func startConductor() {
        peerInfo[config.screenId] = (screenWidthProvider(), false, 0, Date())

        do {
            guard let port = NWEndpoint.Port(rawValue: config.syncPort) else { return }
            let listener = try NWListener(using: .tcp, on: port)
            listener.newConnectionHandler = { [weak self] conn in
                self?.handleHTTPConnection(conn)
            }
            listener.start(queue: netQueue)
            self.listener = listener
        } catch {
            NSLog("Musa FleetSync conductor failed to bind port %d: %@", config.syncPort, "\(error)")
        }

        lastTick = Date()
        conductorTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.conductorTick()
        }
    }

    private func handleHTTPConnection(_ conn: NWConnection) {
        conn.start(queue: netQueue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let firstLine = req.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.components(separatedBy: " ")
            let pathAndQuery = parts.count > 1 ? parts[1] : "/"

            if pathAndQuery.hasPrefix("/toggle") {
                DispatchQueue.main.async {
                    self.isEnabled.toggle()
                }
            } else if pathAndQuery.hasPrefix("/off") {
                DispatchQueue.main.async {
                    self.isEnabled = false
                }
            } else if pathAndQuery.hasPrefix("/on") {
                DispatchQueue.main.async {
                    self.isEnabled = true
                }
            } else if let comps = URLComponents(string: "http://localhost" + pathAndQuery),
               let items = comps.queryItems {
                var sid: String?
                var width: Double = 1440
                var call = false
                var talk: Double = 0
                for item in items {
                    switch item.name {
                    case "screenId": sid = item.value
                    case "width": width = Double(item.value ?? "") ?? 1440
                    case "call": call = (item.value == "1" || item.value == "true")
                    case "talk": talk = Double(item.value ?? "") ?? 0
                    default: break
                    }
                }
                if let sid, !sid.isEmpty {
                    DispatchQueue.main.async {
                        self.peerInfo[sid] = (max(640, width), call, talk, Date())
                    }
                }
            }

            DispatchQueue.main.async {
                let body = self.latestBroadcastData
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                var resp = Data(header.utf8)
                resp.append(body)
                conn.send(content: resp, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
    }

    private func buildActiveSlots(now: Date) -> [ScreenSlot] {
        peerInfo[config.screenId] = (screenWidthProvider(), localCallActive, localTalkLevel, now)

        // Prune peers silent for > 2.5s so Musa never walks onto an offline screen
        let liveIds = peerInfo.filter { now.timeIntervalSince($0.value.lastSeen) < 2.5 }.map { $0.key }

        var orderedIds: [String] = []
        for sid in config.screens where liveIds.contains(sid) {
            orderedIds.append(sid)
        }
        for sid in liveIds.sorted() where !orderedIds.contains(sid) {
            orderedIds.append(sid)
        }
        if orderedIds.isEmpty {
            orderedIds = [config.screenId]
        }

        var slots: [ScreenSlot] = []
        var offset: Double = 0
        for sid in orderedIds {
            let w = peerInfo[sid]?.width ?? 1440
            slots.append(ScreenSlot(screenId: sid, width: w, offsetX: offset))
            offset += w
        }
        return slots
    }

    private func conductorTick() {
        let now = Date()
        let dt = min(0.1, max(0.001, now.timeIntervalSince(lastTick)))
        lastTick = now

        let slots = buildActiveSlots(now: now)
        let totalWidth = slots.reduce(0.0) { $0 + $1.width }

        // Check if ANY live screen has an active voice call
        var activeCallScreen: String? = nil
        var activeTalkLevel: Double = 0.0
        for slot in slots {
            if let info = peerInfo[slot.screenId], info.callActive {
                activeCallScreen = slot.screenId
                activeTalkLevel = max(activeTalkLevel, info.talkLevel)
            }
        }

        let mode: MusaMode
        var broadcastActivity: MusaActivity = .none
        var broadcastActProgress: Double = 0.0

        if let callSid = activeCallScreen,
           let slot = slots.first(where: { $0.screenId == callSid }) {
            // Cancel any idle activity immediately when a Muse call starts
            currentActivity = .none
            activityElapsed = 0

            let minX = slot.offsetX + 180
            let maxX = slot.offsetX + max(200, slot.width - 180)
            let centerX = slot.offsetX + slot.width * 0.5
            if globalX < minX || globalX > maxX {
                let diff = centerX - globalX
                direction = diff >= 0 ? 1.0 : -1.0
                let step = min(abs(diff), max(700.0, config.walkSpeed * 3.8) * dt)
                globalX += direction * step
                walkPhase += dt * 11.0
            }
            mode = activeTalkLevel > 0.08 ? .talking : .listening
        } else if currentActivity != .none {
            // Paused mid-stroll doing a fun activity! (C-Walk actually shuffles sideways across the screen!)
            activityElapsed += dt
            if currentActivity == .cWalk {
                globalX += direction * (config.walkSpeed * 0.72) * dt
                let margin = 120.0
                if globalX >= totalWidth - margin {
                    globalX = totalWidth - margin
                    direction = -1.0
                } else if globalX <= margin {
                    globalX = margin
                    direction = 1.0
                }
            }
            if activityElapsed >= activityDuration {
                currentActivity = .none
                activityElapsed = 0
                walkUntilNextActivity = Double.random(in: 14.0...22.0)
                mode = .walking
            } else {
                mode = .activity
                broadcastActivity = currentActivity
                broadcastActProgress = min(1.0, activityElapsed / activityDuration)
            }
        } else {
            mode = .walking
            globalX += direction * config.walkSpeed * dt
            walkPhase += dt * 7.2

            let margin = 120.0
            if globalX >= totalWidth - margin {
                globalX = totalWidth - margin
                direction = -1.0
            } else if globalX <= margin {
                globalX = margin
                direction = 1.0
            }

            // Count down until next activity break — only stop when safely inside a screen (not straddling a bezel!)
            walkUntilNextActivity -= dt
            if walkUntilNextActivity <= 0 {
                let safelyInsideScreen = slots.contains { s in
                    globalX >= s.offsetX + 260 && globalX <= s.offsetX + s.width - 260
                }
                if safelyInsideScreen {
                    currentActivity = activityCycle[activityRotationIndex % activityCycle.count]
                    activityRotationIndex += 1
                    activityElapsed = 0
                    activityDuration = (currentActivity == .wave || currentActivity == .watchCheck) ? 3.8 : 5.2
                }
            }
        }

        let broadcast = SyncBroadcast(
            globalX: globalX,
            direction: direction,
            mode: mode,
            activity: broadcastActivity,
            activityProgress: broadcastActProgress,
            activeCallScreen: activeCallScreen,
            talkLevel: activeTalkLevel,
            activeScreens: slots,
            walkPhase: walkPhase,
            isEnabled: isEnabled
        )

        if let encoded = try? JSONEncoder().encode(broadcast) {
            latestBroadcastData = encoded
        }
        onBroadcast?(broadcast)
    }

    // MARK: - Client (Mini 2 & MacBook Neo)

    private func startClient() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            self?.pollConductor()
        }
        pollConductor()
    }

    private func pollConductor() {
        // Self-heal if a URLSession callback ever stalls across laptop sleep or Wi-Fi hiccup
        if pollInFlight && Date().timeIntervalSince(pollStartedAt) > 2.0 {
            pollInFlight = false
        }
        guard !pollInFlight else { return }
        pollInFlight = true
        pollStartedAt = Date()

        let w = Int(screenWidthProvider())
        let callFlag = localCallActive ? 1 : 0
        let talkStr = String(format: "%.3f", localTalkLevel)
        let urlStr = "http://\(config.conductorHost):\(config.syncPort)/sync?screenId=\(config.screenId)&width=\(w)&call=\(callFlag)&talk=\(talkStr)"
        guard let url = URL(string: urlStr) else {
            pollInFlight = false
            return
        }

        urlSession.dataTask(with: url) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                if let data, let b = try? JSONDecoder().decode(SyncBroadcast.self, from: data) {
                    self.onBroadcast?(b)
                }
            }
        }.resume()
    }
}
