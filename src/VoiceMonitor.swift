import Foundation
import AppKit
import CoreGraphics
import CoreAudio
import ScreenCaptureKit
import AVFoundation
import Network

/// The process macOS holds responsible for `pid` (for an XPC helper such as `com.apple.WebKit.GPU`,
/// the app it works for). A system call without a public header; it has been in libSystem for years.
@_silgen_name("responsibility_get_pid_responsible_for_pid")
private func musaResponsiblePid(_ pid: pid_t) -> pid_t

/// Monitors the Meta Muse macOS app (bundle ID: com.meta.endo) specifically via ScreenCaptureKit
/// per-app audio capture so Musa ONLY stops & lip-syncs when Muse itself speaks (not Gemini or other apps).
/// Also supports a manual toggle, local HTTP trigger API (:47778), and optional "Any Voice Call" mode.
///
/// The per-app capture alone does not keep other apps out: Muse, Gemini and Safari all play through a
/// `com.apple.WebKit.GPU` helper, and the capture for Muse carried Gemini's voice (2026-12-03). So in
/// "Muse App Only" mode the capture counts only while Core Audio says a client OWNED BY Muse is playing
/// (`museAudioState()`); the rule itself lives in MuseOnlyRule.swift and is tested by ./test.sh.
final class VoiceMonitor: NSObject {
    var onStateChange: ((_ callActive: Bool, _ talkLevel: Double, _ source: String) -> Void)?
    var extraStatusProvider: (() -> String)?

    /// When true (default), only Meta Muse (com.meta.endo) audio/calls trigger Musa.
    /// When false, any active microphone + system audio triggers Musa.
    var museOnlyMode: Bool = true {
        didSet {
            if museOnlyMode != oldValue {
                restartAudioCapture()
            }
        }
    }

    private var pollTimer: Timer?
    private var manualCallActive = false
    private var externalCallActive = false
    private var externalTalkLevel: Double = 0.0
    private var externalTalkTimestamp: Date = .distantPast
    private var micActive = false

    // ScreenCaptureKit per-app (Muse.app) or system audio capture
    private var scStream: SCStream?
    private var capturedMuseApp = false
    private var rawAudioLevel: Double = 0.0
    private var smoothAudioLevel: Double = 0.0
    private var lastVoiceSpokeTime: Date = .distantPast
    private var audioCaptureRunning = false
    private var hadSuccessfulCapture = false
    private var lastAudioError: String = ""
    private let audioQueue = DispatchQueue(label: "musa.audio.rms")

    // Core Audio's answer to "is Muse the app that is playing?", refreshed 5 times a second in tick()
    private var museAudio: MuseAudioState = .unknown

    // HTTP trigger listener
    private var httpListener: NWListener?
    private let httpPort: UInt16

    // Natural cadence for manual demo mode
    private var syntheticPhase: Double = 0.0
    private var tickCounter = 0
    private var lastCallWindowOpen = false
    private var lastCallActive = false   // the last verdict, shown by /status

    init(httpPort: UInt16) {
        self.httpPort = httpPort
        super.init()
    }

    func start() {
        startHTTPServer()
        // Attempt attach ONCE at launch (never loops on failure, so zero prompt spam)
        if isMuseAppRunning() || !museOnlyMode {
            startAudioCapture(userInitiated: true)
        }

        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        httpListener?.cancel()
        httpListener = nil
        if let stream = scStream {
            Task { try? await stream.stopCapture() }
        }
    }

    func toggleManualCall() {
        manualCallActive.toggle()
        tick()
    }

    var isManualCallActive: Bool { manualCallActive }
    var isAudioCaptureActive: Bool { audioCaptureRunning }
    var isTrackingMuseApp: Bool { capturedMuseApp }
    var isCallWindowCurrentlyOpen: Bool { lastCallWindowOpen }

    func requestSystemAudioCapture() {
        CGRequestScreenCaptureAccess()
        restartAudioCapture(userInitiated: true)
    }

    private func restartAudioCapture(userInitiated: Bool = false) {
        let old = scStream
        scStream = nil
        audioCaptureRunning = false
        capturedMuseApp = false
        Task {
            if let old { try? await old.stopCapture() }
            startAudioCapture(userInitiated: userInitiated)
        }
    }

    // MARK: - CoreAudio Mic Check (used only in "Any Voice Call" mode)

