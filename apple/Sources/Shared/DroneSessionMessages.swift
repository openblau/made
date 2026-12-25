import Foundation

// Message bodies for the byte streams of terminals and pipes.

struct DroneAttachBody: Codable, Equatable, Sendable {
    let afterSequence: UInt64
    let afterOffset: UInt64
}

struct DroneInputBody: Codable, Equatable, Sendable {
    let data: Data
    /// Where `data` starts in everything sent to a pipe; terminals omit it.
    var offset: UInt64?

    var maximumBytes: Int { offset == nil ? DroneLimits.maxInputBytes : DroneLimits.maxPipeInputBytes }
}

struct DroneFastCommandBody: Codable, Equatable, Sendable {
    let command: String
}

extension DroneCreateBody {
    /// A pipe is a command and nothing else: no secrets, harness, or settings.
    func validatePipe() throws {
        guard let pipe else { return }
        guard !pipe.isEmpty, !pipe.utf8.contains(0), pipe.utf8.count <= DroneLimits.maxCommandTemplateTotalBytes,
              environment.isEmpty, envReferences == nil, workspaceKey == nil, harness == nil, harvest == nil,
              commandTemplate == nil, templateVariables == nil
        else { throw DroneProtocolError.malformedMessage }
    }
}
