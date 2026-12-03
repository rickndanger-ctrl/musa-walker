import AppKit
import QuartzCore

/// 60fps CoreAnimation articulated puppet renderer for Rick's exact Musa character.
/// Pure prop-free plush animations:
/// - Chill, natural speaking style tuned to native Meta Muse
/// - Funny skipping stroll across Mini 1 -> Mini 2 -> MacBook Neo
/// - 10 expressive prop-free idle gestures during pauses (wave, double-wave, stretch, shrug,
///   groove dance, jumping jacks, squats, look-around, vibing head-nod, watch-check)
final class MusaStageView: NSView {
    private let artW: CGFloat = 534.0
    private let artH: CGFloat = 866.0

    // Stage layers
    private let backdropLayer = CALayer()
    private let floorLineLayer = CALayer()
    private let shadowLayer = CALayer()
    private let rootLayer = CALayer()

    // Articulated Musa puppet layers
    private let bodyRig = CALayer()
    private let legLeftLayer = CALayer()
    private let legRightLayer = CALayer()
    private let armLeftLayer = CALayer()
    private let armRightLayer = CALayer()
    private let torsoLayer = CALayer()
    private let headLayer = CALayer()

    // Facial overlays attached to headLayer
    private let leftEyelidLayer = CALayer()
    private let rightEyelidLayer = CALayer()
    private let leftSquintLayer = CALayer()
    private let rightSquintLayer = CALayer()
    private let mouthBgLayer = CAShapeLayer()
    private let mouthTongueLayer = CAShapeLayer()
    private let statusBadgeLayer = CATextLayer()

    // Live animation state
    private var targetLocalX: CGFloat = 300
    private var currentLocalX: CGFloat = 300
    private var direction: CGFloat = 1.0
    private var currentMode: MusaMode = .walking
    private var currentActivity: MusaActivity = .none
    private var activityProgress: CGFloat = 0.0
    private var targetTalkLevel: CGFloat = 0.0
    private var smoothTalkLevel: CGFloat = 0.0
    private var walkPhase: CGFloat = 0.0
    private var isVisibleOnThisScreen = true
    private var lastSyncAt: Date = Date()

    // Micro-animations
    private var animTimer: Timer?
    private var lastFrameTimestamp: CFTimeInterval = CACurrentMediaTime()
    private var elapsed: CGFloat = 0.0
    private var nextBlinkTime: CGFloat = 3.2
    private var blinkProgress: CGFloat = 0.0
    private var isBlinking = false
    private var scaleBoost: CGFloat = 1.0
    private var syllablePhase: CGFloat = 0.0

    var heightFraction: CGFloat = 0.45 {
        didSet { updateRigLayout() }
    }
    var stageMode: Bool = false {
        didSet { updateBackdrop() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupLayers()
        startAnimLoop()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        animTimer?.invalidate()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        floorLineLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 90)
        updateRigLayout()
        CATransaction.commit()
    }

    // MARK: - Setup

