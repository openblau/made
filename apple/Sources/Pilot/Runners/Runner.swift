import Foundation

struct RunnerScope: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case enterprise, organization, repository

        var title: String {
            switch self {
            case .enterprise: "Enterprise"
            case .organization: "Organization"
            case .repository: "Repository"
            }
        }

        var symbol: String {
            switch self {
            case .enterprise: "building.2.crop.circle"
            case .organization: "building.2"
            case .repository: "folder"
            }
        }

        var inputPlaceholder: String {
            switch self {
            case .enterprise: "enterprise-slug"
            case .organization: "organization-name"
            case .repository: "owner/repository"
            }
        }
    }

    let kind: Kind
    let name: String
    var id: String { "\(kind.rawValue):\(name.lowercased())" }
    var endpoint: String {
        let path: String
        switch kind {
        case .enterprise: path = "enterprises/\(name.lowercased())"
        case .organization: path = "orgs/\(name)"
        case .repository: path = "repos/\(name)"
        }
        return "\(path)/actions/runners?per_page=100"
    }
    var settingsURL: URL? {
        let path: String
        switch kind {
        case .enterprise: path = "enterprises/\(name.lowercased())"
        case .organization: path = "organizations/\(name)"
        case .repository: path = name
        }
        return URL(string: "https://github.com/\(path)/settings/actions/runners")
    }

    static func parse(_ input: String, kind: Kind) -> RunnerScope? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let bytes = Array(name.utf8)
        let slashIndex = bytes.firstIndex(of: 0x2F)  // '/'
        switch kind {
        case .enterprise:
            guard slashIndex == nil, isValidOwner(bytes[...], maxLength: nil) else { return nil }
        case .organization:
            guard slashIndex == nil, isValidOwner(bytes[...], maxLength: 39) else { return nil }
        case .repository:
            guard let slash = slashIndex else { return nil }
            let owner = bytes[..<slash]
            let repo = bytes[(slash + 1)...]
            guard !repo.contains(0x2F),
                  isValidOwner(owner, maxLength: 39),
                  isValidRepository(repo) else { return nil }
        }
        return RunnerScope(kind: kind, name: name)
    }

    private static func isASCIIAlnum(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func isValidOwner(_ bytes: ArraySlice<UInt8>, maxLength: Int?) -> Bool {
        guard let first = bytes.first, isASCIIAlnum(first) else { return false }
        if let maxLength, bytes.count > maxLength { return false }
        for byte in bytes.dropFirst() {
            guard isASCIIAlnum(byte) || byte == 0x2D else { return false }  // '-'
        }
        return true
    }

    private static func isValidRepository(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard !bytes.isEmpty, bytes.count <= 100 else { return false }
        if bytes.count == 1, bytes[bytes.startIndex] == 0x2E { return false }  // "."
        if bytes.count == 2,
           bytes[bytes.startIndex] == 0x2E,
           bytes[bytes.index(after: bytes.startIndex)] == 0x2E {
            return false  // ".."
        }
        for byte in bytes {
            guard isASCIIAlnum(byte) || byte == 0x5F || byte == 0x2E || byte == 0x2D else {
                return false  // '_', '.', '-'
            }
        }
        return true
    }
}

struct GitHubRunner: Decodable, Equatable, Identifiable, Sendable {
    struct Label: Decodable, Equatable, Sendable {
        let name: String
        let type: String
    }

    let id: Int
    let name: String
    let os: String
    let status: String
    let busy: Bool
    let labels: [Label]

    var state: State {
        guard status == "online" else { return .offline }
        return busy ? .busy : .idle
    }

    enum State: String, CaseIterable {
        case idle = "Idle", busy = "Busy", offline = "Offline"
    }

    var platform: String {
        switch os.lowercased() {
        case "macos", "osx": "macOS"
        case "linux": "Linux"
        case "windows": "Windows"
        default: os
        }
    }

    var architecture: String? {
        labels.first { ["arm64", "x64", "arm", "x86"].contains($0.name.lowercased()) }?.name
    }
}

enum RunnerHardware: String, Codable, CaseIterable, Identifiable {
    case macMini, macStudio, macBook, imac, macProTower, macProCylinder, mac, server, desktop, virtualMachine

    var id: String { rawValue }

    var title: String {
        switch self {
        case .macMini: "Mac mini"
        case .macStudio: "Mac Studio"
        case .macBook: "MacBook"
        case .imac: "iMac"
        case .macProTower: "Mac Pro"
        case .macProCylinder: "Mac Pro (2013)"
        case .mac: "Mac"
        case .server: "Server"
        case .desktop: "Desktop PC"
        case .virtualMachine: "Virtual machine"
        }
    }

    var assetName: String? {
        switch self {
        case .macMini: "RunnerMacMini"
        case .macBook: "RunnerMacBook"
        case .imac: "RunnerIMac"
        case .macProTower: "RunnerMacProTower"
        case .macProCylinder: "RunnerMacProCylinder"
        default: nil
        }
    }

    var symbol: String {
        switch self {
        case .macMini: "macmini"
        case .macStudio: "macstudio"
        case .macBook: "laptopcomputer"
        case .imac: "desktopcomputer"
        case .macProTower: "macpro.gen3"
        case .macProCylinder: "macpro.gen2"
        case .mac: "desktopcomputer"
        case .server: "server.rack"
        case .desktop: "pc"
        case .virtualMachine: "square.stack.3d.up"
        }
    }

    static func inferred(for runner: GitHubRunner) -> RunnerHardware {
        var totalCapacity = runner.name.utf8.count
        for label in runner.labels { totalCapacity += 1 + label.name.utf8.count }
        var text = ""
        text.reserveCapacity(totalCapacity)
        text.append(runner.name.lowercased())
        for label in runner.labels {
            text.append(" ")
            text.append(label.name.lowercased())
        }
        var compact = ""
        compact.reserveCapacity(text.utf8.count)
        for ch in text where ch.isLetter { compact.append(ch) }
        if compact.contains("macmini") { return .macMini }
        if compact.contains("macstudio") { return .macStudio }
        if compact.contains("macbook") { return .macBook }
        if compact.contains("imac") { return .imac }
        if compact.contains("macpro") {
            return text.contains("2013") || text.contains("cylinder") ? .macProCylinder : .macProTower
        }
        if text.contains("virtual") || text.contains("vm-") || text.contains("docker") { return .virtualMachine }
        let loweredOS = runner.os.lowercased()
        if loweredOS == "macos" || loweredOS == "osx" { return .mac }
        return loweredOS == "windows" ? .desktop : .server
    }
}

struct RunnerPresentation: Codable, Equatable {
    var name = ""
    var hardware: RunnerHardware?
}
