#import "MLInnerTubeCaptionTrack.h"

@interface MLInnerTubeCaptionController : NSObject
@property (nonatomic, strong, readonly) MLInnerTubeCaptionTrack *activeCaptionTrack;
@property (nonatomic, strong, readonly) MLInnerTubeCaptionTrack *selectedCaptionTrack;
- (void)loadCaptionsWithTrack:(MLInnerTubeCaptionTrack *)track selectionReason:(NSInteger)reason;
@end