    private func loadPartImage(_ name: String) -> CGImage? {
        if let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "parts"),
           let img = NSImage(contentsOf: url) {
            return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        let fallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("assets/parts/\(name).png")
        if let img = NSImage(contentsOf: fallback) {
            return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return nil
    }

    private func setupLayers() {
        guard let host = self.layer else { return }
        host.backgroundColor = NSColor.clear.cgColor

        backdropLayer.backgroundColor = NSColor(calibratedRed: 0.075, green: 0.078, blue: 0.09, alpha: 1.0).cgColor
        backdropLayer.isHidden = true
        host.addSublayer(backdropLayer)

        floorLineLayer.backgroundColor = NSColor(calibratedRed: 0.11, green: 0.115, blue: 0.13, alpha: 1.0).cgColor
        floorLineLayer.isHidden = true
        host.addSublayer(floorLineLayer)

        shadowLayer.backgroundColor = NSColor(calibratedWhite: 0.0, alpha: 0.34).cgColor
        shadowLayer.cornerRadius = 18
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.55
        shadowLayer.shadowRadius = 16
        shadowLayer.shadowOffset = .zero
        host.addSublayer(shadowLayer)

        host.addSublayer(rootLayer)
        rootLayer.addSublayer(bodyRig)

        func configurePart(_ layer: CALayer, name: String, anchorPx: CGPoint) {
            layer.contents = loadPartImage(name)
            layer.contentsGravity = .resizeAspect
            layer.magnificationFilter = .linear
            layer.minificationFilter = .trilinear
            layer.anchorPoint = CGPoint(x: anchorPx.x / artW, y: 1.0 - (anchorPx.y / artH))
        }

        configurePart(legLeftLayer, name: "part_leg_left", anchorPx: CGPoint(x: 205, y: 668))
        configurePart(legRightLayer, name: "part_leg_right", anchorPx: CGPoint(x: 332, y: 668))
        configurePart(armLeftLayer, name: "part_arm_left", anchorPx: CGPoint(x: 132, y: 440))
        configurePart(armRightLayer, name: "part_arm_right", anchorPx: CGPoint(x: 405, y: 440))
        configurePart(torsoLayer, name: "part_torso", anchorPx: CGPoint(x: 267, y: 620))
        configurePart(headLayer, name: "part_head", anchorPx: CGPoint(x: 278, y: 418))

        bodyRig.addSublayer(legLeftLayer)
        bodyRig.addSublayer(legRightLayer)
        bodyRig.addSublayer(armLeftLayer)
        bodyRig.addSublayer(armRightLayer)
        bodyRig.addSublayer(torsoLayer)
        bodyRig.addSublayer(headLayer)

        let skinColor = NSColor(calibratedRed: 241.0/255.0, green: 213.0/255.0, blue: 185.0/255.0, alpha: 1.0).cgColor
        for eyelid in [leftEyelidLayer, rightEyelidLayer, leftSquintLayer, rightSquintLayer] {
            eyelid.backgroundColor = skinColor
            eyelid.opacity = 0
            headLayer.addSublayer(eyelid)
        }

        mouthBgLayer.fillColor = NSColor(calibratedRed: 0.21, green: 0.08, blue: 0.075, alpha: 1.0).cgColor
        mouthBgLayer.strokeColor = NSColor(calibratedRed: 0.14, green: 0.06, blue: 0.055, alpha: 1.0).cgColor
        mouthBgLayer.lineWidth = 1.5
        mouthBgLayer.lineCap = .round
        mouthBgLayer.lineJoin = .round
        headLayer.addSublayer(mouthBgLayer)

        mouthTongueLayer.fillColor = NSColor(calibratedRed: 0.72, green: 0.30, blue: 0.30, alpha: 0.92).cgColor
        headLayer.addSublayer(mouthTongueLayer)

        statusBadgeLayer.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        statusBadgeLayer.fontSize = 12
        statusBadgeLayer.alignmentMode = .center
        statusBadgeLayer.foregroundColor = NSColor(calibratedWhite: 0.96, alpha: 1.0).cgColor
        statusBadgeLayer.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.12, blue: 0.14, alpha: 0.85).cgColor
        statusBadgeLayer.cornerRadius = 10
        statusBadgeLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        statusBadgeLayer.isHidden = true
        rootLayer.addSublayer(statusBadgeLayer)

        updateBackdrop()
        updateRigLayout()
    }

