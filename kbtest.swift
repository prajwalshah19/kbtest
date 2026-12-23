// kbtest — hardware acceptance test for a used Bluetooth keyboard.
//
// Reads raw HID reports from one chosen keyboard (so the built-in MacBook
// keyboard cannot fake a pass) and optionally swallows the events with a
// CGEventTap so test keystrokes never reach the shell.
//
// Build: ./build.sh     Run: ./kbtest [--layout tkl] [--device N] [--no-tap]

import Foundation
import IOKit
import IOKit.hid
import CoreGraphics

// MARK: - HID usage tables

let pageKeyboard: UInt32 = 0x07
let pageConsumer: UInt32 = 0x0C

struct KeyID: Hashable {
    let page: UInt32
    let usage: UInt32
}

let keyboardNames: [UInt32: String] = {
    var m: [UInt32: String] = [:]
    let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
    for (i, c) in letters.enumerated() { m[UInt32(4 + i)] = String(c) }
    let digits = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"]
    for (i, d) in digits.enumerated() { m[UInt32(30 + i)] = d }
    let fixed: [UInt32: String] = [
        40: "Return", 41: "Escape", 42: "Delete", 43: "Tab", 44: "Space",
        45: "Minus", 46: "Equal", 47: "LeftBracket", 48: "RightBracket",
        49: "Backslash", 50: "NonUS#", 51: "Semicolon", 52: "Quote",
        53: "Grave", 54: "Comma", 55: "Period", 56: "Slash", 57: "CapsLock",
        70: "PrintScreen", 71: "ScrollLock", 72: "Pause", 73: "Insert",
        74: "Home", 75: "PageUp", 76: "ForwardDelete", 77: "End", 78: "PageDown",
        79: "Right", 80: "Left", 81: "Down", 82: "Up",
        83: "NumLock", 84: "KP/", 85: "KP*", 86: "KP-", 87: "KP+",
        88: "KPEnter", 98: "KP0", 99: "KP.", 100: "NonUS\\", 101: "Menu",
        103: "KP=", 116: "Execute", 117: "Help", 118: "Menu2", 121: "Undo",
        122: "Cut", 123: "Copy", 124: "Paste", 127: "Mute", 128: "VolumeUp",
        129: "VolumeDown", 133: "KP,",
        224: "LeftControl", 225: "LeftShift", 226: "LeftOption", 227: "LeftCommand",
        228: "RightControl", 229: "RightShift", 230: "RightOption", 231: "RightCommand",
    ]
    m.merge(fixed) { a, _ in a }
    for i in 0..<12 { m[UInt32(58 + i)] = "F\(i + 1)" }
    for i in 0..<12 { m[UInt32(104 + i)] = "F\(i + 13)" }
    for i in 0..<9 { m[UInt32(89 + i)] = "KP\(i + 1)" }
    return m
}()

let consumerNames: [UInt32: String] = [
    0x030: "Power", 0x034: "Sleep", 0x06F: "BrightnessUp", 0x070: "BrightnessDown",
    0x079: "KbdBacklightUp", 0x07A: "KbdBacklightDown", 0x07C: "KbdBacklightToggle",
    0x0B0: "Play", 0x0B1: "Pause", 0x0B5: "NextTrack", 0x0B6: "PrevTrack",
    0x0B7: "Stop", 0x0CD: "PlayPause", 0x0E2: "Mute", 0x0E9: "VolumeUp",
    0x0EA: "VolumeDown", 0x183: "MediaSelect", 0x18A: "Mail", 0x192: "Calculator",
    0x194: "MyComputer", 0x19E: "LockScreen", 0x1A6: "Help", 0x1A7: "Documents",
    0x221: "Search", 0x223: "BrowserHome", 0x224: "BrowserBack",
    0x225: "BrowserForward", 0x226: "BrowserStop", 0x227: "BrowserRefresh",
    0x22A: "Bookmarks", 0x29F: "MissionControl", 0x2A0: "Spotlight",
    0x2A2: "AppExpose", 0x2D0: "Dictation", 0x2D1: "Emoji", 0x2D2: "DoNotDisturb",
]

func usageName(_ k: KeyID) -> String {
    switch k.page {
    case pageKeyboard:
        return keyboardNames[k.usage] ?? String(format: "Key_0x%02X", k.usage)
    case pageConsumer:
        return consumerNames[k.usage] ?? String(format: "Consumer_0x%03X", k.usage)
    default:
        return String(format: "Page%02X_0x%03X", k.page, k.usage)
    }
}

/// ASCII character a keyboard usage produces, for the typing-accuracy test.
func character(for usage: UInt32, shift: Bool) -> Character? {
    if (4...29).contains(usage) {
        let base = UnicodeScalar(UInt8(usage - 4 + (shift ? 65 : 97)))
        return Character(base)
    }
    let unshifted = "1234567890"
    let shifted = "!@#$%^&*()"
    if (30...39).contains(usage) {
        let i = unshifted.index(unshifted.startIndex, offsetBy: Int(usage - 30))
        return shift ? shifted[i] : unshifted[i]
    }
    let pairs: [UInt32: (Character, Character)] = [
        44: (" ", " "), 45: ("-", "_"), 46: ("=", "+"), 47: ("[", "{"),
        48: ("]", "}"), 49: ("\\", "|"), 51: (";", ":"), 52: ("'", "\""),
        53: ("`", "~"), 54: (",", "<"), 55: (".", ">"), 56: ("/", "?"),
        40: ("\n", "\n"), 84: ("/", "/"), 85: ("*", "*"), 86: ("-", "-"),
        87: ("+", "+"), 99: (".", "."), 98: ("0", "0"),
    ]
    if let p = pairs[usage] { return shift ? p.1 : p.0 }
    if (89...97).contains(usage) {
        return Character(UnicodeScalar(UInt8(usage - 89 + 49)))
    }
    return nil
}

// MARK: - Physical layout

/// Fn is resolved on the keyboard's own MCU, so it never reaches the host as a
/// HID usage. It is drawn as a placeholder that can never turn green.
let fnSentinel: UInt32 = 0xFFFF

