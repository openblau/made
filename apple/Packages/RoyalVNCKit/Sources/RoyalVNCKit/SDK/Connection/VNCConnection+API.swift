#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Connect/Disconnect
public extension VNCConnection {
#if canImport(ObjectiveC)
	@objc
#endif
	func connect() {
		beginConnecting()
	}

#if canImport(ObjectiveC)
    @objc
#endif
	func disconnect() {
		beginDisconnecting()
	}
}

// MARK: - Dynamic Desktop Sizing (RFB SetDesktopSize)
public extension VNCConnection {
	/// True once the server has confirmed RFB ExtendedDesktopSize (-308) support
	/// and has not administratively prohibited client resize requests.
	var supportsSetDesktopSize: Bool {
		state.extendedDesktopLock.lock()
		defer { state.extendedDesktopLock.unlock() }
		return state.isExtendedDesktopSizeSupported && !state.isSetDesktopSizeProhibited
	}

	/// True when the server explicitly replied with `resizeIsAdministrativelyProhibited`.
	var isSetDesktopSizeProhibited: Bool {
		state.extendedDesktopLock.lock()
		defer { state.extendedDesktopLock.unlock() }
		return state.isSetDesktopSizeProhibited
	}

	/// Requests the VNC server to resize its desktop using RFB `SetDesktopSize` (message type 251).
	/// Returns `true` if the message was enqueued, or `false` if unsupported, prohibited,
	/// disconnected, or outside safe bounds.
	@discardableResult
	func requestDesktopSize(width: UInt16, height: UInt16) -> Bool {
		guard connectionState.status == .connected,
			  (320...7680).contains(width),
			  (240...4320).contains(height) else {
			return false
		}

		let primaryScreen: (id: UInt32, flags: UInt32)? = {
			state.extendedDesktopLock.lock()
			defer { state.extendedDesktopLock.unlock() }
			guard state.isExtendedDesktopSizeSupported,
				  !state.isSetDesktopSizeProhibited else {
				return nil
			}
			let first = state.extendedDesktopScreens.first
			return (id: first?.id ?? 0, flags: first?.flags ?? 0)
		}()

		guard let primaryScreen else { return false }

		let screen = VNCProtocol.Screen(
			id: primaryScreen.id,
			xPosition: 0,
			yPosition: 0,
			width: width,
			height: height,
			flags: primaryScreen.flags
		)
		let message = VNCProtocol.SetDesktopSize(width: width, height: height, screens: [screen])
		enqueueClientToServerMessage(message)
		return true
	}

	/// Encodes a single-screen RFB SetDesktopSize (251) frame for protocol testing.
	static func encodeSetDesktopSizeFrame(
		width: UInt16,
		height: UInt16,
		screenID: UInt32 = 0,
		flags: UInt32 = 0
	) -> Data {
		let screen = VNCProtocol.Screen(
			id: screenID,
			xPosition: 0,
			yPosition: 0,
			width: width,
			height: height,
			flags: flags
		)
		return VNCProtocol.SetDesktopSize(width: width, height: height, screens: [screen]).data
	}
}

public extension VNCConnection {
#if canImport(ObjectiveC)
    @objc
#endif
	func updateColorDepth(_ colorDepth: Settings.ColorDepth) {
		guard let framebuffer = framebuffer else { return }

		let newPixelFormat = VNCProtocol.PixelFormat(depth: colorDepth.rawValue)

		state.pixelFormat = newPixelFormat

		let sendPixelFormatMessage = VNCProtocol.SetPixelFormat(pixelFormat: newPixelFormat)

		clientToServerMessageQueue.enqueue(sendPixelFormatMessage)

		recreateFramebuffer(size: framebuffer.size,
							screens: framebuffer.screens,
							pixelFormat: newPixelFormat)
	}
}

// MARK: - Mouse Input
public extension VNCConnection {
#if canImport(ObjectiveC)
    @objc
#endif
    func mouseMove(x: UInt16, y: UInt16) {
        enqueueMouseEvent(nonNormalizedX: x,
                          nonNormalizedY: y)
    }

#if canImport(ObjectiveC)
    @objc
#endif
    func mouseButtonDown(_ button: VNCMouseButton,
                         x: UInt16, y: UInt16) {
        updateMouseButtonState(button: button,
                               isDown: true)

        enqueueMouseEvent(nonNormalizedX: x,
                          nonNormalizedY: y)
    }

#if canImport(ObjectiveC)
    @objc
#endif
    func mouseButtonUp(_ button: VNCMouseButton,
                       x: UInt16, y: UInt16) {
        updateMouseButtonState(button: button,
                               isDown: false)

        enqueueMouseEvent(nonNormalizedX: x,
                          nonNormalizedY: y)
    }

#if canImport(ObjectiveC)
    @objc
#endif
    func mouseWheel(_ wheel: VNCMouseWheel,
                    x: UInt16, y: UInt16,
                    steps: UInt32) {
        for _ in 0..<steps {
            updateMouseButtonState(wheel: wheel,
                                   isDown: true)

            enqueueMouseEvent(nonNormalizedX: x,
                              nonNormalizedY: y)

            updateMouseButtonState(wheel: wheel,
                                   isDown: false)
        }
    }
}

extension VNCConnection {
    func updateMouseButtonState(button: VNCMouseButton,
                                isDown: Bool) {
        updateMouseButtonState(mousePointerButton: button.mousePointerButton,
                               isDown: isDown)
    }

    func updateMouseButtonState(wheel: VNCMouseWheel,
                                isDown: Bool) {
        updateMouseButtonState(mousePointerButton: wheel.mousePointerButton,
                               isDown: isDown)
    }

    func updateMouseButtonState(mousePointerButton: VNCProtocol.MousePointerButton,
                                isDown: Bool) {
        if isDown {
            mouseButtonState.insert(mousePointerButton)
        } else {
            mouseButtonState.remove(mousePointerButton)
        }
    }
}

// MARK: - Keyboard Input
public extension VNCConnection {
	func keyDown(_ key: VNCKeyCode) {
		enqueueKeyEvent(key: key,
						isDown: true)
	}

#if canImport(ObjectiveC)
	@objc(keyDown:)
#endif
	func _objc_keyDown(_ key: UInt32) {
		keyDown(.init(key))
	}

	func keyUp(_ key: VNCKeyCode) {
		enqueueKeyEvent(key: key,
						isDown: false)
	}

#if canImport(ObjectiveC)
	@objc(keyUp:)
#endif
	func _objc_keyUp(_ key: UInt32) {
		keyUp(.init(key))
	}
}
