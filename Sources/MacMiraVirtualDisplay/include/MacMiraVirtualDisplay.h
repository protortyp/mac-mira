#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface MMVirtualDisplayHandle : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) uint32_t width;
@property (nonatomic, readonly) uint32_t height;
@property (nonatomic, readonly, copy) NSString *name;

- (nullable instancetype)initWithName:(NSString *)name
                                width:(uint32_t)width
                               height:(uint32_t)height
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI;

- (BOOL)applyWidth:(uint32_t)width
            height:(uint32_t)height
       refreshRate:(double)refreshRate
             hiDPI:(BOOL)hiDPI;

- (void)positionRightOfMainDisplay;
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
