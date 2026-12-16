// Private CoreGraphics virtual display API (macOS 11+), as used by DeskPad and
// BetterDisplay.  Not in the public SDK headers, so declared here and imported
// into Swift with -import-objc-header.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@class CGVirtualDisplay;

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int serialNum;
@property (copy, nonatomic) void (^terminationHandler)(id, CGVirtualDisplay *);
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

@interface CGVirtualDisplayMode : NSObject
@property (readonly, nonatomic) unsigned int width;
@property (readonly, nonatomic) unsigned int height;
@property (readonly, nonatomic) double refreshRate;
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

/// Runs the block and returns NO if it raised an Objective-C exception (AVAudioEngine
/// raises them when the audio hardware changes underneath it; Swift cannot catch those).
BOOL RDTry(void (NS_NOESCAPE ^_Nonnull block)(void));

// Private window-server calls, as remote desktop clients use: with the hot keys off, system
// shortcuts (Cmd-Tab, Cmd-Space, Mission Control...) reach the app as ordinary key events.
// The setting belongs to this process's connection and ends with it.
extern int CGSMainConnectionID(void);
extern CGError CGSSetGlobalHotKeyOperatingMode(int connection, int mode);   // 0 = on, 1 = off
