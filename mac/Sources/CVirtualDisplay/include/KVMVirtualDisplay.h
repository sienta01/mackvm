#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// A display that exists only in memory, created with the private CGVirtualDisplay API
/// (the technique used by Maccar, DeskPad, BetterDisplay and Chromium's test tools).
///
/// Every private class is looked up at runtime, so if a future macOS removes or changes
/// the API, `+isAvailable` returns NO and the initializer returns nil instead of crashing.
/// The display disappears when this object is deallocated.
@interface KVMVirtualDisplay : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) NSUInteger pixelWidth;
@property (nonatomic, readonly) NSUInteger pixelHeight;
@property (nonatomic, readonly) BOOL hiDPI;

+ (BOOL)isAvailable;

/// Vendor number MacKVM's displays report (CGDisplayVendorNumber), to tell them from monitors.
@property (class, nonatomic, readonly) uint32_t vendorID;

/// @param pixelWidth  Backing pixels, e.g. 2880 for a 2880x1800 laptop panel.
/// @param hiDPI       When YES the display offers a Retina mode that looks like
///                    pixelWidth/2 x pixelHeight/2 points.
- (nullable instancetype)initWithName:(NSString *)name
                           pixelWidth:(NSUInteger)pixelWidth
                          pixelHeight:(NSUInteger)pixelHeight
                                hiDPI:(BOOL)hiDPI
                          refreshRate:(double)refreshRate
                    sizeInMillimeters:(CGSize)sizeInMillimeters
                         serialNumber:(uint32_t)serialNumber
                       refreshDeadline:(double)refreshDeadline;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
