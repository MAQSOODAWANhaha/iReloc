#import "RLVirtualAccessoryTransport.h"
#import <dlfcn.h>
#import <errno.h>
#import <math.h>
#import <objc/message.h>
#import <poll.h>
#import <stdatomic.h>
#import <sys/socket.h>
#import <time.h>
#import <unistd.h>

static inline double RLVirtualMonotonicNow(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

@protocol RLACCTransportClient
- (NSString *)createConnectionWithType:(int)type andIdentifier:(NSString *)identifier;
- (NSString *)createEndpointWithTransportType:(int)type andProtocol:(int)protocol
                               andIdentifier:(NSString *)identifier
                           andDataOutHandler:(void (^)(NSString *, NSString *, NSData *))handler
                       forConnectionWithUUID:(NSString *)connection publishConnection:(BOOL)publish;
- (BOOL)publishConnectionWithUUID:(NSString *)connection;
- (BOOL)processIncomingData:(NSData *)data forEndpointWithUUID:(NSString *)endpoint;
- (BOOL)destroyEndpointWithUUID:(NSString *)endpoint;
- (BOOL)destroyConnectionWithUUID:(NSString *)connection;
@end

static dispatch_queue_t RLVirtualAccessoryLifecycleQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("dev.ireloc.virtual-accessory.lifecycle", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

@interface RLVirtualAccessoryTransport () {
    id<RLACCTransportClient> _client;
    NSLock *_writeLock;
    atomic_int _bridgeFD;
    atomic_bool _closed;
    dispatch_group_t _pump;
    dispatch_group_t _teardownDone;
    void (^_eventHandler)(NSString *, NSDictionary *);
}
@end

static NSString *RLVirtualLocalized(NSString *key) {
    NSString *pref = [[NSUserDefaults standardUserDefaults] stringForKey:@"ireloc.language"];
    NSString *code = nil;
    if ([pref isEqualToString:@"en"]) {
        code = @"en";
    } else if ([pref isEqualToString:@"zh-Hans"]) {
        code = @"zh-Hans";
    } else if ([pref isEqualToString:@"zh-Hant"]) {
        code = @"zh-Hant";
    } else if ([pref isEqualToString:@"ja"]) {
        code = @"ja";
    } else if ([pref isEqualToString:@"ko"]) {
        code = @"ko";
    } else if ([pref isEqualToString:@"ar"]) {
        code = @"ar";
    } else {
        NSString *sys = NSBundle.mainBundle.preferredLocalizations.firstObject ?: NSLocale.preferredLanguages.firstObject ?: @"en";
        NSString *lower = sys.lowercaseString;
        if ([lower hasPrefix:@"zh"]) {
            if ([lower containsString:@"hant"] || [lower containsString:@"tw"] || [lower containsString:@"hk"] || [lower containsString:@"mo"]) {
                code = @"zh-Hant";
            } else {
                code = @"zh-Hans";
            }
        } else if ([lower hasPrefix:@"ja"]) {
            code = @"ja";
        } else if ([lower hasPrefix:@"ko"]) {
            code = @"ko";
        } else if ([lower hasPrefix:@"ar"]) {
            code = @"ar";
        } else {
            code = @"en";
        }
    }
    NSString *path = [NSBundle.mainBundle pathForResource:code ofType:@"lproj"];
    NSBundle *bundle = path ? [NSBundle bundleWithPath:path] : NSBundle.mainBundle;
    return [bundle localizedStringForKey:key value:nil table:nil];
}

NSErrorDomain const RLVirtualAccessoryErrorDomain = @"dev.ireloc.virtual-accessory";

static NSError *VirtualErrorWithCode(NSInteger code, NSString *detail) {
    return [NSError errorWithDomain:RLVirtualAccessoryErrorDomain code:code
                          userInfo:@{NSLocalizedDescriptionKey: detail}];
}

static NSError *VirtualError(NSString *detail) {
    return VirtualErrorWithCode(RLVirtualAccessoryErrorCodeTransient, detail);
}

static NSString *RLVirtualErrnoString(int errnum) {
    char errBuf[128] = {0};
    if (strerror_r(errnum, errBuf, sizeof(errBuf)) == 0 && errBuf[0] != '\0') {
        return [NSString stringWithUTF8String:errBuf] ?: @"unknown";
    }
    return [NSString stringWithFormat:@"errno %d", errnum];
}

/// Validate each ABI before making calls into a version-specific private interface.
static BOOL HasSignature(id receiver, NSString *name, NSString *result, NSArray<NSString *> *arguments) {
    NSMethodSignature *signature = [receiver methodSignatureForSelector:NSSelectorFromString(name)];
    if (!signature || strcmp(signature.methodReturnType, result.UTF8String) ||
        signature.numberOfArguments != arguments.count + 2) return NO;
    for (NSUInteger i = 0; i < arguments.count; i++) {
        const char *expected = arguments[i].UTF8String;
        const char *actual = [signature getArgumentTypeAtIndex:i + 2];
        if (!actual) return NO;
        if (strcmp(expected, "@?") == 0) {
            if (strncmp(actual, "@?", 2) != 0) return NO;
        } else if (strcmp(actual, expected) != 0) {
            return NO;
        }
    }
    return YES;
}

@implementation RLVirtualAccessoryTransport
- (instancetype)initWithEventHandler:(void (^ _Nullable)(NSString *, NSDictionary<NSString *, id> *))handler error:(NSError **)error {
    return [self initWithEventHandler:handler shouldCancel:nil error:error];
}

- (instancetype)initWithEventHandler:(void (^ _Nullable)(NSString *, NSDictionary<NSString *, id> *))handler
                        shouldCancel:(BOOL (^ _Nullable)(void))shouldCancel
                               error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    atomic_init(&_bridgeFD, -1);
    atomic_init(&_closed, false);
    _writeLock = [NSLock new];
    _pump = dispatch_group_create();
    // Enter before any close can race the worker. Only the first close schedules the leave.
    _teardownDone = dispatch_group_create();
    dispatch_group_enter(_teardownDone);
    _eventHandler = [handler copy];
    BOOL initialized = NO;
    if (error) *error = nil;
    @try {
        if (shouldCancel && shouldCancel()) {
            if (error) *error = VirtualErrorWithCode(RLVirtualAccessoryErrorCodeCancelled, @"Cancelled");
            return nil;
        }
        static void *framework;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            framework = dlopen("/System/Library/PrivateFrameworks/CoreAccessories.framework/CoreAccessories", RTLD_NOW | RTLD_LOCAL);
        });
        if (!framework) {
            if (error) *error = VirtualErrorWithCode(RLVirtualAccessoryErrorCodeIncompatible, RLVirtualLocalized(@"error.virtual.no_framework"));
            return nil;
        }
        Class cls = NSClassFromString(@"ACCTransportClient");
        if (!HasSignature(cls, @"sharedClient", @"@", @[])) {
            if (error) *error = VirtualErrorWithCode(RLVirtualAccessoryErrorCodeIncompatible, RLVirtualLocalized(@"error.virtual.no_client"));
            return nil;
        }
        _client = ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(@"sharedClient"));
        if (!_client) {
            if (error) *error = VirtualErrorWithCode(RLVirtualAccessoryErrorCodeTransient, RLVirtualLocalized(@"error.virtual.no_client"));
            return nil;
        }
        NSString *boolType = @(@encode(BOOL));
        NSArray *signatures = @[
            @[@"createConnectionWithType:andIdentifier:", @"@", @[@"i", @"@"]],
            @[@"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:",
              @"@", @[@"i", @"i", @"@", @"@?", @"@", boolType]],
            @[@"publishConnectionWithUUID:", boolType, @[@"@"]],
            @[@"processIncomingData:forEndpointWithUUID:", boolType, @[@"@", @"@"]],
            @[@"destroyEndpointWithUUID:", boolType, @[@"@"]],
            @[@"destroyConnectionWithUUID:", boolType, @[@"@"]],
        ];
        for (NSArray *signature in signatures) {
            if (!HasSignature(_client, signature[0], signature[1], signature[2])) {
                if (error) *error = VirtualErrorWithCode(RLVirtualAccessoryErrorCodeIncompatible, [NSString stringWithFormat:RLVirtualLocalized(@"error.virtual.incompatible_abi"), signature[0]]);
                return nil;
            }
        }
        int pair[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) {
            if (error) *error = VirtualError([NSString stringWithFormat:RLVirtualLocalized(@"error.virtual.socketpair"), RLVirtualErrnoString(errno)]);
            return nil;
        }
        _socket = [[RLStreamSocket alloc] initWithFileDescriptor:pair[0]];
        atomic_store(&_bridgeFD, pair[1]);
        int noSigPipe = 1;
        int sockBufSize = 65536;
        struct timeval timeout = {.tv_sec = 1, .tv_usec = 500000};
        setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
        setsockopt(pair[1], SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
        setsockopt(pair[1], SOL_SOCKET, SO_SNDBUF, &sockBufSize, sizeof(sockBufSize));
        setsockopt(pair[1], SOL_SOCKET, SO_RCVBUF, &sockBufSize, sizeof(sockBufSize));
        setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &sockBufSize, sizeof(sockBufSize));
        setsockopt(pair[0], SOL_SOCKET, SO_RCVBUF, &sockBufSize, sizeof(sockBufSize));

        NSString *identifier = [@"dev.ireloc.virtual." stringByAppendingString:NSUUID.UUID.UUIDString];
        __weak typeof(self) weakSelf = self;
        __block NSError *setupError = nil;
        // Serialize CoreAccessories create/publish strictly behind any previous transport teardown.
        dispatch_sync(RLVirtualAccessoryLifecycleQueue(), ^{
            @try {
                // Verified against iOS 27.0.1's exported enum string tables:
                // connection 0 = Virtual, transport 5 = Generic, protocol 4 = iAP2.
                self->_connectionUUID = [self->_client createConnectionWithType:0 andIdentifier:identifier];
                if (!self->_connectionUUID) {
                    setupError = VirtualError(RLVirtualLocalized(@"error.virtual.create_conn"));
                    return;
                }
                self->_endpointUUID = [self->_client createEndpointWithTransportType:5 andProtocol:4 andIdentifier:identifier
                    andDataOutHandler:^(NSString *connection, NSString *endpoint, NSData *data) {
                        [weakSelf receiveData:data];
                    } forConnectionWithUUID:self->_connectionUUID publishConnection:NO];
                if (!self->_endpointUUID || ![self->_client publishConnectionWithUUID:self->_connectionUUID]) {
                    setupError = VirtualError(RLVirtualLocalized(@"error.virtual.create_endpoint"));
                    return;
                }
            } @catch (NSException *exception) {
                setupError = VirtualError(exception.reason ?: exception.name);
            }
        });
        if (setupError) {
            if (error) *error = setupError;
            return nil;
        }
        [self emit:@"virtual_accessory_published" fields:@{@"connection": _connectionUUID, @"endpoint": _endpointUUID}];
        int pumpFD = pair[1];
        dispatch_group_async(_pump, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            uint8_t bytes[8192];
            for (;;) {
                RLVirtualAccessoryTransport *precheck = weakSelf;
                if (!precheck || atomic_load(&precheck->_closed)) break;
                ssize_t count = recv(pumpFD, bytes, sizeof(bytes), 0);
                if (count < 0 && errno == EINTR) continue;
                if (count <= 0) break;
                @autoreleasepool {
                    RLVirtualAccessoryTransport *transport = weakSelf;
                    if (!transport || atomic_load(&transport->_closed)) break;
                    if (![transport forwardData:[NSData dataWithBytes:bytes length:(NSUInteger)count]]) break;
                }
            }
        });
        const uint8_t detectionBytes[] = {0xff, 0x55, 0x02, 0x00, 0xee, 0x10};
        NSData *detection = [NSData dataWithBytes:detectionBytes length:sizeof(detectionBytes)];
        BOOL detectionConfirmed = NO;
        NSError *lastDetectionError = nil;
        for (int attempt = 1; attempt <= 3; attempt++) {
            if (shouldCancel && shouldCancel()) {
                lastDetectionError = VirtualErrorWithCode(RLVirtualAccessoryErrorCodeCancelled, @"Cancelled");
                break;
            }
            lastDetectionError = nil;
            // Send on attempt 1, allow a quiet extra wait on attempt 2 to avoid duplicate late echoes,
            // and resend once on attempt 3 if accessoryd never answered.
            if (attempt == 1 || attempt == 3) {
                if (![_socket writeData:detection timeout:1.5 error:&lastDetectionError]) {
                    break;
                }
            }
            for (int slice = 0; slice < 4; slice++) {
                if (shouldCancel && shouldCancel()) {
                    lastDetectionError = VirtualErrorWithCode(RLVirtualAccessoryErrorCodeCancelled, @"Cancelled");
                    break;
                }
                BOOL timedOut = NO;
                NSData *echo = [_socket readExactLength:detection.length timeout:0.3 timedOut:&timedOut error:&lastDetectionError];
                if ([echo isEqualToData:detection]) {
                    detectionConfirmed = YES;
                    break;
                }
                if (timedOut) {
                    lastDetectionError = nil;
                    continue;
                }
                if (echo != nil) {
                    lastDetectionError = VirtualError(RLVirtualLocalized(@"error.virtual.no_detection"));
                }
                break;
            }
            if (detectionConfirmed || lastDetectionError || (shouldCancel && shouldCancel())) {
                break;
            }
        }
        if (!detectionConfirmed) {
            if (error) *error = lastDetectionError ?: VirtualError(RLVirtualLocalized(@"error.virtual.no_detection"));
            return nil;
        }
        [self emit:@"virtual_accessory_detection_confirmed" fields:@{}];
        initialized = YES;
        return self;
    } @catch (NSException *exception) {
        if (error) *error = VirtualError(exception.reason ?: exception.name);
        return nil;
    } @finally {
        // A failed initializer still releases every endpoint and descriptor it acquired.
        // Successful instances retain an open socket until close/dealloc.
        if (!initialized) [self closeAndWait];
    }
}

