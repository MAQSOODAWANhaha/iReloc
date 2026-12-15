#import "RLIntegrityGuard.h"
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <libkern/OSByteOrder.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <mach-o/loader.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

#if __has_include("RLMFiVaultData.h")
#include "RLMFiVaultData.h"
#else
#define RL_BRAND_VAULT_PRESENT 0
#endif

typedef struct __attribute__((packed)) {
    uint8_t magic[8];
    uint32_t enabled;
    uint32_t textSectionSize;
    uint8_t textSha256[32];
    uint8_t sealMac[32];
} RLBinarySeal;

// Placed in __DATA,__rl_seal so post-link sealing patches this struct without
// altering __TEXT,__text bytes.
__attribute__((used, section("__DATA,__rl_seal")))
static volatile RLBinarySeal gRLBinarySeal = {
    .magic = {'R', 'L', 'S', 'E', 'A', 'L', '0', '1'},
    .enabled = 0,
    .textSectionSize = 0,
    .textSha256 = {0},
    .sealMac = {0},
};

static atomic_uint gRLStickyViolations = 0;
static os_unfair_lock gRLTextSealCacheLock = OS_UNFAIR_LOCK_INIT;
static int gRLTextSealCacheState = 0; // 0 = unchecked, 1 = verified, -1 = failed
static NSTimeInterval gRLTextSealCheckedAt = 0;

static inline void RLGuardSecureZero(void *ptr, size_t len) {
    if (ptr && len > 0) {
        (void)memset_s(ptr, len, 0, len);
    }
}

typedef NS_ENUM(NSUInteger, RLBrandIndex) {
    RLBrandIndexWebsiteURL = 0,
    RLBrandIndexWebsiteDisplay = 1,
};

__attribute__((visibility("hidden")))
static NSString * _Nullable RLDecodeBrandItem(RLBrandIndex targetIndex) {
#if RL_BRAND_VAULT_PRESENT
    uint8_t buf[RL_BRAND_BUF_LEN];
    memset(buf, 0, sizeof(buf));
    for (size_t i = 0; i < RL_BRAND_BUF_LEN; i++) {
        uint8_t idx = kRLBPerm[i];
        if (idx >= RL_BRAND_BUF_LEN) {
            RLGuardSecureZero(buf, sizeof(buf));
            return nil;
        }
        buf[idx] = (uint8_t)(((uint8_t)(kRLBSeg0[i] - kRLBSeg2[i])) ^ kRLBSeg1[i]);
    }

    size_t pos = 0;
    NSString *result = nil;
    for (NSUInteger item = 0; item < RL_BRAND_ITEM_COUNT; item++) {
        if (pos >= RL_BRAND_BUF_LEN) {
            result = nil;
            break;
        }
        uint8_t len = buf[pos++];
        if (pos + len > RL_BRAND_BUF_LEN) {
            result = nil;
            break;
        }
        if (item == (NSUInteger)targetIndex) {
            result = [[NSString alloc] initWithBytes:(buf + pos)
                                              length:len
                                            encoding:NSUTF8StringEncoding];
            break;
        }
        pos += len;
    }

    RLGuardSecureZero(buf, sizeof(buf));
    return result;
#else
    // Fallback only if pre-build vault script was not executed.
    switch (targetIndex) {
        case RLBrandIndexWebsiteURL: return @"https://ireloc.com";
        case RLBrandIndexWebsiteDisplay: return @"iReloc.com";
    }
    return nil;
#endif
}

#if !defined(DEBUG) && !TARGET_OS_SIMULATOR
static os_unfair_lock gRLDylibCacheLock = OS_UNFAIR_LOCK_INIT;
static uint32_t gRLDylibCachedImageCount = 0;
static BOOL gRLDylibCachedInjected = NO;
static NSTimeInterval gRLDylibCheckedAt = 0;

__attribute__((visibility("hidden")))
static BOOL RLHasPathPrefix(const char *path, const char *prefix) {
    return strncmp(path, prefix, strlen(prefix)) == 0;
}

static BOOL RLHasPathSuffix(const char *path, const char *suffix) {
    size_t pathLen = strlen(path);
    size_t suffixLen = strlen(suffix);
    if (pathLen < suffixLen) return NO;
    return strcmp(path + (pathLen - suffixLen), suffix) == 0;
}

