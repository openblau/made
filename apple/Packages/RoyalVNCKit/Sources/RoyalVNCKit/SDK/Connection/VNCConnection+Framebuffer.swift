#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Framebuffer Delegate
extension VNCConnection: VNCFramebufferDelegate {
	func framebuffer(_ framebuffer: VNCFramebuffer,
					 didUpdateRegion updatedRegion: VNCRegion) {
		notifyDelegateAboutFramebuffer(framebuffer,
									   updatedRegion: updatedRegion)
	}

	func framebuffer(_ framebuffer: VNCFramebuffer,
					 didUpdateDesktopName newDesktopName: String) {
		state.desktopName = newDesktopName
	}

	func framebuffer(_ framebuffer: VNCFramebuffer,
					 didUpdateCursor cursor: VNCCursor) {
		notifyDelegateAboutUpdatedCursor(cursor)
	}

	func framebuffer(_ framebuffer: VNCFramebuffer,
					 sizeDidChange newSize: VNCSize,
					 screens newScreens: [VNCScreen]) {
		recreateFramebuffer(size: newSize,
							screens: newScreens,
							pixelFormat: framebuffer.sourcePixelFormat)
	}

	func framebuffer(_ framebuffer: VNCFramebuffer,
					 didReceiveExtendedDesktopSize reason: UInt16,
					 status: UInt16,
					 screens: [VNCProtocol.Screen]) {
		let clientRequested = VNCProtocol.ExtendedDesktopSizeEncoding.Reason.changedBecauseClientRequestedIt.rawValue
		let prohibited = VNCProtocol.ExtendedDesktopSizeEncoding.UserRequestedChangeStatus.resizeIsAdministrativelyProhibited.rawValue

		let notification: (Bool, Bool)? = {
			state.extendedDesktopLock.lock()
			defer { state.extendedDesktopLock.unlock() }

			let wasSupported = state.isExtendedDesktopSizeSupported
			let wasProhibited = state.isSetDesktopSizeProhibited
			state.isExtendedDesktopSizeSupported = true
			if !screens.isEmpty {
				state.extendedDesktopScreens = screens
			}
			if reason == clientRequested && status == prohibited {
				state.isSetDesktopSizeProhibited = true
			}
			let nowSupported = state.isExtendedDesktopSizeSupported
			let nowProhibited = state.isSetDesktopSizeProhibited
			guard nowSupported != wasSupported || nowProhibited != wasProhibited else {
				return nil
			}
			return (nowSupported, nowProhibited)
		}()

		if let (isSupported, isProhibited) = notification {
			onExtendedDesktopSizeChanged?(isSupported, isProhibited)
		}
	}
}

extension VNCConnection {
	func recreateFramebuffer(size: VNCSize,
							 screens: [VNCScreen],
							 pixelFormat: VNCProtocol.PixelFormat) {
		state.incrementalUpdatesEnabled = false

		let newFramebuffer: VNCFramebuffer

		do {
            newFramebuffer = try VNCFramebuffer(logger: logger,
                                                size: size,
                                                screens: screens,
                                                pixelFormat: pixelFormat,
                                                allocator: framebufferAllocator)
		} catch {
			handleBreakingError(error)

			return
		}

        self.framebuffer?.delegate = nil

		newFramebuffer.delegate = self

		self.framebuffer = newFramebuffer

		notifyDelegateAboutFramebufferResize(newFramebuffer)
	}
}
