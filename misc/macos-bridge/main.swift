// DeskHop macOS Bridge.
//
// Lets the Mac's own keyboard and trackpad (e.g. a MacBook's) work on the other computer.
// While the board this Mac is plugged into reports that the other output is active, keys and
// trackpad input are taken away from macOS and sent to the board over its USB serial (CDC)
// interface. The board must run firmware built with -DDH_CDC_KEYBOARD=ON. See README.md in
// this folder.
//
// It runs as a menu bar app; build the app bundle with build-app.sh.

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit
import IOKit.serial

// MARK: - Options

var portPath: String?
var verbose = false

let logTimeFormat: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter
}()

func log(_ message: String) {
    FileHandle.standardError.write("[\(logTimeFormat.string(from: Date()))] \(message)\n".data(using: .utf8)!)
}

func debug(_ message: String) {
    if verbose { log(message) }
}

do {
    var args = CommandLine.arguments.dropFirst()
    while let arg = args.popFirst() {
        switch arg {
        case "--port", "-p":
            guard let value = args.popFirst() else { log("--port needs a path"); exit(2) }
            portPath = value
        case "--verbose", "-v":
            verbose = true
        case "--help", "-h":
            print("""
                Usage: deskhop-macos-bridge [--port /dev/cu.usbmodemXXXX] [--verbose]

                Sends this Mac's keyboard to the other computer while DeskHop's other output is active.
                Without --port, the serial port of the connected "DeskHop Switch" is found automatically.
                """)
            exit(0)
        default:
            log("Unknown argument \(arg), see --help")
            exit(2)
        }
    }
}

// MARK: - Serial link to the board

let statusTimeout: TimeInterval = 1.5  // The board sends its status every 0.5 s

var serialFd: Int32 = -1
var serialPath: String?
var readSource: DispatchSourceRead?
var lineBuffer = Data()
var waitingLogged = false

var boardRole: Character?
var activeOutput: Character?
var lastStatus = Date.distantPast

/// Find the callout device of the USB serial interface whose USB device is called "DeskHop Switch".
func findDeskHopPorts() -> [String] {
    var found: [String] = []
    var iterator: io_iterator_t = 0
    let matching = IOServiceMatching(kIOSerialBSDServiceValue)

    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iterator) }

    while case let service = IOIteratorNext(iterator), service != 0 {
        defer { IOObjectRelease(service) }

        let product = IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, "USB Product Name" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? String

        if product == "DeskHop Switch",
           let path = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0)?
               .takeRetainedValue() as? String {
            found.append(path)
        }
    }
    return found
}

func openSerial() {
    let path: String
    if let portPath {
        path = portPath
    } else {
        let ports = findDeskHopPorts()
        guard ports.count == 1 else {
            if !waitingLogged {
                log(ports.isEmpty
                    ? "Waiting for a DeskHop board with a serial interface"
                    : "More than one DeskHop serial port (\(ports.joined(separator: ", "))), use --port")
                waitingLogged = true
            }
            return
        }
        path = ports[0]
    }

    let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
    guard fd >= 0 else {
        if !waitingLogged {
            log("Can't open \(path): \(String(cString: strerror(errno)))")
            waitingLogged = true
        }
        return
    }

    var tio = termios()
    tcgetattr(fd, &tio)
    cfmakeraw(&tio)
    tio.c_cflag |= tcflag_t(CLOCAL | CREAD)
    tcsetattr(fd, TCSANOW, &tio)

    // The board only talks to us once DTR is set (TIOCMBIS with TIOCM_DTR | TIOCM_RTS)
    var lines: Int32 = 0x006
    _ = ioctl(fd, 0x8004_746c, &lines)

    serialFd = fd
    lineBuffer.removeAll()
    waitingLogged = false

    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    source.setEventHandler { readSerial() }
    source.setCancelHandler { close(fd) }
    source.resume()
    readSource = source

    serialPath = path
    log("Connected to \(path)")
    updateStatusItem()
}

func closeSerial(_ reason: String) {
    guard serialFd >= 0 else { return }
    log("Disconnected: \(reason)")
    readSource?.cancel()
    readSource = nil
    serialFd = -1
    serialPath = nil
    lastStatus = .distantPast
    updateForwarding()
    updateStatusItem()
}

