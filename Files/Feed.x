#import "Headers.h"

// Hide Subbar
@interface YTHeaderContentComboView : UIView
@property (nonatomic, assign) BOOL ymHidChipBar;
- (void)setFeedHeaderScrollMode:(int)mode;
@end

%hook YTHeaderContentComboView
%property (nonatomic, assign) BOOL ymHidChipBar;
- (void)enableSubheaderBarWithView:(UIView *)view {
    if (!IS_ENABLED(HideSubbar) || [view isKindOfClass:%c(YTHomeTabTitlesView)]) {
        %orig;
        return;
    }
    self.ymHidChipBar = YES;
    [self setFeedHeaderScrollMode:0];
}
- (void)setFeedHeaderScrollMode:(int)mode { %orig(self.ymHidChipBar ? 0 : mode); }
%end

%hook YTHomeTabTitlesView
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize fit = %orig;
    if (IS_ENABLED(HideSubbar)) fit.height = 0.5;
    return fit;
}
- (void)layoutSubviews {
    %orig;
    if (IS_ENABLED(HideSubbar)) ((UIView *)self).hidden = YES;
}
%end

// Hide voice search button
@interface YTSearchViewControllerImpl : UIViewController
@end

%hook YTSearchViewController
- (void)viewDidLoad {
    %orig;
    if (IS_ENABLED(HideVoiceSearch)) [self setValue:@(NO) forKey:@"_isVoiceSearchAllowed"];
}
- (void)setSuggestions:(id)arg1 { if (!IS_ENABLED(HideSearchHis)) %orig; }
%end

// 21.45+: the class above became a protocol; this is the class.
%hook YTSearchViewControllerImpl
- (void)viewDidLoad {
    %orig;
    if (IS_ENABLED(HideVoiceSearch)) [self setValue:@(NO) forKey:@"_isVoiceSearchAllowed"];
}
- (void)setSuggestions:(id)arg1 { if (!IS_ENABLED(HideSearchHis)) %orig; }
%end

// Hide search history and suggestions
%hook YTPersonalizedSuggestionsCacheProvider
- (id)activeCache { return IS_ENABLED(HideSearchHis) ? nil : %orig; }
%end

// 21.45+: the class above became a protocol; this is the class.
%hook YTPersonalizedSuggestionsCacheProviderImpl
- (id)activeCache { return IS_ENABLED(HideSearchHis) ? nil : %orig; }
%end

// Hide related videos in the feed
%hook YTWatchNextResultsViewController
- (void)setVisibleSections:(NSInteger)sections {
    if ([self.parentViewController isKindOfClass:%c(YTWatchNextResponseViewController)] && IS_ENABLED(HideRelatedVideos)) {
        sections = 1;
    }
    %orig(sections);
}
%end

%hook YTFloatingBarExperiment
+ (BOOL)enableFloatingBottomBar { return YES; } // testing for #245
%end