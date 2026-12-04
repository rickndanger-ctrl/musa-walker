import Foundation
import Network

// Checks for the "Trigger: Muse App Only" rule (src/MuseOnlyRule.swift) and for who may read the
// call fields of /status (src/StatusAccess.swift). Run with ./test.sh.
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

// 6. Who may read the call fields of /status (src/StatusAccess.swift): this Mac, asking itself.
func request(_ headers: [String], body: String = "") -> String {
    (["GET /status HTTP/1.1"] + headers).joined(separator: "\r\n") + "\r\n\r\n" + body
}
let fromThisMac = request(["Host: 127.0.0.1:47778", "User-Agent: curl/8.7.1", "Accept: */*"])

check("this Mac asks by 127.0.0.1: fields shown",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true, request: fromThisMac), true)
check("this Mac asks by localhost: fields shown",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true, request: request(["Host: localhost:47778"])), true)
check("this Mac asks by [::1]: fields shown",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true, request: request(["Host: [::1]:47778"])), true)
check("header name in capitals, no port: fields shown",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true, request: request(["HOST: 127.0.0.1"])), true)

check("another device asks, with the same words: withheld",
      StatusAccess.mayReadCallFields(remoteIsLoopback: false, request: fromThisMac), false)
check("web page that reached the port by DNS rebinding (its own site in Host): withheld",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true, request: request(["Host: evil.example:47778"])), false)
check("web page fetching across sites (Origin header): withheld",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true,
                                     request: request(["Host: 127.0.0.1:47778", "Origin: https://evil.example"])), false)
check("no Host header: withheld",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true, request: request(["Accept: */*"])), false)
check("two Host headers: withheld",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true,
                                     request: request(["Host: 127.0.0.1:47778", "Host: evil.example"])), false)
check("Host that only starts like this Mac: withheld",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true, request: request(["Host: 127.0.0.1.evil.example"])), false)
check("Host with something after the port: withheld",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true, request: request(["Host: localhost:47778@evil.example"])), false)
check("Host only in the body, after the blank line: withheld",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true,
                                     request: request(["Accept: */*"], body: "Host: 127.0.0.1:47778\r\n")), false)
check("request with bare line feeds: withheld",
      StatusAccess.mayReadCallFields(remoteIsLoopback: true, request: "GET /status HTTP/1.1\nHost: 127.0.0.1\n\n"), false)

// 7. "This Mac", read from the address bytes.
check("127.0.0.1 is this Mac", StatusAccess.isLoopback(addressBytes: [127, 0, 0, 1]), true)
check("127.9.8.7 is this Mac", StatusAccess.isLoopback(addressBytes: [127, 9, 8, 7]), true)
check("192.168.1.20 is another device", StatusAccess.isLoopback(addressBytes: [192, 168, 1, 20]), false)
check("100.64.0.9 (a VPN-range address) is another device", StatusAccess.isLoopback(addressBytes: [100, 64, 0, 9]), false)
check("::1 is this Mac", StatusAccess.isLoopback(addressBytes: [UInt8](repeating: 0, count: 15) + [1]), true)
check("::ffff:127.0.0.1 is this Mac",
      StatusAccess.isLoopback(addressBytes: [UInt8](repeating: 0, count: 10) + [0xff, 0xff, 127, 0, 0, 1]), true)
check("::ffff:192.168.1.20 is another device",
      StatusAccess.isLoopback(addressBytes: [UInt8](repeating: 0, count: 10) + [0xff, 0xff, 192, 168, 1, 20]), false)
check("fe80::1 is another device",
      StatusAccess.isLoopback(addressBytes: [0xfe, 0x80] + [UInt8](repeating: 0, count: 13) + [1]), false)
check("no bytes: not this Mac", StatusAccess.isLoopback(addressBytes: []), false)

// 8. The same through the address types the listener really hands over. An address that cannot be
//    built counts as a failed check, never as a crash.
func checkEndpoint(_ name: String, _ endpoint: NWEndpoint?, _ want: Bool) {
    guard let endpoint else {
        total += 1
        failures += 1
        print("FAIL  \(name): the test could not build this address")
        return
    }
    check(name, StatusAccess.isLoopback(endpoint), want)
}
func v4(_ text: String) -> NWEndpoint? { IPv4Address(text).map { .hostPort(host: .ipv4($0), port: 47778) } }
func v6(_ text: String) -> NWEndpoint? { IPv6Address(text).map { .hostPort(host: .ipv6($0), port: 47778) } }

checkEndpoint("connection from 127.0.0.1: this Mac", v4("127.0.0.1"), true)
checkEndpoint("connection from ::1: this Mac", v6("::1"), true)
checkEndpoint("connection from ::ffff:127.0.0.1: this Mac", v6("::ffff:127.0.0.1"), true)
checkEndpoint("connection from 192.168.1.20: another device", v4("192.168.1.20"), false)
checkEndpoint("connection from 2001:db8::5: another device", v6("2001:db8::5"), false)
checkEndpoint("connection named, not numbered: not this Mac",
              NWEndpoint.hostPort(host: .name("localhost", nil), port: 47778), false)

print(failures == 0 ? "RESULT: PASS (\(total) checks)" : "RESULT: FAIL (\(failures) of \(total) checks)")
exit(failures == 0 ? 0 : 1)
