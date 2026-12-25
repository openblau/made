// PhoneHIDKit: drive a physical iPhone from this Mac without Developer Mode.
//
// The Mac publishes a Bluetooth HID pointer + keyboard. With AssistiveTouch
// on, iOS turns that absolute pointer into touches. Ported from ShortReel.
//
// Both halves use private Apple interfaces:
//   - CBHIDBridge: CoreBluetooth's classic-transport classes (CBClassicManager,
//     CBClassicPeer) and a hook on CBClassicPeer's message handler so the HID
//     L2CAP channels (PSM 0x11/0x13) reach us.
//   - USBPhoneBridge: MobileDevice.framework (dlopen) to read the phone's
//     Bluetooth address and turn AssistiveTouch on over a trusted USB session.
// Every entry point fails with an NSError instead of crashing when a symbol
// is missing, so an OS update degrades to "unavailable".

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Bluetooth HID

@interface CBHIDPeerState : NSObject
@property (nonatomic, copy) NSString *address;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) BOOL hasControlChannel;
@property (nonatomic) BOOL hasInterruptChannel;
@end

/// Callbacks run on the bridge's private serial queue.
@interface CBHIDBridge : NSObject

@property (nonatomic, copy, nullable) void (^onPeerChannelsChanged)(CBHIDPeerState *peer);
@property (nonatomic, copy, nullable) void (^onPeerDisconnected)(NSString *address);
@property (nonatomic, copy, nullable) void (^onConnectionFailed)(NSString *address, NSError *error);
@property (nonatomic, copy, nullable) void (^onLog)(NSString *message);

- (BOOL)startWithServiceName:(NSString *)serviceName
               serviceRecord:(NSData *)sdpRecord
                       error:(NSError **)error;
- (void)stop;
- (void)disconnectPeerWithAddress:(NSString *)address;

- (void)requestConnectionToPeerWithAddress:(NSString *)address NS_SWIFT_NAME(requestConnection(address:));
- (void)cancelConnectionRequestWithAddress:(NSString *)address NS_SWIFT_NAME(cancelConnectionRequest(address:));

- (BOOL)sendReport:(NSData *)report toPeerWithAddress:(NSString *)address error:(NSError **)error;
- (void)sendReport:(NSData *)report
 toPeerWithAddress:(NSString *)address
        completion:(void (^ _Nullable)(NSError * _Nullable error))completion;

- (NSArray<NSString *> *)connectedPeerAddresses;

@end

/// Answers the host's HID control-channel transactions (GET_REPORT,
/// SET_REPORT, protocol, suspend/unplug) for one connected phone.
@interface HIDControlSession : NSObject
@property (nonatomic, readonly) BOOL suspended;
@property (nonatomic, readonly) BOOL unplugged;
- (nullable NSData *)responseToPacket:(NSData *)packet;
- (void)recordInput:(NSData *)packet;
@end

#pragma mark - USB setup

/// Lightweight USB control-plane snapshot merged from IOKit (`IOUSBHostDevice`)
/// and MobileDevice (`AMDeviceConnect` without `AMDeviceStartSession`), so every
/// physically connected iPhone or iPad is visible even if locked, untrusted, or
/// missing from CoreMediaIO.
@interface USBHardwareDevice : NSObject
/// Authoritative hardware UDID (MobileDevice formatted UDID when available, else raw USB serial).
@property (nonatomic, copy, readonly) NSString *udid;
/// Raw IOKit USB Serial Number (no hyphens), used for targeted per-device USB re-enumeration.
@property (nonatomic, copy, readonly) NSString *usbSerial;
/// Best available display name (MobileDevice DeviceName -> IOKit product string -> "iOS Device").
@property (nonatomic, copy, readonly) NSString *name;
/// ProductType (e.g. "iPhone18,1", "iPad16,5") or IOKit product string ("iPhone", "iPad").
@property (nonatomic, copy, readonly, nullable) NSString *productType;
/// Whether MobileDevice reports the device is paired/trusted with this Mac.
@property (nonatomic, readonly) BOOL paired;
/// Whether MobileDevice currently sees this device over USB (vs IOKit-only).
@property (nonatomic, readonly) BOOL seenByMobileDevice;
/// Active USB configuration value (e.g. 5 = default, 6 = QuickTime screen capture active).
@property (nonatomic, readonly) NSInteger activeUSBConfiguration;
/// Total USB configuration count exposed by the device.
@property (nonatomic, readonly) NSInteger totalUSBConfigurations;
/// Physical USB topology locationID from IOKit (0 if unavailable).
@property (nonatomic, readonly) uint32_t usbLocationID;
@end

@interface USBPhoneSnapshot : NSObject
/// The phone's UDID.
@property (nonatomic, copy, readonly) NSString *identifier;
@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly, nullable) NSString *productType;
@property (nonatomic, copy, readonly, nullable) NSString *bluetoothAddress;
@property (nonatomic, readonly) BOOL paired;
@property (nonatomic, readonly) BOOL trusted;
@property (nonatomic, strong, readonly, nullable) NSNumber *assistiveTouchEnabled;
@property (nonatomic, copy, readonly, nullable) NSString *statusMessage;
@end

/// Completions run on the main queue.
@interface USBPhoneBridge : NSObject
/// Fast, non-intrusive inventory from IOKit + MobileDevice (never opens a lockdownd TLS session).
- (void)fetchUSBDevicesWithCompletion:(void (^)(NSArray<USBHardwareDevice *> *devices))completion;

/// Starts persistent IOKit + AMDeviceNotificationSubscribe hot-plug monitoring on a background RunLoop.
/// The handler fires on an arbitrary background queue whenever Apple USB devices attach or detach.
- (void)startUSBMonitoringWithHandler:(void (^)(void))onChange;

/// Stops persistent USB monitoring and releases its RunLoop resources.
- (void)stopUSBMonitoring;

/// Performs an unprivileged per-device IOKit `USBDeviceReEnumerate` on a single wedged Apple USB
/// device (equivalent to unplugging and replugging only that cable) without affecting sibling devices.
- (void)reEnumerateUSBDeviceWithSerial:(NSString *)usbSerial
                            completion:(void (^)(BOOL succeeded, NSError * _Nullable error))completion;

- (void)fetchConnectedPhonesWithCompletion:(void (^)(NSArray<USBPhoneSnapshot *> *phones, NSError * _Nullable error))completion;

- (void)requestTrustForIdentifier:(NSString *)identifier
                     completion:(void (^)(USBPhoneSnapshot * _Nullable phone, NSError * _Nullable error))completion;

/// Turns AssistiveTouch on (if needed) and reads the Bluetooth address.
- (void)preparePhoneWithIdentifier:(NSString *)identifier
                      completion:(void (^)(USBPhoneSnapshot * _Nullable phone, NSError * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
