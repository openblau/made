import Foundation
import Testing

struct DroneDevicePolicyTests {
    private func merged(_ sources: [String], version: String? = "1.2.3") -> DevicePolicy {
        var result = DevicePolicy()
        for (index, json) in sources.enumerated() {
            result.ingest(source: "store-\(index)", scope: "whole Mac", version: version) { Data(json.utf8) }
        }
        return result
    }

    @Test func storesIntersectWithoutWildcards() {
        let policy = merged([
            #"{"version":1, /* local */ "allow_pairing":false, "allowed_harnesses":["Swift","*"], "max_tool_lease_seconds":10,}"#,
            #"{"version":1,"allow_pairing":true,"allowed_harnesses":["swift","agent"],"max_tool_lease_seconds":600,"future":true}"#
        ])
        #expect(!policy.isUntrusted)
        #expect(policy.features["allow_pairing"]?.lockedBy == ["store-0"])
        #expect(policy.allows("SWIFT", in: "allowed_harnesses"))
        #expect(!policy.allows("agent", in: "allowed_harnesses"))
        #expect(policy.maxToolLeaseSeconds == 10)
        #expect(policy.stores.last?.warnings == ["Unknown key future"])
    }

    @Test func invalidInputLocksAllRemoteCapabilitiesAcrossStores() {
        for malformed in [#"{"version":1,"version":1}"#, #"{"version":true}"#,
                          #"{"version":1,"allow_pairing":1}"#, #"{"version":1,"future":{"x":0,"x":1}}"#,
                          #"{"version":1} /*"#, #"{"version":1,"allowed_controller_keys":["*"]}"#] {
            let policy = merged([malformed, #"{"version":1,"allow_remote_access":true}"#])
            #expect(policy.isUntrusted)
            #expect(policy.features.values.allSatisfy { !$0.allowed })
            #expect(policy.maxToolLeaseSeconds == 0)
        }
    }

    @Test func minimumVersionRejectsOldOrUnversionedBuild() {
        let json = "{// manager\n\"version\":1,\"minimum_version\":\"1.2.3\"}"
        #expect(merged([json]).allows("allow_remote_access"))
        #expect(!merged([json], version: nil).allows("allow_remote_access"))
        #expect(!merged([json], version: "1.2.2").allows("allow_remote_access"))
        #expect(merged([json], version: "10.0.0").allows("allow_remote_access"))
    }

    @Test func keyBytesAndWorkspaceCaseSurviveNormalization() {
        let bytes = Data(repeating: 0, count: 32)
        let pin = bytes.base64EncodedString()
        let hex = String(repeating: "00", count: 32)
        let policy = merged([
            "{\"version\":1,\"allowed_controller_keys\":[\"\(pin)\"],\"allowed_workspace_roots\":[\"/Build/Project\"]}",
            "{\"version\":1,\"allowed_controller_keys\":[\"\(hex)\"]}"
        ])
        #expect(policy.allows(pin, in: "allowed_controller_keys"))
        #expect(!policy.allows(pin.lowercased(), in: "allowed_controller_keys"))
        #expect(policy.allows("/Build/Project", in: "allowed_workspace_roots"))
        #expect(!policy.allows("/build/project", in: "allowed_workspace_roots"))
    }
}
