#import <UIKit/UIViewController.h>

// Matches the binary exactly (21.51.1): setCurrentMediaTime: takes a 24-byte
// media-time struct by value, like CMTime.
typedef struct { double x0; double x1; double x2; } YMCaptionMediaTime;

@interface YTCaptionViewController : UIViewController
@property (readonly, nonatomic) UIView *captionView;
- (void)setCaptionsHidden:(BOOL)hidden;
- (void)setCurrentMediaTime:(YMCaptionMediaTime)time;
- (void)clearCaptions;
- (void)addFormat3Captions:(id)captions;
@end
