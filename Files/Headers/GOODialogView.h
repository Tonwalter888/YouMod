#import "GOOMultiLineView.h"
#import "GOODialogViewAction.h"

@interface GOODialogView : GOOMultiLineView
@property (nonatomic, assign, readonly) UIView *extraContentView;
- (NSMutableArray <GOODialogViewAction *> *)actions;
- (UILabel *)titleLabel;
- (UILabel *)subtitleLabel;
@end
