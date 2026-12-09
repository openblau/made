#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CBHIDSocket : NSObject
- (nullable instancetype)initWithFileDescriptor:(int)descriptor
                                 callbackQueue:(dispatch_queue_t)callbackQueue
                                      onPacket:(void (^)(NSData *packet))onPacket
                                       onClose:(void (^)(NSError * _Nullable error))onClose
                                         error:(NSError **)error;
- (BOOL)writePacket:(NSData *)packet maximumSize:(NSUInteger)maximumSize error:(NSError **)error;
- (void)writePacket:(NSData *)packet
        maximumSize:(NSUInteger)maximumSize
         completion:(void (^ _Nullable)(NSError * _Nullable error))completion;
- (void)close;
@end

NS_ASSUME_NONNULL_END
