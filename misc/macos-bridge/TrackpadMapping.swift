// Trackpad handling for the DeskHop macOS Bridge: Mac trackpad movement, clicks and scrolling turned into what
// the board needs. No system calls here, so it can be tested on its own.

/// DeskHop's absolute screen coordinates go from 0 to this on both axes, whatever the screen size.
let screenCoordinateMax = 32767.0

/// Trackpad scrolling, in points, that makes one mouse wheel step on the other computer.
let pointsPerWheelStep = 20.0

/// How far, in points, the trackpad must push past the Mac's edge to switch to the other computer.
let edgePushThreshold = 10.0

/// Mouse button bits as the board expects them, from a macOS mouse button number.
func mouseButtonBit(_ buttonNumber: Int64) -> UInt8 {
    buttonNumber >= 0 && buttonNumber < 8 ? UInt8(1) << UInt8(buttonNumber) : 0
}

/// Trackpad input held for the other computer.
struct TrackpadState {
    var buttons: UInt8 = 0
    private var remainderX = 0.0, remainderY = 0.0
    private var scrollVertical = 0.0, scrollHorizontal = 0.0

    /// Movement in Mac points to DeskHop screen coordinates: crossing the Mac's screen crosses the other screen.
    /// Fractions are kept for the next movement, so slow movement isn't lost.
    mutating func move(dx: Double, dy: Double, screenWidth: Double, screenHeight: Double) -> (x: Int16, y: Int16) {
        remainderX += dx * screenCoordinateMax / screenWidth
        remainderY += dy * screenCoordinateMax / screenHeight
        let x = clampedInt16(remainderX.rounded(.towardZero)), y = clampedInt16(remainderY.rounded(.towardZero))
        remainderX -= Double(x)
        remainderY -= Double(y)
        return (x, y)
    }

    /// Smooth trackpad scrolling (points, positive moves the content down or right) to wheel and pan steps.
    /// A positive wheel step scrolls up and a positive pan step scrolls right, so the pan sign is flipped.
    mutating func scroll(vertical: Double, horizontal: Double) -> (wheel: Int8, pan: Int8) {
        scrollVertical += vertical
        scrollHorizontal += horizontal
        let wheel = steps(&scrollVertical), pan = steps(&scrollHorizontal)
        return (wheel, Int8(clamping: -Int(pan)))
    }

    mutating func reset() {
        self = TrackpadState()
    }

    private func steps(_ accumulated: inout Double) -> Int8 {
        let whole = (accumulated / pointsPerWheelStep).rounded(.towardZero)
        accumulated -= whole * pointsPerWheelStep
        return Int8(clamping: Int(whole))
    }

    private func clampedInt16(_ value: Double) -> Int16 {
        Int16(max(-32767, min(32767, value)))
    }
}

/// Payload of a trackpad ('M') frame: buttons, x and y (int16 little endian), wheel, pan.
func mousePayload(buttons: UInt8, x: Int16, y: Int16, wheel: Int8, pan: Int8) -> [UInt8] {
    let ux = UInt16(bitPattern: x), uy = UInt16(bitPattern: y)
    return [buttons, UInt8(ux & 0xFF), UInt8(ux >> 8), UInt8(uy & 0xFF), UInt8(uy >> 8),
            UInt8(bitPattern: wheel), UInt8(bitPattern: pan), 0]
}

/// Payload of a switch ('S') frame: where on the screen's height the pointer crossed (int16 little endian).
func switchPayload(y: Double, top: Double, height: Double) -> [UInt8] {
    let fraction = max(0, min(1, (y - top) / height))
    let coordinate = UInt16(fraction * screenCoordinateMax)
    return [UInt8(coordinate & 0xFF), UInt8(coordinate >> 8), 0, 0, 0, 0, 0, 0]
}

/// Notices the trackpad pushing past the Mac's edge towards the other computer.
struct EdgePush {
    private var pushed = 0.0
    private var lastSwitch = -Double.infinity

    /// `atEdge`: the pointer is at the edge towards the other computer. `towardsOther`: movement in that direction.
    /// Returns true when it's time to switch.
    mutating func update(atEdge: Bool, towardsOther: Double, now: Double) -> Bool {
        guard atEdge, towardsOther > 0 else {
            if !atEdge { pushed = 0 }
            return false
        }
        pushed += towardsOther
        guard pushed >= edgePushThreshold, now - lastSwitch > 0.5 else { return false }
        pushed = 0
        lastSwitch = now
        return true
    }
}
