#import "MacMiraVirtualDisplay.h"

@interface CGVirtualDisplayMode : NSObject
@property (readonly, nonatomic) uint32_t width;
@property (readonly, nonatomic) uint32_t height;
@property (readonly, nonatomic) double refreshRate;
- (instancetype)initWithWidth:(uint32_t)width
                       height:(uint32_t)height
                  refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) uint32_t hiDPI;
@property (nonatomic, copy) NSArray<CGVirtualDisplayMode *> *modes;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic) uint32_t vendorID;
@property (nonatomic) uint32_t productID;
@property (nonatomic) uint32_t serialNum;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) uint32_t maxPixelsWide;
@property (nonatomic) uint32_t maxPixelsHigh;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, copy, nullable) void (^terminationHandler)(id, id);
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@implementation MMVirtualDisplayHandle {
    CGVirtualDisplay *_virtualDisplay;
    dispatch_queue_t _queue;
}

- (nullable instancetype)initWithName:(NSString *)name
                                width:(uint32_t)width
                               height:(uint32_t)height
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI {
    self = [super init];
    if (!self) return nil;

    Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class dispCls = NSClassFromString(@"CGVirtualDisplay");
    if (!descCls || !dispCls) {
        return nil;
    }

    _queue = dispatch_queue_create("com.macmira.virtualdisplay", DISPATCH_QUEUE_SERIAL);
    _name = [name copy];

    CGVirtualDisplayDescriptor *descriptor = [[descCls alloc] init];
    descriptor.vendorID = 0x4D4D;   // 'MM'
    descriptor.productID = 0x0001;
    descriptor.serialNum = 0x0001;
    descriptor.name = name;
    descriptor.maxPixelsWide = MAX(width, 1920u);
    descriptor.maxPixelsHigh = MAX(height, 1080u);
    // Standard 16:9 27-inch physical size so macOS scales UI legibly on TVs.
    descriptor.sizeInMillimeters = CGSizeMake(597.0, 336.0);
    descriptor.redPrimary = CGPointMake(0.6400, 0.3300);
    descriptor.greenPrimary = CGPointMake(0.3000, 0.6000);
    descriptor.bluePrimary = CGPointMake(0.1500, 0.0600);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    descriptor.queue = _queue;

    CGVirtualDisplay *display = [[dispCls alloc] initWithDescriptor:descriptor];
    if (!display || display.displayID == 0) {
        return nil;
    }

    _virtualDisplay = display;
    _displayID = display.displayID;

    if (![self applyWidth:width height:height refreshRate:refreshRate hiDPI:hiDPI]) {
        _virtualDisplay = nil;
        _displayID = 0;
        return nil;
    }

    [self positionRightOfMainDisplay];
    return self;
}

- (BOOL)applyWidth:(uint32_t)width
            height:(uint32_t)height
       refreshRate:(double)refreshRate
             hiDPI:(BOOL)hiDPI {
    if (!_virtualDisplay) return NO;

    Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
    if (!modeCls || !settingsCls) return NO;

    NSMutableArray<CGVirtualDisplayMode *> *modes = [NSMutableArray array];
    CGVirtualDisplayMode *primary = [[modeCls alloc] initWithWidth:width height:height refreshRate:refreshRate];
    if (primary) [modes addObject:primary];

    if (width != 1920 || height != 1080) {
        CGVirtualDisplayMode *fhd = [[modeCls alloc] initWithWidth:1920 height:1080 refreshRate:60.0];
        if (fhd) [modes addObject:fhd];
    }
    if (width != 1280 || height != 720) {
        CGVirtualDisplayMode *hd = [[modeCls alloc] initWithWidth:1280 height:720 refreshRate:60.0];
        if (hd) [modes addObject:hd];
    }

    CGVirtualDisplaySettings *settings = [[settingsCls alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.modes = modes;

    BOOL ok = [_virtualDisplay applySettings:settings];
    if (ok) {
        _width = width;
        _height = height;
    }
    return ok;
}

- (void)positionRightOfMainDisplay {
    if (_displayID == 0) return;
    CGDirectDisplayID mainID = CGMainDisplayID();
    if (mainID == _displayID) return;

    CGRect mainBounds = CGDisplayBounds(mainID);
    int32_t targetX = (int32_t)CGRectGetMaxX(mainBounds);
    int32_t targetY = (int32_t)CGRectGetMinY(mainBounds);

    CGDisplayConfigRef config = NULL;
    if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess && config != NULL) {
        CGConfigureDisplayOrigin(config, _displayID, targetX, targetY);
        CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
    }
}

- (void)invalidate {
    _virtualDisplay = nil;
    _displayID = 0;
}

- (void)dealloc {
    _virtualDisplay = nil;
}

@end
