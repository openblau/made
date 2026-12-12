# iPhone Mirroring in Pilot

Pilot can show the main window of Apple's iPhone Mirroring app inside a
Device pane. This experimental preview is view-only. Apple's app handles
the connection, authentication, taps, typing and audio.

1. Keep the iPhone locked and near the Mac. Follow
   [Apple's setup instructions](https://support.apple.com/en-us/120421)
   to connect it in iPhone Mirroring.
2. In Pilot, choose **New Tab → Device → Apple → iPhone Mirroring**
   or press **D**, **A**, **M** in a new tab.
3. Give Pilot Screen Recording access if prompted. If macOS asks you to
   relaunch Pilot, do so and reopen the pane.
4. Keep Apple's window open and unminimized. Use **Open iPhone Mirroring**
   in the pane toolbar to finish setup, reconnect, or interact with the phone.
   The preview shows whatever Apple's window displays, including a paused
   session or a connection message.

**Stop Preview** ends Pilot's capture. Hiding the pane also stops capture.
Choose **Start Preview** to resume. To end Apple's own session, quit iPhone
Mirroring or unlock the phone. For input inside the IDE, choose **Use USB**
and follow [iPhone control](iphone-control.md).

## Capture scope

Pilot requests only the main window of the system app through
`SCContentFilter(desktopIndependentWindow:)`. It checks the bundle, path,
process and localized window title. If it can't find exactly one matching
window, it stops after 15 seconds. It never falls back to the desktop.
If you resize or rotate Apple's window, restart the preview to recalculate
the capture size.

The preview doesn't record files, capture audio or forward input. Anyone
you share the Pilot window with may also see the preview.

## Direct session experiment

On macOS 27.2.1, Pilot could check
`ContinuityEligibility.isiPhoneMirroringEligible` in the private
`ScreenContinuityServices` framework. If the getter is missing, Pilot
leaves eligibility to Apple's app. A positive result only describes the
Mac's eligibility.

The private `ScreenSharingKit` framework includes a video layer interface
for `ContinuityMirroringSession`. Its underlying Rapport display discovery
service rejected our test client with `RPErrorDomain -71168` and
`Missing entitlement 'com.apple.RemoteDisplay'`. Apple's system app has
that entitlement. Pilot's signature doesn't. Pilot therefore opens Apple's
app for the actual session.

Run `apple/bin/probe-iphone-mirroring.swift` on a development Mac to retest
discovery after an OS update. The probe neither pairs a device nor reads
screen contents. Exit code 0 means discovery activated, 1 means the
service rejected it, and 2 indicates a timeout or an unavailable interface.
Discovery alone doesn't verify pairing or video.