- (void)emit:(NSString *)event fields:(NSDictionary *)fields {
    if (_eventHandler) _eventHandler(event, fields);
}

- (BOOL)forwardData:(NSData *)data {
    if (atomic_load(&_closed)) return NO;
    BOOL accepted = NO;
    @try {
        accepted = [_client processIncomingData:data forEndpointWithUUID:_endpointUUID];
    } @catch (NSException *exception) {
        [self emit:@"virtual_accessory_input_rejected" fields:@{@"detail": exception.reason ?: exception.name}];
        [_socket close];
        return NO;
    }
    if (!accepted) {
        [self emit:@"virtual_accessory_input_rejected" fields:@{}];
        [_socket close];
    }
    return accepted;
}

- (void)receiveData:(NSData *)data {
    if (![data isKindOfClass:NSData.class] || data.length == 0) return;
    if (atomic_load(&_closed)) return;
    [_writeLock lock];
    BOOL failed = NO;
    int fd = atomic_load(&_bridgeFD);
    if (!atomic_load(&_closed) && fd >= 0) {
        const uint8_t *bytes = data.bytes;
        NSUInteger offset = 0;
        double deadline = RLVirtualMonotonicNow() + 1.5;
        while (offset < data.length && !atomic_load(&_closed)) {
            ssize_t count = send(fd, bytes + offset, data.length - offset, MSG_DONTWAIT);
            if (count > 0) {
                offset += (NSUInteger)count;
                continue;
            }
            if (count < 0 && errno == EINTR) continue;
            if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                double remaining = deadline - RLVirtualMonotonicNow();
                if (remaining <= 0) {
                    failed = YES;
                    break;
                }
                struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
                int ready = -1;
                while (!atomic_load(&_closed)) {
                    remaining = deadline - RLVirtualMonotonicNow();
                    if (remaining <= 0) {
                        ready = 0;
                        break;
                    }
                    int timeoutMs = (int)fmax(1.0, ceil(remaining * 1000.0));
                    ready = poll(&pfd, 1, timeoutMs);
                    if (ready < 0 && errno == EINTR) continue;
                    break;
                }
                if (ready > 0 && (pfd.revents & POLLOUT) && !(pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) {
                    continue;
                }
                failed = YES;
                break;
            }
            failed = YES;
            break;
        }
    }
    [_writeLock unlock];
    if (failed && !atomic_load(&_closed)) {
        [self emit:@"virtual_accessory_output_failed" fields:@{}];
        [_socket close];
    }
}