func readSerial() {
    var buffer = [UInt8](repeating: 0, count: 512)
    let count = read(serialFd, &buffer, buffer.count)

    if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) {
        closeSerial(count == 0 ? "port closed" : String(cString: strerror(errno)))
        return
    }
    guard count > 0 else { return }

    lineBuffer.append(contentsOf: buffer[0..<count])

    while let newline = lineBuffer.firstIndex(of: 0x0A) {
        let line = String(decoding: lineBuffer[lineBuffer.startIndex..<newline], as: UTF8.self)
        lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
        parseLine(line)
    }

    // Debug firmware prints other lines too, don't let garbage pile up
    if lineBuffer.count > 1024 { lineBuffer.removeAll() }
}

/// Status line: "DESKHOP-KBD role=A active=B"
func parseLine(_ line: String) {
    guard let range = line.range(of: "DESKHOP-KBD role=") else { return }
    let rest = Array(line[range.upperBound...])

    guard rest.count >= 10, String(rest[1...8]) == " active=",
          "AB".contains(rest[0]), "AB".contains(rest[9]) else { return }

    let role = rest[0], active = rest[9]
    if role != boardRole || active != activeOutput {
        debug("Board role \(role), active output \(active)")
    }

    boardRole = role
    activeOutput = active
    lastStatus = Date()
    updateForwarding()
}

// Timing of forwarded keys, logged with --verbose: macOS event -> written to the board, and the write itself
var eventTimestamp: CGEventTimestamp = 0
var latencySamples: [(age: Double, write: Double)] = []

func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// CGEvent timestamps are nanoseconds on some Macs and mach ticks on others; only one gives a plausible age.
func eventAgeMs(_ timestamp: CGEventTimestamp, nowNs now: UInt64) -> Double? {
    var timebase = mach_timebase_info()
    mach_timebase_info(&timebase)
    let fromNs = (Double(now) - Double(timestamp)) / 1e6
    let fromTicks = (Double(mach_absolute_time()) - Double(timestamp)) * Double(timebase.numer) / Double(timebase.denom) / 1e6
    return [fromNs, fromTicks].first { $0 >= 0 && $0 < 10_000 }
}

func recordLatency(writeStart: UInt64, writeEnd: UInt64) {
    guard verbose, eventTimestamp != 0, let age = eventAgeMs(eventTimestamp, nowNs: writeEnd) else { return }
    latencySamples.append((age, Double(writeEnd - writeStart) / 1e6))

    guard latencySamples.count >= 30 else { return }
    let ages = latencySamples.map(\.age), writes = latencySamples.map(\.write)
    log(String(format: "Last %d reports: key event to board avg %.2f ms, max %.2f ms; write avg %.3f ms, max %.3f ms",
               latencySamples.count, ages.reduce(0, +) / Double(ages.count), ages.max()!,
               writes.reduce(0, +) / Double(writes.count), writes.max()!))
    latencySamples.removeAll()
}

/// Frame: 0x02, type ('K' keyboard, 'M' trackpad, 'S' switch), 8-byte payload, XOR of type and payload.
func sendFrame(_ type: Character, _ payload: [UInt8]) -> Bool {
    guard serialFd >= 0 else { return false }

    let typeByte = type.asciiValue!
    let checksum = payload.reduce(typeByte, ^)
    let frame: [UInt8] = [0x02, typeByte] + payload + [checksum]

    let writeStart = nowNs()
    let written = frame.withUnsafeBytes { write(serialFd, $0.baseAddress, $0.count) }
    let writeEnd = nowNs()

    if written != frame.count {
        closeSerial("write failed: \(written < 0 ? String(cString: strerror(errno)) : "short write")")
        return false
    }
    if type == "K" { recordLatency(writeStart: writeStart, writeEnd: writeEnd) }
    return true
}

func sendReport(_ modifier: UInt8, _ keys: [UInt8]) -> Bool {
    var report: [UInt8] = [modifier, 0] + keys.prefix(6)
    report += [UInt8](repeating: 0, count: 8 - report.count)
    return sendFrame("K", report)
}

// MARK: - Keyboard capture

log("Started (pid \(getpid()))")

enum Owner { case mac, board }

var forwarding = false
var owners: [UInt16: Owner] = [:]  // Which computer got the key down, so the key up goes there too
var keyboard = KeyboardState()
var lastSent: Report?
var capsLockOn = CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
var eventTap: CFMachPort?

func sendState() {
    let target = Report(modifier: keyboard.reportModifiers, keys: keyboard.reportKeys)
    for step in reportSteps(from: lastSent, to: target) {
        if step.settle { usleep(useconds_t(modifierSettleDelay * 1_000_000)) }
        guard sendReport(step.report.modifier, step.report.keys) else { return }
        lastSent = step.report
    }
}