struct KeyCap {
    let usage: UInt32
    let label: String
    let units: Double
    init(_ usage: UInt32, _ label: String, _ units: Double = 1) {
        self.usage = usage
        self.label = label
        self.units = units
    }
    static func gap(_ units: Double) -> KeyCap { KeyCap(0, "", units) }
}

let fullRows: [[KeyCap]] = [
    [KeyCap(41, "Esc"), .gap(1),
     KeyCap(58, "F1"), KeyCap(59, "F2"), KeyCap(60, "F3"), KeyCap(61, "F4"), .gap(0.5),
     KeyCap(62, "F5"), KeyCap(63, "F6"), KeyCap(64, "F7"), KeyCap(65, "F8"), .gap(0.5),
     KeyCap(66, "F9"), KeyCap(67, "F10"), KeyCap(68, "F11"), KeyCap(69, "F12"), .gap(0.5),
     KeyCap(70, "PrSc"), KeyCap(71, "ScLk"), KeyCap(72, "Paus")],

    [KeyCap(53, "`"), KeyCap(30, "1"), KeyCap(31, "2"), KeyCap(32, "3"), KeyCap(33, "4"),
     KeyCap(34, "5"), KeyCap(35, "6"), KeyCap(36, "7"), KeyCap(37, "8"), KeyCap(38, "9"),
     KeyCap(39, "0"), KeyCap(45, "-"), KeyCap(46, "="), KeyCap(42, "Bksp", 2), .gap(0.5),
     KeyCap(73, "Ins"), KeyCap(74, "Home"), KeyCap(75, "PgUp"), .gap(0.5),
     KeyCap(83, "NmLk"), KeyCap(84, "/"), KeyCap(85, "*"), KeyCap(86, "-")],

    [KeyCap(43, "Tab", 1.5), KeyCap(20, "Q"), KeyCap(26, "W"), KeyCap(8, "E"),
     KeyCap(21, "R"), KeyCap(23, "T"), KeyCap(28, "Y"), KeyCap(24, "U"), KeyCap(12, "I"),
     KeyCap(18, "O"), KeyCap(19, "P"), KeyCap(47, "["), KeyCap(48, "]"),
     KeyCap(49, "\\", 1.5), .gap(0.5),
     KeyCap(76, "Del"), KeyCap(77, "End"), KeyCap(78, "PgDn"), .gap(0.5),
     KeyCap(95, "7"), KeyCap(96, "8"), KeyCap(97, "9"), KeyCap(87, "+")],

    [KeyCap(57, "Caps", 1.75), KeyCap(4, "A"), KeyCap(22, "S"), KeyCap(7, "D"),
     KeyCap(9, "F"), KeyCap(10, "G"), KeyCap(11, "H"), KeyCap(13, "J"), KeyCap(14, "K"),
     KeyCap(15, "L"), KeyCap(51, ";"), KeyCap(52, "'"), KeyCap(40, "Return", 2.25),
     .gap(4.0),
     KeyCap(92, "4"), KeyCap(93, "5"), KeyCap(94, "6")],

    [KeyCap(225, "LShift", 2.25), KeyCap(29, "Z"), KeyCap(27, "X"), KeyCap(6, "C"),
     KeyCap(25, "V"), KeyCap(5, "B"), KeyCap(17, "N"), KeyCap(16, "M"), KeyCap(54, ","),
     KeyCap(55, "."), KeyCap(56, "/"), KeyCap(229, "RShift", 2.75), .gap(1.5),
     KeyCap(82, "Up"), .gap(1.5),
     KeyCap(89, "1"), KeyCap(90, "2"), KeyCap(91, "3"), KeyCap(88, "Ent")],

    [KeyCap(224, "LCtl", 1.25), KeyCap(226, "LOpt", 1.25), KeyCap(227, "LCmd", 1.25),
     KeyCap(44, "Space", 6.25), KeyCap(231, "RCmd", 1.25), KeyCap(230, "ROpt", 1.25),
     KeyCap(101, "Menu", 1.25), KeyCap(228, "RCtl", 1.25), .gap(0.5),
     KeyCap(80, "Left"), KeyCap(81, "Down"), KeyCap(79, "Rght"), .gap(0.5),
     KeyCap(98, "0", 2), KeyCap(99, ".")],
]

/// 75% template, matching the NuPhy Air75 and its cousins: no numpad, no system
/// row, a single right-hand column and inline arrows.
/// Every row is 16.25u wide, so the right-hand column lines up exactly.
let ansi75Rows: [[KeyCap]] = [
    [KeyCap(41, "Esc"), .gap(0.25),
     KeyCap(58, "F1"), KeyCap(59, "F2"), KeyCap(60, "F3"), KeyCap(61, "F4"), .gap(0.25),
     KeyCap(62, "F5"), KeyCap(63, "F6"), KeyCap(64, "F7"), KeyCap(65, "F8"), .gap(0.25),
     KeyCap(66, "F9"), KeyCap(67, "F10"), KeyCap(68, "F11"), KeyCap(69, "F12"), .gap(0.5),
     KeyCap(76, "Del"), KeyCap(74, "Home")],

    [KeyCap(53, "`"), KeyCap(30, "1"), KeyCap(31, "2"), KeyCap(32, "3"), KeyCap(33, "4"),
     KeyCap(34, "5"), KeyCap(35, "6"), KeyCap(36, "7"), KeyCap(37, "8"), KeyCap(38, "9"),
     KeyCap(39, "0"), KeyCap(45, "-"), KeyCap(46, "="), KeyCap(42, "Bksp", 2), .gap(0.25),
     KeyCap(75, "PgUp")],

    [KeyCap(43, "Tab", 1.5), KeyCap(20, "Q"), KeyCap(26, "W"), KeyCap(8, "E"),
     KeyCap(21, "R"), KeyCap(23, "T"), KeyCap(28, "Y"), KeyCap(24, "U"), KeyCap(12, "I"),
     KeyCap(18, "O"), KeyCap(19, "P"), KeyCap(47, "["), KeyCap(48, "]"),
     KeyCap(49, "\\", 1.5), .gap(0.25),
     KeyCap(78, "PgDn")],

    [KeyCap(57, "Caps", 1.75), KeyCap(4, "A"), KeyCap(22, "S"), KeyCap(7, "D"),
     KeyCap(9, "F"), KeyCap(10, "G"), KeyCap(11, "H"), KeyCap(13, "J"), KeyCap(14, "K"),
     KeyCap(15, "L"), KeyCap(51, ";"), KeyCap(52, "'"), KeyCap(40, "Return", 2.25),
     .gap(0.25), KeyCap(77, "End")],

    [KeyCap(225, "LShift", 2.25), KeyCap(29, "Z"), KeyCap(27, "X"), KeyCap(6, "C"),
     KeyCap(25, "V"), KeyCap(5, "B"), KeyCap(17, "N"), KeyCap(16, "M"), KeyCap(54, ","),
     KeyCap(55, "."), KeyCap(56, "/"), KeyCap(229, "RShift", 1.75),
     .gap(0.25), KeyCap(82, "Up")],

    [KeyCap(224, "LCtl", 1.25), KeyCap(226, "LOpt", 1.25), KeyCap(227, "LCmd", 1.25),
     KeyCap(44, "Space", 6.25), KeyCap(231, "RCmd"), KeyCap(230, "ROpt"),
     KeyCap(fnSentinel, "Fn"), .gap(0.25),
     KeyCap(80, "Left"), KeyCap(81, "Down"), KeyCap(79, "Rght")],
]

