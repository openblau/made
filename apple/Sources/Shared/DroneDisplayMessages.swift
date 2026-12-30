import Foundation

struct DroneDisplayResizeRequest: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable {
        case resize
        case restore
    }

    static let minWidth: UInt16 = 640
    static let maxWidth: UInt16 = 7_680
    static let minHeight: UInt16 = 480
    static let maxHeight: UInt16 = 4_320
    static let minScaleFactor: UInt8 = 1
    static let maxScaleFactor: UInt8 = 2

    let action: Action
    let width: UInt16?
    let height: UInt16?
    let scaleFactor: UInt8?
    let displayID: UInt32?

    init(
        action: Action,
        width: UInt16? = nil,
        height: UInt16? = nil,
        scaleFactor: UInt8? = nil,
        displayID: UInt32? = nil
    ) {
        self.action = action
        self.width = width
        self.height = height
        self.scaleFactor = scaleFactor
        self.displayID = displayID
    }

    static func resize(
        width: UInt16,
        height: UInt16,
        scaleFactor: UInt8 = 2,
        displayID: UInt32? = nil
    ) -> Self {
        Self(action: .resize, width: width, height: height, scaleFactor: scaleFactor, displayID: displayID)
    }

    static func restore(displayID: UInt32? = nil) -> Self {
        Self(action: .restore, displayID: displayID)
    }

    func validate() throws {
        switch action {
        case .resize:
            guard let width, let height,
                  (Self.minWidth ... Self.maxWidth).contains(width),
                  (Self.minHeight ... Self.maxHeight).contains(height) else {
                throw DroneProtocolError.malformedMessage
            }
            if let scaleFactor {
                guard (Self.minScaleFactor ... Self.maxScaleFactor).contains(scaleFactor) else {
                    throw DroneProtocolError.malformedMessage
                }
            }
        case .restore:
            guard width == nil, height == nil, scaleFactor == nil else {
                throw DroneProtocolError.malformedMessage
            }
        }
    }
}

struct DroneDisplayResizeResult: Codable, Equatable, Sendable {
    static let maxReasonBytes = 128

    let applied: Bool
    let width: UInt16
    let height: UInt16
    let pixelWidth: UInt16
    let pixelHeight: UInt16
    let isHiDPI: Bool
    let restoredPreviousMode: Bool
    let reason: String?

    func validate() throws {
        if applied {
            guard width > 0, height > 0, pixelWidth > 0, pixelHeight > 0 else {
                throw DroneProtocolError.malformedMessage
            }
        }
        if let reason {
            guard !reason.isEmpty,
                  reason.utf8.count <= Self.maxReasonBytes,
                  reason.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else {
                throw DroneProtocolError.malformedMessage
            }
        }
    }
}

extension DroneEnvelope {
    func validateDisplayResize() throws {
        guard requestID != nil, sessionID == nil, idempotencyKey == nil, lease == nil else {
            throw DroneProtocolError.malformedMessage
        }
        switch (kind, body) {
        case (.displayResize, .displayResize(let request)):
            try request.validate()
        case (.displayResizeResult, .displayResizeResult(let result)):
            try result.validate()
        default:
            throw DroneProtocolError.malformedMessage
        }
    }
}
