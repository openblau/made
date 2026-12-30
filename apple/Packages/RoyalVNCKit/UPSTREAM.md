# RoyalVNCKit RFB SetDesktopSize adaptation

This directory contains the library sources and license from
[RoyalVNC 1.1.0](https://github.com/royalapplications/royalvnc/tree/92d4427c73817d8f849bb289ff190aa4b40c44ea),
revision `92d4427c73817d8f849bb289ff190aa4b40c44ea`. The upstream MIT license
and copyright notices are retained in `LICENSE` and source headers.

Upstream `1.1.0` advertises the RFB `ExtendedDesktopSize` (`-308`)
pseudo-encoding and receives server-initiated framebuffer resizes, but does not
implement the client-to-server RFB `SetDesktopSize` (message type `251`)
request or expose whether the server confirmed `ExtendedDesktopSize` support.

Local changes:

- `Protocol/Messages/ClientToServer/SetDesktopSize.swift` implements RFC 6143
  RFB `SetDesktopSize` (message type `251`) wire encoding with big-endian screen
  descriptors.
- `Protocol/Encodings/Pseudo/ExtendedDesktopSizeEncoding.swift`,
  `Framebuffer/VNCFramebuffer.swift`, and
  `Framebuffer/VNCFramebufferDelegate.swift` forward the received
  `ExtendedDesktopSize` reason, status, and screen descriptors to
  `VNCConnection`.
- `SDK/Connection/State.swift`, `SDK/Connection/VNCConnection.swift`,
  `SDK/Connection/VNCConnection+Framebuffer.swift`, and
  `SDK/Connection/VNCConnection+API.swift` track server-confirmed
  `ExtendedDesktopSize` support and administrative rejection (`status == 1`),
  and expose `supportsSetDesktopSize`, `isSetDesktopSizeProhibited`,
  `onExtendedDesktopSizeChanged`, and `requestDesktopSize(width:height:)`.
- `Package.swift` omits the unused demo executables and Windows-only bundled
  `zlib-1.3.1` sources while keeping the exact upstream dependency pins.

When updating upstream, compare this directory against the tagged revision,
reapply the changes above, and rerun `PilotTests` Remote Desktop suites.
