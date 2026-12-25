#import <PhoneHIDKit/PhoneHIDKit.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/usb/IOUSBLib.h>
#import <dlfcn.h>

typedef void *USBMobileDeviceRef;
static NSString * const USBPhoneErrorDomain = @"PhoneHIDKit.USBPhone";
static const uint16_t kAppleUSBVendorID = 0x05AC;

typedef NS_ENUM(NSInteger, USBPhoneError) {
    USBPhoneErrorUnavailable = 1,
    USBPhoneErrorNotFound,
    USBPhoneErrorConnect,
    USBPhoneErrorTrustRequired,
    USBPhoneErrorValidate,
    USBPhoneErrorSession,
    USBPhoneErrorPair,
    USBPhoneErrorPreferenceWrite,
    USBPhoneErrorPreferenceRead,
    USBPhoneErrorReEnumerate,
};

typedef struct {
    USBMobileDeviceRef device;
    uint32_t message; // 1 = attached, 2 = detached, 3 = unsubscribed, 4 = paired
    void *subscription;
} AMDeviceNotificationInfo;

typedef void (*AMDeviceNotificationCallback)(AMDeviceNotificationInfo *info, void *cookie);

typedef struct {
    CFArrayRef (*createDeviceList)(void);
    CFStringRef (*copyIdentifier)(USBMobileDeviceRef);
    int (*interfaceType)(USBMobileDeviceRef);
    int (*connect)(USBMobileDeviceRef);
    int (*disconnect)(USBMobileDeviceRef);
    int (*isPaired)(USBMobileDeviceRef);
    int (*pair)(USBMobileDeviceRef);
    int (*validatePairing)(USBMobileDeviceRef);
    int (*startSession)(USBMobileDeviceRef);
    int (*stopSession)(USBMobileDeviceRef);
    CFTypeRef (*copyValue)(USBMobileDeviceRef, CFStringRef, CFStringRef);
    int (*setValue)(USBMobileDeviceRef, CFStringRef, CFStringRef, CFTypeRef);
    const char *(*errorString)(int);
    int (*notificationSubscribe)(AMDeviceNotificationCallback, uint32_t, uint32_t, void *, void **);
    int (*notificationUnsubscribe)(void *);
} USBMobileDeviceAPI;

