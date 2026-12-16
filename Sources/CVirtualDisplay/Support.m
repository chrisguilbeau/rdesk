#import "CGVirtualDisplay.h"

BOOL RDTry(void (NS_NOESCAPE ^block)(void)) {
    @try {
        block();
        return YES;
    } @catch (NSException *e) {
        NSLog(@"rdesk: %@", e.reason);
        return NO;
    }
}
