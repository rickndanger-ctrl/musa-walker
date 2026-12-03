import Foundation
import AppKit
import AVFoundation
import Speech
import ApplicationServices

/// Always-on, 100% on-device "Hey Musa" wake-word listener using Apple's Speech.framework + AVAudioEngine.
/// Automatically rolls sessions every 45s to stay active indefinitely, pauses cleanly while a Muse call is
/// in progress, and triggers Meta Muse's "Call your assistant" button on wake.
final class WakeWordListener: NSObject {
    var onWakeTriggered: (() -> Void)?
    var onStatusChange: ((_ active: Bool, _ statusText: String) -> Void)?

    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var restartTimer: Timer?
    private var watchdogTimer: Timer?

    private var userEnabled = false
    private var callInProgress = false
    private var lastTriggerTime: Date = .distantPast
    private var isListening = false
    private(set) var lastStatusText: String = "Off"
    private(set) var lastTranscript: String = ""
    private(set) var lastError: String = ""

    // Broad phonetic variants Apple Speech transcribes for "Hey Musa" / "Hey Muse"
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

    private func startWatchdog() {
        watchdogTimer?.invalidate()
        NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: audioEngine)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioConfigChange),
            name: .AVAudioEngineConfigurationChange,
            object: audioEngine
        )
        // Self-healing watchdog: if macOS sleep, mic switch, or "No speech detected" ever stalls the engine, auto-recover!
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
        NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: audioEngine)
    }

    @objc private func handleAudioConfigChange() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.userEnabled, !self.callInProgress else { return }
            if !self.audioEngine.isRunning {
                self.startListeningSession()
            }
        }
    }

    func setCallInProgress(_ inCall: Bool) {
        guard inCall != callInProgress else { return }
        callInProgress = inCall
        guard userEnabled else { return }
        if inCall {
            stopListening()
            onStatusChange?(false, "Paused (On Call)")
        } else {
            // Resume 1.5s after call ends so mic settles cleanly
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.userEnabled, !self.callInProgress else { return }
                self.startListeningSession()
            }
        }
    }

    // MARK: - Permissions

    private func requestPermissionsAndStart() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] micGranted in
            guard let self else { return }
            guard micGranted else {
                DispatchQueue.main.async {
                    self.userEnabled = false
                    self.onStatusChange?(false, "Mic Denied")
                }
                return
            }
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async {
                    guard status == .authorized else {
                        self.userEnabled = false
                        self.onStatusChange?(false, "Speech Denied")
                        return
                    }
                    if self.userEnabled && !self.callInProgress {
                        self.startListeningSession()
                    }
                }
            }
        }
    }

    // MARK: - Recognition Loop

    private func startListeningSession() {
        stopListening()
        guard userEnabled, !callInProgress else { return }
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            onStatusChange?(false, "Recognizer Unavailable")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = false
        // Low-latency short-command mode + bias recognizer strongly toward "Hey Musa"
        request.taskHint = .confirmation
        request.contextualStrings = ["Hey Musa", "Musa", "Hey Muse", "Muse", "OK Musa", "Hi Musa"]
        self.recognitionRequest = request

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            lastStatusText = "No Mic Input"
            onStatusChange?(false, lastStatusText)
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 512, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            lastError = error.localizedDescription
            lastStatusText = "Audio Engine Error"
            onStatusChange?(false, lastStatusText)
            return
        }

        isListening = true
        lastError = ""
        lastStatusText = "Listening"
        onStatusChange?(true, "Listening for \"Hey Musa\"")

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString.lowercased()
                self.lastTranscript = String(text.suffix(64))
                if self.matchesWakeWord(text) {
                    self.handleWakeDetected()
                    return
                }
            }
            if let error {
                self.lastError = error.localizedDescription
            }
            if error != nil || (result?.isFinal ?? false) {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.userEnabled && !self.callInProgress && self.isListening {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                            guard let self, self.userEnabled, !self.callInProgress else { return }
                            self.startListeningSession()
                        }
                    }
                }
            }
        }

        // Roll session cleanly every 45s before Apple's 60s limit
        restartTimer = Timer.scheduledTimer(withTimeInterval: 45.0, repeats: false) { [weak self] _ in
            guard let self, self.userEnabled, !self.callInProgress else { return }
            self.startListeningSession()
        }
    }

    private func stopListening() {
        restartTimer?.invalidate()
        restartTimer = nil
        isListening = false
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func matchesWakeWord(_ transcript: String) -> Bool {
        // Check only the tail of the rolling transcript so old words don't re-trigger
        let tail = String(transcript.suffix(48))
        return wakePhrases.contains { tail.contains($0) }
    }

    private func handleWakeDetected() {
        let now = Date()
        guard now.timeIntervalSince(lastTriggerTime) > 4.0 else { return }
        lastTriggerTime = now

        DispatchQueue.main.async {
            self.stopListening()
            NSSound(named: NSSound.Name("Tink"))?.play()
            self.onStatusChange?(true, "Starting Muse Call...")
            self.onWakeTriggered?()
            self.startMuseVoiceCall()

            // If AmbientPanel hasn't taken over after 5s, resume listening automatically
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self, self.userEnabled, !self.callInProgress, !self.isListening else { return }
                self.startListeningSession()
            }
        }
    }

    // MARK: - Trigger Meta Muse Call ("Call your assistant")

    private func startMuseVoiceCall() {
        // 1. Ensure Muse.app is running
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
            // Un-minimize Muse main window briefly if needed so Accessibility can press the call button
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

        // If AmbientPanel is already open, call is already active!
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

        // Aggressively bring Muse to the foreground across Spaces / OMAC workspaces:
        // LaunchServices openApplication + AXRaise + activate ensures OMAC switches to Muse's window cleanly.
        let museURL = URL(fileURLWithPath: "/Applications/Muse.app")
        let openCfg = NSWorkspace.OpenConfiguration()
        openCfg.activates = true
        NSWorkspace.shared.openApplication(at: museURL, configuration: openCfg, completionHandler: nil)

        for win in windows {
            AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        museApp.activate(options: [.activateAllWindows])

        // Poll cleanly until Muse is frontmost and call starts (handles OMAC workspace switches + any "Start call" confirmation!)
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

            // Success! AmbientPanel is live — tuck Muse cleanly and return Rick to his previous page once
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

            // 1. Check for any secondary confirmation button ("Start call", "Start voice call", "Join call", etc.)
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

            // 2. Click "Call your assistant" (or retry once if OMAC swallowed the first click)
            if !clickedInitial || attemptsLeft == 9 || attemptsLeft == 4 {
                for win in freshWindows {
                    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                    if let btn = self.findButton(in: win, matching: ["call your assistant"], depth: 0) {
                        self.clickElementCenter(btn)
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
        for w in wins {
            var tRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &tRef) == .success,
               (tRef as? String) == "AmbientPanel" {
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

        // Briefly drop floating stage level so Full-Screen Stage Mode never intercepts the click on Muse
        for w in NSApp.windows { w.level = .normal; w.ignoresMouseEvents = true }

        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: center, mouseButton: .left),
           let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: center, mouseButton: .left) {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        if let savedLoc, let moveBack = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: savedLoc, mouseButton: .left) {
            moveBack.post(tap: .cghidEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            for w in NSApp.windows { w.level = .floating }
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