func rows(for profile: String) -> [[KeyCap]] {
    switch profile {
    case "air75", "75", "65", "60": return ansi75Rows
    default: return fullRows
    }
}

/// Which usages each form factor is expected to have.
let profiles: [String: Set<UInt32>] = {
    let alphas = Set<UInt32>(4...29)
    let digits = Set<UInt32>(30...39)
    let punct: Set<UInt32> = [45, 46, 47, 48, 49, 51, 52, 53, 54, 55, 56]
    let core: Set<UInt32> = [40, 41, 42, 43, 44, 57]
    let mods: Set<UInt32> = [224, 225, 226, 227, 228, 229, 230, 231]
    let fRow = Set<UInt32>(58...69)
    let arrows: Set<UInt32> = [79, 80, 81, 82]
    let nav: Set<UInt32> = [73, 74, 75, 76, 77, 78]
    let sysRow: Set<UInt32> = [70, 71, 72]
    let numpad = Set<UInt32>(83...99).union([103])

    let p60 = alphas.union(digits).union(punct).union(core).union(mods)
    let p65 = p60.union(arrows).union([76, 74, 77, 75, 78])
    let p75 = p65.union(fRow).union([41])
    let tkl = p60.union(arrows).union(nav).union(fRow).union(sysRow)
    let full = tkl.union(numpad)
    return ["60": p60, "65": p65, "75": p75, "air75": p75, "tkl": tkl, "full": full]
}()

/// Keys a profile may or may not have. Untested optional keys are not failures.
let optionalUsages: [String: Set<UInt32>] = [
    "air75": [228],   // some Air75 units ship without a right Control
]

// MARK: - Event model

struct Event {
    let t: Double        // seconds since start
    let key: KeyID
    let down: Bool
    let device: UInt64
}

final class KeyStats {
    var presses = 0
    var firstSeen: Double?
    var lastDown: Double?
    var lastUp: Double?
    var minDwell = Double.infinity
    var maxDwell = 0.0
    var chatter = 0          // release→press gap under the bounce threshold
    var shortDwell = 0       // press→release shorter than a human can type
    var orphanUps = 0        // release with no matching press
}

enum Phase: Int, CaseIterable {
    case coverage, rollover, typing, hold, report

    var title: String {
        switch self {
        case .coverage: return "1/4  KEY COVERAGE"
        case .rollover: return "2/4  N-KEY ROLLOVER"
        case .typing:   return "3/4  TYPING ACCURACY"
        case .hold:     return "4/4  HOLD / LINK STABILITY"
        case .report:   return "REPORT"
        }
    }

    var instruction: String {
        switch self {
        case .coverage:
            return "Press every key once. Red = untested, green = confirmed. Include Fn and media keys."
        case .rollover:
            return "Hold as many keys at once as you can (both hands). Release, repeat a few times."
        case .typing:
            return "Type the line below exactly, at your normal speed. Mistakes are fine — retype them."
        case .hold:
            return "Hold any single key down for 5 seconds without moving. Release. Repeat twice."
        case .report:
            return ""
        }
    }
}

let typingTarget = "the quick brown fox jumps over 13 lazy dogs; pack my box with 5 dozen jugs!"

// MARK: - Shared state

final class Tester {
    var profileName = "tkl"
    var required: Set<UInt32> = profiles["tkl"]!
    var optional: Set<UInt32> = []
    var mode = "unspecified"
    var deviceFilter: UInt64?
    var deviceLabel = "(any keyboard)"
    var tapActive = false

    var phase: Phase = .coverage
    var stats: [KeyID: KeyStats] = [:]
    var held: Set<KeyID> = []
    var events: [Event] = []

    // rollover
    var maxConcurrent = 0
    var bestCombo: [String] = []

    // typing
    var typedIndex = 0
    var typedBuffer = ""
    var dropped: [Character] = []
    var doubled: [Character] = []
    var substituted: [(Character, Character)] = []
    var burstGaps: [Double] = []
    var lastTypedAt: Double?

    // hold
    var holdRuns: [(key: String, duration: Double, breaks: Int)] = []
    var holdStart: Double?
    var holdKey: KeyID?
    var holdBreaks = 0

    // link
    var longestSilenceDuringUse = 0.0
    var foreignDeviceEvents = 0

    // esc handling
    var escTaps: [Double] = []
    var escDownAt: Double?
    var quitRequested = false

    let chatterThresholdMs = 25.0
    let shortDwellMs = 18.0
    let start = Date()

    func now() -> Double { Date().timeIntervalSince(start) }

    func stat(_ k: KeyID) -> KeyStats {
        if let s = stats[k] { return s }
        let s = KeyStats()
        stats[k] = s
        return s
    }

    var testedUsages: Set<UInt32> {
        Set(stats.keys.filter { $0.page == pageKeyboard && ($0.presses(in: self) > 0) }.map { $0.usage })
    }
}

private extension KeyID {
    func presses(in t: Tester) -> Int { t.stats[self]?.presses ?? 0 }
}