    private func updateBackdrop() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.isHidden = !stageMode
        floorLineLayer.isHidden = !stageMode
        updateRigLayout()
        CATransaction.commit()
    }

    private func currentMusaSize() -> CGSize {
        let frac: CGFloat = stageMode ? 0.76 : heightFraction
        let h = max(180, bounds.height * frac)
        let w = h * (artW / artH)
        return CGSize(width: w, height: h)
    }

    private func updateRigLayout() {
        let size = currentMusaSize()
        let sx = size.width / artW
        let sy = size.height / artH

        bodyRig.bounds = CGRect(origin: .zero, size: size)
        bodyRig.anchorPoint = CGPoint(x: 0.5, y: 0.0)
        bodyRig.position = .zero

        func layoutPart(_ layer: CALayer, anchorPx: CGPoint) {
            layer.bounds = CGRect(origin: .zero, size: size)
            layer.position = CGPoint(x: anchorPx.x * sx, y: size.height - anchorPx.y * sy)
        }

        layoutPart(legLeftLayer, anchorPx: CGPoint(x: 205, y: 668))
        layoutPart(legRightLayer, anchorPx: CGPoint(x: 332, y: 668))
        layoutPart(armLeftLayer, anchorPx: CGPoint(x: 132, y: 440))
        layoutPart(armRightLayer, anchorPx: CGPoint(x: 405, y: 440))
        layoutPart(torsoLayer, anchorPx: CGPoint(x: 267, y: 620))
        layoutPart(headLayer, anchorPx: CGPoint(x: 278, y: 418))

        let eyeW = 26 * sx
        let eyeH = 29 * sy
        leftEyelidLayer.frame = CGRect(x: 231 * sx - eyeW/2, y: size.height - 291 * sy - eyeH/2, width: eyeW, height: eyeH)
        rightEyelidLayer.frame = CGRect(x: 339 * sx - eyeW/2, y: size.height - 296 * sy - eyeH/2, width: eyeW, height: eyeH)
        leftEyelidLayer.cornerRadius = eyeW * 0.45
        rightEyelidLayer.cornerRadius = eyeW * 0.45

        let sqW = 28 * sx
        let sqH = 12 * sy
        leftSquintLayer.frame = CGRect(x: 231 * sx - sqW/2, y: size.height - 304 * sy - sqH/2, width: sqW, height: sqH)
        rightSquintLayer.frame = CGRect(x: 339 * sx - sqW/2, y: size.height - 309 * sy - sqH/2, width: sqW, height: sqH)
        leftSquintLayer.cornerRadius = sqW * 0.45
        rightSquintLayer.cornerRadius = sqW * 0.45

        shadowLayer.bounds = CGRect(x: 0, y: 0, width: size.width * 0.62, height: max(14, size.height * 0.045))
        shadowLayer.cornerRadius = shadowLayer.bounds.height * 0.5

        statusBadgeLayer.frame = CGRect(x: -54, y: size.height + 6, width: 108, height: 22)
    }

    // MARK: - External State Update from FleetSync

    func applySync(broadcast: SyncBroadcast, myScreenId: String) {
        let mySlot = broadcast.activeScreens.first(where: { $0.screenId == myScreenId })
            ?? ScreenSlot(screenId: myScreenId, width: Double(bounds.width), offsetX: 0)

        let localX = CGFloat(broadcast.globalX - mySlot.offsetX)
        let size = currentMusaSize()
        let margin = size.width * 0.75

        lastSyncAt = Date()
        isVisibleOnThisScreen = broadcast.isEnabled && (localX >= -margin && localX <= bounds.width + margin)
        backdropLayer.isHidden = !stageMode || !broadcast.isEnabled
        floorLineLayer.isHidden = !stageMode || !broadcast.isEnabled
        targetLocalX = localX
        direction = CGFloat(broadcast.direction)

        currentMode = broadcast.mode
        currentActivity = broadcast.activity
        activityProgress = CGFloat(broadcast.activityProgress)
        targetTalkLevel = CGFloat(broadcast.talkLevel)
        walkPhase = CGFloat(broadcast.walkPhase)

        if abs(currentLocalX - targetLocalX) > bounds.width * 0.85 {
            currentLocalX = targetLocalX
        }
    }

    // MARK: - 60fps Animation Loop

    private func startAnimLoop() {
        lastFrameTimestamp = CACurrentMediaTime()
        animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CACurrentMediaTime()
            let dt = CGFloat(min(0.05, max(0.001, now - self.lastFrameTimestamp)))
            self.lastFrameTimestamp = now
            self.stepFrame(dt: dt)
        }
    }

    private func stepFrame(dt: CGFloat) {
        elapsed += dt

        currentLocalX += (targetLocalX - currentLocalX) * min(1.0, dt * 18.0)
        smoothTalkLevel += (targetTalkLevel - smoothTalkLevel) * min(1.0, dt * 16.0)

        if currentMode == .talking {
            syllablePhase += dt * (8.5 + smoothTalkLevel * 4.5)
        }

        let desiredScale: CGFloat = (currentMode == .listening || currentMode == .talking) ? 1.08 : 1.0
        scaleBoost += (desiredScale - scaleBoost) * min(1.0, dt * 5.5)

        if !isBlinking && elapsed >= nextBlinkTime {
            isBlinking = true
            blinkProgress = 0
        }
        var eyelidOpacity: Float = 0.0
        if isBlinking {
            blinkProgress += dt / 0.13
            if blinkProgress >= 1.0 {
                isBlinking = false
                nextBlinkTime = elapsed + CGFloat.random(in: 2.8...5.5)
                eyelidOpacity = 0.0
            } else {
                eyelidOpacity = Float(sin(blinkProgress * .pi))
            }
        }

        let size = currentMusaSize()
        let groundY: CGFloat = stageMode ? 52.0 : 12.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Never leave a frozen ghost Musa on screen if Tailscale/conductor sync drops for > 2s
        let staleSync = Date().timeIntervalSince(lastSyncAt) > 2.0
        let shouldShow = isVisibleOnThisScreen && !staleSync
        rootLayer.isHidden = !shouldShow
        shadowLayer.isHidden = !shouldShow
        guard shouldShow else {
            CATransaction.commit()
            return
        }

        var legLAngle: CGFloat = 0
        var legRAngle: CGFloat = 0
        var legLLift: CGFloat = 0
        var legRLift: CGFloat = 0
        var armLAngle: CGFloat = 0
        var armRAngle: CGFloat = 0
        var bodyBounce: CGFloat = 0
        var bodyTilt: CGFloat = 0
        var headTilt: CGFloat = 0
        var headBob: CGFloat = 0
        var squashX: CGFloat = 1.0
        var squashY: CGFloat = 1.0
        var mouthOpen: CGFloat = 0.0
        var mouthRoundness: CGFloat = 0.0
        var happySquint: Float = 0.0

        let breathe = sin(elapsed * 2.1)
        // Smooth fade-in / fade-out envelope (0->1->0) for gesture transitions
        let env = sin(min(1.0, max(0.0, activityProgress)) * .pi)
        let smoothEnv = min(1.0, env * 2.6)

        switch currentMode {
        case .walking:
            // Sweet-spot 78-BPM West Coast C-Walk locked to real wall-clock time across all 3 Macs!
            let bpm: CGFloat = 78.0
            let beatPos = elapsed * (bpm / 60.0) * 2.0 // eighth-note grid
            let phase8 = beatPos.truncatingRemainder(dividingBy: 8.0)
            let snap = { (x: CGFloat) -> CGFloat in
                let s = sin(x)
                return (s >= 0 ? 1 : -1) * pow(abs(s), 0.55)
            }
            let microHop = pow(abs(sin(beatPos * .pi)), 1.6)

            if phase8 < 2.0 {
                // Counts 1-2: Sharp V-Step (sneakers snap wide V-out -> sharp V-in)
                let v = snap(phase8 * .pi)
                legLAngle = -0.36 * v
                legRAngle = 0.36 * v
                legLLift = microHop * size.height * 0.032
                legRLift = microHop * size.height * 0.032
                armLAngle = -0.18 - 0.28 * abs(v)
                armRAngle = 0.18 + 0.28 * abs(v)
                bodyTilt = 0.055 * v
            } else if phase8 < 5.0 {
                // Counts 3-5: Alternating Heel-Toe Cross Shuffle
                let alt = snap((phase8 - 2.0) * .pi)
                legLAngle = alt * 0.42
                legRAngle = -alt * 0.34
                legLLift = max(0, alt) * size.height * 0.052
                legRLift = max(0, -alt) * size.height * 0.052
                armLAngle = -0.22 - max(0, -alt) * 0.36 + max(0, alt) * 0.14
                armRAngle = 0.22 + max(0, alt) * 0.36 - max(0, -alt) * 0.14
                bodyTilt = -alt * 0.11 - direction * 0.05
            } else if phase8 < 7.0 {
                // Counts 6-7: Double-Time Heel-Toe Side Shuffle Glide
                let dbl = snap((phase8 - 5.0) * .pi * 2.0)
                legLAngle = dbl * 0.32
                legRAngle = dbl * 0.28
                legLLift = max(0, dbl) * size.height * 0.040
                legRLift = max(0, -dbl) * size.height * 0.040
                armLAngle = -0.32 + dbl * 0.22
                armRAngle = 0.32 + dbl * 0.22
                bodyTilt = -direction * 0.10 + dbl * 0.06
            } else {
                // Count 8: Low-slung swagger dip & confident head nod
                let dip = sin((phase8 - 7.0) * .pi)
                legLAngle = -0.26 * dip
                legRAngle = 0.26 * dip
                armLAngle = -0.44 * dip
                armRAngle = 0.44 * dip
                bodyTilt = -direction * 0.08 * dip
                squashX = 1.0 + dip * 0.075
                squashY = 1.0 - dip * 0.085
            }

            bodyBounce = microHop * size.height * 0.024
            headTilt = -bodyTilt * 0.65
            headBob = max(0, -sin(beatPos * .pi)) * size.height * 0.015
            happySquint = 0.25
            mouthOpen = 0.18
            statusBadgeLayer.isHidden = true

        case .activity:
            // Pure, clean, prop-free body & hand gestures (no floating text badges!)
            statusBadgeLayer.isHidden = true

            switch currentActivity {
            case .cWalk:
                // Authentic 8-count 94-BPM West Coast C-Walk (V-Step -> Cross Shuffle -> Heel-Toe Glide -> Low Dip)
                // Sharp staccato easing so sneakers & hands snap crisply on the beat instead of mushy sine waves!
                let bpm: CGFloat = 94.0
                let beatPos = elapsed * (bpm / 60.0) * 2.0 // eighth-note grid
                let phase8 = beatPos.truncatingRemainder(dividingBy: 8.0)
                let snap = { (x: CGFloat) -> CGFloat in
                    let s = sin(x)
                    return (s >= 0 ? 1 : -1) * pow(abs(s), 0.55)
                }

                // Micro-hop right on each eighth-note foot pivot
                let microHop = pow(abs(sin(beatPos * .pi)), 1.6) * smoothEnv

                if phase8 < 2.0 {
                    // Counts 1-2: Crisp V-Step (sneakers snap wide V-out -> sharp V-in!)
                    let v = snap(phase8 * .pi)
                    legLAngle = (-0.36 * v) * smoothEnv
                    legRAngle = (0.36 * v) * smoothEnv
                    legLLift = microHop * size.height * 0.032
                    legRLift = microHop * size.height * 0.032
                    // Hands pump low at waist/hip opposite the V-step
                    armLAngle = (-0.18 - 0.28 * abs(v)) * smoothEnv
                    armRAngle = (0.18 + 0.28 * abs(v)) * smoothEnv
                    bodyTilt = (0.055 * v) * smoothEnv
                } else if phase8 < 5.0 {
                    // Counts 3-5: Alternating Heel-Toe Cross Shuffle (one foot lifts & crosses sharp while the other pivots)
                    let alt = snap((phase8 - 2.0) * .pi)
                    legLAngle = (alt * 0.42) * smoothEnv
                    legRAngle = (-alt * 0.34) * smoothEnv
                    legLLift = max(0, alt) * size.height * 0.052 * smoothEnv
                    legRLift = max(0, -alt) * size.height * 0.052 * smoothEnv
                    // Staccato low West Coast hand pumps alternating with the cross-step
                    armLAngle = (-0.22 - max(0, -alt) * 0.36 + max(0, alt) * 0.14) * smoothEnv
                    armRAngle = (0.22 + max(0, alt) * 0.36 - max(0, -alt) * 0.14) * smoothEnv
                    bodyTilt = (-alt * 0.11 - direction * 0.05) * smoothEnv
                } else if phase8 < 7.0 {
                    // Counts 6-7: Double-Time Heel-Toe Side Shuffle Glide
                    let dbl = snap((phase8 - 5.0) * .pi * 2.0)
                    legLAngle = (dbl * 0.32) * smoothEnv
                    legRAngle = (dbl * 0.28) * smoothEnv
                    legLLift = max(0, dbl) * size.height * 0.040 * smoothEnv
                    legRLift = max(0, -dbl) * size.height * 0.040 * smoothEnv
                    armLAngle = (-0.32 + dbl * 0.22) * smoothEnv
                    armRAngle = (0.32 + dbl * 0.22) * smoothEnv
                    bodyTilt = (-direction * 0.10 + dbl * 0.06) * smoothEnv
                } else {
                    // Count 8: Low-slung swagger dip & confident head nod
                    let dip = sin((phase8 - 7.0) * .pi) * smoothEnv
                    legLAngle = -0.26 * dip
                    legRAngle = 0.26 * dip
                    armLAngle = -0.44 * dip
                    armRAngle = 0.44 * dip
                    bodyTilt = (-direction * 0.08) * dip
                    squashX = 1.0 + dip * 0.075
                    squashY = 1.0 - dip * 0.085
                }

                bodyBounce = microHop * size.height * 0.024
                headTilt = (-bodyTilt * 0.65) * smoothEnv
                headBob = max(0, -sin(beatPos * .pi)) * size.height * 0.015 * smoothEnv
                happySquint = Float(0.32 * smoothEnv)
                mouthOpen = 0.20

            case .dustShoes:
                // Iconic C-Walk sneaker dust-off: bends down, brushes off left New Balance twice, then right New Balance twice!
                if activityProgress < 0.48 {
                    let t = activityProgress / 0.48
                    let bend = sin(t * .pi)
                    let brush = sin(t * .pi * 5.0) // 2.5 crisp brush swipes across shoe
                    squashX = 1.0 + bend * 0.065
                    squashY = 1.0 - bend * 0.14
                    bodyTilt = -0.18 * bend
                    headTilt = 0.22 * bend
                    legLLift = bend * size.height * 0.042
                    legLAngle = 0.18 * bend
                    // Reach down and swipe across left sneaker
                    armLAngle = (0.35 + brush * 0.28) * bend
                    armRAngle = (-0.52 + brush * 0.26) * bend
                    mouthOpen = 0.16
                } else if activityProgress < 0.96 {
                    let t = (activityProgress - 0.48) / 0.48
                    let bend = sin(t * .pi)
                    let brush = sin(t * .pi * 5.0)
                    squashX = 1.0 + bend * 0.065
                    squashY = 1.0 - bend * 0.14
                    bodyTilt = 0.18 * bend
                    headTilt = -0.22 * bend
                    legRLift = bend * size.height * 0.042
                    legRAngle = -0.18 * bend
                    // Reach down and swipe across right sneaker
                    armRAngle = (-0.35 - brush * 0.28) * bend
                    armLAngle = (0.52 - brush * 0.26) * bend
                    mouthOpen = 0.16
                } else {
                    // Stand tall with confident nod
                    happySquint = 0.45
                    mouthOpen = 0.24
                }

            case .wave:
                // Friendly watch-hand wave + warm smile
                armRAngle = (0.85 + sin(elapsed * 14.0) * 0.22) * smoothEnv
                armLAngle = -0.06 * smoothEnv
                headTilt = -0.09 * smoothEnv
                bodyBounce = breathe * size.height * 0.005
                happySquint = Float(0.55 * smoothEnv)
                mouthOpen = 0.30 * smoothEnv + 0.12

            case .doubleWave:
                // Big enthusiastic two-handed wave + joyful little hops!
                let hop = abs(sin(elapsed * 7.5)) * smoothEnv
                armLAngle = (-0.92 - sin(elapsed * 14.0) * 0.22) * smoothEnv
                armRAngle = (0.92 + sin(elapsed * 14.0) * 0.22) * smoothEnv
                bodyBounce = hop * size.height * 0.026
                headTilt = sin(elapsed * 7.5) * 0.07 * smoothEnv
                happySquint = Float(0.65 * smoothEnv)
                mouthOpen = 0.36 * smoothEnv + 0.12

            case .stretch:
                // Cozy overhead stretch + big yawn/smile + relax
                let s = sin(activityProgress * .pi)
                armLAngle = -1.35 * s
                armRAngle = 1.35 * s
                squashX = 1.0 - s * 0.045
                squashY = 1.0 + s * 0.065
                headTilt = -0.06 * s
                headBob = s * size.height * 0.014
                happySquint = Float(0.50 * s)
                mouthOpen = 0.44 * s + 0.10
                mouthRoundness = 0.80

            case .shrug:
                // Playful "what's up?" shoulder shrug
                let sh = sin(min(1.0, activityProgress * 1.15) * .pi)
                armLAngle = -0.58 * sh
                armRAngle = 0.58 * sh
                headTilt = 0.14 * sh
                headBob = -0.008 * size.height * sh
                squashX = 1.0 + sh * 0.03
                squashY = 1.0 - sh * 0.025
                mouthOpen = 0.16

            case .bounceDance:
                // Happy groove / shoulder-shimmy rhythm dance!
                let beat = sin(elapsed * 8.2)
                let hop = abs(sin(elapsed * 8.2)) * smoothEnv
                bodyTilt = beat * 0.085 * smoothEnv
                headTilt = -beat * 0.10 * smoothEnv
                bodyBounce = hop * size.height * 0.024
                armLAngle = (-0.35 + beat * 0.32) * smoothEnv
                armRAngle = (0.35 + beat * 0.32) * smoothEnv
                legLAngle = beat * 0.08 * smoothEnv
                legRAngle = -beat * 0.08 * smoothEnv
                happySquint = Float(0.45 * smoothEnv)
                mouthOpen = 0.26 * smoothEnv + 0.12

            case .calisthenics:
                // Crisp jumping jacks!
                let jack = (0.5 - 0.5 * cos(elapsed * 9.2)) * smoothEnv
                armLAngle = -0.15 - jack * 1.38
                armRAngle = 0.15 + jack * 1.38
                legLAngle = jack * 0.22
                legRAngle = -jack * 0.22
                bodyBounce = jack * size.height * 0.052
                squashX = 1.0 - jack * 0.028
                squashY = 1.0 + jack * 0.034
                headBob = jack * size.height * 0.010
                mouthOpen = 0.18 + jack * 0.12

            case .squats:
                // Smooth bodyweight squats (3 reps!)
                let dip = (0.5 - 0.5 * cos(activityProgress * .pi * 6.0)) * smoothEnv
                squashX = 1.0 + dip * 0.075
                squashY = 1.0 - dip * 0.12
                armLAngle = -0.55 * dip
                armRAngle = 0.55 * dip
                legLAngle = 0.14 * dip
                legRAngle = -0.14 * dip
                headTilt = 0.04 * dip
                happySquint = Float(0.35 * dip)
                mouthOpen = 0.14 + dip * 0.16

            case .lookAround:
                // Curious look left -> right -> friendly head tilt
                let pan = sin(activityProgress * .pi * 2.0)
                headTilt = pan * 0.14 * smoothEnv
                bodyTilt = pan * 0.035 * smoothEnv
                armLAngle = -0.05 + pan * 0.06
                armRAngle = 0.05 + pan * 0.06
                bodyBounce = breathe * size.height * 0.004
                mouthOpen = 0.12

            case .nodAlong:
                // Chill vibing head-nod with subtle foot tap
                let groove = sin(elapsed * 6.5) * smoothEnv
                headBob = max(0, groove) * size.height * 0.018
                headTilt = sin(elapsed * 3.25) * 0.065 * smoothEnv
                armLAngle = -0.10 + groove * 0.08
                armRAngle = 0.10 - groove * 0.08
                legRLift = max(0, groove) * size.height * 0.014
                happySquint = Float(0.30 * smoothEnv)
                mouthOpen = 0.20

            case .watchCheck, .none:
                // Lifts watch wrist, tilts head to check time, nods
                armRAngle = -0.56 * smoothEnv
                armLAngle = -0.05
                headTilt = 0.11 * smoothEnv
                bodyBounce = breathe * size.height * 0.004
                mouthOpen = 0.12
            }

        case .listening:
            bodyBounce = breathe * size.height * 0.003
            headTilt = sin(elapsed * 0.55) * 0.045 + 0.02
            armLAngle = -0.03 + breathe * 0.015
            armRAngle = 0.03 - breathe * 0.015
            squashX = 1.0 - breathe * 0.004
            squashY = 1.0 + breathe * 0.004
            mouthOpen = 0.12
            statusBadgeLayer.isHidden = false
            statusBadgeLayer.string = "Listening"

        case .talking:
            let lvl = smoothTalkLevel
            let chatter = 0.78 + 0.22 * sin(syllablePhase)
            let activeOpen = max(0.14, min(0.72, lvl * 0.85 * chatter))
            mouthOpen = activeOpen
            mouthRoundness = max(0, min(1, 0.5 + 0.5 * sin(syllablePhase * 0.38)))

            bodyBounce = (breathe * 0.003 + activeOpen * 0.005) * size.height
            bodyTilt = sin(elapsed * 1.9) * 0.014 * (0.3 + lvl)
            headTilt = sin(elapsed * 2.4) * 0.045 * (0.35 + lvl)
            headBob = activeOpen * size.height * 0.006

            armLAngle = -0.04 - lvl * 0.13 - sin(elapsed * 3.8) * 0.03 * lvl
            armRAngle = 0.04 + lvl * 0.14 + cos(elapsed * 3.4) * 0.03 * lvl

            squashX = 1.0 + activeOpen * 0.010
            squashY = 1.0 - activeOpen * 0.006 + activeOpen * 0.012
            happySquint = Float(max(0, min(0.35, (lvl - 0.55) * 0.8)))

            statusBadgeLayer.isHidden = false
            statusBadgeLayer.string = "Talking"
        }

        // Apply transforms
        rootLayer.position = CGPoint(x: currentLocalX, y: groundY + bodyBounce)
        var rootTransform = CATransform3DIdentity
        rootTransform = CATransform3DScale(rootTransform, scaleBoost * squashX, scaleBoost * squashY, 1.0)
        rootTransform = CATransform3DRotate(rootTransform, bodyTilt, 0, 0, 1)
        bodyRig.transform = rootTransform

        let shadowScale = max(0.75, 1.0 - (bodyBounce / max(1, size.height)) * 2.5) * scaleBoost
        shadowLayer.position = CGPoint(x: currentLocalX, y: groundY + 4)
        shadowLayer.transform = CATransform3DMakeScale(shadowScale, 1.0, 1.0)

        legLeftLayer.transform = CATransform3DConcat(
            CATransform3DMakeRotation(legLAngle, 0, 0, 1),
            CATransform3DMakeTranslation(0, legLLift, 0)
        )
        legRightLayer.transform = CATransform3DConcat(
            CATransform3DMakeRotation(legRAngle, 0, 0, 1),
            CATransform3DMakeTranslation(0, legRLift, 0)
        )
        armLeftLayer.transform = CATransform3DMakeRotation(armLAngle, 0, 0, 1)
        armRightLayer.transform = CATransform3DMakeRotation(armRAngle, 0, 0, 1)
        headLayer.transform = CATransform3DConcat(
            CATransform3DMakeRotation(headTilt, 0, 0, 1),
            CATransform3DMakeTranslation(0, headBob, 0)
        )

        leftEyelidLayer.opacity = eyelidOpacity
        rightEyelidLayer.opacity = eyelidOpacity
        leftSquintLayer.opacity = happySquint
        rightSquintLayer.opacity = happySquint

        drawMouth(openness: mouthOpen, roundness: mouthRoundness, size: size)

        CATransaction.commit()
    }

    private func drawMouth(openness: CGFloat, roundness: CGFloat, size: CGSize) {
        let sx = size.width / artW
        let sy = size.height / artH

        let cx = 283.0 * sx
        let cy = size.height - 330.0 * sy

        let widthFactor = 1.0 - roundness * 0.28
        let heightFactor = 1.0 + roundness * 0.16

        let halfW = (17.5 + openness * 6.5) * widthFactor * sx
        let openH = (4.0 + openness * 14.5) * heightFactor * sy

        let path = CGMutablePath()
        if openness < 0.15 {
            path.move(to: CGPoint(x: cx - halfW * 0.82, y: cy + 2 * sy))
            path.addQuadCurve(
                to: CGPoint(x: cx + halfW * 0.82, y: cy + 2 * sy),
                control: CGPoint(x: cx, y: cy - 6.5 * sy)
            )
            mouthBgLayer.path = path
            mouthBgLayer.fillColor = NSColor.clear.cgColor
            mouthBgLayer.lineWidth = max(1.8, 3.0 * sx)
            mouthTongueLayer.path = nil
        } else if roundness > 0.65 && openness > 0.25 {
            let rect = CGRect(x: cx - halfW * 0.80, y: cy + 3.5 * sy - openH, width: halfW * 1.60, height: openH)
            path.addEllipse(in: rect)
            mouthBgLayer.path = path
            mouthBgLayer.fillColor = NSColor(calibratedRed: 0.21, green: 0.08, blue: 0.075, alpha: 1.0).cgColor
            mouthBgLayer.lineWidth = max(1.2, 1.8 * sx)

            let tPath = CGMutablePath()
            let tw = halfW * 0.42
            let th = openH * 0.30
            tPath.addEllipse(in: CGRect(x: cx - tw, y: rect.minY + openH * 0.08, width: tw * 2, height: th))
            mouthTongueLayer.path = tPath
        } else {
            let topY = cy + 4.2 * sy
            let botY = topY - openH
            path.move(to: CGPoint(x: cx - halfW, y: topY))
            path.addQuadCurve(
                to: CGPoint(x: cx + halfW, y: topY),
                control: CGPoint(x: cx, y: topY + 1.2 * sy)
            )
            path.addCurve(
                to: CGPoint(x: cx - halfW, y: topY),
                control1: CGPoint(x: cx + halfW * 0.85, y: botY),
                control2: CGPoint(x: cx - halfW * 0.85, y: botY)
            )
            path.closeSubpath()

            mouthBgLayer.path = path
            mouthBgLayer.fillColor = NSColor(calibratedRed: 0.21, green: 0.08, blue: 0.075, alpha: 1.0).cgColor
            mouthBgLayer.lineWidth = max(1.2, 1.8 * sx)

            let tPath = CGMutablePath()
            let tw = halfW * 0.52
            let th = openH * 0.36
            tPath.addEllipse(in: CGRect(x: cx - tw, y: botY + openH * 0.07, width: tw * 2, height: th))
            mouthTongueLayer.path = tPath
        }
    }
}
