import Foundation
import AppKit
import AVFoundation
import Speech
import ApplicationServices

/// Rock-solid, 24/7 always-on "Hey Musa" wake-word listener.
/// Uses local Voice Activity Detection (VAD) on AVAudioEngine with a 0.45s pre-roll buffer:
/// - Zero cloud calls while quiet (never hits Apple Speech rate limits!)
/// - Transcribes short speech bursts locally via whisper-server (127.0.0.1:5194) in ~120ms
/// - Automatically falls back to on-demand Apple Speech (WAV file) on Macs without local whisper-server
final class WakeWordListener: NSObject {
    var onWakeTriggered: (() -> Void)?
    var onStatusChange: ((_ active: Bool, _ statusText: String) -> Void)?

    private let audioEngine = AVAudioEngine()
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let audioQueue = DispatchQueue(label: "musa.wake.audio")
    private var watchdogTimer: Timer?

    private var userEnabled = false
    private var callInProgress = false
    private var lastTriggerTime: Date = .distantPast
    private var isListening = false

    private(set) var lastStatusText: String = "Off"
    private(set) var lastTranscript: String = ""
    private(set) var lastError: String = ""
    private(set) var lastMicRMS: Double = 0.0
    private(set) var backendUsed: String = "idle"

    // VAD + 16kHz mono float buffer
    private let targetRate: Double = 16000.0
    private var preRoll: [Float] = []
    private let preRollMaxSamples = 7200 // 0.45s @ 16kHz
    private var captureBuf: [Float] = []
    private var inSpeech = false
    private var silenceSamples = 0
    private var speechSamples = 0
    private var transcribing = false

    private let wakePhrases = [
        "hey musa", "hey moose", "hey muse", "hey moosa",
        "hey musah", "hey mews", "hey muca", "ok musa",
        "okay musa", "hey moussa", "hey muso", "hey music",
        "hey mesa", "hey missa", "hey news", "hey mrs",
        "a musa", "hey moos", "hey moo", "hey mu",
        "hey miss", "yo musa", "hi musa", "musa"
    ]

    var isEnabled: Bool { userEnabled }
    var isActivelyListening: Bool { isListening }

    func setEnabled(_ enabled: Bool) {
        userEnabled = enabled
        if enabled {
            startWatchdog()
            requestPermissionsAndStart()
        } else {
            stopWatchdog()
            stopListening()
            lastStatusText = "Off"
            onStatusChange?(false, "Off")
        }
    }