let tester = Tester()

// MARK: - Event ingestion

func ingest(key: KeyID, down: Bool, device: UInt64, at t: Double) {
    if let filter = tester.deviceFilter, device != filter {
        // Still honour the quit chord from any keyboard so the user is never trapped.
        if key.page == pageKeyboard && key.usage == 41 { handleEscape(down: down, at: t) }
        if down { tester.foreignDeviceEvents += 1 }
        return
    }

    tester.events.append(Event(t: t, key: key, down: down, device: device))
    let s = tester.stat(key)

    if down {
        if let lastUp = s.lastUp {
            let gap = (t - lastUp) * 1000
            if gap < tester.chatterThresholdMs { s.chatter += 1 }
        }
        if tester.held.contains(key) { return }   // OS-level autorepeat, not a new press
        s.presses += 1
        s.lastDown = t
        if s.firstSeen == nil { s.firstSeen = t }
        tester.held.insert(key)
        if tester.held.count > tester.maxConcurrent {
            tester.maxConcurrent = tester.held.count
            tester.bestCombo = tester.held.map(usageName).sorted()
        }
    } else {
        if !tester.held.contains(key) {
            s.orphanUps += 1
        } else {
            tester.held.remove(key)
            if let d = s.lastDown {
                let dwell = (t - d) * 1000
                s.minDwell = min(s.minDwell, dwell)
                s.maxDwell = max(s.maxDwell, dwell)
                if dwell < tester.shortDwellMs { s.shortDwell += 1 }
            }
        }
        s.lastUp = t
    }

    if key.page == pageKeyboard && key.usage == 41 { handleEscape(down: down, at: t) }

    switch tester.phase {
    case .typing: if down { typingStep(key: key, at: t) }
    case .hold: holdStep(key: key, down: down, at: t)
    default: break
    }
}

func handleEscape(down: Bool, at t: Double) {
    if down {
        tester.escDownAt = t
        tester.escTaps.append(t)
        tester.escTaps = tester.escTaps.filter { t - $0 < 1.5 }
        if tester.escTaps.count >= 3 { tester.quitRequested = true }
    } else {
        tester.escDownAt = nil
    }
}

func typingStep(key: KeyID, at t: Double) {
    guard key.page == pageKeyboard else { return }
    let shift = tester.held.contains(KeyID(page: pageKeyboard, usage: 225))
        || tester.held.contains(KeyID(page: pageKeyboard, usage: 229))
    if key.usage == 42 {                                   // backspace = user self-correcting
        if !tester.typedBuffer.isEmpty {
            tester.typedBuffer.removeLast()
            tester.typedIndex = max(0, tester.typedIndex - 1)
        }
        return
    }
    guard let ch = character(for: key.usage, shift: shift) else { return }

    if let last = tester.lastTypedAt {
        let gap = t - last
        tester.burstGaps.append(gap)
        tester.longestSilenceDuringUse = max(tester.longestSilenceDuringUse, gap)
    }
    tester.lastTypedAt = t

    let target = Array(typingTarget)
    guard tester.typedIndex < target.count else { return }
    let expected = target[tester.typedIndex]

    if ch == expected {
        tester.typedBuffer.append(ch)
        tester.typedIndex += 1
    } else if tester.typedIndex + 1 < target.count && ch == target[tester.typedIndex + 1] {
        tester.dropped.append(expected)                    // keyboard swallowed a press
        tester.typedBuffer.append(ch)
        tester.typedIndex += 2
    } else if tester.typedIndex > 0 && ch == target[tester.typedIndex - 1] {
        tester.doubled.append(ch)                          // switch fired twice
    } else {
        tester.substituted.append((expected, ch))
        tester.typedBuffer.append(ch)
        tester.typedIndex += 1
    }
}

func holdStep(key: KeyID, down: Bool, at t: Double) {
    if down {
        if tester.holdKey == nil {
            tester.holdKey = key
            tester.holdStart = t
            tester.holdBreaks = 0
        } else if key == tester.holdKey {
            tester.holdBreaks += 1                         // re-press mid-hold = link drop or chatter
        }
    } else if key == tester.holdKey {
        guard let s = tester.holdStart else { return }
        let dur = t - s
        if dur > 0.4 {
            tester.holdRuns.append((usageName(key), dur, tester.holdBreaks))
        }
        tester.holdKey = nil
        tester.holdStart = nil
        tester.holdBreaks = 0
    }
}

// MARK: - HID plumbing

var deviceNames: [UInt64: String] = [:]

func deviceKey(_ device: IOHIDDevice) -> UInt64 {
    UInt64(UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque().hashValue))
}

func prop(_ device: IOHIDDevice, _ key: String) -> Any? {
    IOHIDDeviceGetProperty(device, key as CFString)
}

func describe(_ device: IOHIDDevice) -> String {
    let name = prop(device, kIOHIDProductKey) as? String ?? "Unknown"
    let transport = prop(device, kIOHIDTransportKey) as? String ?? "?"
    let vid = prop(device, kIOHIDVendorIDKey) as? Int ?? 0
    let pid = prop(device, kIOHIDProductIDKey) as? Int ?? 0
    return String(format: "%@  [%@, %04X:%04X]", name, transport, vid, pid)
}

let hidCallback: IOHIDValueCallback = { _, _, _, value in
    let element = IOHIDValueGetElement(value)
    let page = IOHIDElementGetUsagePage(element)
    let usage = IOHIDElementGetUsage(element)
    let intValue = IOHIDValueGetIntegerValue(value)
    guard page == pageKeyboard || page == pageConsumer || page >= 0xFF00 else { return }
    guard usage != 0, usage != 1 else { return }              // ErrorRollOver / reserved
    let device = IOHIDElementGetDevice(element)
    ingest(key: KeyID(page: page, usage: usage),
           down: intValue != 0,
           device: deviceKey(device),
           at: tester.now())
}

// MARK: - Event tap (keeps keystrokes out of the shell)

var eventTap: CFMachPort?

let tapCallback: CGEventTapCallBack = { proxy, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    return nil   // swallow
}

