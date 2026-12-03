import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = MusaConfig.loadOrCreate()
    private var window: NSWindow!
    private var stageView: MusaStageView!
    private var voiceMonitor: VoiceMonitor!
    private var fleetSync: FleetSync!

    // Menu bar
    private var statusItem: NSStatusItem!
    private var statusHeaderItem: NSMenuItem!
    private var powerToggleItem: NSMenuItem!
    private var callToggleItem: NSMenuItem!
    private var museOnlyItem: NSMenuItem!
    private var autoHideMuseItem: NSMenuItem!
    private var stageToggleItem: NSMenuItem!
    private var audioCaptureItem: NSMenuItem!

    private var autoHideNativeMuse = true
    private var lastWasEnabled = true
    private var lastWasOnCall = false
    private var savedMuseWindowPositions: [CGPoint] = []
    private var museWindowsTucked = false
    private var lastBroadcast: SyncBroadcast?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupWindow()
        setupMenuBar()
        setupHotkeys()
        setupServices()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        voiceMonitor?.stop()
        fleetSync?.stop()
    }

    /// Clicking the Musa icon in the Dock toggles Musa ON / OFF across all 3 screens!
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        togglePower()
        return false
    }

    // MARK: - Window

    private func setupWindow() {
        let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        window = NSWindow(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.ignoresMouseEvents = !config.stageMode

        stageView = MusaStageView(frame: NSRect(origin: .zero, size: screenFrame.size))
        stageView.autoresizingMask = [.width, .height]
        stageView.heightFraction = CGFloat(config.heightFraction)
        stageView.stageMode = config.stageMode
        window.contentView = stageView
        window.orderFrontRegardless()
    }

    @objc private func screenChanged() {
        guard let screenFrame = NSScreen.main?.frame else { return }
        window.setFrame(screenFrame, display: true)
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            if let iconURL = Bundle.main.url(forResource: "musa_menubar", withExtension: "png"),
               let img = NSImage(contentsOf: iconURL) {
                img.size = NSSize(width: 20, height: 20)
                img.isTemplate = false
                button.image = img
                button.toolTip = "Musa Walker — Click Dock icon or ⌘⇧H to turn On/Off"
            } else {
                button.title = "Musa"
            }
        }

        let menu = NSMenu()

        statusHeaderItem = NSMenuItem(title: "Walking • \(config.screenId)", action: nil, keyEquivalent: "")
        statusHeaderItem.isEnabled = false
        menu.addItem(statusHeaderItem)
        menu.addItem(.separator())

        powerToggleItem = NSMenuItem(title: "Turn Musa Off (⌘⇧H)", action: #selector(togglePower), keyEquivalent: "")
        powerToggleItem.target = self
        menu.addItem(powerToggleItem)

        callToggleItem = NSMenuItem(title: "Test Talk / Call Mode (⌘⇧M)", action: #selector(toggleCallMode), keyEquivalent: "")
        callToggleItem.target = self
        menu.addItem(callToggleItem)

        museOnlyItem = NSMenuItem(title: "Trigger: Muse App Only", action: #selector(toggleMuseOnly), keyEquivalent: "")
        museOnlyItem.target = self
        museOnlyItem.state = .on
        menu.addItem(museOnlyItem)

        autoHideMuseItem = NSMenuItem(title: "Auto-Tuck Native Muse Window", action: #selector(toggleAutoHideMuse), keyEquivalent: "")
        autoHideMuseItem.target = self
        autoHideMuseItem.state = .on
        menu.addItem(autoHideMuseItem)

        stageToggleItem = NSMenuItem(title: "Full-Screen Stage Mode (⌘⇧S)", action: #selector(toggleStageMode), keyEquivalent: "")
        stageToggleItem.target = self
        stageToggleItem.state = config.stageMode ? .on : .off
        menu.addItem(stageToggleItem)

        menu.addItem(.separator())

        let sizeMenu = NSMenu()
        for (label, frac) in [("Compact (30%)", 0.30), ("Medium (45%)", 0.45), ("Large (62%)", 0.62), ("Full Height (82%)", 0.82)] {
            let item = NSMenuItem(title: label, action: #selector(selectSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = frac
            if abs(config.heightFraction - frac) < 0.04 { item.state = .on }
            sizeMenu.addItem(item)
        }
        let sizeRoot = NSMenuItem(title: "Musa Size", action: nil, keyEquivalent: "")
        sizeRoot.submenu = sizeMenu
        menu.addItem(sizeRoot)

        audioCaptureItem = NSMenuItem(title: "Enable Live Lip-Sync Audio", action: #selector(enableLiveAudio), keyEquivalent: "")
        audioCaptureItem.target = self
        menu.addItem(audioCaptureItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Musa", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func setupHotkeys() {
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == [.command, .shift] else { return }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "h":
                DispatchQueue.main.async { self?.togglePower() }
            case "m":
                DispatchQueue.main.async { self?.toggleCallMode() }
            case "s":
                DispatchQueue.main.async { self?.toggleStageMode() }
            default:
                break
            }
        }
    }

    // MARK: - Services

    private func setupServices() {
        fleetSync = FleetSync(config: config) { [weak self] in
            Double(self?.window.frame.width ?? NSScreen.main?.frame.width ?? 1440)
        }
        fleetSync.onBroadcast = { [weak self] broadcast in
            guard let self else { return }
            self.lastBroadcast = broadcast
            self.stageView.applySync(broadcast: broadcast, myScreenId: self.config.screenId)
            self.window.ignoresMouseEvents = !self.config.stageMode || !broadcast.isEnabled
            self.handleNativeMuseVisibility(broadcast)
            self.refreshMenuStatus(broadcast)
        }
        fleetSync.start()

        voiceMonitor = VoiceMonitor(httpPort: config.httpPort)
        voiceMonitor.onStateChange = { [weak self] callActive, talkLevel, _ in
            self?.fleetSync.updateLocalCall(active: callActive, talkLevel: talkLevel)
            if let self {
                self.audioCaptureItem.state = self.voiceMonitor.isAudioCaptureActive ? .on : .off
            }
        }
        voiceMonitor.start()
    }

    private func refreshMenuStatus(_ b: SyncBroadcast) {
        let screenNames = b.activeScreens.map { $0.screenId }.joined(separator: " → ")
        statusItem.button?.alphaValue = b.isEnabled ? 1.0 : 0.40
        powerToggleItem.title = b.isEnabled ? "Turn Musa Off (⌘⇧H)" : "Turn Musa On (⌘⇧H)"

        if !b.isEnabled {
            statusHeaderItem.title = "Off (Hidden) • \(screenNames)"
            return
        }
        switch b.mode {
        case .walking:
            statusHeaderItem.title = "Skipping • \(screenNames)"
        case .activity:
            statusHeaderItem.title = "Break: \(b.activity.rawValue) • \(screenNames)"
        case .listening:
            statusHeaderItem.title = "On Call (Listening) • \(b.activeCallScreen ?? config.screenId)"
        case .talking:
            statusHeaderItem.title = "On Call (Talking) • \(b.activeCallScreen ?? config.screenId)"
        }
    }

    // MARK: - Actions

    @objc private func togglePower() {
        fleetSync.toggleEnabled()
    }

    @objc private func toggleCallMode() {
        voiceMonitor.toggleManualCall()
        callToggleItem.state = voiceMonitor.isManualCallActive ? .on : .off
    }

    @objc private func toggleMuseOnly() {
        voiceMonitor.museOnlyMode.toggle()
        museOnlyItem.state = voiceMonitor.museOnlyMode ? .on : .off
    }

    @objc private func toggleAutoHideMuse() {
        autoHideNativeMuse.toggle()
        autoHideMuseItem.state = autoHideNativeMuse ? .on : .off
        if autoHideNativeMuse && !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
        }
        if autoHideNativeMuse && (lastBroadcast?.isEnabled ?? true) {
            tuckNativeMuseWindows(true)
        } else if !autoHideNativeMuse {
            tuckNativeMuseWindows(false)
        }
    }

    private func handleNativeMuseVisibility(_ b: SyncBroadcast) {
        let onCallHere = (b.mode == .listening || b.mode == .talking) && (b.activeCallScreen == config.screenId)
        if autoHideNativeMuse {
            // Tuck native Muse windows off-screen (WITHOUT hiding/suspending the app, so the call never drops!)
            if b.isEnabled && !lastWasOnCall && onCallHere {
                tuckNativeMuseWindows(true)
            } else if lastWasEnabled && !b.isEnabled {
                tuckNativeMuseWindows(false)
            } else if lastWasOnCall && !onCallHere && museWindowsTucked {
                // Keep tucked while Musa is still active, or restore only when Musa is turned Off
            }
        }
        lastWasEnabled = b.isEnabled
        lastWasOnCall = onCallHere
    }

    /// Slides ALL Muse.app windows (including the small floating call screen) off to the bottom-right corner
    /// without calling app.hide() — keeps iOS/Catalyst Muse 100% active so live voice calls NEVER drop!
    private func tuckNativeMuseWindows(_ tuck: Bool) {
        guard AXIsProcessTrusted() else { return }
        guard let museApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.meta.endo" || $0.localizedName?.lowercased() == "muse"
        }) else { return }

        // Always make sure Muse.app itself is NOT hidden (hiding can drop Catalyst voice calls)
        if museApp.isHidden { museApp.unhide() }

        let axApp = AXUIElementCreateApplication(museApp.processIdentifier)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else { return }

        let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)

        if tuck {
            if !museWindowsTucked {
                savedMuseWindowPositions = windows.map { win in
                    var posRef: CFTypeRef?
                    var pt = CGPoint(x: 24, y: 54)
                    if AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
                       let val = posRef {
                        AXValueGetValue(val as! AXValue, .cgPoint, &pt)
                    }
                    return pt
                }
            }
            // Tuck every Muse window (main + small call popup) to bottom-right off-screen sliver
            var offPt = CGPoint(x: screen.width - 4, y: screen.height - 4)
            if let axVal = AXValueCreate(.cgPoint, &offPt) {
                for win in windows {
                    AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, axVal)
                }
            }
            museWindowsTucked = true
        } else if museWindowsTucked {
            for (idx, win) in windows.enumerated() {
                var restorePt = idx < savedMuseWindowPositions.count ? savedMuseWindowPositions[idx] : CGPoint(x: 24, y: 54)
                if let axVal = AXValueCreate(.cgPoint, &restorePt) {
                    AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, axVal)
                }
            }
            museWindowsTucked = false
        }
    }

    @objc private func toggleStageMode() {
        config.stageMode.toggle()
        config.save()
        stageView.stageMode = config.stageMode
        let enabled = lastBroadcast?.isEnabled ?? true
        window.ignoresMouseEvents = !config.stageMode || !enabled
        stageToggleItem.state = config.stageMode ? .on : .off
    }

    @objc private func selectSize(_ sender: NSMenuItem) {
        guard let frac = sender.representedObject as? Double else { return }
        config.heightFraction = frac
        config.save()
        stageView.heightFraction = CGFloat(frac)
        if let menu = sender.menu {
            for item in menu.items { item.state = (item == sender) ? .on : .off }
        }
    }

    @objc private func enableLiveAudio() {
        voiceMonitor.requestSystemAudioCapture()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