    func setCallInProgress(_ inCall: Bool) {
        guard inCall != callInProgress else { return }
        callInProgress = inCall
        guard userEnabled else { return }
        if inCall {
            stopListening()
            lastStatusText = "Paused (On Call)"
            onStatusChange?(false, lastStatusText)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.userEnabled, !self.callInProgress else { return }
                self.startListeningSession()
            }
        }
    }

    // MARK: - Watchdog

    private func startWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            guard let self, self.userEnabled, !self.callInProgress else { return }
            if !self.isListening || !self.audioEngine.isRunning {
                self.startListeningSession()
            }
        }
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    // MARK: - Permissions

    private func requestPermissionsAndStart() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] micGranted in
            guard let self else { return }
            DispatchQueue.main.async {
                guard micGranted else {
                    self.userEnabled = false
                    self.lastStatusText = "Mic Denied"
                    self.onStatusChange?(false, self.lastStatusText)
                    return
                }
                if self.userEnabled && !self.callInProgress {
                    self.startListeningSession()
                }
            }
        }
    }

    // MARK: - Local VAD Mic Capture

    private func startListeningSession() {
        stopListening()
        guard userEnabled, !callInProgress else { return }

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            lastStatusText = "No Mic Input"
            onStatusChange?(false, lastStatusText)
            return
        }

        let inRate = format.sampleRate
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.processAudioBuffer(buffer, sampleRate: inRate)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            lastError = error.localizedDescription
            lastStatusText = "Audio Start Error"
            onStatusChange?(false, lastStatusText)
            return
        }

        isListening = true
        lastError = ""
        lastStatusText = "Listening"
        onStatusChange?(true, "Listening for \"Hey Musa\"")
    }

    private func stopListening() {
        isListening = false
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioQueue.async {
            self.preRoll.removeAll(keepingCapacity: true)
            self.captureBuf.removeAll(keepingCapacity: true)
            self.inSpeech = false
            self.silenceSamples = 0
            self.speechSamples = 0
        }
    }

    private func processAudioBuffer(_ buffer: AVAudioPCMBuffer, sampleRate: Double) {
        guard let chData = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }

        // Downsample to 16kHz mono float array + compute RMS
        let stride = max(1.0, sampleRate / targetRate)
        let outCount = Int(Double(frameCount) / stride)
        var samples = [Float](repeating: 0, count: outCount)
        let ptr = chData[0]
        var sumSq: Float = 0
        for i in 0..<outCount {
            let idx = min(frameCount - 1, Int(Double(i) * stride))
            let s = ptr[idx]
            samples[i] = s
            sumSq += s * s
        }
        let rms = Double(sqrt(sumSq / Float(max(1, outCount))))

        audioQueue.async { [weak self] in
            guard let self else { return }
            self.lastMicRMS = rms

            // Threshold 0.012 catches normal conversational voice cleanly while ignoring room hum
            let isVoice = rms > 0.012

            if !self.inSpeech {
                self.preRoll.append(contentsOf: samples)
                if self.preRoll.count > self.preRollMaxSamples {
                    self.preRoll.removeFirst(self.preRoll.count - self.preRollMaxSamples)
                }
                if isVoice && !self.transcribing {
                    self.inSpeech = true
                    self.captureBuf = self.preRoll
                    self.speechSamples = samples.count
                    self.silenceSamples = 0
                }
            } else {
                self.captureBuf.append(contentsOf: samples)
                if isVoice {
                    self.speechSamples += samples.count
                    self.silenceSamples = 0
                } else {
                    self.silenceSamples += samples.count
                }

                // Finish utterance on 0.50s trailing silence OR 2.4s max burst
                let doneBySilence = self.silenceSamples >= 8000 && self.speechSamples >= 2400
                let doneByMaxLen = self.captureBuf.count >= 38400
                if doneBySilence || doneByMaxLen {
                    let utterance = self.captureBuf
                    self.captureBuf.removeAll(keepingCapacity: true)
                    self.preRoll.removeAll(keepingCapacity: true)
                    self.inSpeech = false
                    self.silenceSamples = 0
                    self.speechSamples = 0
                    self.transcribeUtterance(utterance)
                }
            }
        }
    }

    // MARK: - Local Whisper (127.0.0.1:5194) + Apple Speech Fallback

    private func makeWavData(from samples: [Float]) -> Data {
        let numSamples = samples.count
        let dataSize = UInt32(numSamples * 2)
        let fileSize = 36 + dataSize
        var data = Data(capacity: Int(44 + dataSize))

        func appendU32(_ v: UInt32) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 4)) }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 2)) }

        data.append(contentsOf: "RIFF".utf8)
        appendU32(fileSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendU32(16)
        appendU16(1) // PCM
        appendU16(1) // mono
        appendU32(16000)
        appendU32(32000)
        appendU16(2)
        appendU16(16)
        data.append(contentsOf: "data".utf8)
        appendU32(dataSize)

        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            var i16 = Int16(clamped * 32767.0).littleEndian
            data.append(Data(bytes: &i16, count: 2))
        }
        return data
    }

    private func transcribeUtterance(_ samples: [Float]) {
        guard !transcribing, userEnabled, !callInProgress else { return }
        transcribing = true
        let wav = makeWavData(from: samples)

        // Try local whisper-server (127.0.0.1:5194) first — 100% local, ~120ms, zero rate limits!
        guard let url = URL(string: "http://127.0.0.1:5194/inference") else {
            transcribing = false
            return
        }
        let boundary = "MusaBoundary\(UUID().uuidString)"
        var req = URLRequest(url: url, timeoutInterval: 2.5)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"wake.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            if err == nil,
               let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let text = obj["text"] as? String {
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                self.audioQueue.async {
                    self.backendUsed = "whisper-local"
                    self.transcribing = false
                    if !clean.isEmpty {
                        self.lastTranscript = String(clean.suffix(64))
                        self.lastError = ""
                        if self.matchesWakeWord(clean) {
                            self.handleWakeDetected()
                        }
                    }
                }
            } else {
                // Fallback to on-demand Apple Speech (WAV file) on Macs without local whisper-server
                self.transcribeWithAppleSpeech(wav: wav)
            }
        }.resume()
    }

    private func transcribeWithAppleSpeech(wav: Data) {
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            audioQueue.async { self.transcribing = false }
            return
        }
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("musa_wake_\(UUID().uuidString).wav")
        do {
            try wav.write(to: tmpURL)
        } catch {
            audioQueue.async { self.transcribing = false }
            return
        }
        let req = SFSpeechURLRecognitionRequest(url: tmpURL)
        req.shouldReportPartialResults = false
        req.taskHint = .confirmation
        req.contextualStrings = ["Hey Musa", "Musa", "Hey Muse", "Muse"]

        recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result, result.isFinal {
                let clean = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                try? FileManager.default.removeItem(at: tmpURL)
                self.audioQueue.async {
                    self.backendUsed = "apple-speech-vad"
                    self.transcribing = false
                    if !clean.isEmpty {
                        self.lastTranscript = String(clean.suffix(64))
                        self.lastError = ""
                        if self.matchesWakeWord(clean) {
                            self.handleWakeDetected()
                        }
                    }
                }
            } else if let error {
                try? FileManager.default.removeItem(at: tmpURL)
                self.audioQueue.async {
                    self.backendUsed = "apple-speech-vad"
                    self.lastError = error.localizedDescription
                    self.transcribing = false
                }
            }
        }
    }

    private func matchesWakeWord(_ transcript: String) -> Bool {
        let stripped = transcript.replacingOccurrences(of: "[^a-z0-9 ]", with: " ", options: .regularExpression)
        return wakePhrases.contains { stripped.contains($0) }
    }

    private func handleWakeDetected() {
        let now = Date()
        guard now.timeIntervalSince(lastTriggerTime) > 4.0 else { return }
        lastTriggerTime = now

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stopListening()
            NSSound(named: NSSound.Name("Tink"))?.play()
            self.lastStatusText = "Starting Muse Call..."
            self.onStatusChange?(true, self.lastStatusText)
            self.onWakeTriggered?()
            self.startMuseVoiceCall()

            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self, self.userEnabled, !self.callInProgress, !self.isListening else { return }
                self.startListeningSession()
            }
        }
    }

    // MARK: - Trigger Meta Muse Call ("Call your assistant")

    private func startMuseVoiceCall() {
        let running = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == "com.meta.endo" || $0.localizedName?.lowercased() == "muse"
        }
        if running == nil {
            let museURL = URL(fileURLWithPath: "/Applications/Muse.app")
            NSWorkspace.shared.openApplication(at: museURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    self.pressMuseCallButton()
                }
            }
            return
        }

        if let app = running {
            if app.isHidden { app.unhide() }
            pressMuseCallButton()
        }
    }

    private func pressMuseCallButton() {
        guard AXIsProcessTrusted() else { return }
        guard let museApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.meta.endo" || $0.localizedName?.lowercased() == "muse"
        }) else { return }

        let previousApp = NSWorkspace.shared.frontmostApplication
        let axApp = AXUIElementCreateApplication(museApp.processIdentifier)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return }

        for win in windows {
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
               (titleRef as? String) == "AmbientPanel" {
                return
            }
            var minRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success,
               (minRef as? Bool) == true {
                AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
        }

        let museURL = URL(fileURLWithPath: "/Applications/Muse.app")
        let openCfg = NSWorkspace.OpenConfiguration()
        openCfg.activates = true
        NSWorkspace.shared.openApplication(at: museURL, configuration: openCfg, completionHandler: nil)

        for win in windows {
            AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        museApp.activate(options: [.activateAllWindows])

        attemptStartCallFlow(museApp: museApp, axApp: axApp, previousApp: previousApp, clickedInitial: false, attemptsLeft: 14)
    }

    private func attemptStartCallFlow(
        museApp: NSRunningApplication,
        axApp: AXUIElement,
        previousApp: NSRunningApplication?,
        clickedInitial: Bool,
        attemptsLeft: Int
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self else { return }

            if self.isAmbientPanelPresent(in: axApp) {
                var winsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
                   let wins = winsRef as? [AXUIElement] {
                    let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
                    for w in wins {
                        var tRef: CFTypeRef?
                        let title = (AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &tRef) == .success) ? (tRef as? String ?? "") : ""
                        if title == "AmbientPanel" {
                            var offPt = CGPoint(x: screen.width - 2, y: screen.height - 2)
                            if let axVal = AXValueCreate(.cgPoint, &offPt) {
                                AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, axVal)
                            }
                        }
                        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                    }
                }
                if let prev = previousApp,
                   prev.bundleIdentifier != "com.meta.endo",
                   prev.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                    prev.activate()
                }
                return
            }

            guard attemptsLeft > 0 else { return }

            if !museApp.isActive {
                museApp.activate(options: [.activateAllWindows])
                self.attemptStartCallFlow(museApp: museApp, axApp: axApp, previousApp: previousApp, clickedInitial: clickedInitial, attemptsLeft: attemptsLeft - 1)
                return
            }

            var freshRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &freshRef) == .success,
                  let freshWindows = freshRef as? [AXUIElement] else {
                self.attemptStartCallFlow(museApp: museApp, axApp: axApp, previousApp: previousApp, clickedInitial: clickedInitial, attemptsLeft: attemptsLeft - 1)
                return
            }

            for win in freshWindows {
                if let confirmBtn = self.findButton(in: win, matching: [
                    "start call", "start voice call", "start the call", "join call", "begin call"
                ], depth: 0) {
                    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                    self.clickElementCenter(confirmBtn)
                    self.attemptStartCallFlow(museApp: museApp, axApp: axApp, previousApp: previousApp, clickedInitial: true, attemptsLeft: attemptsLeft - 1)
                    return
                }
            }

            if !clickedInitial || attemptsLeft == 7 {
                for win in freshWindows {
                    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                    if let btn = self.findButton(in: win, matching: ["call your assistant"], depth: 0) {
                        // First try clean native AXPress only (never double-fire AXPress + CGEvent together!);
                        // only fall back to a paced CGEvent click on retry if AXPress didn't open the call.
                        if !clickedInitial {
                            AXUIElementPerformAction(btn, kAXPressAction as CFString)
                        } else {
                            self.clickElementCenter(btn)
                        }
                        self.attemptStartCallFlow(museApp: museApp, axApp: axApp, previousApp: previousApp, clickedInitial: true, attemptsLeft: attemptsLeft - 1)
                        return
                    }
                }
            }

            self.attemptStartCallFlow(museApp: museApp, axApp: axApp, previousApp: previousApp, clickedInitial: clickedInitial, attemptsLeft: attemptsLeft - 1)
        }
    }

    private func isAmbientPanelPresent(in axApp: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement] else { return false }
        if wins.count >= 2 { return true }
        for w in wins {
            var tRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &tRef) == .success,
               (tRef as? String) == "AmbientPanel" {
                return true
            }
            if findButton(in: w, matching: ["end call", "cancel voice call"], depth: 0) != nil {
                return true
            }
        }
        return false
    }

    private func clickElementCenter(_ el: AXUIElement) {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pVal = posRef, let sVal = sizeRef else { return }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(pVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sVal as! AXValue, .cgSize, &sz)
        let center = CGPoint(x: pt.x + sz.width * 0.5, y: pt.y + sz.height * 0.5)
        let savedLoc = CGEvent(source: nil)?.location

        for w in NSApp.windows { w.level = .normal; w.ignoresMouseEvents = true }

        // Move -> pause 30ms -> mouseDown -> pause 50ms -> mouseUp (Catalyst buttons drop 0ms clicks!)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left) {
                move.post(tap: .cghidEventTap)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: center, mouseButton: .left) {
                    down.post(tap: .cghidEventTap)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: center, mouseButton: .left) {
                        up.post(tap: .cghidEventTap)
                    }
                    if let savedLoc, let moveBack = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: savedLoc, mouseButton: .left) {
                        moveBack.post(tap: .cghidEventTap)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        for w in NSApp.windows { w.level = .floating }
                    }
                }
            }
        }
    }

    private func findButton(in element: AXUIElement, matching targets: [String], depth: Int) -> AXUIElement? {
        guard depth < 22 else { return nil }
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           (roleRef as? String) == "AXButton" {
            var titleRef: CFTypeRef?
            var descRef: CFTypeRef?
            let title = (AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success)
                ? (titleRef as? String ?? "") : ""
            let desc = (AXUIElementCopyAttributeValue(element, kAXDescriptionAttribute as CFString, &descRef) == .success)
                ? (descRef as? String ?? "") : ""
            for target in targets {
                if title.localizedCaseInsensitiveContains(target) || desc.localizedCaseInsensitiveContains(target) {
                    return element
                }
            }
        }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                if let found = findButton(in: child, matching: targets, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }
}
