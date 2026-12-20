#import "KVMVirtualDisplay.h"

#if !__has_feature(objc_arc)
#error "KVMVirtualDisplay.m must be compiled with ARC (-fobjc-arc)"
#endif

// ---------------------------------------------------------------------------
// Private CoreGraphics interfaces. Only the members we use are declared, with the
// exact types reported by the Objective-C runtime on macOS 14+. The classes are never
// referenced by symbol, only through NSClassFromString, so nothing here is linked.
// ---------------------------------------------------------------------------

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (copy, nonatomic) void (^terminationHandler)(id, id);
- (void)setDispatchQueue:(dispatch_queue_t)queue;
- (void)setQueue:(dispatch_queue_t)queue;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) unsigned int hiDPI;
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) double refreshDeadline;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) unsigned int displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@implementation KVMVirtualDisplay {
    CGVirtualDisplay *_display;
}

+ (uint32_t)vendorID {
    return 0x4B56;  // "KV"
}

+ (BOOL)isAvailable {
    Class descriptor = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class display = NSClassFromString(@"CGVirtualDisplay");
    Class settings = NSClassFromString(@"CGVirtualDisplaySettings");
    Class mode = NSClassFromString(@"CGVirtualDisplayMode");
    if (!descriptor || !display || !settings || !mode) return NO;
    return [display instancesRespondToSelector:@selector(initWithDescriptor:)]
        && [display instancesRespondToSelector:@selector(applySettings:)]
        && [mode instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]
        && [settings instancesRespondToSelector:@selector(setModes:)]
        && [settings instancesRespondToSelector:@selector(setHiDPI:)];
}

- (nullable instancetype)initWithName:(NSString *)name
                           pixelWidth:(NSUInteger)pixelWidth
                          pixelHeight:(NSUInteger)pixelHeight
                                hiDPI:(BOOL)hiDPI
                          refreshRate:(double)refreshRate
                    sizeInMillimeters:(CGSize)sizeInMillimeters
                         serialNumber:(uint32_t)serialNumber
                       refreshDeadline:(double)refreshDeadline {
    if (![KVMVirtualDisplay isAvailable] || pixelWidth < 320 || pixelHeight < 200) return nil;
    self = [super init];
    if (!self) return nil;

    CGVirtualDisplayDescriptor *descriptor = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
    if ([descriptor respondsToSelector:@selector(setDispatchQueue:)]) {
        [descriptor setDispatchQueue:dispatch_get_main_queue()];
    } else if ([descriptor respondsToSelector:@selector(setQueue:)]) {
        [descriptor setQueue:dispatch_get_main_queue()];
    }
    descriptor.name = name;
    descriptor.maxPixelsWide = (unsigned int)pixelWidth;
    descriptor.maxPixelsHigh = (unsigned int)pixelHeight;
    descriptor.sizeInMillimeters = sizeInMillimeters;
    descriptor.vendorID = KVMVirtualDisplay.vendorID;
    descriptor.productID = 0x4D4B;  // "MK"
    // A stable serial per resolution lets macOS remember the arrangement and wallpaper.
    descriptor.serialNum = serialNumber;
    descriptor.terminationHandler = ^(id _Nullable unused1, id _Nullable unused2) {
        NSLog(@"MacKVM: virtual display terminated by the system");
    };

    CGVirtualDisplay *display = [(CGVirtualDisplay *)[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
    if (!display || display.displayID == 0) return nil;

    CGVirtualDisplaySettings *settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    // A negative value keeps the system default (0, "no deadline").
    if (refreshDeadline >= 0 && [settings respondsToSelector:@selector(setRefreshDeadline:)]) {
        settings.refreshDeadline = refreshDeadline;
    }

    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    NSMutableArray *modes = [NSMutableArray array];
    // Full-resolution mode. With hiDPI enabled macOS derives a Retina variant from it.
    [modes addObject:[(CGVirtualDisplayMode *)[modeClass alloc] initWithWidth:(unsigned int)pixelWidth
                                                                     height:(unsigned int)pixelHeight
                                                                refreshRate:refreshRate]];
    if (hiDPI) {
        // Also list the point size explicitly: depending on the macOS version the Retina
        // mode is derived from either entry, and we select the right one afterwards.
        [modes addObject:[(CGVirtualDisplayMode *)[modeClass alloc] initWithWidth:(unsigned int)(pixelWidth / 2)
                                                                         height:(unsigned int)(pixelHeight / 2)
                                                                    refreshRate:refreshRate]];
    }
    settings.modes = modes;

    if (![display applySettings:settings]) return nil;

    _display = display;
    _displayID = display.displayID;
    _pixelWidth = pixelWidth;
    _pixelHeight = pixelHeight;
    _hiDPI = hiDPI;
    return self;
}

@end