- (void)closeAndWait {
    [self close];
    dispatch_group_wait(_teardownDone, DISPATCH_TIME_FOREVER);
}

- (void)close {
    bool expected = false;
    if (!atomic_compare_exchange_strong(&_closed, &expected, true)) {
        return;
    }
    int fd = atomic_exchange(&_bridgeFD, -1);
    [_socket close];
    if (fd >= 0) shutdown(fd, SHUT_RDWR);

    // Wait for the recv pump to exit (woken by shutdown(fd, SHUT_RDWR)) before tearing down
    // the CoreAccessories endpoint & connection so forwardData: cannot race with destruction.
    id<RLACCTransportClient> client = _client;
    NSString *endpoint = _endpointUUID;
    NSString *connection = _connectionUUID;
    dispatch_group_t pump = _pump;
    NSLock *writeLock = _writeLock;
    void (^handler)(NSString *, NSDictionary *) = _eventHandler;
    BOOL hasCoreAccessoriesResources = (endpoint != nil || connection != nil);
    dispatch_group_t teardownDone = _teardownDone;

    void (^teardownBlock)(void) = ^{
        @try {
            if (hasCoreAccessoriesResources) {
                BOOL endpointRemoved = NO;
                @try {
                    endpointRemoved = !endpoint || [client destroyEndpointWithUUID:endpoint];
                } @finally {
                    BOOL connectionRemoved = !connection || [client destroyConnectionWithUUID:connection];
                    if (handler) {
                        handler(@"virtual_accessory_closed", @{@"endpoint_removed": @(endpointRemoved), @"connection_removed": @(connectionRemoved)});
                    }
                }
            }
        } @catch (NSException *exception) {
            if (handler) {
                handler(@"virtual_accessory_cleanup_error", @{@"detail": exception.reason ?: exception.name});
            }
        } @finally {
            if (fd >= 0) {
                // Ensure any in-flight receiveData: write has exited before closing fd.
                [writeLock lock];
                [writeLock unlock];
                close(fd);
            }
            dispatch_group_leave(teardownDone);
        }
    };

    if (fd >= 0) {
        dispatch_group_notify(pump, RLVirtualAccessoryLifecycleQueue(), teardownBlock);
    } else if (hasCoreAccessoriesResources) {
        dispatch_async(RLVirtualAccessoryLifecycleQueue(), teardownBlock);
    } else {
        dispatch_group_leave(teardownDone);
    }
}

- (void)dealloc { [self close]; }
@end