static NSString *normalizeDeviceKey(NSString * _Nullable value) {
    if (!value.length) return @"";
    return [[value stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
}

static BOOL isAppleMobileProduct(NSString * _Nullable productName, uint16_t productID) {
    if (productName.length) {
        if ([productName rangeOfString:@"iPhone" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [productName rangeOfString:@"iPad" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return productID >= 0x1290 && productID <= 0x12AF;
}

static BOOL isAppleMobileClassOrType(NSString * _Nullable productType, NSString * _Nullable deviceClass) {
    if (deviceClass.length) {
        if ([deviceClass isEqualToString:@"iPhone"] || [deviceClass isEqualToString:@"iPad"]) {
            return YES;
        }
        return NO;
    }
    if (!productType.length) return YES;
    return [productType hasPrefix:@"iPhone"] || [productType hasPrefix:@"iPad"];
}

@interface USBHardwareDevice ()
@property (nonatomic, copy, readwrite) NSString *udid;
@property (nonatomic, copy, readwrite) NSString *usbSerial;
@property (nonatomic, copy, readwrite) NSString *name;
@property (nonatomic, copy, readwrite, nullable) NSString *productType;
@property (nonatomic, readwrite) BOOL paired;
@property (nonatomic, readwrite) BOOL seenByMobileDevice;
@property (nonatomic, readwrite) NSInteger activeUSBConfiguration;
@property (nonatomic, readwrite) NSInteger totalUSBConfigurations;
@property (nonatomic, readwrite) uint32_t usbLocationID;
@end
@implementation USBHardwareDevice
@end

@interface USBPhoneSnapshot ()
@property (nonatomic, copy, readwrite) NSString *identifier;
@property (nonatomic, copy, readwrite) NSString *name;
@property (nonatomic, copy, readwrite, nullable) NSString *productType;
@property (nonatomic, copy, readwrite, nullable) NSString *bluetoothAddress;
@property (nonatomic, readwrite) BOOL paired;
@property (nonatomic, readwrite) BOOL trusted;
@property (nonatomic, strong, readwrite, nullable) NSNumber *assistiveTouchEnabled;
@property (nonatomic, copy, readwrite, nullable) NSString *statusMessage;
@end
@implementation USBPhoneSnapshot
@end

@interface USBMonitorContext : NSObject
@property (nonatomic, copy) void (^handler)(void);
@property (nonatomic, assign) CFRunLoopRef runLoop;
@property (nonatomic, assign) BOOL stopped;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *trackedAppleEntries;
@end
@implementation USBMonitorContext
- (instancetype)init {
    if ((self = [super init])) {
        _trackedAppleEntries = [NSMutableSet set];
    }
    return self;
}
@end

static void drainIOKitMatched(void *refcon, io_iterator_t iterator, BOOL notify) {
    USBMonitorContext *ctx = (__bridge USBMonitorContext *)refcon;
    BOOL sawApple = NO;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        CFTypeRef vidRef = IORegistryEntryCreateCFProperty(service, CFSTR("idVendor"), kCFAllocatorDefault, 0);
        NSNumber *vid = vidRef ? CFBridgingRelease(vidRef) : nil;
        if (vid.unsignedShortValue == kAppleUSBVendorID) {
            CFTypeRef prodRef = IORegistryEntryCreateCFProperty(service, CFSTR("kUSBProductString"), kCFAllocatorDefault, 0);
            CFTypeRef pidRef = IORegistryEntryCreateCFProperty(service, CFSTR("idProduct"), kCFAllocatorDefault, 0);
            NSString *prod = prodRef ? CFBridgingRelease(prodRef) : nil;
            NSNumber *pid = pidRef ? CFBridgingRelease(pidRef) : nil;
            if (isAppleMobileProduct(prod, pid.unsignedShortValue)) {
                uint64_t entryID = 0;
                if (IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS) {
                    [ctx.trackedAppleEntries addObject:@(entryID)];
                }
                sawApple = YES;
            }
        }
        IOObjectRelease(service);
    }
    if (notify && sawApple && !ctx.stopped && ctx.handler) {
        ctx.handler();
    }
}

static void drainIOKitTerminated(void *refcon, io_iterator_t iterator, BOOL notify) {
    USBMonitorContext *ctx = (__bridge USBMonitorContext *)refcon;
    BOOL sawApple = NO;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        uint64_t entryID = 0;
        if (IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS &&
            [ctx.trackedAppleEntries containsObject:@(entryID)]) {
            [ctx.trackedAppleEntries removeObject:@(entryID)];
            sawApple = YES;
        }
        IOObjectRelease(service);
    }
    if (notify && sawApple && !ctx.stopped && ctx.handler) {
        ctx.handler();
    }
}

static void ioKitMatchedCallback(void *refcon, io_iterator_t iterator) {
    drainIOKitMatched(refcon, iterator, YES);
}

static void ioKitTerminatedCallback(void *refcon, io_iterator_t iterator) {
    drainIOKitTerminated(refcon, iterator, YES);
}

static void amDeviceNotificationCallback(AMDeviceNotificationInfo *info, void *cookie) {
    USBMonitorContext *ctx = (__bridge USBMonitorContext *)cookie;
    if (!info || ctx.stopped || !ctx.handler) return;
    if (info->message == 1 || info->message == 2 || info->message == 4) {
        ctx.handler();
    }
}

@implementation USBPhoneBridge {
    dispatch_queue_t _queue;
    void *_library;
    USBMobileDeviceAPI _api;
    NSError *_loadError;
    BOOL _loaded;
    NSLock *_monitorLock;
    USBMonitorContext *_monitorContext;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("app.blau.pilot.phone-usb", DISPATCH_QUEUE_SERIAL);
        _monitorLock = [NSLock new];
    }
    return self;
}

- (void)dealloc {
    [self stopUSBMonitoring];
}

- (BOOL)loadRuntime {
    if (_loaded) return _loadError == nil;
    _loaded = YES;
    _library = dlopen("/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice", RTLD_NOW | RTLD_LOCAL);
    if (!_library) {
        _loadError = [self error:USBPhoneErrorUnavailable message:@"Apple's iPhone USB service is unavailable on this Mac." nativeCode:0];
        return NO;
    }
#define LOAD(FIELD, SYMBOL) _api.FIELD = dlsym(_library, SYMBOL)
    LOAD(createDeviceList, "AMDCreateDeviceList");
    LOAD(copyIdentifier, "AMDeviceCopyDeviceIdentifier");
    LOAD(interfaceType, "AMDeviceGetInterfaceType");
    LOAD(connect, "AMDeviceConnect");
    LOAD(disconnect, "AMDeviceDisconnect");
    LOAD(isPaired, "AMDeviceIsPaired");
    LOAD(pair, "AMDevicePair");
    LOAD(validatePairing, "AMDeviceValidatePairing");
    LOAD(startSession, "AMDeviceStartSession");
    LOAD(stopSession, "AMDeviceStopSession");
    LOAD(copyValue, "AMDeviceCopyValue");
    LOAD(setValue, "AMDeviceSetValue");
    LOAD(errorString, "AMDErrorString");
    LOAD(notificationSubscribe, "AMDeviceNotificationSubscribe");
    LOAD(notificationUnsubscribe, "AMDeviceNotificationUnsubscribe");
#undef LOAD
    if (!_api.createDeviceList || !_api.copyIdentifier || !_api.connect || !_api.disconnect ||
        !_api.isPaired || !_api.pair || !_api.validatePairing || !_api.startSession ||
        !_api.stopSession || !_api.copyValue || !_api.setValue) {
        _loadError = [self error:USBPhoneErrorUnavailable message:@"This version of Apple's iPhone USB service is missing a required setup function." nativeCode:0];
        return NO;
    }
    return YES;
}

- (NSError *)error:(USBPhoneError)code message:(NSString *)message nativeCode:(int)nativeCode {
    NSMutableDictionary *info = [@{NSLocalizedDescriptionKey: message} mutableCopy];
    if (nativeCode) {
        const char *nativeText = _api.errorString ? _api.errorString(nativeCode) : NULL;
        NSString *detail = nativeText ? [NSString stringWithUTF8String:nativeText] : nil;
        info[@"MobileDeviceErrorCode"] = @(nativeCode);
        info[NSLocalizedDescriptionKey] = [NSString stringWithFormat:@"%@ (%@0x%08x)", message,
            detail.length ? [detail stringByAppendingString:@", "] : @"", (unsigned int)nativeCode];
    }
    return [NSError errorWithDomain:USBPhoneErrorDomain code:code userInfo:info];
}

- (id)valueForDevice:(USBMobileDeviceRef)device domain:(NSString * _Nullable)domain key:(NSString *)key {
    CFTypeRef value = _api.copyValue(device, (__bridge CFStringRef)domain, (__bridge CFStringRef)key);
    return value ? CFBridgingRelease(value) : nil;
}

- (NSString * _Nullable)stringForDevice:(USBMobileDeviceRef)device key:(NSString *)key {
    id value = [self valueForDevice:device domain:nil key:key];
    return [value isKindOfClass:NSString.class] ? value : nil;
}

- (NSNumber * _Nullable)booleanForDevice:(USBMobileDeviceRef)device domain:(NSString * _Nullable)domain key:(NSString *)key {
    id value = [self valueForDevice:device domain:domain key:key];
    return [value isKindOfClass:NSNumber.class] ? @([value boolValue]) : nil;
}

#pragma mark - Control-Plane USB Inventory & Monitoring

- (NSArray<USBHardwareDevice *> *)scanUSBDevicesLocked {
    NSMutableDictionary<NSString *, USBHardwareDevice *> *byNormalizedKey = [NSMutableDictionary dictionary];

    // 1. Authoritative hardware scan via IOKit (`IOUSBHostDevice`). Works with
    // zero lockdownd or CoreMediaIO dependencies and catches devices immediately
    // on physical plug-in, even if untrusted or while usbmuxd is restarting.
    CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
    io_iterator_t iter = 0;
    if (matching && IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS) {
        io_service_t service;
        while ((service = IOIteratorNext(iter))) {
            CFTypeRef vidRef = IORegistryEntryCreateCFProperty(service, CFSTR("idVendor"), kCFAllocatorDefault, 0);
            NSNumber *vid = vidRef ? CFBridgingRelease(vidRef) : nil;
            if (vid.unsignedShortValue != kAppleUSBVendorID) {
                IOObjectRelease(service);
                continue;
            }
            CFTypeRef prodRef = IORegistryEntryCreateCFProperty(service, CFSTR("kUSBProductString"), kCFAllocatorDefault, 0);
            CFTypeRef pidRef = IORegistryEntryCreateCFProperty(service, CFSTR("idProduct"), kCFAllocatorDefault, 0);
            NSString *prod = prodRef ? CFBridgingRelease(prodRef) : nil;
            NSNumber *pid = pidRef ? CFBridgingRelease(pidRef) : nil;
            if (!isAppleMobileProduct(prod, pid.unsignedShortValue)) {
                IOObjectRelease(service);
                continue;
            }
            CFTypeRef serRef = IORegistryEntryCreateCFProperty(service, CFSTR("USB Serial Number"), kCFAllocatorDefault, 0);
            CFTypeRef curCfgRef = IORegistryEntryCreateCFProperty(service, CFSTR("kUSBCurrentConfiguration"), kCFAllocatorDefault, 0);
            CFTypeRef numCfgRef = IORegistryEntryCreateCFProperty(service, CFSTR("bNumConfigurations"), kCFAllocatorDefault, 0);
            CFTypeRef locRef = IORegistryEntryCreateCFProperty(service, CFSTR("locationID"), kCFAllocatorDefault, 0);
            NSString *serial = serRef ? CFBridgingRelease(serRef) : nil;
            NSNumber *curCfg = curCfgRef ? CFBridgingRelease(curCfgRef) : nil;
            NSNumber *numCfg = numCfgRef ? CFBridgingRelease(numCfgRef) : nil;
            NSNumber *loc = locRef ? CFBridgingRelease(locRef) : nil;
            IOObjectRelease(service);

            NSString *key = normalizeDeviceKey(serial);
            if (!key.length) continue;

            USBHardwareDevice *hw = [USBHardwareDevice new];
            hw.udid = serial;
            hw.usbSerial = serial;
            hw.name = prod.length ? prod : @"iOS Device";
            hw.productType = prod;
            hw.paired = NO;
            hw.seenByMobileDevice = NO;
            hw.activeUSBConfiguration = curCfg.integerValue;
            hw.totalUSBConfigurations = numCfg.integerValue;
            hw.usbLocationID = loc.unsignedIntValue;
            byNormalizedKey[key] = hw;
        }
        IOObjectRelease(iter);
    }

    // 2. Enrich with lightweight MobileDevice metadata (`AMDeviceConnect` +
    // `AMDeviceIsPaired` + basic `AMDeviceCopyValue` WITHOUT `AMDeviceStartSession`).
    // Never opens a TLS lockdown session, so it cannot race USB Config 5 <-> 6
    // transitions or throw kAMDInvalidResponseError.
    if ([self loadRuntime]) {
        CFArrayRef devices = _api.createDeviceList();
        for (CFIndex i = 0; devices && i < CFArrayGetCount(devices); i++) {
            USBMobileDeviceRef device = (USBMobileDeviceRef)CFArrayGetValueAtIndex(devices, i);
            if (_api.interfaceType && _api.interfaceType(device) != 1) continue;
            CFStringRef idRef = _api.copyIdentifier(device);
            NSString *udid = idRef ? CFBridgingRelease(idRef) : nil;
            NSString *key = normalizeDeviceKey(udid);
            if (!key.length) continue;

            NSString *name = nil;
            NSString *productType = nil;
            NSString *deviceClass = nil;
            BOOL paired = NO;
            if (_api.connect(device) == 0) {
                paired = _api.isPaired(device) != 0;
                name = [self stringForDevice:device key:@"DeviceName"];
                productType = [self stringForDevice:device key:@"ProductType"];
                deviceClass = [self stringForDevice:device key:@"DeviceClass"];
                _api.disconnect(device);
            }
            if (!isAppleMobileClassOrType(productType, deviceClass)) {
                [byNormalizedKey removeObjectForKey:key];
                continue;
            }

            USBHardwareDevice *hw = byNormalizedKey[key] ?: [USBHardwareDevice new];
            hw.udid = udid;
            if (!hw.usbSerial.length) {
                hw.usbSerial = [udid stringByReplacingOccurrencesOfString:@"-" withString:@""];
            }
            if (name.length) {
                hw.name = name;
            } else if (!hw.name.length) {
                hw.name = deviceClass.length ? deviceClass : @"iOS Device";
            }
            if (productType.length) {
                hw.productType = productType;
            }
            hw.paired = paired;
            hw.seenByMobileDevice = YES;
            byNormalizedKey[key] = hw;
        }
        if (devices) CFRelease(devices);
    }

    NSArray<USBHardwareDevice *> *sorted = [byNormalizedKey.allValues sortedArrayUsingComparator:^NSComparisonResult(USBHardwareDevice *a, USBHardwareDevice *b) {
        NSComparisonResult cmp = [a.name localizedCaseInsensitiveCompare:b.name];
        return cmp == NSOrderedSame ? [a.udid compare:b.udid] : cmp;
    }];
    return sorted;
}

- (void)fetchUSBDevicesWithCompletion:(void (^)(NSArray<USBHardwareDevice *> *))completion {
    dispatch_async(_queue, ^{
        NSArray<USBHardwareDevice *> *devices = [self scanUSBDevicesLocked];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(devices);
        });
    });
}

- (void)startUSBMonitoringWithHandler:(void (^)(void))onChange {
    [_monitorLock lock];
    if (_monitorContext && !_monitorContext.stopped) {
        _monitorContext.handler = onChange;
        [_monitorLock unlock];
        return;
    }
    USBMonitorContext *ctx = [USBMonitorContext new];
    ctx.handler = onChange;
    _monitorContext = ctx;
    [_monitorLock unlock];

    // Load MobileDevice symbols on the bridge queue first so AMDeviceNotificationSubscribe
    // is ready before the RunLoop thread subscribes.
    dispatch_async(_queue, ^{
        [self loadRuntime];
        int (*subscribeFn)(AMDeviceNotificationCallback, uint32_t, uint32_t, void *, void **) = self->_api.notificationSubscribe;
        int (*unsubscribeFn)(void *) = self->_api.notificationUnsubscribe;

        NSThread *thread = [[NSThread alloc] initWithBlock:^{
            @autoreleasepool {
                CFRunLoopRef rl = CFRunLoopGetCurrent();
                [self->_monitorLock lock];
                if (ctx.stopped) {
                    [self->_monitorLock unlock];
                    return;
                }
                CFRetain(rl);
                ctx.runLoop = rl;
                [self->_monitorLock unlock];

                IONotificationPortRef notifyPort = IONotificationPortCreate(kIOMainPortDefault);
                io_iterator_t matchedIter = 0;
                io_iterator_t terminatedIter = 0;
                if (notifyPort) {
                    CFRunLoopSourceRef source = IONotificationPortGetRunLoopSource(notifyPort);
                    CFRunLoopAddSource(rl, source, kCFRunLoopDefaultMode);

                    CFMutableDictionaryRef matchAdd = IOServiceMatching("IOUSBHostDevice");
                    if (matchAdd && IOServiceAddMatchingNotification(
                            notifyPort, kIOMatchedNotification, matchAdd,
                            ioKitMatchedCallback, (__bridge void *)ctx, &matchedIter) == KERN_SUCCESS) {
                        drainIOKitMatched((__bridge void *)ctx, matchedIter, NO);
                    }
                    CFMutableDictionaryRef matchRem = IOServiceMatching("IOUSBHostDevice");
                    if (matchRem && IOServiceAddMatchingNotification(
                            notifyPort, kIOTerminatedNotification, matchRem,
                            ioKitTerminatedCallback, (__bridge void *)ctx, &terminatedIter) == KERN_SUCCESS) {
                        drainIOKitTerminated((__bridge void *)ctx, terminatedIter, NO);
                    }
                }

                void *amSubscription = NULL;
                if (subscribeFn) {
                    subscribeFn(amDeviceNotificationCallback, 0, 0, (__bridge void *)ctx, &amSubscription);
                }

                while (!ctx.stopped) {
                    @autoreleasepool {
                        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, true);
                    }
                }

                if (amSubscription && unsubscribeFn) {
                    unsubscribeFn(amSubscription);
                }
                if (matchedIter) IOObjectRelease(matchedIter);
                if (terminatedIter) IOObjectRelease(terminatedIter);
                if (notifyPort) IONotificationPortDestroy(notifyPort);

                [self->_monitorLock lock];
                CFRunLoopRef retainedRL = ctx.runLoop;
                ctx.runLoop = NULL;
                [self->_monitorLock unlock];
                if (retainedRL) CFRelease(retainedRL);
            }
        }];
        thread.name = @"app.blau.pilot.usb-monitor";
        thread.qualityOfService = NSQualityOfServiceUtility;
        [thread start];
    });
}

