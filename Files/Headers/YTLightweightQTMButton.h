#import <UIKit/UIButton.h>
#import "MDCInkView.h"
#import "YTTouchFeedbackView.h"

@interface YTLightweightQTMButton : UIButton
@property (nonatomic, assign, readwrite, getter=isUppercaseTitle) BOOL uppercaseTitle;
@property (nonatomic, assign, readwrite) BOOL flatButtonHasOpaqueBackground;
@property (nonatomic, assign, readwrite) BOOL disableTouchResponse;
@property (nonatomic, strong, readwrite) UIColor *customTitleColor;
@property (nonatomic, strong, readwrite) UIColor *enabledBackgroundColor;
@property (nonatomic, strong, readwrite) MDCInkView *inkView;
@property (nonatomic, strong, readwrite) YTTouchFeedbackView *touchFeedbackView;
@end