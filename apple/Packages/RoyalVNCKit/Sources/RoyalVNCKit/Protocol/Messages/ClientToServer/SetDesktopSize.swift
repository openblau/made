#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension VNCProtocol {
	/// RFB ExtendedDesktopSize client-to-server SetDesktopSize message (type 251).
	struct SetDesktopSize: VNCSendableMessage {
		let messageType: UInt8 = 251

		let width: UInt16
		let height: UInt16
		let screens: [VNCProtocol.Screen]
	}
}

extension VNCProtocol.SetDesktopSize {
	var data: Data {
		let screenCount = UInt8(clamping: screens.count)
		let length = 8 + Int(screenCount) * 16

		var data = Data(capacity: length)

		data.append(messageType)
		data.append(UInt8(0)) // padding
		data.append(width, bigEndian: true)
		data.append(height, bigEndian: true)
		data.append(screenCount)
		data.append(UInt8(0)) // padding

		for screen in screens.prefix(Int(screenCount)) {
			data.append(screen.id, bigEndian: true)
			data.append(screen.xPosition, bigEndian: true)
			data.append(screen.yPosition, bigEndian: true)
			data.append(screen.width, bigEndian: true)
			data.append(screen.height, bigEndian: true)
			data.append(screen.flags, bigEndian: true)
		}

		guard data.count == length else {
			fatalError("VNCProtocol.SetDesktopSize data.count (\(data.count)) != \(length)")
		}

		return data
	}

	func send(connection: NetworkConnectionWriting) async throws {
		try await connection.write(data: data)
	}
}
