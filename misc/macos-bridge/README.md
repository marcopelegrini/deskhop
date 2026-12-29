# DeskHop macOS Bridge

Lets the Mac's own keyboard and trackpad, for example a MacBook's, work on the other computer through DeskHop.
Nothing is installed on the other computer and no network is used.

## Requirements

- The board plugged into the Mac runs firmware built with `-DDH_CDC_KEYBOARD=ON`.
  The other board needs no change.
- The program, or the terminal app that starts it, is allowed in
  **System Settings > Privacy & Security > Accessibility**.
  Until then, the program waits and shows a warning icon in the menu bar.

## Build

Firmware for the board plugged into the Mac:

```shell
cmake -S . -B build -DDH_CDC_KEYBOARD=ON
cmake --build build
```

Add `-DDH_DEBUG_CDC_FLASH=ON` to keep the CDC `flash` command for later firmware upgrades.

The bridge is a menu bar app.
Build it from this folder with the Xcode command line tools:

```shell
./build-app.sh
```

This creates `build/DeskHop macOS Bridge.app`; pass another folder as the first argument to build there.

macOS ties the Accessibility permission to the app's signature.
An ad hoc signature changes with every build, so a rebuilt app needs the permission again.
To keep it, sign with a code signing identity: set `SIGN_IDENTITY`, or create a self-signed code signing certificate
named `DeskHop macOS Bridge Signing` (Keychain Access > Certificate Assistant > Create a Certificate), which the
script uses when it's in the keychain.

## Run

Open the app, or run its executable to see the log in the terminal:

```shell
"build/DeskHop macOS Bridge.app/Contents/MacOS/deskhop-macos-bridge" --verbose
```

On first start the app asks for Accessibility, which adds it to the list in
**System Settings > Privacy & Security > Accessibility**, and waits until it's allowed.
It finds the serial port of the connected **DeskHop Switch** and reconnects if the board is unplugged.
Use `--port /dev/cu.usbmodemXXXX` if it can't, and `--verbose` to log every output change and, every 30 reports, the
time from the key event to the write to the board.

The menu bar icon shows the state:

| Icon                     | Meaning                                  |
|--------------------------|------------------------------------------|
| Warning triangle         | Accessibility isn't allowed yet          |
| Keyboard with dots, dim  | No board connected                       |
| Keyboard outline         | Typing on this Mac                       |
| Filled keyboard          | Typing on the other computer             |

Its menu shows the board and output, opens the log when output goes to a file, and quits the app.

### Start at login

Load the app's executable as a launchd agent (`~/Library/LaunchAgents/<label>.plist`) with `--verbose`,
`RunAtLoad`, `LimitLoadToSessionType` set to `Aqua`, and `StandardOutPath` and `StandardErrorPath` set to a log file.
With `KeepAlive` set to restart only after a failed exit, launchd restarts it if it fails but not after **Quit**.

## Behavior

- While the other output is active, the Mac's keys go to the other computer and the Mac doesn't receive them.
  While the Mac's output is active, nothing changes.
- A key goes up on the computer that received it going down, so moving the mouse while holding a key doesn't leave it
  stuck on either computer.
- Keys are mapped Mac-style, so Mac shortcuts keep working on Windows:

  | Mac key   | Sent as          |
  |-----------|------------------|
  | Command   | Ctrl             |
  | Control   | Windows key      |
  | Option    | Alt              |
  | fn        | not sent         |

  | Mac shortcut               | Sent as                       |
  |----------------------------|-------------------------------|
  | Cmd+Tab, Cmd+Shift+Tab     | Alt+Tab, Alt+Shift+Tab        |
  | Cmd+Q                      | Alt+F4                        |
  | Cmd+Left, Cmd+Right        | Home, End                     |
  | Cmd+Up, Cmd+Down           | Ctrl+Home, Ctrl+End           |
  | Option+Left, Option+Right  | Ctrl+Left, Ctrl+Right         |
  | Option+Delete, Cmd+Delete  | Ctrl+Backspace (delete word)  |

  Option alone isn't sent, because Windows opens an app's menus when Alt is pressed and released alone; Alt is sent
  once a key that uses it is pressed.
  The mapping is in `KeyMapping.swift`.
- **Ctrl+Option+Command+K** switches back to the Mac.
  It sends DeskHop's output toggle shortcut (Left Ctrl + Caps Lock by default) to the board, which switches without
  passing it on.
- The bridge doesn't capture system-defined key events, which macOS uses for brightness, volume and media keys, so
  those keep working on the Mac.
- Other DeskHop shortcuts work from the Mac's keyboard while the other output is active, typed with the mapped keys:
  for example, Command + Caps Lock arrives as Left Ctrl + Caps Lock.
  They can't switch away from the Mac, because the Mac's keys aren't sent then; move the mouse instead.
- The trackpad works like a mouse plugged into DeskHop:
  - Pushing the pointer past the right edge of the Mac's rightmost display switches to the other computer at the same
    height, after about 10 points of push.
  - While the other output is active, movement, clicks, right-clicks, drags and two-finger scrolling go to the other
    computer, and crossing its border switches back as usual.
    Crossing the Mac's screen with the trackpad crosses the other screen.
  - Movement and scrolling in the first 150 ms after switching to the other computer are ignored: the board's last
    pointer position for the Mac can arrive in that time and mustn't be sent back as trackpad movement.
  - Pinch, swipe and other trackpad gestures are dropped while the other output is active.
  - Movement, scrolling and edge-push settings are in `TrackpadMapping.swift`.
- If the board stops reporting its status for 1.5 seconds, or the serial port fails, the keys and trackpad go back to
  the Mac.

## How it works

The board sends `DESKHOP-KBD role=A active=B` over its USB serial (CDC) interface when the active output changes, and
every 500 ms.
The bridge captures keys and the trackpad with a macOS event tap only while the active output isn't the board's own.
It sends them to the board as 11-byte frames: `0x02`, a type, an 8-byte payload, and the XOR of the type and payload.

| Type  | Payload                                                                     |
|-------|-----------------------------------------------------------------------------|
| `'K'` | Boot keyboard report                                                        |
| `'M'` | Buttons, x and y movement in DeskHop screen coordinates, wheel and pan      |
| `'S'` | Height where the trackpad crossed the edge, to switch to the other output   |

The board handles keyboard and trackpad input like that of devices plugged into it, so it reaches the other computer
through the normal board-to-board link.
See `src/cdc_keyboard.c`.

## Limitations

- Mapping uses US (ANSI) key positions; the other computer applies its own keyboard layout.
- Caps Lock is sent as a tap whenever macOS toggles it.
  The Mac's own Caps Lock state may toggle as well.
- macOS secure input, for example in password fields or Terminal's Secure Keyboard Entry, may hide keys from event
  taps; such keys would stay on the Mac.
  This hasn't been tested.
- The Mac's cursor also moves while the trackpad moves the other computer's pointer.
  macOS moves the cursor before event taps see the movement, and the API that detaches the cursor
  (`CGAssociateMouseAndMouseCursorPosition`) only works for the app in the foreground.
- The pointer switches to the other computer only at the Mac's right edge, matching a Mac on the left.

## Security

This feature lets the Mac send input to the other computer, switch outputs and trigger DeskHop shortcuts, including firmware upgrade
and configuration mode.
It goes against the "no inbound connectivity from the output computers" and "no FW upgrade triggering from the
outputs" rules in the main README's Security and Safety section, so build it only when that's acceptable.