func installTap() -> Bool {
    let mask: CGEventMask =
        (1 << CGEventType.keyDown.rawValue) |
        (1 << CGEventType.keyUp.rawValue) |
        (1 << CGEventType.flagsChanged.rawValue) |
        (1 << 14)   // NSEventTypeSystemDefined — media keys
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                      place: .headInsertEventTap,
                                      options: .defaultTap,
                                      eventsOfInterest: mask,
                                      callback: tapCallback,
                                      userInfo: nil) else { return false }
    eventTap = tap
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
}

// MARK: - Terminal

var savedTermios = termios()

func enterRawMode() {
    tcgetattr(STDIN_FILENO, &savedTermios)
    var raw = savedTermios
    raw.c_lflag &= ~(UInt(ECHO) | UInt(ICANON) | UInt(ISIG))
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
    print("\u{1B}[?25l", terminator: "")   // hide cursor
}

func leaveRawMode() {
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &savedTermios)
    print("\u{1B}[?25h\u{1B}[0m", terminator: "")
    fflush(stdout)
}

let reset = "\u{1B}[0m"
func paint(_ s: String, _ code: String) -> String { "\u{1B}[\(code)m\(s)\(reset)" }

func center(_ s: String, _ width: Int) -> String {
    if s.count >= width { return String(s.prefix(width)) }
    let total = width - s.count
    let left = total / 2
    return String(repeating: " ", count: left) + s + String(repeating: " ", count: total - left)
}

/// Usages drawn on the board, so anything else can be surfaced separately.
var drawnUsages: Set<UInt32> = []

/// Columns per 1u key. Keys are positioned from a running unit total rather than
/// their own width, so fractional caps cannot push the right column out of line.
let unitCols = 5.0

func renderKeyboard() -> [String] {
    var lines: [String] = []
    for row in rows(for: tester.profileName) {
        var line = "  "
        var col = 0
        var units = 0.0
        for cap in row {
            let start = Int((units * unitCols).rounded())
            units += cap.units
            let end = Int((units * unitCols).rounded())
            guard cap.usage != 0 else { continue }

            if start > col {
                line += String(repeating: " ", count: start - col)
                col = start
            }
            let width = max(1, end - start - 1)
            let body = center(cap.label, width)

            if cap.usage == fnSentinel {
                line += paint(body, "2;90;48;5;236")
                col += width
                continue
            }
            let k = KeyID(page: pageKeyboard, usage: cap.usage)
            let s = tester.stats[k]
            let pressed = tester.held.contains(k)
            let tested = (s?.presses ?? 0) > 0
            let flagged = (s?.chatter ?? 0) > 0 || (s?.shortDwell ?? 0) > 0
            let required = tester.required.contains(cap.usage) && !tester.optional.contains(cap.usage)

            let style: String
            if pressed { style = "1;30;107" }
            else if flagged { style = "1;97;41" }
            else if tested { style = "30;42" }
            else if required { style = "97;48;5;52" }
            else { style = "90;48;5;236" }
            line += paint(body, style)
            col += width
        }
        lines.append(line)
    }
    return lines
}

func progressBar(_ fraction: Double, _ width: Int) -> String {
    let filled = Int((fraction * Double(width)).rounded())
    let bar = String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
    return bar
}

/// Keys that reported but are not drawn on the board: Fn-layer media codes,
/// F13+, vendor pages. Seeing these is informative, never a failure.
func extraKeys() -> [KeyID] {
    tester.stats.keys
        .filter { $0.page != pageKeyboard || !drawnUsages.contains($0.usage) }
        .sorted { usageName($0) < usageName($1) }
}

func render() {
    var out = "\u{1B}[H\u{1B}[2J"
    let core = tester.required.subtracting(tester.optional)
    let testedRequired = core.filter { u in
        (tester.stats[KeyID(page: pageKeyboard, usage: u)]?.presses ?? 0) > 0
    }
    let frac = Double(testedRequired.count) / Double(max(1, core.count))

    out += paint(" kbtest ", "1;30;107") + "  " + tester.deviceLabel
        + "   layout: \(tester.profileName)   mode: \(tester.mode)"
        + (tester.tapActive ? "   " + paint("keys captured", "32") : "   " + paint("keys passing through", "33"))
        + "\n\n"
    out += paint(tester.phase.title, "1;96") + "\n"
    out += "  " + tester.phase.instruction + "\n\n"
    out += renderKeyboard().joined(separator: "\n") + "\n"

    let extras = extraKeys()
    if !extras.isEmpty {
        var strip = "  "
        for k in extras.prefix(14) {
            let held = tester.held.contains(k)
            strip += paint(" \(usageName(k)) ", held ? "1;30;107" : "30;46") + " "
        }
        if extras.count > 14 { strip += paint("+\(extras.count - 14) more", "90") }
        out += "\n  " + paint("Fn layer / extra keys seen", "1;36") + "\n" + strip + "\n"
    }
    out += "\n"

    out += String(format: "  coverage  %@  %d/%d required   extras seen: %d\n",
                  progressBar(frac, 28), testedRequired.count, core.count, extras.count)

    let chatter = tester.stats.values.reduce(0) { $0 + $1.chatter }
    let bounce = tester.stats.values.reduce(0) { $0 + $1.shortDwell }
    let flagColour = (chatter + bounce) > 0 ? "1;91" : "32"
    out += "  rollover  " + paint("\(tester.maxConcurrent) keys", "96")
        + "   chatter: " + paint("\(chatter)", flagColour)
        + "   micro-dwell: " + paint("\(bounce)", flagColour)
        + "   held now: \(tester.held.count)\n"

    switch tester.phase {
    case .rollover:
        if !tester.bestCombo.isEmpty {
            out += "\n  best simultaneous set: " + tester.bestCombo.joined(separator: " + ") + "\n"
        }
    case .typing:
        let target = Array(typingTarget)
        var shown = ""
        for (i, c) in target.enumerated() {
            if i < tester.typedIndex { shown += paint(String(c), "32") }
            else if i == tester.typedIndex { shown += paint(String(c), "1;30;107") }
            else { shown += paint(String(c), "90") }
        }
        out += "\n  " + shown + "\n"
        out += String(format: "  dropped: %d   doubled: %d   wrong: %d   longest inter-key gap: %.0f ms\n",
                      tester.dropped.count, tester.doubled.count, tester.substituted.count,
                      (tester.burstGaps.max() ?? 0) * 1000)
        if tester.typedIndex >= target.count {
            out += "\n  " + paint(" line complete — hold Esc to continue ", "1;30;42") + "\n"
        }
    case .hold:
        if let s = tester.holdStart, let k = tester.holdKey {
            out += String(format: "\n  holding %@ for %.1fs   interruptions: %d\n",
                          usageName(k), tester.now() - s, tester.holdBreaks)
        }
        for run in tester.holdRuns.suffix(4) {
            let ok = run.breaks == 0 && run.duration >= 4.5
            out += String(format: "  %@ %@ held %.1fs, %d interruption(s)\n",
                          ok ? paint("PASS", "32") : paint("FAIL", "91"),
                          run.key, run.duration, run.breaks)
        }
    default:
        break
    }

    out += "\n  " + paint("hold Esc", "1") + " = next phase    "
        + paint("Esc Esc Esc", "1") + " = finish and print report\n"
    if tester.foreignDeviceEvents > 0 {
        out += "  " + paint("note", "33") + ": \(tester.foreignDeviceEvents) presses from a different keyboard were ignored\n"
    }
    print(out, terminator: "")
    fflush(stdout)
}