func releaseAll() {
    keyboard.releaseAll()
    sendState()
}

/// Capture keys only while the board recently told us the other output is active.
func updateForwarding() {
    let fresh = serialFd >= 0 && Date().timeIntervalSince(lastStatus) < statusTimeout
    let shouldForward = fresh && boardRole != nil && activeOutput != boardRole

    guard shouldForward != forwarding else { return }
    forwarding = shouldForward
    log(forwarding ? "Typing on the other computer" : "Typing on this Mac")
    trackpad.reset()
    forwardingSince = nowNs()
    updateStatusItem()

    if !forwarding {
        // The board releases all keys when it switches outputs. Repeat that in case we stopped for another reason.
        if serialFd >= 0 { releaseAll() }
        lastSent = nil
    }
}

/// Switch back to this Mac with DeskHop's own output toggle shortcut (HOTKEY_MODIFIER + HOTKEY_TOGGLE in
/// src/include/user_config.h, Left Ctrl + Caps Lock by default). The board acts on it and doesn't pass it on.
func switchToThisMac() {
    log("Switching to this Mac")
    if sendReport(0x01, [capsLockUsage]) { _ = sendReport(0x00, []) }
    lastSent = nil
}

/// Which computer a key going down or up belongs to.
func owner(_ keycode: UInt16, isDown: Bool) -> (owner: Owner, isNew: Bool) {
    if isDown {
        if let existing = owners[keycode] { return (existing, false) }  // Auto-repeat
        let owner: Owner = forwarding ? .board : .mac
        owners[keycode] = owner
        return (owner, true)
    }
    return (owners.removeValue(forKey: keycode) ?? (forwarding ? .board : .mac), true)
}

func keyDown(_ keycode: UInt16) -> Owner {
    let (owner, isNew) = owner(keycode, isDown: true)
    guard owner == .board, isNew else { return owner }

    if keycode == switchKeycode && keyboard.isSwitchCombination {
        switchToThisMac()
    } else if keyboard.keyDown(keycode) {
        sendState()
    }
    return owner
}

func keyUp(_ keycode: UInt16) -> Owner {
    let (owner, _) = owner(keycode, isDown: false)
    if owner == .board {
        keyboard.keyUp(keycode)
        if forwarding { sendState() }
    }
    return owner
}

func modifierChanged(_ keycode: UInt16, bit: UInt8, isDown: Bool) -> Owner {
    let (owner, isNew) = owner(keycode, isDown: isDown)
    guard owner == .board, isNew else { return owner }

    keyboard.modifierChanged(bit: bit, isDown: isDown)
    if forwarding { sendState() }
    return owner
}

/// macOS reports Caps Lock as a toggle rather than press and release, so send a tap whenever it toggles.
func capsLockChanged(_ event: CGEvent) -> Unmanaged<CGEvent>? {
    let isOn = event.flags.contains(.maskAlphaShift)
    let toggled = isOn != capsLockOn
    capsLockOn = isOn

    guard forwarding else { return Unmanaged.passUnretained(event) }

    if toggled {
        keyboard.heldKeys.append(HeldKey(keycode: capsLockKeycode, usage: capsLockUsage))
        sendState()
        keyboard.keyUp(capsLockKeycode)
        sendState()
    }
    return nil
}

// MARK: - Trackpad capture

var trackpad = TrackpadState()
var buttonOwners: [Int64: Owner] = [:]  // Like owners, for mouse buttons
var edgePush = EdgePush()
var forwardingSince: UInt64 = 0

/// Right after the board switches to the other output, it sends its last pointer position to this Mac. If that
/// arrives after we learn about the switch, it would be mistaken for trackpad movement and could switch straight back.
let switchSettleNs: UInt64 = 150_000_000
var displayCache: (bounds: [CGRect], time: Double) = ([], -Double.infinity)

let mouseEventTypes: Set<UInt32> = [1, 2, 3, 4, 5, 6, 7, 22, 25, 26, 27]  // Buttons, movement, drags, scroll
// Trackpad gestures (rotate, begin/end gesture, gesture, magnify, swipe, smart magnify, quick look, pressure)
let gestureEventTypes: Set<UInt32> = [18, 19, 20, 29, 30, 31, 32, 33, 34]

