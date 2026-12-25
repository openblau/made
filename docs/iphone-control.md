# iPhone control from the Device pane

Connect and unlock the iPhone, then select its USB preview in the Device pane.
Pilot automatically starts control when the live preview opens or resumes.
USB carries the picture and Bluetooth carries input. No Developer Mode or
iPhone app is required. Wireless sharing and Apple's iPhone Mirroring preview
are view-only.

Once connected, click inside the image to tap, drag to swipe, or hold and
release for a long press. Scrolling down sends an upward swipe. Each trackpad
gesture or mouse-wheel burst sends one swipe. Hold Option to pass scrolling
through to the Mac. Right-click to open the AssistiveTouch menu. Use
⌘-drag to export a screenshot.

Click the image to give the phone keyboard focus. To send a whole line, type
in **Forward text**, then press Return or click the blue up arrow. Pasting in
the field or pressing ⌘V with the preview focused forwards text immediately.
Pilot checks the entire line before sending any keys.
It accepts up to 500 printable US keyboard characters and sends no Return.
For other text already copied on the iPhone, use the **Paste from Device**
accessibility action.

## How it works

Pilot publishes a Bluetooth HID device (an absolute pointer plus a
keyboard). With AssistiveTouch on, iOS treats that pointer as a finger.

1. **USB setup.** Over the trusted USB connection, Pilot reads the phone's
   Bluetooth address and turns AssistiveTouch on by writing
   `com.apple.Accessibility / AssistiveTouchEnabledByiTunes` through
   MobileDevice.framework.
2. **Bluetooth service.** Pilot publishes the HID SDP record and accepts the
   HID control (PSM 0x11) and interrupt (PSM 0x13) L2CAP channels. If the phone
   is already paired with this Mac, Pilot asks it to reconnect.
3. **First pairing.** For a new phone, open Settings › Accessibility › Touch › AssistiveTouch › Devices ›
   Bluetooth Devices and choose this Mac. Later sessions reconnect without it.
4. **Input.** The pane maps clicks to the fitted video rectangle, excluding
   letterboxing. A serial queue sends absolute pointer reports (0...32767 on
   each axis) with timed hover, press, movement and release steps. A drag is
   interpolated between the press and release points even if the Mac skipped
   intermediate mouse events.

Each live USB preview exposes a macOS accessibility group named for the phone
and workspace. Its controls have identifiers scoped to the pane and capture
device. The footer offers Home, Forward text and Send.
The screen offers four directional swipe actions, Paste from Mac and Paste
from Device. Changing the active phone invalidates outstanding input and
clears the draft.

The implementation lives in `apple/Sources/PhoneHIDKit` (Objective-C bridge)
and `apple/Sources/Pilot/Device/PhoneControl` (reports, SDP record, session).
It is ported from ShortReel's Bluetooth HID host.

## Private interfaces

| Interface | Used for |
| --- | --- |
| `CBClassicManager`, `CBClassicPeer` (CoreBluetooth) | Publishing the SDP record, discoverability, peer reconnect, L2CAP channels |
| `CBClassicPeer handleMsg:args:` (method hook) | Routing HID channel open/close messages to the bridge |
| MobileDevice.framework (`dlopen`) | Reading `BluetoothAddress`, enabling AssistiveTouch |

Every private symbol is looked up at runtime. A missing class, selector, or
function fails setup quietly in the log instead of crashing, so an
OS update degrades the feature to unavailable without covering the preview.

## Threat model

Pilot scopes each Bluetooth session to a single live USB preview.

- **Automatic control.** One pane owns control at a time. Selecting another
  live USB preview transfers control. Choosing another device, switching to
  wireless sharing, or closing the pane disconnects the phone, removes the
  SDP record, and stops discoverability.
- **One allowed phone.** Both Bluetooth channels must belong to the address
  read over the trusted USB connection. Pilot checks ownership again before
  writing input. A Bluetooth disconnect clears queued input. For a paired
  phone, retries continue with increasing delays up to 30 seconds while the
  preview stays active. Each new USB session checks the phone identity again.
- **Physical trust first.** USB setup requires the phone to have trusted this
  Mac (the iOS Trust prompt). The first Bluetooth pairing is confirmed on the
  phone itself.
- **Bounded input.** Reports are fixed-size and built from clamped
  coordinates. The input queue drops events past 256 pending, and writes give
  up after 100 ms, so a stalled channel cannot grow memory or block the UI.
  Incoming control-channel packets are answered by a fixed responder and never
  allocate beyond one packet.
- **Permissions.** macOS Bluetooth permission (`NSBluetoothAlwaysUsageDescription`,
  `com.apple.security.device.bluetooth`) is requested the first time control
  starts.

AssistiveTouch stays enabled on the phone after a session. Turn it off in
Settings › Accessibility › Touch if you no longer want it. Pairing persists in
Bluetooth settings on both devices until removed.

## Known limits

- Portrait-first: pointer coordinates follow the mirrored frame, which matches
  the phone's portrait screen. Landscape apps may need calibration.
- Multi-touch (pinch, rotate) is not available through a single pointer.
- Typing uses US key codes. ⌘ shortcuts that Pilot's menus claim stay on
  the Mac.