// MARK: - Report

func verdictLines() -> [String] {
    var lines: [String] = []
    let core = tester.required.subtracting(tester.optional)
    let testedRequired = core.filter {
        (tester.stats[KeyID(page: pageKeyboard, usage: $0)]?.presses ?? 0) > 0
    }
    let missing = core.subtracting(testedRequired)
        .map { usageName(KeyID(page: pageKeyboard, usage: $0)) }.sorted()

    lines.append("Device:        \(tester.deviceLabel)")
    lines.append("Connection:    \(tester.mode)")
    lines.append("Layout tested: \(tester.profileName) (\(core.count) required keys)")
    lines.append("")

    if missing.isEmpty {
        lines.append("[PASS] every required key registered")
    } else {
        let shown = missing.prefix(24).joined(separator: ", ")
        let rest = missing.count > 24 ? " (+\(missing.count - 24) more)" : ""
        lines.append("[FAIL] \(missing.count) key(s) never registered: \(shown)\(rest)")
    }

    let chattering = tester.stats.filter { $0.value.chatter > 0 }
    if chattering.isEmpty {
        lines.append("[PASS] no switch chatter (no release→press gap under \(Int(tester.chatterThresholdMs)) ms)")
    } else {
        lines.append("[FAIL] chatter on \(chattering.count) key(s) — worn or dirty switches:")
        for (k, s) in chattering.sorted(by: { $0.value.chatter > $1.value.chatter }).prefix(10) {
            lines.append("         \(usageName(k)): \(s.chatter) bounce(s) over \(s.presses) press(es)")
        }
    }

    let bouncy = tester.stats.filter { $0.value.shortDwell > 0 }
    if !bouncy.isEmpty {
        lines.append("[WARN] \(bouncy.count) key(s) produced presses shorter than \(Int(tester.shortDwellMs)) ms: "
            + bouncy.keys.map(usageName).sorted().joined(separator: ", "))
    }

    let orphans = tester.stats.filter { $0.value.orphanUps > 0 }
    if !orphans.isEmpty {
        lines.append("[WARN] release without press on: "
            + orphans.keys.map(usageName).sorted().joined(separator: ", ")
            + " — dropped reports over the air")
    }

    if tester.maxConcurrent >= 6 {
        lines.append("[PASS] rollover: \(tester.maxConcurrent) simultaneous keys (6KRO or better)")
    } else if tester.maxConcurrent >= 4 {
        lines.append("[WARN] rollover: only \(tester.maxConcurrent) simultaneous keys reached — test again before judging")
    } else {
        lines.append("[WARN] rollover: \(tester.maxConcurrent) keys — too few presses to judge")
    }

    let typingErrors = tester.dropped.count + tester.doubled.count
    if tester.typedIndex == 0 {
        lines.append("[SKIP] typing accuracy not run")
    } else if typingErrors == 0 {
        lines.append("[PASS] typing: \(tester.typedIndex)/\(typingTarget.count) characters, no drops or doubles")
    } else {
        lines.append("[FAIL] typing: \(tester.dropped.count) dropped, \(tester.doubled.count) doubled "
            + "(dropped: \(String(tester.dropped)) / doubled: \(String(tester.doubled)))")
    }

    let gaps = tester.burstGaps.filter { $0 < 3.0 }
    if let worst = gaps.max() {
        let verdict = worst > 0.35 ? "[WARN]" : "[PASS]"
        lines.append(String(format: "%@ link: longest stall mid-typing %.0f ms (median %.0f ms)",
                            verdict, worst * 1000, median(gaps) * 1000))
    }

    if tester.holdRuns.isEmpty {
        lines.append("[SKIP] hold test not run")
    } else {
        let bad = tester.holdRuns.filter { $0.breaks > 0 }
        if bad.isEmpty {
            lines.append("[PASS] hold: \(tester.holdRuns.count) run(s), no mid-hold dropouts")
        } else {
            lines.append("[FAIL] hold: \(bad.count) of \(tester.holdRuns.count) run(s) broke mid-hold — "
                + "intermittent Bluetooth link or failing switch")
        }
    }

    let extras = extraKeys()
    if !extras.isEmpty {
        lines.append("")
        lines.append("Fn-layer and extra keys that reported (not scored):")
        for name in extras.map(usageName) { lines.append("         \(name)") }
    }
    return lines
}

func median(_ xs: [Double]) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