func displays() -> [CGRect] {
    let now = Double(nowNs()) / 1e9
    if now - displayCache.time > 2 {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        displayCache = (ids.prefix(Int(count)).map { CGDisplayBounds($0) }, now)
    }
    return displayCache.bounds
}

/// Size of the screen the Mac cursor is on, used to scale trackpad movement.
func screenSize(at point: CGPoint) -> CGSize {
    (displays().first { $0.contains(point) } ?? CGDisplayBounds(CGMainDisplayID())).size
}

func sendTrackpad(x: Int16 = 0, y: Int16 = 0, wheel: Int8 = 0, pan: Int8 = 0) {
    _ = sendFrame("M", mousePayload(buttons: trackpad.buttons, x: x, y: y, wheel: wheel, pan: pan))
}

/// While the Mac's own output is active: switch when the trackpad pushes past the right edge of the rightmost display.
func checkEdgePush(_ event: CGEvent) {
    let location = event.location
    let all = displays()
    guard let display = all.first(where: { $0.contains(location) }) else { return }

    let rightmost = all.map(\.maxX).max() ?? display.maxX
    let atEdge = display.maxX == rightmost && location.x >= display.maxX - 1
    let dx = event.getDoubleValueField(.mouseEventDeltaX)

    if edgePush.update(atEdge: atEdge, towardsOther: dx, now: Double(nowNs()) / 1e9) {
        debug("Trackpad pushed past the right edge, switching")
        _ = sendFrame("S", switchPayload(y: location.y, top: display.minY, height: display.height))
    }
}

func handleMouse(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
    let raw = type.rawValue

    if gestureEventTypes.contains(raw) {
        return forwarding ? nil : Unmanaged.passUnretained(event)
    }

    let settling = forwarding && nowNs() - forwardingSince < switchSettleNs

    switch type {
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        let owner: Owner = forwarding ? .board : .mac
        buttonOwners[button] = owner
        guard owner == .board else { return Unmanaged.passUnretained(event) }
        trackpad.buttons |= mouseButtonBit(button)
        sendTrackpad()
        return nil

    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        let owner = buttonOwners.removeValue(forKey: button) ?? (forwarding ? .board : .mac)
        guard owner == .board else { return Unmanaged.passUnretained(event) }
        trackpad.buttons &= ~mouseButtonBit(button)
        if forwarding { sendTrackpad() }
        return nil

    case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
        guard forwarding else {
            if type == .mouseMoved { checkEdgePush(event) }
            return Unmanaged.passUnretained(event)
        }
        guard !settling else { return nil }
        let size = screenSize(at: event.location)
        let move = trackpad.move(dx: event.getDoubleValueField(.mouseEventDeltaX),
                                 dy: event.getDoubleValueField(.mouseEventDeltaY),
                                 screenWidth: size.width, screenHeight: size.height)
        if move.x != 0 || move.y != 0 { sendTrackpad(x: move.x, y: move.y) }
        return nil

    case .scrollWheel:
        guard forwarding else { return Unmanaged.passUnretained(event) }
        guard !settling else { return nil }
        let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let vertical = continuous ? event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            : Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)) * pointsPerWheelStep
        let horizontal = continuous ? event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            : Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)) * pointsPerWheelStep
        let steps = trackpad.scroll(vertical: vertical, horizontal: horizontal)
        if steps.wheel != 0 || steps.pan != 0 { sendTrackpad(wheel: steps.wheel, pan: steps.pan) }
        return nil

    default:
        return Unmanaged.passUnretained(event)
    }
}

func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
        return Unmanaged.passUnretained(event)
    }

    updateForwarding()  // Stops capturing as soon as the board goes quiet

    eventTimestamp = event.timestamp
    defer { eventTimestamp = 0 }

    if mouseEventTypes.contains(type.rawValue) || gestureEventTypes.contains(type.rawValue) {
        return handleMouse(type, event)
    }

    let keycode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
    let owner: Owner

    switch type {
    case .keyDown:
        owner = keyDown(keycode)
    case .keyUp:
        owner = keyUp(keycode)
    case .flagsChanged:
        if keycode == capsLockKeycode {
            return capsLockChanged(event)
        }
        guard let modifier = modifierKeys[keycode] else {
            return forwarding ? nil : Unmanaged.passUnretained(event)
        }
        let isDown = event.flags.rawValue & modifier.flag != 0
        owner = modifierChanged(keycode, bit: modifier.bit, isDown: isDown)
    default:
        return Unmanaged.passUnretained(event)
    }

    return owner == .board ? nil : Unmanaged.passUnretained(event)
}

