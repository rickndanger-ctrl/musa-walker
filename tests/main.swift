import Foundation

// Checks for the "Trigger: Muse App Only" rule (src/MuseOnlyRule.swift). Run with ./test.sh.
// Every check runs; none returns early, so one failure cannot hide another.

var total = 0
var failures = 0

func check(_ name: String, _ got: Bool, _ want: Bool) {
    total += 1
    if got == want {
        print("ok    \(name)")
    } else {
        failures += 1
        print("FAIL  \(name): got \(got), want \(want)")
    }
}

// 1. The fault of 2026-12-03 (Mini 2): the Gemini voice agent is talking, Muse is silent,
//    Muse shows no call. The capture is loud, and it is not Muse's sound.
check("another app talks, Muse silent: no call",
      MuseOnlyRule.callActive(callWindow: false, capturing: true, audio: .quiet, secondsSinceVoice: 0.1), false)
check("another app talks, Muse silent: Muse did not speak",
      MuseOnlyRule.museSpoke(capturing: true, audio: .quiet, secondsSinceVoice: 0.1), false)
check("another app talks, Muse silent: mouth stays shut",
      MuseOnlyRule.captureDrivesMouth(audio: .quiet), false)

// 2. The opposite failure: real Muse sound must still count, exactly as before.
check("Muse talks: call",
      MuseOnlyRule.callActive(callWindow: false, capturing: true, audio: .live, secondsSinceVoice: 0.1), true)
check("Muse talks: mouth moves",
      MuseOnlyRule.captureDrivesMouth(audio: .live), true)
check("Muse pauses 4 s between sentences: still a call",
      MuseOnlyRule.callActive(callWindow: false, capturing: true, audio: .live, secondsSinceVoice: 4.0), true)
check("Muse stopped 6 s ago: the call is over",
      MuseOnlyRule.callActive(callWindow: false, capturing: true, audio: .live, secondsSinceVoice: 6.0), false)

// 3. The call window is its own proof of a call, with or without sound.
check("call window open, nobody talking: call (listening)",
      MuseOnlyRule.callActive(callWindow: true, capturing: true, audio: .quiet, secondsSinceVoice: 99), true)
check("call window open, no capture at all: call",
      MuseOnlyRule.callActive(callWindow: true, capturing: false, audio: .unknown, secondsSinceVoice: 99), true)

// 4. If the sound system cannot say who is playing, behave as before the fix instead of going deaf.
check("owner unknown, loud capture: call (old behaviour)",
      MuseOnlyRule.callActive(callWindow: false, capturing: true, audio: .unknown, secondsSinceVoice: 0.1), true)
check("owner unknown: mouth moves (old behaviour)",
      MuseOnlyRule.captureDrivesMouth(audio: .unknown), true)

// 5. No capture, no call window: nothing to go on.
check("not capturing, no call window: no call",
      MuseOnlyRule.callActive(callWindow: false, capturing: false, audio: .live, secondsSinceVoice: 0.1), false)

print(failures == 0 ? "RESULT: PASS (\(total) checks)" : "RESULT: FAIL (\(failures) of \(total) checks)")
exit(failures == 0 ? 0 : 1)
