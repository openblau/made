import Foundation
import Network
import Observation

struct DroneDiscoveryCandidate: Equatable, Identifiable, Sendable {
    var id: String
    var displayName: String
    var endpoint: DroneEndpoint
    var advertisedProtocolVersions: [UInt16]
    var hostName: String?
    var hardware: DroneHardwarePresentation
    var fleetTag: String?

    init(
        id: String,
        displayName: String,
        endpoint: DroneEndpoint,
        advertisedProtocolVersions: [UInt16],
        hostName: String? = nil,
        hardware: DroneHardwarePresentation = .unknown,
        fleetTag: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.endpoint = endpoint
        self.advertisedProtocolVersions = advertisedProtocolVersions
        self.hostName = hostName
        self.hardware = hardware
        self.fleetTag = fleetTag
    }
}

@Observable
@MainActor
final class DroneDiscovery {
    enum BrowseState: Equatable {
        case idle
        case browsing
        case needsPermission(String)
        case failed(String)
    }

    static let serviceType = "_blau-drone._tcp"

    private(set) var candidates: [DroneDiscoveryCandidate] = []
    private(set) var browseState: BrowseState = .idle
    var onCandidatesChange: ([DroneDiscoveryCandidate]) -> Void = { _ in }

    @ObservationIgnored private let allowsNetwork: Bool
    @ObservationIgnored private var browser: NWBrowser?

    var isNetworkEnabled: Bool { allowsNetwork }

    init(allowsNetwork: Bool = true) {
        self.allowsNetwork = allowsNetwork
    }

    func start() {
        guard allowsNetwork, DevicePolicy.load(.pilot).allows("allow_bonjour"), browser == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil),
            using: parameters
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in self?.apply(results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready:
                    self?.browseState = .browsing
                case .waiting(let error):
                    self?.browseState = .needsPermission(error.localizedDescription)
                case .failed(let error):
                    self?.browseState = .failed(error.localizedDescription)
                    self?.browser = nil
                case .cancelled:
                    break
                default:
                    break
                }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func retry() {
        browser?.cancel()
        browser = nil
        browseState = .idle
        start()
    }

    func stop() {
        browser?.cancel()
        browser = nil
        candidates = []
        browseState = .idle
        onCandidatesChange([])
    }

    func apply(_ incoming: [DroneDiscoveryCandidate]) {
        var byID: [String: DroneDiscoveryCandidate] = [:]
        for candidate in incoming {
            guard (try? candidate.endpoint.validate()) != nil else { continue }
            let existing = byID[candidate.id]
            let existingVersions = existing?.advertisedProtocolVersions ?? []
            let versions = Array(Set(existingVersions + candidate.advertisedProtocolVersions))
                .sorted()
                .prefix(DroneLimits.maxProtocolVersions)
            let sanitizedName = DroneBonjourMetadata.sanitize(candidate.displayName, maxBytes: 80)
                ?? String(candidate.displayName.prefix(80))
            let sanitizedHost = DroneBonjourMetadata.sanitize(candidate.hostName)
            let sanitizedHardware = DroneHardwarePresentation(
                model: DroneBonjourMetadata.sanitize(candidate.hardware.model) ?? "",
                processor: DroneBonjourMetadata.sanitize(candidate.hardware.processor) ?? ""
            )
            let sanitizedFleetTag = candidate.fleetTag.flatMap { raw -> String? in
                let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return DroneFleetEnrollment.isValidFleetTag(lowered) ? lowered : nil
            }
            if let existing {
                let mergedHost = sanitizedHost ?? existing.hostName
                let mergedHardware = sanitizedHardware.displayText.isEmpty ? existing.hardware : sanitizedHardware
                let mergedFleetTag = sanitizedFleetTag ?? existing.fleetTag
                let incomingHasRichMetadata = sanitizedHost != nil || !sanitizedHardware.displayText.isEmpty
                    || sanitizedName != candidate.endpoint.displayText
                let existingHasRichMetadata = existing.hostName != nil || !existing.hardware.displayText.isEmpty
                    || existing.displayName != existing.endpoint.displayText
                let mergedName = (incomingHasRichMetadata || !existingHasRichMetadata)
                    ? sanitizedName
                    : existing.displayName
                byID[candidate.id] = DroneDiscoveryCandidate(
                    id: candidate.id,
                    displayName: mergedName,
                    endpoint: candidate.endpoint,
                    advertisedProtocolVersions: Array(versions),
                    hostName: mergedHost,
                    hardware: mergedHardware,
                    fleetTag: mergedFleetTag
                )
            } else {
                byID[candidate.id] = DroneDiscoveryCandidate(
                    id: candidate.id,
                    displayName: sanitizedName,
                    endpoint: candidate.endpoint,
                    advertisedProtocolVersions: Array(versions),
                    hostName: sanitizedHost,
                    hardware: sanitizedHardware,
                    fleetTag: sanitizedFleetTag
                )
            }
        }
        let candidates = byID.values.sorted {
            let order = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        guard candidates != self.candidates else { return }
        self.candidates = candidates
        onCandidatesChange(candidates)
    }

    static func candidate(
        serviceName: String,
        type: String,
        domain: String,
        txtRecord: [String: String]
    ) -> DroneDiscoveryCandidate {
        let versionValue = txtRecord["version"] ?? txtRecord["v"] ?? ""
        let versions = Array(Set(versionValue.split(separator: ",").compactMap {
            UInt16($0.trimmingCharacters(in: .whitespaces))
        }))
        .sorted()
        .prefix(DroneLimits.maxProtocolVersions)
        let advertisedName = DroneBonjourMetadata.sanitize(txtRecord["name"])
        let hostName = DroneBonjourMetadata.sanitize(txtRecord["host"])
        let model = DroneBonjourMetadata.sanitize(txtRecord["model"]) ?? ""
        let chip = DroneBonjourMetadata.sanitize(txtRecord["chip"]) ?? ""
        let rawFleet = txtRecord["fleet"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fleetTag = rawFleet.flatMap { DroneFleetEnrollment.isValidFleetTag($0) ? $0 : nil }
        let hostFallback = hostName.map(Self.stripLocalSuffix).flatMap { DroneBonjourMetadata.sanitize($0) }
        let displayName = advertisedName ?? hostFallback ?? serviceName
        return DroneDiscoveryCandidate(
            id: "\(serviceName).\(type).\(domain)",
            displayName: displayName,
            endpoint: .bonjour(name: serviceName, type: type, domain: domain),
            advertisedProtocolVersions: Array(versions),
            hostName: hostName,
            hardware: DroneHardwarePresentation(model: model, processor: chip),
            fleetTag: fleetTag
        )
    }

    private func apply(_ results: Set<NWBrowser.Result>) {
        let candidates = results.compactMap { result -> DroneDiscoveryCandidate? in
            guard case .service(let name, let type, let domain, _) = result.endpoint else {
                return nil
            }
            var txt: [String: String] = [:]
            if case .bonjour(let record) = result.metadata {
                for key in ["version", "v", "name", "host", "model", "chip", "fleet"] {
                    if let value = record[key] {
                        txt[key] = value
                    }
                }
            }
            return Self.candidate(serviceName: name, type: type, domain: domain, txtRecord: txt)
        }
        apply(candidates)
    }

    private static func stripLocalSuffix(_ host: String) -> String {
        if host.lowercased().hasSuffix(".local.") {
            return String(host.dropLast(".local.".count))
        }
        if host.lowercased().hasSuffix(".local") {
            return String(host.dropLast(".local".count))
        }
        return host
    }
}
