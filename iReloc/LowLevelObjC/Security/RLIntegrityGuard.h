#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_OPTIONS(NSUInteger, RLIntegrityViolation) {
    RLIntegrityViolationNone          = 0,
    RLIntegrityViolationBrandTampered = 1 << 0,
    RLIntegrityViolationDylibInjected = 1 << 1,
    RLIntegrityViolationTextTampered  = 1 << 2,
};

/// Runtime anti-tampering, encrypted brand vault, anti-dylib injection,
/// Mach-O __TEXT,__text integrity verification, and UI attestation guard.
@interface RLIntegrityGuard : NSObject

/// Decrypted official brand endpoints (never stored as plaintext in the binary).
+ (NSString *)officialWebsiteURLString;
+ (nullable NSURL *)officialWebsiteURL;
+ (NSString *)officialWebsiteDisplay;

/// Computes the 32-byte SHA-256 brand context digest from the live decrypted
/// official brand strings (used to bind MFi-v3 KDF and Mach-O seal MAC).
+ (BOOL)deriveBrandContextDigest:(uint8_t *)outDigest32;

/// Records that ConfigurationView's About section rendered with the official URL & domain.
+ (void)attestAboutViewRenderedWithWebsiteURL:(nullable NSURL *)websiteURL
                                displayDomain:(nullable NSString *)displayDomain;

/// Runs full integrity checks (brand vault, loaded dylibs, and __TEXT,__text seal).
+ (RLIntegrityViolation)verifyAll;

/// Convenience check returning YES only when no integrity violation is detected.
+ (BOOL)isIntegrityValid;

@end

NS_ASSUME_NONNULL_END