- (void)stopUSBMonitoring {
    CFRunLoopRef rlToStop = NULL;
    [_monitorLock lock];
    USBMonitorContext *ctx = _monitorContext;
    _monitorContext = nil;
    if (ctx) {
        ctx.stopped = YES;
        ctx.handler = nil;
        if (ctx.runLoop) {
            rlToStop = (CFRunLoopRef)CFRetain(ctx.runLoop);
        }
    }
    [_monitorLock unlock];
    if (rlToStop) {
        CFRunLoopStop(rlToStop);
        CFRelease(rlToStop);
    }
}

- (void)reEnumerateUSBDeviceWithSerial:(NSString *)usbSerial
                            completion:(void (^)(BOOL, NSError * _Nullable))completion {
    NSString *targetKey = normalizeDeviceKey(usbSerial);
    dispatch_async(_queue, ^{
        if (!targetKey.length) {
            NSError *err = [self error:USBPhoneErrorNotFound message:@"Missing USB serial number for device reset." nativeCode:0];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, err); });
            return;
        }
        CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
        io_iterator_t iter = 0;
        if (!matching || IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) {
            NSError *err = [self error:USBPhoneErrorReEnumerate message:@"Couldn't query macOS USB devices." nativeCode:0];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, err); });
            return;
        }
        io_service_t service = 0;
        io_service_t found = 0;
        while ((service = IOIteratorNext(iter))) {
            CFTypeRef vidRef = IORegistryEntryCreateCFProperty(service, CFSTR("idVendor"), kCFAllocatorDefault, 0);
            NSNumber *vid = vidRef ? CFBridgingRelease(vidRef) : nil;
            if (vid.unsignedShortValue == kAppleUSBVendorID) {
                CFTypeRef serRef = IORegistryEntryCreateCFProperty(service, CFSTR("USB Serial Number"), kCFAllocatorDefault, 0);
                NSString *ser = serRef ? CFBridgingRelease(serRef) : nil;
                if ([normalizeDeviceKey(ser) isEqualToString:targetKey]) {
                    found = service;
                    break;
                }
            }
            IOObjectRelease(service);
        }
        IOObjectRelease(iter);

        if (!found) {
            NSError *err = [self error:USBPhoneErrorNotFound message:@"The iPhone is not currently visible on the USB bus." nativeCode:0];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, err); });
            return;
        }

        IOCFPlugInInterface **plugIn = NULL;
        SInt32 score = 0;
        kern_return_t kr = IOCreatePlugInInterfaceForService(found, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugIn, &score);
        IOObjectRelease(found);
        if (kr != KERN_SUCCESS || !plugIn) {
            NSError *err = [self error:USBPhoneErrorReEnumerate message:@"Couldn't open the iPhone's USB control interface." nativeCode:(int)kr];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, err); });
            return;
        }

        IOUSBDeviceInterface300 **dev = NULL;
        HRESULT hr = (*plugIn)->QueryInterface(plugIn, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID300), (LPVOID *)&dev);
        (*plugIn)->Release(plugIn);
        if (hr != 0 || !dev) {
            NSError *err = [self error:USBPhoneErrorReEnumerate message:@"Couldn't query the USB device interface." nativeCode:(int)hr];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, err); });
            return;
        }

        IOReturn openRes = kIOReturnError;
        for (int attempt = 0; attempt < 3; attempt++) {
            openRes = (*dev)->USBDeviceOpen(dev);
            if (openRes == kIOReturnSuccess) break;
            usleep(100000);
        }

        BOOL succeeded = NO;
        NSError *error = nil;
        if (openRes == kIOReturnSuccess) {
            IOReturn reenumRes = (*dev)->USBDeviceReEnumerate(dev, 0);
            (*dev)->USBDeviceClose(dev);
            if (reenumRes == kIOReturnSuccess) {
                succeeded = YES;
            } else {
                error = [self error:USBPhoneErrorReEnumerate message:@"Couldn't re-enumerate the iPhone's USB link." nativeCode:(int)reenumRes];
            }
        } else {
            error = [self error:USBPhoneErrorReEnumerate message:@"Another service holds exclusive access to the iPhone's USB interface." nativeCode:(int)openRes];
        }
        (*dev)->Release(dev);

        dispatch_async(dispatch_get_main_queue(), ^{
            completion(succeeded, error);
        });
    });
}