    private func isAnyInputDeviceRunning() -> Bool {
        var propAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddress, 0, nil, &dataSize) == noErr else {
            return false
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddress, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return false
        }

        for deviceID in deviceIDs {
            var inputStreamsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(deviceID, &inputStreamsAddr, 0, nil, &streamSize) != noErr || streamSize == 0 {
                continue
            }
            var runningAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var isRunning: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &runningAddr, 0, nil, &runSize, &isRunning) == noErr, isRunning != 0 {
                return true
            }
        }
        return false
    }

    private func isMuseAppRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            app.bundleIdentifier == "com.meta.endo" ||
            app.localizedName?.lowercased() == "muse"
        }
    }

    /// Detects a REAL active Meta Muse voice call (zero false positives from popovers/settings windows):
    /// checks for "AmbientPanel" OR (via AX when trusted) an "End call" / "Cancel voice call" button in Muse.
    private func isMuseCallWindowOpen() -> Bool {
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in list {
                let owner = (w[kCGWindowOwnerName as String] as? String)?.lowercased() ?? ""
                let name = (w[kCGWindowName as String] as? String) ?? ""
                if owner == "muse" && name == "AmbientPanel" { return true }
            }
        }
        guard AXIsProcessTrusted(),
              let museApp = NSWorkspace.shared.runningApplications.first(where: {
                  $0.bundleIdentifier == "com.meta.endo" || $0.localizedName?.lowercased() == "muse"
              }) else { return false }

        let axApp = AXUIElementCreateApplication(museApp.processIdentifier)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement] else { return false }
        for w in wins {
            if hasActiveCallButton(in: w, depth: 0) { return true }
        }
        return false
    }

    private func hasActiveCallButton(in el: AXUIElement, depth: Int) -> Bool {
        guard depth < 14 else { return false }
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success,
           (roleRef as? String) == "AXButton" {
            var tRef: CFTypeRef?; var dRef: CFTypeRef?
            let t = (AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &tRef) == .success) ? (tRef as? String ?? "") : ""
            let d = (AXUIElementCopyAttributeValue(el, kAXDescriptionAttribute as CFString, &dRef) == .success) ? (dRef as? String ?? "") : ""
            let low = (t + " " + d).lowercased()
            if low.contains("end call") || low.contains("cancel voice call") { return true }
        }
        var chRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &chRef) == .success,
           let children = chRef as? [AXUIElement] {
            for c in children {
                if hasActiveCallButton(in: c, depth: depth + 1) { return true }
            }
        }
        return false
    }

    // MARK: - Whose sound is it? (Core Audio client list, matched to its owning app)

    /// Asks Core Audio which processes are playing and whether one of them belongs to Muse.
    /// A WebKit app's sound comes from a `com.apple.WebKit.GPU` helper whose bundle id is the same for
    /// every app, so a helper is matched to its app by the process responsible for it, never by name.
    /// Needs no permission and reads no audio.
    private func museAudioState() -> MuseAudioState {
        let musePids = Set(NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == "com.meta.endo" || $0.localizedName?.lowercased() == "muse"
        }.map { $0.processIdentifier })
        guard !musePids.isEmpty else { return .quiet }

        let system = AudioObjectID(kAudioObjectSystemObject)
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &listAddress, 0, nil, &size) == noErr, size > 0 else {
            return .unknown
        }
        var clients = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let listStatus = clients.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &listAddress, 0, nil, &size, $0.baseAddress!)
        }
        guard listStatus == noErr else { return .unknown }

        for client in clients {
            var pid: pid_t = -1
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(client, &pidAddress, 0, nil, &pidSize, &pid) == noErr, pid > 0 else { continue }
            guard musePids.contains(pid) || musePids.contains(musaResponsiblePid(pid)) else { continue }

            var playing: UInt32 = 0
            var playingSize = UInt32(MemoryLayout<UInt32>.size)
            var playingAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(client, &playingAddress, 0, nil, &playingSize, &playing) == noErr, playing != 0 {
                return .live
            }
        }
        return .quiet
    }

    // MARK: - Tick (30Hz)

    private func tick() {
        tickCounter += 1

        // Periodically attach to Muse.app ONLY if we already know permission is granted AND Muse.app is running
        if museOnlyMode && !capturedMuseApp && tickCounter % 150 == 0 {
            if (hadSuccessfulCapture || CGPreflightScreenCaptureAccess()) && isMuseAppRunning() {
                startAudioCapture(userInitiated: false)
            }
        }

        if !museOnlyMode && tickCounter % 8 == 0 {
            micActive = isAnyInputDeviceRunning()
        }

        // Whose sound is in the capture? Ask Core Audio 5 times a second (cheap: one short client list).
        if museOnlyMode && tickCounter % 6 == 0 {
            museAudio = museAudioState()
        }

        let now = Date()
        let museRecentlySpoke = MuseOnlyRule.museSpoke(
            capturing: capturedMuseApp,
            audio: museAudio,
            secondsSinceVoice: now.timeIntervalSince(lastVoiceSpokeTime)
        )
        let museCallWindow = (tickCounter % 30 == 0) ? isMuseCallWindowOpen() : lastCallWindowOpen
        lastCallWindowOpen = museCallWindow

        let callActive: Bool
        if manualCallActive || externalCallActive {
            callActive = true
        } else if museOnlyMode {
            callActive = museCallWindow || museRecentlySpoke
        } else {
            callActive = micActive || museCallWindow || (audioCaptureRunning && now.timeIntervalSince(lastVoiceSpokeTime) < 3.0)
        }

        let source: String
        if externalCallActive {
            source = "external"
        } else if manualCallActive {
            source = "manual"
        } else if museRecentlySpoke {
            source = "muse"
        } else if !museOnlyMode && micActive {
            source = "mic"
        } else {
            source = "idle"
        }

        var level: Double = 0.0
        if callActive {
            if now.timeIntervalSince(externalTalkTimestamp) < 0.35 && externalTalkLevel > 0.02 {
                level = externalTalkLevel
            } else if manualCallActive {
                // Expressive natural conversational demo cadence
                syntheticPhase += 0.16
                let pauseGate = sin(syntheticPhase * 0.23) > -0.35 ? 1.0 : 0.0
                let syllable = max(0, sin(syntheticPhase * 1.9) * 0.45 + sin(syntheticPhase * 3.7) * 0.35 + sin(syntheticPhase * 0.85) * 0.30)
                level = pauseGate * min(1.0, syllable * 1.15)
            } else if audioCaptureRunning && (!museOnlyMode || MuseOnlyRule.captureDrivesMouth(audio: museAudio)) {
                // Decay smoothly if no fresh audio packet in 120ms
                if now.timeIntervalSince(lastVoiceSpokeTime) < 0.22 {
                    level = smoothAudioLevel
                } else {
                    smoothAudioLevel *= 0.65
                    level = smoothAudioLevel > 0.03 ? smoothAudioLevel : 0.0
                }
            }
        }

        lastCallActive = callActive
        onStateChange?(callActive, level, source)
    }

    // MARK: - ScreenCaptureKit Per-App Audio Capture (Meta Muse: com.meta.endo)

    private func startAudioCapture(userInitiated: Bool = false) {
        // Hard guard: never invoke SCShareableContent unless permission is already granted (or user explicitly clicked)
        guard userInitiated || CGPreflightScreenCaptureAccess() else { return }
        if museOnlyMode && !isMuseAppRunning() { return }

        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let display = content.displays.first else { return }

                let filter: SCContentFilter
                if museOnlyMode {
                    // Find Meta Muse app (bundleId == "com.meta.endo" or name == "Muse")
                    let museApps = content.applications.filter { app in
                        app.bundleIdentifier == "com.meta.endo" ||
                        app.applicationName.lowercased() == "muse"
                    }
                    guard !museApps.isEmpty else {
                        // Muse.app is not running on this Mac right now; stay quiet until it opens
                        self.capturedMuseApp = false
                        self.audioCaptureRunning = false
                        return
                    }
                    filter = SCContentFilter(display: display, including: museApps, exceptingWindows: [])
                    self.capturedMuseApp = true
                } else {
                    filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
                    self.capturedMuseApp = false
                }

                let config = SCStreamConfiguration()
                config.capturesAudio = true
                config.excludesCurrentProcessAudio = true
                config.sampleRate = 48000
                config.channelCount = 1
                config.width = 2
                config.height = 2
                config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

                let stream = SCStream(filter: filter, configuration: config, delegate: nil)
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
                try await stream.startCapture()
                self.scStream = stream
                self.audioCaptureRunning = true
                self.hadSuccessfulCapture = true
                self.lastAudioError = ""
            } catch {
                self.audioCaptureRunning = false
                self.capturedMuseApp = false
                self.lastAudioError = "\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Local HTTP Trigger Server (:47778)

    private func startHTTPServer() {
        do {
            let params = NWParameters.tcp
            guard let nwPort = NWEndpoint.Port(rawValue: httpPort) else { return }
            let listener = try NWListener(using: params, on: nwPort)
            listener.newConnectionHandler = { [weak self] conn in
                conn.start(queue: .global(qos: .userInitiated))
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                        conn.cancel()
                        return
                    }
                    let firstLine = req.components(separatedBy: "\r\n").first ?? ""
                    let parts = firstLine.components(separatedBy: " ")
                    let path = parts.count > 1 ? parts[1] : "/"
                    // The call fields of /status are for this Mac only (see StatusAccess).
                    let callFieldsAllowed = StatusAccess.mayReadCallFields(
                        remoteIsLoopback: StatusAccess.isLoopback(conn.currentPath?.remoteEndpoint ?? conn.endpoint),
                        request: req)

                    var body = "{\"ok\":true}\n"
                    DispatchQueue.main.async {
                        if path.hasPrefix("/call/start") {
                            self.externalCallActive = true
                        } else if path.hasPrefix("/call/stop") {
                            self.externalCallActive = false
                            self.externalTalkLevel = 0
                        } else if path.hasPrefix("/call/talk") {
                            self.externalCallActive = true
                            self.externalTalkTimestamp = Date()
                            if let range = path.range(of: "level="),
                               let val = Double(path[range.upperBound...].components(separatedBy: "&").first ?? "") {
                                self.externalTalkLevel = max(0, min(1, val))
                            } else {
                                self.externalTalkLevel = 0.75
                            }
                        } else if path.hasPrefix("/status") {
                            let pre = CGPreflightScreenCaptureAccess()
                            let ax = AXIsProcessTrusted()
                            let museRun = self.isMuseAppRunning()
                            let errSafe = self.lastAudioError.replacingOccurrences(of: "\"", with: "'")
                            let extra = self.extraStatusProvider?() ?? ""
                            var callFields = ""
                            if callFieldsAllowed {
                                // Seconds since the capture last heard a voice (999 = not since launch); a number, no content
                                let sinceVoice = String(format: "%.1f", min(999.0, Date().timeIntervalSince(self.lastVoiceSpokeTime)))
                                callFields = ",\"museAudio\":\"\(self.museAudio.rawValue)\",\"callWindow\":\(self.lastCallWindowOpen),\"call\":\(self.lastCallActive),\"sinceVoice\":\(sinceVoice)"
                            }
                            body = "{\"museOnly\":\(self.museOnlyMode),\"museRunning\":\(museRun),\"preflight\":\(pre),\"axTrusted\":\(ax),\"trackingMuse\":\(self.capturedMuseApp),\"audioCapture\":\(self.audioCaptureRunning),\"manualCall\":\(self.manualCallActive),\"externalCall\":\(self.externalCallActive)\(callFields),\"err\":\"\(errSafe)\"\(extra)}\n"
                        }
                        let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                        conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in
                            conn.cancel()
                        })
                    }
                }
            }
            listener.start(queue: .global(qos: .utility))
            self.httpListener = listener
        } catch {
            // Non-fatal if port already bound
        }
    }
}

extension VoiceMonitor: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var length = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPointer) == noErr,
              let ptr = dataPointer, length >= 4 else { return }

        let floatCount = length / MemoryLayout<Float>.size
        let floatPtr = ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { $0 }
        var sumSq: Float = 0
        for i in 0..<floatCount {
            let s = floatPtr[i]
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(max(1, floatCount)))
        // Sensitive voice envelope mapping (0.005..0.11 -> 0.0..1.0) so speech pops crisply
        let normalized = max(0.0, min(1.0, Double((rms - 0.005) / 0.105)))

        DispatchQueue.main.async {
            self.rawAudioLevel = normalized
            if normalized > self.smoothAudioLevel {
                self.smoothAudioLevel = self.smoothAudioLevel * 0.25 + normalized * 0.75
            } else {
                self.smoothAudioLevel = self.smoothAudioLevel * 0.68 + normalized * 0.32
            }
            if normalized > 0.04 {
                self.lastVoiceSpokeTime = Date()
            }
        }
    }
}
