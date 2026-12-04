import Foundation

/// What Core Audio says about the Muse app's own sound, judged by the app that owns each stream
/// (see `VoiceMonitor.museAudioState()`).
enum MuseAudioState: String {
    /// A sound-system client that belongs to Muse is playing.
    case live
    /// Muse is not playing anything: whatever the capture hears is another app's sound.
    case quiet
    /// The sound system gave no client list. Behave as before the owner check existed.
    case unknown
}

/// The "Trigger: Muse App Only" rule, kept free of hardware so it can be tested
/// (`tests/main.swift`, run with `./test.sh`).
///
/// Why the owner check exists (found 2026-12-03 on Mini 2): the ScreenCaptureKit per-app audio
/// filter for Muse also delivered the Gemini app's voice. Muse, Gemini and Safari each play sound
/// through a `com.apple.WebKit.GPU` helper process, and that helper carries the same bundle id for
/// every app. With Muse silent and the Gemini voice agent talking, "sound in the Muse capture"
/// declared a Muse call and Musa lip-synced to Gemini on every screen. Sound in the capture now
/// counts only while Muse itself is playing.
enum MuseOnlyRule {
    /// How long after Muse's last loud packet a call is still assumed (pauses between sentences).
    static let lingerSeconds = 5.0

    /// Did Muse speak recently? `secondsSinceVoice` is the age of the last loud packet in the capture.
    static func museSpoke(capturing: Bool, audio: MuseAudioState, secondsSinceVoice: Double) -> Bool {
        guard capturing, audio != .quiet else { return false }
        return secondsSinceVoice < lingerSeconds
    }

    /// Is Muse on a call? `callWindow` is the "End call" / "Cancel voice call" check.
    static func callActive(callWindow: Bool, capturing: Bool, audio: MuseAudioState, secondsSinceVoice: Double) -> Bool {
        callWindow || museSpoke(capturing: capturing, audio: audio, secondsSinceVoice: secondsSinceVoice)
    }

    /// May the captured level move Musa's mouth? Not while Muse is silent: that sound is another app's.
    static func captureDrivesMouth(audio: MuseAudioState) -> Bool {
        audio != .quiet
    }
}