#pragma mark - Lockdown / AssistiveTouch Setup

- (USBPhoneSnapshot *)snapshotForDevice:(USBMobileDeviceRef)device
                           requestTrust:(BOOL)requestTrust
                                prepare:(BOOL)prepare
                                  error:(NSError **)error {
    USBPhoneSnapshot *snapshot = [USBPhoneSnapshot new];
    CFStringRef identifier = _api.copyIdentifier(device);
    snapshot.identifier = identifier ? CFBridgingRelease(identifier) : @"";
    snapshot.name = @"iPhone";
    int result = _api.connect(device);
    if (result != 0) {
        *error = [self error:USBPhoneErrorConnect message:@"Could not open the iPhone's USB connection." nativeCode:result];
        snapshot.statusMessage = (*error).localizedDescription;
        return snapshot;
    }
    BOOL sessionStarted = NO;
    @try {
        snapshot.name = [self stringForDevice:device key:@"DeviceName"] ?: snapshot.name;
        snapshot.productType = [self stringForDevice:device key:@"ProductType"];
        snapshot.paired = _api.isPaired(device) != 0;
        if (requestTrust && !snapshot.paired) {
            result = _api.pair(device);
            if (result != 0) {
                *error = [self error:USBPhoneErrorPair message:@"Unlock this iPhone and accept its Trust This Computer prompt, then try again." nativeCode:result];
                snapshot.statusMessage = (*error).localizedDescription;
                return snapshot;
            }
            snapshot.paired = _api.isPaired(device) != 0;
        }
        if (!snapshot.paired) {
            *error = [self error:USBPhoneErrorTrustRequired message:@"This iPhone has not trusted this Mac. Unlock it and accept Trust This Computer to finish setup." nativeCode:0];
            snapshot.statusMessage = (*error).localizedDescription;
            return snapshot;
        }
        result = _api.validatePairing(device);
        if (result != 0) {
            if (requestTrust) {
                result = _api.pair(device);
                if (result == 0) result = _api.validatePairing(device);
            }
            if (result != 0) {
                *error = [self error:USBPhoneErrorValidate message:@"The iPhone could not verify this Mac's trust. Unlock it and accept Trust This Computer." nativeCode:result];
                snapshot.statusMessage = (*error).localizedDescription;
                return snapshot;
            }
        }
        result = _api.startSession(device);
        if (result != 0) {
            *error = [self error:USBPhoneErrorSession message:@"Could not open a trusted iPhone session. Keep the iPhone unlocked." nativeCode:result];
            snapshot.statusMessage = (*error).localizedDescription;
            return snapshot;
        }
        sessionStarted = YES;
        snapshot.trusted = YES;
        // The current name may only be available inside the trusted session.
        snapshot.name = [self stringForDevice:device key:@"DeviceName"] ?: snapshot.name;
        snapshot.bluetoothAddress = [self stringForDevice:device key:@"BluetoothAddress"];
        snapshot.assistiveTouchEnabled = [self booleanForDevice:device domain:@"com.apple.Accessibility" key:@"AssistiveTouchEnabledByiTunes"];
        if (prepare && !snapshot.assistiveTouchEnabled.boolValue) {
            result = _api.setValue(device, CFSTR("com.apple.Accessibility"), CFSTR("AssistiveTouchEnabledByiTunes"), kCFBooleanTrue);
            if (result != 0) {
                *error = [self error:USBPhoneErrorPreferenceWrite message:@"Could not enable AssistiveTouch on this iPhone." nativeCode:result];
                snapshot.statusMessage = (*error).localizedDescription;
                return snapshot;
            }
            snapshot.assistiveTouchEnabled = [self booleanForDevice:device domain:@"com.apple.Accessibility" key:@"AssistiveTouchEnabledByiTunes"];
            if (!snapshot.assistiveTouchEnabled.boolValue) {
                *error = [self error:USBPhoneErrorPreferenceRead message:@"The iPhone has not confirmed that AssistiveTouch is enabled. Try again with the phone unlocked." nativeCode:0];
                snapshot.statusMessage = (*error).localizedDescription;
                return snapshot;
            }
        }
        if (prepare && !snapshot.bluetoothAddress.length) {
            *error = [self error:USBPhoneErrorPreferenceRead message:@"This iPhone did not provide its Bluetooth address. Keep it unlocked and try again." nativeCode:0];
            snapshot.statusMessage = (*error).localizedDescription;
        }
        return snapshot;
    } @finally {
        if (sessionStarted) _api.stopSession(device);
        _api.disconnect(device);
    }
}