func writeReport() {
    let lines = verdictLines()
    print("\u{1B}[H\u{1B}[2J", terminator: "")
    print(paint(" kbtest report ", "1;30;107") + "\n")
    for l in lines {
        print("  " + l
            .replacingOccurrences(of: "[PASS]", with: paint("[PASS]", "1;32"))
            .replacingOccurrences(of: "[FAIL]", with: paint("[FAIL]", "1;91"))
            .replacingOccurrences(of: "[WARN]", with: paint("[WARN]", "1;33"))
            .replacingOccurrences(of: "[SKIP]", with: paint("[SKIP]", "90")))
    }

    print("\n" + paint("  Per-key detail", "1"))
    let sorted = tester.stats.sorted { usageName($0.key) < usageName($1.key) }
    func pad(_ s: String, _ w: Int) -> String {
        s.count >= w ? s : s + String(repeating: " ", count: w - s.count)
    }
    func rpad(_ s: String, _ w: Int) -> String {
        s.count >= w ? s : String(repeating: " ", count: w - s.count) + s
    }
    print("  " + paint(pad("key", 18) + rpad("presses", 9) + rpad("min dwell", 11)
        + rpad("max dwell", 11) + rpad("chatter", 9) + rpad("short", 7), "4"))
    for (k, s) in sorted {
        let minD = s.minDwell.isFinite ? String(format: "%.0f ms", s.minDwell) : "-"
        let row = pad(usageName(k), 18) + rpad("\(s.presses)", 9) + rpad(minD, 11)
            + rpad(String(format: "%.0f ms", s.maxDwell), 11)
            + rpad("\(s.chatter)", 9) + rpad("\(s.shortDwell)", 7)
        print("  " + ((s.chatter + s.shortDwell) > 0 ? paint(row, "91") : row))
    }

    // JSON for diffing a retest after cleaning or a firmware update
    var json: [String: Any] = [
        "device": tester.deviceLabel,
        "layout": tester.profileName,
        "mode": tester.mode,
        "timestamp": ISO8601DateFormatter().string(from: Date()),
        "max_concurrent": tester.maxConcurrent,
        "typing": ["completed": tester.typedIndex, "target": typingTarget.count,
                   "dropped": String(tester.dropped), "doubled": String(tester.doubled)],
        "verdicts": lines,
    ]
    var keys: [[String: Any]] = []
    for (k, s) in sorted {
        keys.append(["key": usageName(k), "page": k.page, "usage": k.usage,
                     "presses": s.presses, "chatter": s.chatter, "short_dwell": s.shortDwell,
                     "min_dwell_ms": s.minDwell.isFinite ? s.minDwell : 0, "max_dwell_ms": s.maxDwell])
    }
    json["keys"] = keys

    let dir = ("~/Projects/kbtest/reports" as NSString).expandingTildeInPath
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let stamp = DateFormatter()
    stamp.dateFormat = "yyyyMMdd-HHmmss"
    let path = "\(dir)/kbtest-\(tester.mode)-\(stamp.string(from: Date())).json"
    if let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: URL(fileURLWithPath: path))
        print("\n  report written to \(path)")
    }

    print("""

      \u{1B}[1mWhat this script cannot test — check by hand before you pay\u{1B}[0m
        - Battery: charge to 100%, then run ./btwatch.sh overnight. A used cell
          that drops more than a few percent idle is near end of life.
        - Charging: confirm it charges over USB-C and still types while wired.
        - Pairing slots: pair to a second device, switch back and forth 3 times.
        - Sleep/wake: close the lid, wait a minute, reopen. Time the reconnect.
        - Range: walk 10 m away and keep typing; then type next to a USB-3 hub.
        - Feel: press every key off-centre, listen for grinding or rattle, check
          stabilisers on Space, Shift, Return and Backspace.
        - Shell: look for cracks at the screw bosses, worn legends, missing feet,
          and battery-compartment corrosion.
    """)

    if tester.profileName == "air75" {
        print("""

          \u{1B}[1mNuPhy Air75 V1 — model-specific checks\u{1B}[0m
            - Three connection paths, three separate runs. Rerun kbtest as:
                ./kbtest --layout air75 --mode wired     (USB-C cable)
                ./kbtest --layout air75 --mode 2.4g      (bundled dongle)
                ./kbtest --layout air75 --mode bt1       (Fn+1, then Fn+2, Fn+3)
              Compare the JSON reports. A board that passes wired but drops keys
              on Bluetooth has a radio or battery fault, not a switch fault.
            - The 2.4 GHz dongle is paired to the board at the factory and is the
              single most common missing accessory. Confirm it is in the box and
              that --mode 2.4g actually works; a replacement is not sold separately.
            - Rear OS switch: test both Mac and Win positions. In Mac mode the
              bottom row must report Cmd/Opt; in Win mode Alt/GUI swap. Both
              positions should give a full pass.
            - Fn layer in Mac mode should emit brightness, Mission Control,
              Spotlight, Dictation, media transport and volume. They appear in the
              "Fn layer / extra keys" strip above — anything absent is a firmware
              or switch problem on that F-key.
            - Hot-swap sockets: pull two or three switches with the included puller
              and reseat them. Bent socket legs are a known failure on used units
              and show up here as a dead key that revives when reseated.
            - Low-profile Gateron switches wear faster than full-size. Chatter in
              the table above is the signal; a used board with chatter on common
              keys (E, T, Space) has real mileage on it.
            - RGB: hold Fn and cycle the backlight modes; look for dead or
              colour-shifted LEDs, especially under the bottom row.
            - Ask the seller which firmware is on it. Early Air75 V1 firmware had a
              slow Bluetooth wake; NuPhy published updates for it.
        """)
    }
}

// MARK: - Startup

func parseArgs() -> (layout: String, device: Int?, useTap: Bool, mode: String) {
    var layout = "tkl"
    var device: Int?
    var useTap = true
    var mode = "unspecified"
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--layout": if let v = it.next() { layout = v }
        case "--device": if let v = it.next() { device = Int(v) }
        case "--mode": if let v = it.next() { mode = v }
        case "--no-tap": useTap = false
        case "--preview", "--report": break   // handled after setup; synthetic frame or report
        case "--help", "-h":
            print("""
            usage: kbtest [--layout air75|60|65|75|tkl|full] [--mode LABEL]
                          [--device N] [--no-tap]

              --layout   which keys count as required coverage (default tkl)
              --mode     label for this run: wired, 2.4g, bt1, bt2, bt3, win, mac.
                         Tags the report so you can diff one connection path
                         against another.
              --device   skip the picker and use device N from the list
              --no-tap   do not swallow keystrokes (they will hit your shell)

            Run one pass per connection path and compare the JSON in ./reports.
            """)
            exit(0)
        default:
            FileHandle.standardError.write("unknown argument \(a)\n".data(using: .utf8)!)
            exit(2)
        }
    }
    return (layout, device, useTap, mode)
}

