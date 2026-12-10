// YMSplitSettingsViewController — iPad two-pane YouMod settings page (sidebar + detail) inside the modal settings navigation created by YMPresentSettingsPage (YMSplitSettings.x). Windows too narrow for a detail pane wider than the sidebar get the iPhone single-stack layout instead.
#import "YMSettingsItem.h"
#import "YMSubSettingsViewController.h"

@interface YMSplitSettingsViewController : UIViewController <UINavigationControllerDelegate>
- (NSArray<YMSettingsItem *> *)sidebarItems;
- (void)setSidebarItems:(NSArray<YMSettingsItem *> *)items;
- (YMSubSettingsViewController *)sidebarVC;
- (void)setSidebarVC:(YMSubSettingsViewController *)vc;
- (YMSubSettingsViewController *)resultsVC;
- (void)setResultsVC:(YMSubSettingsViewController *)vc;
- (UINavigationController *)detailNav;
- (void)setDetailNav:(UINavigationController *)nav;
- (UIViewController *)groupRootVC;
- (void)setGroupRootVC:(UIViewController *)vc;
- (UIView *)detailContainer;
- (void)setDetailContainer:(UIView *)view;
- (NSString *)currentTitle;
- (void)setCurrentTitle:(NSString *)title;
- (NSArray<YMSettingsItem *> *)currentItems;
- (void)setCurrentItems:(NSArray<YMSettingsItem *> *)items;
- (NSInteger)currentKind;
- (void)setCurrentKind:(NSInteger)kind;
- (NSString *)searchQuery;
- (void)setSearchQuery:(NSString *)query;
- (UIView *)sidebarPane;
- (void)setSidebarPane:(UIView *)view;
- (UIView *)detailPane;
- (void)setDetailPane:(UIView *)view;
- (UIView *)separatorView;
- (void)setSeparatorView:(UIView *)view;
// Layout mode: YES while collapsed into the iPhone single-stack layout because
// the window is too narrow for a detail pane wider than the sidebar.
- (BOOL)ymPhoneLayout;
- (void)setYmPhoneLayout:(BOOL)phone;
// Re-checks the window width and switches layout mode if needed (used by the
// page's own layout callbacks and by the window-level resize probe).
- (void)ymCheckLayoutModeForWidth:(CGFloat)width;
// The sidebar's width rule pair — exactly one is active at a time (380pt two-pane / full-width iPhone layout).
- (NSLayoutConstraint *)sidebarWidthConstraint;
- (void)setSidebarWidthConstraint:(NSLayoutConstraint *)constraint;
- (NSLayoutConstraint *)sidebarFullWidthConstraint;
- (void)setSidebarFullWidthConstraint:(NSLayoutConstraint *)constraint;
@end