- (void)fetchConnectedPhonesWithCompletion:(void (^)(NSArray<USBPhoneSnapshot *> *, NSError * _Nullable))completion {
    dispatch_async(_queue, ^{
        if (![self loadRuntime]) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], self->_loadError); });
            return;
        }
        CFArrayRef devices = self->_api.createDeviceList();
        NSMutableArray<USBPhoneSnapshot *> *snapshots = [NSMutableArray array];
        for (CFIndex i = 0; devices && i < CFArrayGetCount(devices); i++) {
            USBMobileDeviceRef device = (USBMobileDeviceRef)CFArrayGetValueAtIndex(devices, i);
            if (self->_api.interfaceType && self->_api.interfaceType(device) != 1) continue;
            NSError *phoneError = nil;
            USBPhoneSnapshot *snapshot = [self snapshotForDevice:device requestTrust:NO prepare:NO error:&phoneError];
            if (snapshot.identifier.length && isAppleMobileClassOrType(snapshot.productType, nil)) {
                [snapshots addObject:snapshot];
            }
        }
        if (devices) CFRelease(devices);
        NSArray *result = [snapshots copy];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(result, nil); });
    });
}

- (void)performForIdentifier:(NSString *)identifier
               requestTrust:(BOOL)requestTrust
                    prepare:(BOOL)prepare
                 completion:(void (^)(USBPhoneSnapshot * _Nullable, NSError * _Nullable))completion {
    NSString *selectedKey = normalizeDeviceKey(identifier);
    dispatch_async(_queue, ^{
        if (![self loadRuntime]) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, self->_loadError); });
            return;
        }
        CFArrayRef devices = self->_api.createDeviceList();
        USBPhoneSnapshot *snapshot = nil;
        NSError *error = nil;
        for (CFIndex i = 0; devices && i < CFArrayGetCount(devices); i++) {
            USBMobileDeviceRef device = (USBMobileDeviceRef)CFArrayGetValueAtIndex(devices, i);
            if (self->_api.interfaceType && self->_api.interfaceType(device) != 1) continue;
            CFStringRef deviceID = self->_api.copyIdentifier(device);
            NSString *candidate = deviceID ? CFBridgingRelease(deviceID) : nil;
            if (![normalizeDeviceKey(candidate) isEqualToString:selectedKey]) continue;
            snapshot = [self snapshotForDevice:device requestTrust:requestTrust prepare:prepare error:&error];
            break;
        }
        if (devices) CFRelease(devices);
        if (!snapshot && !error) {
            error = [self error:USBPhoneErrorNotFound message:@"The selected iPhone is no longer connected over USB." nativeCode:0];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(snapshot, error); });
    });
}

- (void)requestTrustForIdentifier:(NSString *)identifier completion:(void (^)(USBPhoneSnapshot * _Nullable, NSError * _Nullable))completion {
    [self performForIdentifier:identifier requestTrust:YES prepare:NO completion:completion];
}

- (void)preparePhoneWithIdentifier:(NSString *)identifier completion:(void (^)(USBPhoneSnapshot * _Nullable, NSError * _Nullable))completion {
    [self performForIdentifier:identifier requestTrust:NO prepare:YES completion:completion];
}

@end