let args = parseArgs()
guard let required = profiles[args.layout] else {
    print("unknown layout \(args.layout); choose one of \(profiles.keys.sorted().joined(separator: ", "))")
    exit(2)
}
tester.profileName = args.layout
tester.required = required
tester.optional = optionalUsages[args.layout] ?? []
tester.mode = args.mode.replacingOccurrences(of: "/", with: "-")
drawnUsages = Set(rows(for: args.layout).flatMap { $0.map(\.usage) }).subtracting([0, fnSentinel])

// --preview draws one frame with synthetic state so the layout can be checked
// without a keyboard attached.
if CommandLine.arguments.contains("--preview") {
    tester.deviceLabel = "NuPhy Air75  [Bluetooth, 05AC:024F]"
    tester.tapActive = true
    for u in [4, 22, 7, 9, 20, 26, 8, 21, 44, 225, 40, 58, 59, 76, 82, 41] {
        let s = tester.stat(KeyID(page: pageKeyboard, usage: UInt32(u)))
        s.presses = 1
        s.minDwell = 84
        s.maxDwell = 120
    }
    let bad = tester.stat(KeyID(page: pageKeyboard, usage: 23))
    bad.presses = 3; bad.chatter = 2; bad.minDwell = 9; bad.maxDwell = 110
    tester.held = [KeyID(page: pageKeyboard, usage: 27), KeyID(page: pageKeyboard, usage: 224)]
    tester.maxConcurrent = 7
    for u: UInt32 in [0x0CD, 0x0E9, 0x06F, 0x29F] {
        tester.stat(KeyID(page: pageConsumer, usage: u)).presses = 1
    }
    if CommandLine.arguments.contains("--report") {
        tester.dropped = ["o"]
        tester.typedIndex = typingTarget.count
        tester.burstGaps = [0.08, 0.11, 0.42, 0.09]
        tester.holdRuns = [("A", 5.1, 0), ("Space", 4.9, 2)]
        writeReport()
    } else {
        render()
    }
    exit(0)
}

if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
    print("Requesting Input Monitoring permission — approve it, then run kbtest again.")
    _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    print("If no prompt appeared: System Settings > Privacy & Security > Input Monitoring,")
    print("add your terminal app, then restart the terminal.")
    exit(1)
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let matching: [[String: Any]] = [
    [kIOHIDDeviceUsagePageKey: 0x01, kIOHIDDeviceUsageKey: 0x06],   // keyboard
    [kIOHIDDeviceUsagePageKey: 0x01, kIOHIDDeviceUsageKey: 0x07],   // keypad
    [kIOHIDDeviceUsagePageKey: 0x0C, kIOHIDDeviceUsageKey: 0x01],   // consumer control
]
IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)
let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
guard openResult == kIOReturnSuccess else {
    print(String(format: "IOHIDManagerOpen failed (0x%08X). Grant Input Monitoring to your terminal.", openResult))
    exit(1)
}

let devices = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>).map {
    Array($0).sorted { describe($0) < describe($1) }
} ?? []

guard !devices.isEmpty else {
    print("No keyboard-class HID devices found. Is the keyboard paired and awake?")
    exit(1)
}

var chosenIndex: Int
if let d = args.device, d >= 0, d < devices.count {
    chosenIndex = d
} else {
    print(paint("Keyboards visible to the system:", "1"))
    for (i, d) in devices.enumerated() {
        let transport = (prop(d, kIOHIDTransportKey) as? String ?? "").lowercased()
        let hint = transport.contains("bluetooth") ? paint("  <- bluetooth", "36") : ""
        print("  [\(i)] \(describe(d))\(hint)")
    }
    print("  [a] accept presses from any of them")
    print("\nWhich device is the keyboard under test? ", terminator: "")
    let answer = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
    if answer.lowercased() == "a" {
        chosenIndex = -1
    } else if let n = Int(answer), n >= 0, n < devices.count {
        chosenIndex = n
    } else {
        chosenIndex = devices.firstIndex {
            ((prop($0, kIOHIDTransportKey) as? String) ?? "").lowercased().contains("bluetooth")
        } ?? 0
        print("Defaulting to [\(chosenIndex)]")
    }
}

if chosenIndex >= 0 {
    tester.deviceFilter = deviceKey(devices[chosenIndex])
    tester.deviceLabel = describe(devices[chosenIndex])
} else {
    tester.deviceLabel = "any keyboard"
}

IOHIDManagerRegisterInputValueCallback(manager, hidCallback, nil)
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

if args.useTap {
    tester.tapActive = installTap()
    if !tester.tapActive {
        print("""

        Could not create an event tap, so your keystrokes will also reach the shell.
        Grant Accessibility to your terminal (System Settings > Privacy & Security >
        Accessibility) for a clean run, or pass --no-tap to silence this notice.
        Continuing in 3 seconds...
        """)
        Thread.sleep(forTimeInterval: 3)
    }
}

enterRawMode()
atexit { leaveRawMode() }
signal(SIGINT) { _ in leaveRawMode(); exit(130) }
signal(SIGTERM) { _ in leaveRawMode(); exit(143) }

var advanceArmed = true
let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
    // drain anything that leaked to the terminal so the shell stays clean
    var buf = [UInt8](repeating: 0, count: 64)
    while read(STDIN_FILENO, &buf, 64) > 0 {}

    if tester.quitRequested {
        CFRunLoopStop(CFRunLoopGetCurrent())
        return
    }
    if let escDown = tester.escDownAt, tester.now() - escDown > 1.0, advanceArmed {
        advanceArmed = false
        if let next = Phase(rawValue: tester.phase.rawValue + 1), next != .report {
            tester.phase = next
            tester.lastTypedAt = nil
        } else {
            tester.quitRequested = true
        }
    }
    if tester.escDownAt == nil { advanceArmed = true }
    render()
}
RunLoop.current.add(timer, forMode: .default)

_ = fcntl(STDIN_FILENO, F_SETFL, fcntl(STDIN_FILENO, F_GETFL) | O_NONBLOCK)
render()
CFRunLoopRun()

if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
leaveRawMode()
writeReport()
