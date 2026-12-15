#import <Foundation/Foundation.h>
#import "RLStreamSocket.h"

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const RLVirtualAccessoryErrorDomain;

typedef NS_ENUM(NSInteger, RLVirtualAccessoryErrorCode) {
    RLVirtualAccessoryErrorCodeTransient = 1,
    RLVirtualAccessoryErrorCodeIncompatible = 2,
    RLVirtualAccessoryErrorCodeCancelled = 3,
};

/// A software-only CoreAccessories iAP2 endpoint, exposed as the existing socket transport.
/// Requires no pairing record or IP loopback. MFi authentication still runs over iAP2.
@interface RLVirtualAccessoryTransport : NSObject
@property(nonatomic, strong, readonly) RLStreamSocket *socket;
@property(nonatomic, copy, readonly) NSString *connectionUUID;
@property(nonatomic, copy, readonly) NSString *endpointUUID;

- (nullable instancetype)initWithEventHandler:(nullable void (^)(NSString *, NSDictionary<NSString *, id> *))handler
                                 shouldCancel:(nullable BOOL (^)(void))shouldCancel
                                        error:(NSError * _Nullable * _Nullable)error NS_DESIGNATED_INITIALIZER;
- (nullable instancetype)initWithEventHandler:(nullable void (^)(NSString *, NSDictionary<NSString *, id> *))handler
                                        error:(NSError * _Nullable * _Nullable)error;
- (instancetype)init NS_UNAVAILABLE;
/// Unblocks the socket immediately and schedules cleanup. Safe from cancellation callbacks.
- (void)close;
/// Only for the session worker. Joins cleanup even if another thread already called close.
- (void)closeAndWait;
@end

NS_ASSUME_NONNULL_END