static BOOL RLIsAllowedImagePath(const char *path, const char * _Nullable ownBundlePrefix) {
    if (!path || path[0] == '\0') return NO;

    // Reject path-traversal tricks (e.g. /usr/lib/../../tmp/tweak.dylib).
    if (strstr(path, "/../") != NULL || RLHasPathSuffix(path, "/..")) {
        return NO;
    }

    // Never allow rootless jailbreak paths under /private/preboot or /var/jb.
    static const char * const kBlockedMarkers[] = {
        "/jb-",
        "/jb/",
        "/var/jb/",
        "/procursus/",
    };
    for (size_t i = 0; i < sizeof(kBlockedMarkers) / sizeof(kBlockedMarkers[0]); i++) {
        if (strstr(path, kBlockedMarkers[i]) != NULL) {
            return NO;
        }
    }

    // System & Apple runtime frameworks / dyld shared cache / cryptexes
    static const char * const kAllowedPrefixes[] = {
        "/System/Library/",
        "/System/Cryptexes/",
        "/usr/lib/",
        "/private/preboot/Cryptexes/",
        "/System/Developer/",
        "/Developer/",
        "/Library/Developer/",
        "/Applications/Xcode",
    };
    for (size_t i = 0; i < sizeof(kAllowedPrefixes) / sizeof(kAllowedPrefixes[0]); i++) {
        if (RLHasPathPrefix(path, kAllowedPrefixes[i])) {
            return YES;
        }
    }
    if (RLHasPathPrefix(path, "/private/preboot/") && strstr(path, "/cryptex1/") != NULL) {
        return YES;
    }

    // Legitimate LiveContainer guest runtime dylibs (strictly outside our own app bundle)
    BOOL inBundleContainer = RLHasPathPrefix(path, "/private/var/containers/Bundle/Application/") ||
                             RLHasPathPrefix(path, "/var/containers/Bundle/Application/");
    BOOL inOwnBundle = (ownBundlePrefix != NULL && ownBundlePrefix[0] != '\0' && RLHasPathPrefix(path, ownBundlePrefix));
    if (inBundleContainer && !inOwnBundle) {
        if (strstr(path, "/LiveContainer.app/") != NULL ||
            RLHasPathSuffix(path, "/LiveContainer.dylib") ||
            strstr(path, "/LiveContainerShared/") != NULL) {
            return YES;
        }
    }

    BOOL inDeveloperOrSystem = RLHasPathPrefix(path, "/System/") ||
                               RLHasPathPrefix(path, "/usr/lib/") ||
                               RLHasPathPrefix(path, "/Developer/") ||
                               RLHasPathPrefix(path, "/Library/Developer/") ||
                               RLHasPathPrefix(path, "/Applications/Xcode");
    if (inDeveloperOrSystem) {
        static const char * const kXcodeDylibNames[] = {
            "/libMainThreadChecker.dylib",
            "/libViewDebuggerSupport.dylib",
            "/libBacktraceRecording.dylib",
            "/libRPAC.dylib",
            "/PreviewsInjection",
            "/libLogRedirect.dylib",
            "/libXCTTargetBootstrapInject.dylib",
        };
        for (size_t i = 0; i < sizeof(kXcodeDylibNames) / sizeof(kXcodeDylibNames[0]); i++) {
            if (RLHasPathSuffix(path, kXcodeDylibNames[i]) ||
                (strcmp(kXcodeDylibNames[i], "/PreviewsInjection") == 0 && strstr(path, "/PreviewsInjection") != NULL)) {
                return YES;
            }
        }
    }

    return NO;
}
#endif