// MARK: - Menu bar

let app = NSApplication.shared
let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
let menu = NSMenu()
let boardMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
let typingMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
let accessibilityMenuItem = NSMenuItem(title: "Allow in Accessibility…", action: nil, keyEquivalent: "")
let logMenuItem = NSMenuItem(title: "Open Log", action: nil, keyEquivalent: "")
let quitMenuItem = NSMenuItem(title: "Quit DeskHop macOS Bridge", action: nil, keyEquivalent: "q")

/// Where launchd (or the shell) sends our output, if it's a regular file.
let logFileURL: URL? = {
    var stats = stat()
    guard fstat(STDERR_FILENO, &stats) == 0, (stats.st_mode & S_IFMT) == S_IFREG else { return nil }
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(STDERR_FILENO, F_GETPATH, &path) == 0 else { return nil }
    return URL(fileURLWithPath: String(cString: path))
}()

/// Calls a closure when a menu item is chosen.
final class MenuAction: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func run() { handler() }
}
var menuActions: [MenuAction] = []

func setAction(_ item: NSMenuItem, _ handler: @escaping () -> Void) {
    let action = MenuAction(handler)
    menuActions.append(action)
    item.target = action
    item.action = #selector(MenuAction.run)
}

func updateStatusItem() {
    let trusted = eventTap != nil
    let symbol: String
    let description: String

    if !trusted {
        symbol = "exclamationmark.triangle"
        description = "DeskHop: needs Accessibility permission"
    } else if serialFd < 0 {
        symbol = "keyboard.badge.ellipsis"
        description = "DeskHop: board not connected"
    } else if forwarding {
        symbol = "keyboard.fill"
        description = "DeskHop: typing on the other computer"
    } else {
        symbol = "keyboard"
        description = "DeskHop: typing on this Mac"
    }

    if let button = statusItem.button {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        button.image?.isTemplate = true
        button.appearsDisabled = trusted && serialFd < 0
        button.toolTip = description
    }

    boardMenuItem.title = serialPath.map { "Board: connected (\($0))" } ?? "Board: not connected"
    typingMenuItem.title = forwarding ? "Typing on: other computer" : "Typing on: this Mac"
    accessibilityMenuItem.isHidden = trusted
}

func quit() {
    if forwarding { releaseAll() }
    log("Quit")
    exit(0)
}

boardMenuItem.isEnabled = false
typingMenuItem.isEnabled = false
setAction(accessibilityMenuItem) {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
}
setAction(logMenuItem) {
    if let logFileURL { NSWorkspace.shared.open(logFileURL) }
}
setAction(quitMenuItem) { quit() }
logMenuItem.isHidden = logFileURL == nil

for item in [boardMenuItem, typingMenuItem, accessibilityMenuItem, .separator(), logMenuItem, quitMenuItem] {
    menu.addItem(item)
}
menu.autoenablesItems = false
statusItem.menu = menu

// MARK: - Keyboard capture setup

let eventMask = [CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue, CGEventType.flagsChanged.rawValue]
    .reduce(UInt64(0)) { $0 | (1 << UInt64($1)) }
    | mouseEventTypes.union(gestureEventTypes).reduce(UInt64(0)) { $0 | (1 << UInt64($1)) }

func startCapture() -> Bool {
    guard let tap = CGEvent.tapCreate(
        tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: CGEventMask(eventMask),
        callback: { _, type, event, _ in handle(type, event) }, userInfo: nil)
    else { return false }

    let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    eventTap = tap
    updateStatusItem()
    return true
}

// Asking with the prompt option adds this app to the Accessibility list and shows the system dialog.
let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)

if !(trusted && startCapture()) {
    log("Waiting for permission: allow DeskHop macOS Bridge in System Settings > Privacy & Security > Accessibility")
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { timer in
        if AXIsProcessTrusted() && startCapture() {
            log("Accessibility allowed")
            timer.invalidate()
        }
    }
}

// MARK: - Main loop

// Connect, reconnect after the board is unplugged, and notice when status lines stop coming.
let timer = DispatchSource.makeTimerSource(queue: .main)
timer.schedule(deadline: .now(), repeating: 0.5)
timer.setEventHandler {
    if serialFd < 0 { openSerial() }
    updateForwarding()
}
timer.resume()

// Leave the other computer with no keys held down
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { quit() }
    source.resume()
    signalSources.append(source)
}

updateStatusItem()
app.setActivationPolicy(.accessory)
app.run()
