#import <UIKit/UIKit.h>

@interface YTSlideForActionsView : UIView
@property (nonatomic, assign, readwrite) BOOL actionsEnabledRight;
@property (nonatomic, assign, readwrite) BOOL enableMinSnap;
@property (nonatomic, assign, readwrite) BOOL enableHapticFeedback;
- (void)setBackgroundColorOverride:(UIColor *)color;
@end
