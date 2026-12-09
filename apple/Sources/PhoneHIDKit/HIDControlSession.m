#import <PhoneHIDKit/PhoneHIDKit.h>
#import <string.h>

static NSData *HIDBytes(const uint8_t *bytes, NSUInteger count) {
    return [NSData dataWithBytes:bytes length:count];
}
static NSData *HIDHandshake(uint8_t status) { return HIDBytes(&status, 1); }
@implementation HIDControlSession {
    uint8_t _keyboardReport[9];
    uint8_t _pointerReport[9];
    uint8_t _keyboardLEDs;
}
- (instancetype)init {
    if ((self = [super init])) {
        _keyboardReport[0] = 1;
        _pointerReport[0] = 2;
    }
    return self;
}
- (void)recordInput:(NSData *)packet {
    if (packet.length != 10) return;
    const uint8_t *bytes = packet.bytes;
    if (bytes[0] != 0xA1) return;
    if (bytes[1] == 1) {
        memcpy(_keyboardReport, bytes + 1, 9);
    } else if (bytes[1] == 2) {
        memcpy(_pointerReport, bytes + 1, 9);
    }
}
- (NSData *)responseToPacket:(NSData *)packet {
    if (!packet.length) return nil;
    const uint8_t *bytes = packet.bytes;
    uint8_t header = bytes[0], transaction = header >> 4, parameter = header & 0x0F;
    switch (transaction) {
        case 0: return nil;
        case 1:
            if (packet.length != 1) return nil;
            if (parameter == 3) _suspended = YES;
            if (parameter == 4) _suspended = NO;
            if (parameter == 5) _unplugged = YES;
            return nil;
        case 4: {
            BOOL sized = (parameter & 8) != 0;
            if ((parameter & 4) || packet.length != (sized ? 4 : 2)) return HIDHandshake(4);
            uint8_t type = parameter & 3, reportID = bytes[1];
            const uint8_t *reportBytes = NULL;
            NSUInteger reportLength = 0;
            uint8_t output[2] = {1, _keyboardLEDs};
            if (type == 1) {
                if (reportID == 1) { reportBytes = _keyboardReport; reportLength = sizeof(_keyboardReport); }
                else if (reportID == 2) { reportBytes = _pointerReport; reportLength = sizeof(_pointerReport); }
            } else if (type == 2 && reportID == 1) {
                reportBytes = output;
                reportLength = sizeof(output);
            } else if (type == 0) {
                return HIDHandshake(4);
            }
            if (!reportBytes) return HIDHandshake(2);
            NSUInteger length = reportLength;
            if (sized) length = MIN(length, (NSUInteger)(bytes[2] | (bytes[3] << 8)));
            uint8_t buffer[10];
            buffer[0] = (uint8_t)(0xA0 | type);
            memcpy(buffer + 1, reportBytes, length);
            return [NSData dataWithBytes:buffer length:1 + length];
        }
        case 5:
            if (parameter != 2 || packet.length < 2) return HIDHandshake(4);
            if (bytes[1] != 1) return HIDHandshake(2);
            if (packet.length != 3) return HIDHandshake(4);
            _keyboardLEDs = bytes[2] & 0x1F;
            return HIDHandshake(0);
        case 6: {
            if (parameter || packet.length != 1) return HIDHandshake(4);
            uint8_t response[] = {0xA0, 1};
            return HIDBytes(response, sizeof(response));
        }
        case 7:
            if (packet.length != 1 || parameter > 1) return HIDHandshake(4);
            return HIDHandshake(parameter == 1 ? 0 : 3);
        case 10:
            if (parameter == 2 && packet.length == 3 && bytes[1] == 1) _keyboardLEDs = bytes[2] & 0x1F;
            return nil;
        default: return HIDHandshake(3);
    }
}
@end