__attribute__((visibility("hidden")))
static BOOL RLDetectInjectedDylibs(void) {
#if defined(DEBUG) || TARGET_OS_SIMULATOR
    // Xcode Debug builds load *.debug.dylib, __preview.dylib, and debugger instrumentation dylibs.
    return NO;
#else
    uint32_t count = _dyld_image_count();
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_lock(&gRLDylibCacheLock);
    if (gRLDylibCachedInjected) {
        os_unfair_lock_unlock(&gRLDylibCacheLock);
        return YES;
    }
    if (gRLDylibCachedImageCount == count && count > 0 && (now - gRLDylibCheckedAt) < 30.0) {
        os_unfair_lock_unlock(&gRLDylibCacheLock);
        return NO;
    }
    os_unfair_lock_unlock(&gRLDylibCacheLock);

    NSString *ownBundle = NSBundle.mainBundle.bundlePath;
    NSString *ownBundleSlash = (ownBundle.length > 0 && ![ownBundle hasSuffix:@"/"])
        ? [ownBundle stringByAppendingString:@"/"]
        : ownBundle;
    const char *ownBundlePrefix = ownBundleSlash.UTF8String;

    BOOL detected = NO;

    // 1. Check DYLD_INSERT_LIBRARIES environment variable
    const char *envInsert = getenv("DYLD_INSERT_LIBRARIES");
    if (envInsert && envInsert[0] != '\0') {
        NSString *envStr = [NSString stringWithUTF8String:envInsert];
        if (!envStr) {
            detected = YES;
        } else {
            NSArray<NSString *> *parts = [envStr componentsSeparatedByString:@":"];
            for (NSString *entry in parts) {
                NSString *trimmed = [entry stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (trimmed.length == 0) continue;
                if (!RLIsAllowedImagePath(trimmed.UTF8String, ownBundlePrefix)) {
                    detected = YES;
                    break;
                }
            }
        }
    }

    // 2. Identify our own Mach-O image path via dladdr so LiveContainer and standalone both work
    if (!detected) {
        Dl_info selfInfo;
        const char *selfPath = NULL;
        if (dladdr((const void *)&gRLBinarySeal, &selfInfo) != 0 && selfInfo.dli_fname) {
            selfPath = selfInfo.dli_fname;
        }

        for (uint32_t i = 0; i < count; i++) {
            const char *name = _dyld_get_image_name(i);
            if (!name || name[0] == '\0') continue;
            if (i == 0) continue; // Main executable
            if (selfPath && strcmp(name, selfPath) == 0) continue; // Self binary (e.g., under LiveContainer)
            if (!RLIsAllowedImagePath(name, ownBundlePrefix)) {
                detected = YES;
                break;
            }
        }
    }

    os_unfair_lock_lock(&gRLDylibCacheLock);
    gRLDylibCachedImageCount = count;
    gRLDylibCachedInjected = detected;
    gRLDylibCheckedAt = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_unlock(&gRLDylibCacheLock);

    return detected;
#endif
}

__attribute__((visibility("hidden")))
static BOOL RLVerifyTextSegmentSeal(const uint8_t brandDigest[CC_SHA256_DIGEST_LENGTH]) {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_lock(&gRLTextSealCacheLock);
    int cachedState = gRLTextSealCacheState;
    NSTimeInterval checkedAt = gRLTextSealCheckedAt;
    os_unfair_lock_unlock(&gRLTextSealCacheLock);
    if (cachedState == 1 && (now - checkedAt) < 300.0) {
        return YES;
    }

    RLBinarySeal sealCopy;
    const volatile uint8_t *sealSrc = (const volatile uint8_t *)&gRLBinarySeal;
    uint8_t *sealDst = (uint8_t *)&sealCopy;
    for (size_t i = 0; i < sizeof(RLBinarySeal); i++) {
        sealDst[i] = sealSrc[i];
    }

    static const uint8_t kExpectedMagic[8] = {'R', 'L', 'S', 'E', 'A', 'L', '0', '1'};
    if (timingsafe_bcmp(sealCopy.magic, kExpectedMagic, 8) != 0) {
        return NO;
    }

    if (sealCopy.enabled == 0) {
#if defined(DEBUG) || TARGET_OS_SIMULATOR
        return YES;
#else
        return NO;
#endif
    }

    if (sealCopy.enabled != 1 || sealCopy.textSectionSize == 0) {
        return NO;
    }

    // Locate our own 64-bit Mach-O header via dladdr (works standalone and under LiveContainer)
    Dl_info selfInfo;
    if (dladdr((const void *)&gRLBinarySeal, &selfInfo) == 0 || !selfInfo.dli_fbase) {
        return NO;
    }

    const struct mach_header_64 *header = (const struct mach_header_64 *)selfInfo.dli_fbase;
    if (header->magic != MH_MAGIC_64) {
        return NO;
    }

    unsigned long textSize = 0;
    const uint8_t *textPtr = getsectiondata(header, "__TEXT", "__text", &textSize);
    if (!textPtr || textSize == 0 || textSize != (unsigned long)sealCopy.textSectionSize) {
        return NO;
    }

    // Hash __TEXT,__text in chunks
    uint8_t computedTextHash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_CTX shaCtx;
    CC_SHA256_Init(&shaCtx);
    size_t remaining = (size_t)textSize;
    const uint8_t *cursor = textPtr;
    while (remaining > 0) {
        CC_LONG chunk = (remaining > (size_t)0x40000000u) ? (CC_LONG)0x40000000u : (CC_LONG)remaining;
        CC_SHA256_Update(&shaCtx, cursor, chunk);
        cursor += chunk;
        remaining -= (size_t)chunk;
    }
    CC_SHA256_Final(computedTextHash, &shaCtx);

    int textDiff = timingsafe_bcmp(computedTextHash, sealCopy.textSha256, CC_SHA256_DIGEST_LENGTH);
    RLGuardSecureZero(computedTextHash, sizeof(computedTextHash));
    if (textDiff != 0) {
        return NO;
    }

    // Verify sealMac = HMAC-SHA256(brandDigest, enabled_le(4) || textSectionSize_le(4) || textSha256(32))
    uint8_t macInput[4 + 4 + CC_SHA256_DIGEST_LENGTH];
    uint32_t enabledLE = OSSwapHostToLittleInt32(sealCopy.enabled);
    uint32_t sizeLE = OSSwapHostToLittleInt32(sealCopy.textSectionSize);
    memcpy(macInput, &enabledLE, 4);
    memcpy(macInput + 4, &sizeLE, 4);
    memcpy(macInput + 8, sealCopy.textSha256, CC_SHA256_DIGEST_LENGTH);

    uint8_t computedMac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, brandDigest, CC_SHA256_DIGEST_LENGTH, macInput, sizeof(macInput), computedMac);
    int macDiff = timingsafe_bcmp(computedMac, sealCopy.sealMac, CC_SHA256_DIGEST_LENGTH);
    RLGuardSecureZero(computedMac, sizeof(computedMac));
    RLGuardSecureZero(macInput, sizeof(macInput));

    BOOL valid = (macDiff == 0);
    os_unfair_lock_lock(&gRLTextSealCacheLock);
    gRLTextSealCacheState = valid ? 1 : -1;
    gRLTextSealCheckedAt = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_unlock(&gRLTextSealCacheLock);
    return valid;
}

