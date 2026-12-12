#!/usr/bin/env swift
// Isolated check of the discovery service used by ScreenSharingKit.
// No pairing, phone selection, app launch, or access to screen contents.
import Foundation
import ObjectiveC

func unavailable(_ message: String) -> Never {
    print(message)
    exit(2)
}

let kit = "/System/Library/PrivateFrameworks/ScreenSharingKit.framework/ScreenSharingKit"
guard dlopen(kit, RTLD_NOW | RTLD_LOCAL) != nil,
      let type = NSClassFromString("RPRemoteDisplayDiscovery") as? NSObject.Type else {
    unavailable("ScreenSharingKit or Rapport display discovery is unavailable.")
}

let activate = NSSelectorFromString("activateWithCompletion:")
let invalidate = NSSelectorFromString("invalidate")
guard let start = class_getInstanceMethod(type, activate),
      let stop = class_getInstanceMethod(type, invalidate),
      let startType = method_getTypeEncoding(start), String(cString: startType) == "v24@0:8@?16",
      let stopType = method_getTypeEncoding(stop), String(cString: stopType) == "v16@0:8" else {
    unavailable("The discovery interface changed. Check the installed macOS frameworks.")
}

let discovery = type.init()
typealias Completion = @convention(block) @Sendable (NSError?) -> Void
typealias Activate = @convention(c) (NSObject, Selector, Completion) -> Void
typealias Invalidate = @convention(c) (NSObject, Selector) -> Void

@MainActor func finish(_ message: String, status: Int32) -> Never {
    unsafeBitCast(method_getImplementation(stop), to: Invalidate.self)(discovery, invalidate)
    print(message)
    exit(status)
}

let completion: Completion = { error in
    DispatchQueue.main.async {
        if let error {
            finish("Discovery refused (\(error.domain) \(error.code)). \(error.localizedDescription)", status: 1)
        }
        finish("Discovery activated. Pairing and video remain untested.", status: 0)
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
    finish("Discovery timed out.", status: 2)
}
unsafeBitCast(method_getImplementation(start), to: Activate.self)(discovery, activate, completion)
dispatchMain()
