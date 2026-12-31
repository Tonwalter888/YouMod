#import <Foundation/NSObject.h>

@interface YTWatchPlaybackController : NSObject
- (NSString *)contentVideoID;
- (void)didPressPlay;
- (void)didPressPause;
@end