@implementation RLIntegrityGuard

+ (NSString *)officialWebsiteURLString {
    return RLDecodeBrandItem(RLBrandIndexWebsiteURL) ?: @"";
}

+ (nullable NSURL *)officialWebsiteURL {
    NSString *str = [self officialWebsiteURLString];
    if (str.length == 0) return nil;
    return [NSURL URLWithString:str];
}

+ (NSString *)officialWebsiteDisplay {
    return RLDecodeBrandItem(RLBrandIndexWebsiteDisplay) ?: @"";
}

+ (BOOL)deriveBrandContextDigest:(uint8_t *)outDigest32 {
    if (!outDigest32) return NO;
    NSString *urlStr = RLDecodeBrandItem(RLBrandIndexWebsiteURL);
    NSString *displayStr = RLDecodeBrandItem(RLBrandIndexWebsiteDisplay);
    if (urlStr.length == 0 || displayStr.length == 0) {
        return NO;
    }

    NSString *combined = [NSString stringWithFormat:@"%@|%@", urlStr, displayStr];
    NSData *utf8 = [combined dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8.length == 0) return NO;

    CC_SHA256(utf8.bytes, (CC_LONG)utf8.length, outDigest32);
    return YES;
}

+ (void)attestAboutViewRenderedWithWebsiteURL:(nullable NSURL *)websiteURL
                                displayDomain:(nullable NSString *)displayDomain {
    NSString *expectedURL = [self officialWebsiteURLString];
    NSString *expectedDisplay = [self officialWebsiteDisplay];
    BOOL urlOK = (websiteURL.absoluteString.length > 0 &&
                  expectedURL.length > 0 &&
                  [websiteURL.absoluteString caseInsensitiveCompare:expectedURL] == NSOrderedSame);
    BOOL displayOK = (displayDomain.length > 0 &&
                      expectedDisplay.length > 0 &&
                      [displayDomain isEqualToString:expectedDisplay]);
    if (!(urlOK && displayOK)) {
        atomic_fetch_or(&gRLStickyViolations, (unsigned int)RLIntegrityViolationBrandTampered);
    }
}

+ (RLIntegrityViolation)verifyAll {
    RLIntegrityViolation violations = (RLIntegrityViolation)atomic_load(&gRLStickyViolations);

    uint8_t brandDigest[CC_SHA256_DIGEST_LENGTH];
    BOOL brandOK = [self deriveBrandContextDigest:brandDigest];
    if (!brandOK) {
        violations |= RLIntegrityViolationBrandTampered;
    }

    if ((violations & RLIntegrityViolationDylibInjected) == 0 && RLDetectInjectedDylibs()) {
        violations |= RLIntegrityViolationDylibInjected;
    }

    if (brandOK &&
        (violations & RLIntegrityViolationTextTampered) == 0 &&
        !RLVerifyTextSegmentSeal(brandDigest)) {
        violations |= RLIntegrityViolationTextTampered;
    }

    RLGuardSecureZero(brandDigest, sizeof(brandDigest));

    if (violations != RLIntegrityViolationNone) {
        atomic_fetch_or(&gRLStickyViolations, (unsigned int)violations);
    }
    return violations;
}

+ (BOOL)isIntegrityValid {
    return [self verifyAll] == RLIntegrityViolationNone;
}

@end
