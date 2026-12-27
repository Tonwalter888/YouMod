#import "Headers.h"
#import <objc/runtime.h>

typedef MPRemoteCommandHandlerStatus (^YouModRemoteCommandHandler)(MPRemoteCommandEvent *event);

static int gNetworkType = 0;
extern BOOL sStartupVideoPlaying;

@implementation YouModNetworkMonitor
+ (void)startMonitoring {
    static nw_path_monitor_t monitor;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        monitor = nw_path_monitor_create();
        dispatch_queue_t queue = dispatch_queue_create("com.youmod.network", DISPATCH_QUEUE_SERIAL);

        nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
            nw_path_status_t status = nw_path_get_status(path);
            if (status == nw_path_status_satisfied) {
                if (nw_path_uses_interface_type(path, nw_interface_type_wifi)) {
                    gNetworkType = 1;
                } else if (nw_path_uses_interface_type(path, nw_interface_type_cellular)) {
                    gNetworkType = 2;
                } else {
                    gNetworkType = 0;
                }
            } else {
                gNetworkType = 0;
            }
        });

        nw_path_monitor_set_queue(monitor, queue);
        nw_path_monitor_start(monitor);
    });
}
+ (int)networkType {
    return gNetworkType;
}
@end

#pragma mark - Rewind / Fast-forward on iOS media controls

// Handler tokens for the two skip commands; a non-nil token means the handler is already installed.
static id gYouModRewindTarget = nil;
static id gYouModForwardTarget = nil;
static NSMutableArray *gYouModRemoteCommandTargetProxies = nil;

@implementation YouModRemoteSkipCommands

// Points the system now-playing skip controls (lock screen, Bluetooth, Control Center, CarPlay) at our
// per-direction seek, disabling previous/next. Handlers installed once; %hook MPRemoteCommand enforces the state.
+ (void)configure {
    MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
    BOOL back = IS_ENABLED(SkipBackwardEnabled);
    BOOL fwd = IS_ENABLED(SkipForwardEnabled);

    // Each direction is independent: only the side the user enabled is remapped to a skip.
    cc.skipBackwardCommand.enabled = back;
    cc.skipBackwardCommand.preferredIntervals = @[@([self rewindSeconds])];
    cc.skipForwardCommand.enabled = fwd;
    cc.skipForwardCommand.preferredIntervals = @[@([self forwardSeconds])];
    cc.previousTrackCommand.enabled = !back;
    cc.nextTrackCommand.enabled = !fwd;

    if (!gYouModRewindTarget) {
        gYouModRewindTarget = [cc.skipBackwardCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
            return [self statusForSeek:[self seekByInterval:-[self rewindSeconds]]];
        }];
    }
    if (!gYouModForwardTarget) {
        gYouModForwardTarget = [cc.skipForwardCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
            return [self statusForSeek:[self seekByInterval:[self forwardSeconds]]];
        }];
    }
}

// Skip amount in seconds per direction; falls back to 10 when never set.
+ (CGFloat)rewindSeconds {
    CGFloat s = FLOAT_FOR_KEY(RewindSeconds);
    return s > 0 ? s : 10.0;
}

+ (CGFloat)forwardSeconds {
    CGFloat s = FLOAT_FOR_KEY(ForwardSeconds);
    return s > 0 ? s : 10.0;
}

// Seeks the active player by delta seconds, clamped to [0, duration]. Returns NO if no player is active.
// Runs on the main queue since remote command handlers may arrive off-main (Bluetooth/CarPlay).
+ (BOOL)seekByInterval:(CGFloat)delta {
    YTPlayerViewController *player = YouModCurrentPlayerViewController;
    if (!player) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        CGFloat cur = [player currentVideoMediaTime];
        CGFloat dur = [player currentVideoTotalMediaTime];
        CGFloat target = cur + delta;
        if (target < 0) target = 0;
        if (dur > 0 && target > dur) target = dur;
        [player seekToTime:target];
    });
    return YES;
}

+ (BOOL)isPreviousTrackCommand:(MPRemoteCommand *)command {
    return command == [MPRemoteCommandCenter sharedCommandCenter].previousTrackCommand;
}

+ (BOOL)isNextTrackCommand:(MPRemoteCommand *)command {
    return command == [MPRemoteCommandCenter sharedCommandCenter].nextTrackCommand;
}

+ (BOOL)isPreviousNextCommand:(MPRemoteCommand *)command {
    return [self isPreviousTrackCommand:command] || [self isNextTrackCommand:command];
}

+ (BOOL)isSkipBackwardCommand:(MPRemoteCommand *)command {
    return command == [MPRemoteCommandCenter sharedCommandCenter].skipBackwardCommand;
}

+ (BOOL)isSkipForwardCommand:(MPRemoteCommand *)command {
    return command == [MPRemoteCommandCenter sharedCommandCenter].skipForwardCommand;
}

+ (MPRemoteCommandHandlerStatus)statusForSeek:(BOOL)handled {
    return handled ? MPRemoteCommandHandlerStatusSuccess : MPRemoteCommandHandlerStatusNoSuchContent;
}

// Remap previous/next track events (Bluetooth/CarPlay/Lock Screen) to seeks when Skip Backward/Forward is on.
// Otherwise report unhandled so YouTube's default track change applies.
+ (BOOL)handlePreviousNextRemoteCommand:(MPRemoteCommandEvent *)event {
    if ([self isPreviousTrackCommand:event.command] && IS_ENABLED(SkipBackwardEnabled)) {
        return [self seekByInterval:-[self rewindSeconds]];
    }
    if ([self isNextTrackCommand:event.command] && IS_ENABLED(SkipForwardEnabled)) {
        return [self seekByInterval:[self forwardSeconds]];
    }
    return NO;
}

@end

@implementation YouModRemoteCommandTargetProxy
- (MPRemoteCommandHandlerStatus)youModHandleRemoteCommandEvent:(MPRemoteCommandEvent *)event {
    if ([YouModRemoteSkipCommands isPreviousNextCommand:event.command]) {
        BOOL remapped = ([YouModRemoteSkipCommands isPreviousTrackCommand:event.command] && IS_ENABLED(SkipBackwardEnabled))
            || ([YouModRemoteSkipCommands isNextTrackCommand:event.command] && IS_ENABLED(SkipForwardEnabled));
        if (remapped) {
            return [YouModRemoteSkipCommands statusForSeek:[YouModRemoteSkipCommands handlePreviousNextRemoteCommand:event]];
        }
    }

    if (!self.target || !self.action) return MPRemoteCommandHandlerStatusCommandFailed;

    NSMethodSignature *signature = [self.target methodSignatureForSelector:self.action];
    if (!signature) return MPRemoteCommandHandlerStatusCommandFailed;

    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.target = self.target;
    invocation.selector = self.action;
    MPRemoteCommandEvent *eventArg = event;
    if (signature.numberOfArguments > 2) [invocation setArgument:&eventArg atIndex:2];
    [invocation invoke];

    if (signature.methodReturnLength == 0) return MPRemoteCommandHandlerStatusSuccess;

    MPRemoteCommandHandlerStatus status = MPRemoteCommandHandlerStatusSuccess;
    [invocation getReturnValue:&status];
    return status;
}
@end

// Points the system now-playing skip controls (lock screen, Bluetooth, Control Center, CarPlay) at our
// per-direction seek, disabling previous/next. Handlers installed once; %hook MPRemoteCommand enforces the state.
void YouModConfigureRemoteSkipCommands() {
    [YouModRemoteSkipCommands configure];
}

// Wrap YouTube's previous/next remote targets so presses seek when Skip Backward/Forward is enabled,
// and keep YouTube from re-enabling previous/next or disabling skip.
%hook MPRemoteCommand
- (void)addTarget:(id)target action:(SEL)action {
    if ([YouModRemoteSkipCommands isPreviousNextCommand:self]) {
        if (!gYouModRemoteCommandTargetProxies) gYouModRemoteCommandTargetProxies = [NSMutableArray array];

        YouModRemoteCommandTargetProxy *proxy = [[YouModRemoteCommandTargetProxy alloc] init];
        proxy.command = self;
        proxy.target = target;
        proxy.action = action;
        [gYouModRemoteCommandTargetProxies addObject:proxy];
        %orig(proxy, @selector(youModHandleRemoteCommandEvent:));
        YouModConfigureRemoteSkipCommands();
        return;
    }

    %orig;
}

- (id)addTargetWithHandler:(YouModRemoteCommandHandler)handler {
    if ([YouModRemoteSkipCommands isPreviousNextCommand:self]) {
        YouModRemoteCommandHandler wrappedHandler = ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
            BOOL remapped = ([YouModRemoteSkipCommands isPreviousTrackCommand:event.command] && IS_ENABLED(SkipBackwardEnabled))
                || ([YouModRemoteSkipCommands isNextTrackCommand:event.command] && IS_ENABLED(SkipForwardEnabled));
            if (remapped) {
                return [YouModRemoteSkipCommands statusForSeek:[YouModRemoteSkipCommands handlePreviousNextRemoteCommand:event]];
            }
            return handler(event);
        };
        id commandTarget = %orig(wrappedHandler);
        YouModConfigureRemoteSkipCommands();
        return commandTarget;
    }

    return %orig;
}

- (void)setEnabled:(BOOL)enabled {
    if ([YouModRemoteSkipCommands isPreviousTrackCommand:self] && IS_ENABLED(SkipBackwardEnabled)) enabled = NO;
    else if ([YouModRemoteSkipCommands isNextTrackCommand:self] && IS_ENABLED(SkipForwardEnabled)) enabled = NO;
    else if ([YouModRemoteSkipCommands isSkipBackwardCommand:self] && IS_ENABLED(SkipBackwardEnabled)) enabled = YES;
    else if ([YouModRemoteSkipCommands isSkipForwardCommand:self] && IS_ENABLED(SkipForwardEnabled)) enabled = YES;
    %orig(enabled);
}

- (void)removeTarget:(id)target action:(SEL)action {
    if ([YouModRemoteSkipCommands isPreviousNextCommand:self] && gYouModRemoteCommandTargetProxies.count > 0) {
        NSArray *proxies = [gYouModRemoteCommandTargetProxies copy];
        for (YouModRemoteCommandTargetProxy *proxy in proxies) {
            BOOL targetMatches = !target || proxy.target == target;
            BOOL actionMatches = !action || proxy.action == action;
            if (proxy.command == self && targetMatches && actionMatches) {
                %orig(proxy, @selector(youModHandleRemoteCommandEvent:));
                [gYouModRemoteCommandTargetProxies removeObject:proxy];
            }
        }
    }

    %orig;
}

- (void)removeTarget:(id)target {
    if ([YouModRemoteSkipCommands isPreviousNextCommand:self] && gYouModRemoteCommandTargetProxies.count > 0) {
        NSArray *proxies = [gYouModRemoteCommandTargetProxies copy];
        for (YouModRemoteCommandTargetProxy *proxy in proxies) {
            if (proxy.command == self && (!target || proxy.target == target)) {
                %orig(proxy);
                [gYouModRemoteCommandTargetProxies removeObject:proxy];
            }
        }
    }

    %orig;
}
%end

#pragma mark - Replace prev/next paddles in playlists

static const void *kYouModSeekRemapKey = &kYouModSeekRemapKey;
static const void *kYouModSeekRefreshKey = &kYouModSeekRefreshKey;
static const void *kYouModOverlayRefreshHandlerKey = &kYouModOverlayRefreshHandlerKey;
static BOOL gYouModEnforcingOverlayReplacement = NO;

@implementation YouModOverlayRefreshHandler
- (void)refreshSoon {
    YTMainAppControlsOverlayView *overlay = [self overlay];
    [YouModPrevNextReplacement applyToOverlay:overlay];
    if (!overlay) return;
    static const NSTimeInterval kDelays[] = {0.05, 0.15, 0.35, 0.75, 1.5};
    for (size_t i = 0; i < sizeof(kDelays) / sizeof(kDelays[0]); i++) {
        NSTimeInterval delay = kDelays[i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [YouModPrevNextReplacement applyToOverlay:overlay];
        });
    }
}
+ (instancetype)handlerForOverlay:(YTMainAppControlsOverlayView *)overlay {
    YouModOverlayRefreshHandler *handler = objc_getAssociatedObject(overlay, kYouModOverlayRefreshHandlerKey);
    if (!handler) {
        handler = [YouModOverlayRefreshHandler new];
        handler.overlay = overlay;
        objc_setAssociatedObject(overlay, kYouModOverlayRefreshHandlerKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return handler;
}
@end

@implementation YouModSeekTapHandler
- (void)handleTap:(UITapGestureRecognizer *)gr {
    [YouModRemoteSkipCommands seekByInterval:(self.rewind ? -[YouModRemoteSkipCommands rewindSeconds] : [YouModRemoteSkipCommands forwardSeconds])];
    YouModOverlayRefreshHandler *refreshHandler = [YouModOverlayRefreshHandler handlerForOverlay:[self overlay]];
    [refreshHandler refreshSoon];
}
+ (instancetype)rewindHandlerForOverlay:(YTMainAppControlsOverlayView *)overlay {
    static YouModSeekTapHandler *handler;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handler = [YouModSeekTapHandler new];
        handler.rewind = YES;
    });
    handler.overlay = overlay;
    return handler;
}
+ (instancetype)forwardHandlerForOverlay:(YTMainAppControlsOverlayView *)overlay {
    static YouModSeekTapHandler *handler;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handler = [YouModSeekTapHandler new];
        handler.rewind = NO;
    });
    handler.overlay = overlay;
    return handler;
}
@end

@implementation YouModSeekRefreshTapHandler
- (void)handleTap:(UITapGestureRecognizer *)gr {
    YouModOverlayRefreshHandler *refreshHandler = [YouModOverlayRefreshHandler handlerForOverlay:[self overlay]];
    [refreshHandler refreshSoon];
}
+ (instancetype)handlerForOverlay:(YTMainAppControlsOverlayView *)overlay {
    YouModSeekRefreshTapHandler *handler = objc_getAssociatedObject(overlay, kYouModSeekRefreshKey);
    if (!handler) {
        handler = [YouModSeekRefreshTapHandler new];
        handler.overlay = overlay;
        objc_setAssociatedObject(overlay, kYouModSeekRefreshKey, handler, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return handler;
}
@end

@implementation YouModPrevNextReplacement

+ (BOOL)shouldForceReplacement {
    return IS_ENABLED(ReplacePrevNextButtons) && !IS_ENABLED(HideNextAndPrevButtons);
}

+ (UIView *)overlayIvarView:(id)object name:(const char *)name {
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    if (!ivar) return nil;
    return (UIView *)object_getIvar(object, ivar);
}

+ (void)setOverlayIvarHidden:(id)object name:(const char *)name hidden:(BOOL)hidden {
    UIView *view = [self overlayIvarView:object name:name];
    if (view) view.hidden = hidden;
}

+ (YTMainAppControlsOverlayView *)overlayForSubview:(UIView *)view {
    for (UIView *v = view; v; v = v.superview) {
        if ([v isKindOfClass:%c(YTMainAppControlsOverlayView)]) return (YTMainAppControlsOverlayView *)v;
    }
    return nil;
}

+ (BOOL)isPrevNextSubview:(UIView *)view overlay:(YTMainAppControlsOverlayView *)overlay {
    return view == [self overlayIvarView:overlay name:"_previousButtonView"]
        || view == [self overlayIvarView:overlay name:"_nextButtonView"]
        || view == [self overlayIvarView:overlay name:"_previousButton"]
        || view == [self overlayIvarView:overlay name:"_nextButton"];
}

+ (BOOL)isSeekSubview:(UIView *)view overlay:(YTMainAppControlsOverlayView *)overlay {
    return view == [self overlayIvarView:overlay name:"_seekBackwardAccessibilityButtonView"]
        || view == [self overlayIvarView:overlay name:"_seekForwardAccessibilityButtonView"];
}

+ (void)enforceVisibility:(YTMainAppControlsOverlayView *)overlay {
    UIView *seekBack = [self overlayIvarView:overlay name:"_seekBackwardAccessibilityButtonView"];
    UIView *seekFwd = [self overlayIvarView:overlay name:"_seekForwardAccessibilityButtonView"];
    if (!seekBack || !seekFwd) return;

    gYouModEnforcingOverlayReplacement = YES;
    [self setOverlayIvarHidden:overlay name:"_nextButton" hidden:YES];
    [self setOverlayIvarHidden:overlay name:"_previousButton" hidden:YES];
    [self setOverlayIvarHidden:overlay name:"_nextButtonView" hidden:YES];
    [self setOverlayIvarHidden:overlay name:"_previousButtonView" hidden:YES];
    seekBack.hidden = NO;
    seekFwd.hidden = NO;
    seekBack.userInteractionEnabled = YES;
    seekFwd.userInteractionEnabled = YES;
    gYouModEnforcingOverlayReplacement = NO;
}

// When seek paddles are unavailable, remap prev/next taps to seek within the video.
+ (void)remapPrevNextToSeek:(YTMainAppControlsOverlayView *)overlay {
    [self attachSeekRemap:[self overlayIvarView:overlay name:"_previousButtonView"] handler:[YouModSeekTapHandler rewindHandlerForOverlay:overlay]];
    [self attachSeekRemap:[self overlayIvarView:overlay name:"_nextButtonView"] handler:[YouModSeekTapHandler forwardHandlerForOverlay:overlay]];
    [self attachSeekRemap:[self overlayIvarView:overlay name:"_previousButton"] handler:[YouModSeekTapHandler rewindHandlerForOverlay:overlay]];
    [self attachSeekRemap:[self overlayIvarView:overlay name:"_nextButton"] handler:[YouModSeekTapHandler forwardHandlerForOverlay:overlay]];
}

+ (void)attachSeekRemap:(UIView *)view handler:(YouModSeekTapHandler *)handler {
    if (!view || objc_getAssociatedObject(view, kYouModSeekRemapKey)) return;
    view.userInteractionEnabled = YES;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:handler action:@selector(handleTap:)];
    tap.cancelsTouchesInView = YES;
    [view addGestureRecognizer:tap];
    objc_setAssociatedObject(view, kYouModSeekRemapKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (void)attachSeekRefresh:(UIView *)view overlay:(YTMainAppControlsOverlayView *)overlay {
    static const void *kViewRefreshKey = &kViewRefreshKey;
    if (!view || objc_getAssociatedObject(view, kViewRefreshKey)) return;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:[YouModSeekRefreshTapHandler handlerForOverlay:overlay] action:@selector(handleTap:)];
    tap.cancelsTouchesInView = NO;
    [view addGestureRecognizer:tap];
    objc_setAssociatedObject(view, kViewRefreshKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (void)applyToOverlay:(YTMainAppControlsOverlayView *)overlay {
    if (![self shouldForceReplacement]) return;

    UIView *seekBack = [self overlayIvarView:overlay name:"_seekBackwardAccessibilityButtonView"];
    UIView *seekFwd = [self overlayIvarView:overlay name:"_seekForwardAccessibilityButtonView"];

    if (seekBack && seekFwd) {
        [self enforceVisibility:overlay];
        [self attachSeekRefresh:seekBack overlay:overlay];
        [self attachSeekRefresh:seekFwd overlay:overlay];
    }

    [self remapPrevNextToSeek:overlay];
}

@end

void YouModApplyPrevNextReplacement(YTMainAppControlsOverlayView *overlay) {
    [YouModPrevNextReplacement applyToOverlay:overlay];
}

static YTLabel *YouModPlayerBarDurationLabel(YTInlinePlayerBarContainerView *playerBar) {
    if ([playerBar respondsToSelector:@selector(durationLabel)]) return playerBar.durationLabel;
    else if ([playerBar respondsToSelector:@selector(timestampGestureView)]) {
        WatchTimestampView *view = playerBar.timestampGestureView;
        if ([view isKindOfClass:%c(WatchTimestampView)]) return view.durationLabel;
    }
    return nil;
}    

%hook YTInlinePlayerBarContainerView
%property (nonatomic, strong) NSString *endTimeString;
- (void)didMoveToWindow {
    %orig;
    if (!IS_ENABLED(TapToSeek) || ![self._viewControllerForAncestor isKindOfClass:%c(YTMainAppVideoPlayerOverlayViewController)]) return;
    for (UIView *subview in self.subviews) {
        if ([subview isKindOfClass:%c(YTInlineScrubGestureView)]) {
            BOOL hasCustomTap = NO;
            for (UIGestureRecognizer *gesture in subview.gestureRecognizers) {
                if ([gesture isKindOfClass:[UITapGestureRecognizer class]] && 
                    [gesture.name isEqualToString:@"YouModTapToSeek"]) {
                    hasCustomTap = YES;
                    break;
                }
            }
            if (!hasCustomTap) {
                UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleYouModScrubTap:)];
                tap.name = @"YouModTapToSeek";
                [subview addGestureRecognizer:tap];
            }
            break;
        }
    }
}
%new
- (void)handleYouModScrubTap:(UITapGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateEnded) {
        UIView *progressBar = nil;

        for (UIView *subview in self.subviews) {
            if ([subview isKindOfClass:%c(YTModularPlayerBarView)]) {
                progressBar = subview;
                break;
            }
        }
        if (!progressBar) return;
        
        CGPoint touchPoint = [gesture locationInView:progressBar];
        CGFloat barWidth = progressBar.bounds.size.width;
        
        if (barWidth > 0) {
            CGFloat relativeX = touchPoint.x;
            CGFloat percentage = relativeX / barWidth;
            CGFloat snapThreshold = 8.0;
            
            if (relativeX <= snapThreshold) {
                percentage = 0.0;
            } else if (relativeX >= barWidth - snapThreshold) {
                percentage = 1.0;
            } else {
                if (percentage < 0.0) percentage = 0.0;
                else if (percentage > 1.0) percentage = 1.0;
            }

            YTMainAppVideoPlayerOverlayViewController *ovcon = (YTMainAppVideoPlayerOverlayViewController *)self._viewControllerForAncestor;
            YTPlayerViewController *pvcon = (YTPlayerViewController *)ovcon.parentViewController;
            CGFloat totalDuration = [pvcon currentVideoTotalMediaTime];
            CGFloat targetTime = totalDuration * percentage;    
            [pvcon seekToTime:targetTime];
        }
    }
}
// Disable toggle time remaining - @bhackel
- (void)setShouldDisplayTimeRemaining:(BOOL)arg {
    if (IS_ENABLED(DisablesShowRemaining)) arg = NO;
    else if (IS_ENABLED(AlwaysShowRemaining)) arg = YES;
    %orig(arg);
}
// Always show seekbar
- (void)setPlayerBarAlpha:(CGFloat)alpha { %orig(IS_ENABLED(AlwaysShowSeekbar) ? 1 : alpha); }
// Disables snap to chapter
- (void)inlinePlayerBarView:(id)arg1 didScrubToChapteredTime:(CGFloat)arg2 shouldSnap:(BOOL)arg3 { %orig(arg1, arg2, IS_ENABLED(DontSnapToChapter) ? NO : arg3); }
- (void)setPeekableViewVisible:(BOOL)visible {
    %orig;
    if (!IS_ENABLED(ShowExtraTimeRemaining) && !IS_ENABLED(SBShowDuration)) return;
    YTLabel *dLabel = YouModPlayerBarDurationLabel(self);
    if (dLabel && self.endTimeString) {
        if (![dLabel.text isEqualToString:self.endTimeString]) {
            dLabel.text = self.endTimeString;
            [dLabel sizeToFit];
        }
    }
}
%new
- (void)youModAddEndTimeForOverlayController:(YTMainAppVideoPlayerOverlayViewController *)ovcon player:(YTPlayerViewController *)player {
    CGFloat rate = [ovcon currentPlaybackRate] != 0 ? [ovcon currentPlaybackRate] : 1.0;
    CGFloat totalVideo = player.currentVideoTotalMediaTime;
    NSTimeInterval remainingSeconds = (lround(totalVideo) - lround(player.currentVideoMediaTime)) / rate;

    NSString *remainingTimeText;
    NSString *SBTimeRemaining = nil;
    NSTimeInterval SBTotalTimeRemaining = 0.0;

    if (IS_ENABLED(SBShowDuration) && player.sbSegments && player.sbSegments.count > 0 && IS_ENABLED(SBButtonKey)) {
        for (SBSegment *segment in player.sbSegments) {
            SBSegmentAction action = [segment configuredAction];
            if (action == SBSegmentActionDisable) continue;

            CGFloat timeValue = segment.endTime - segment.startTime;
            SBTotalTimeRemaining = SBTotalTimeRemaining + timeValue;
        }
        if (SBTotalTimeRemaining != 0.0) {
            NSTimeInterval SBRemaining = totalVideo - SBTotalTimeRemaining;
            int hours = (int)(SBRemaining / 3600);
            int minutes = (int)(((int)SBRemaining % 3600) / 60);
            int seconds = (int)((int)SBRemaining % 60);
            if (hours > 0) {
                SBTimeRemaining = [NSString stringWithFormat:@"%d:%02d:%02d", hours, minutes, seconds];
            } else {
                SBTimeRemaining = [NSString stringWithFormat:@"%d:%02d", minutes, seconds];
            }
        }
    }

    if (IS_ENABLED(ShowExtraTimeRemaining)) {
        NSDate *estimatedEndTime = [NSDate dateWithTimeIntervalSinceNow:remainingSeconds];
        NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
        [dateFormatter setLocale:[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"]];
        [dateFormatter setDateFormat:IS_ENABLED(Uses24HoursTime) ? @"HH:mm" : @"h:mm a"];
        remainingTimeText = [dateFormatter stringFromDate:estimatedEndTime];
    }

    NSString *safeRemainingTimeText = remainingTimeText ?: @"";
    NSString *safeSBTimeRemaining = SBTimeRemaining ?: @"";

    YTLabel *durationLabel2 = YouModPlayerBarDurationLabel(self);
    if (!durationLabel2) return;

    NSString *labelText = durationLabel2.text ?: @"";

    NSString *baseText = labelText;
    NSRange sbRange = [baseText rangeOfString:@" ("];
    if (sbRange.location != NSNotFound) {
        baseText = [baseText substringToIndex:sbRange.location];
    }
    NSRange extraTimeRange = [baseText rangeOfString:@" • "];
    if (extraTimeRange.location != NSNotFound) {
        baseText = [baseText substringToIndex:extraTimeRange.location];
    }

    NSMutableString *newLabelText = [NSMutableString stringWithString:baseText];
    if (IS_ENABLED(SBShowDuration) && safeSBTimeRemaining.length > 0) {
        [newLabelText appendFormat:@" (%@)", safeSBTimeRemaining];
    }

    if (IS_ENABLED(ShowExtraTimeRemaining) && safeRemainingTimeText.length > 0) {
        [newLabelText appendFormat:@" • %@", safeRemainingTimeText];
    }

    if (![labelText isEqualToString:newLabelText]) {
        durationLabel2.text = newLabelText;
        self.endTimeString = newLabelText;
        [durationLabel2 sizeToFit];
    }
}
- (void)updateCurrentTimeTitleLabel {
    %orig;
    if (!IS_ENABLED(ShowExtraTimeRemaining) && !IS_ENABLED(SBShowDuration)) return;
    YTMainAppVideoPlayerOverlayViewController *ovcon = (YTMainAppVideoPlayerOverlayViewController *)self._viewControllerForAncestor;
    if (![ovcon isKindOfClass:%c(YTMainAppVideoPlayerOverlayViewController)]) return;
    YTPlayerViewController *pvc = (YTPlayerViewController *)ovcon.parentViewController;
    [self youModAddEndTimeForOverlayController:ovcon player:pvc];
}
%end

%hook YTMainAppControlsOverlayView
// Hide autoplay Switch
- (void)setAutoplaySwitchButtonRenderer:(id)arg1 { if (!IS_ENABLED(HideAutoPlayToggle)) %orig; }
// Hide captions Button
- (void)setClosedCaptionsOrSubtitlesButtonAvailable:(BOOL)arg1 { if (!IS_ENABLED(HideCaptionsButton)) %orig; }
// Hide video title in full screen
- (BOOL)titleViewHidden { return IS_ENABLED(HideFullvidTitle) ? YES : %orig; }
// Pause On Overlay
- (void)setOverlayVisible:(BOOL)visible {
    %orig;
    [YouModPrevNextReplacement applyToOverlay:self];
    if (!IS_ENABLED(PauseOnOverlay)) return;
    YTMainAppVideoPlayerOverlayViewController *mainOverlayController = (YTMainAppVideoPlayerOverlayViewController *)self.eventsDelegate;
    YTPlayerViewController *playerViewController = (YTPlayerViewController *)mainOverlayController.parentViewController;
    visible ? [playerViewController pause] : [playerViewController play];
}
%end

%hook YTTransportControlsButtonView
- (void)setHidden:(BOOL)hidden {
    if (!gYouModEnforcingOverlayReplacement && [YouModPrevNextReplacement shouldForceReplacement]) {
        YTMainAppControlsOverlayView *overlay = [YouModPrevNextReplacement overlayForSubview:self];
        if (overlay) {
            if ([YouModPrevNextReplacement isPrevNextSubview:self overlay:overlay]) hidden = YES;
            else if ([YouModPrevNextReplacement isSeekSubview:self overlay:overlay]) hidden = NO;
        }
    }
    %orig(hidden);
}
%end

%hook YTQTMButton
- (void)setHidden:(BOOL)hidden {
    if (!gYouModEnforcingOverlayReplacement && [YouModPrevNextReplacement shouldForceReplacement]) {
        YTMainAppControlsOverlayView *overlay = [YouModPrevNextReplacement overlayForSubview:self];
        if (overlay && [YouModPrevNextReplacement isPrevNextSubview:self overlay:overlay]) hidden = YES;
    }
    %orig(hidden);
}
%end

%hook YTAutonavEndscreenController
- (void)showEndscreen { if (!IS_ENABLED(HideSuggestedVideo)) %orig; }
- (void)showEndscreenControlsInPlayerBar:(BOOL)arg { %orig(IS_ENABLED(HideSuggestedVideo) ? NO : arg); }
%end

%hook YTSettings
- (BOOL)isAutoplayEnabled { return IS_ENABLED(HideAutoPlayToggle) ? NO : %orig; }
%end

%hook YTSettingsImpl
- (BOOL)isAutoplayEnabled { return IS_ENABLED(HideAutoPlayToggle) ? NO : %orig; }
%end

%hook YTColdConfig
- (BOOL)isLandscapeEngagementPanelEnabled { return IS_ENABLED(DisablesEngagementPanel) ? NO : %orig; }
- (BOOL)removeNextPaddleForAllVideos { return IS_ENABLED(HideNextAndPrevButtons) ? YES : %orig; }
- (BOOL)removePreviousPaddleForAllVideos { return IS_ENABLED(HideNextAndPrevButtons) ? YES : %orig; }
// Helper for seek buttons
- (BOOL)replaceNextPaddleWithFastForwardButtonForSingletonVods { return IS_ENABLED(ReplacePrevNextButtons) ? YES : %orig; }
- (BOOL)replacePreviousPaddleWithRewindButtonForSingletonVods { return IS_ENABLED(ReplacePrevNextButtons) ? YES : %orig; }
%end

// No Endscreen Cards
%hook YTCreatorEndscreenView
- (void)setHidden:(BOOL)arg { %orig(IS_ENABLED(HideEndScreenCards) ? YES : arg); }
- (void)setHoverCardHidden:(BOOL)arg { %orig(IS_ENABLED(HideEndScreenCards) ? YES : arg); }
- (void)setHoverCardRenderer:(id)arg { if (!IS_ENABLED(HideEndScreenCards)) %orig; }
%end

%hook YTMainAppVideoPlayerOverlayViewController
// Disable Double Tap To Seek
- (BOOL)allowDoubleTapToSeekGestureRecognizer { return IS_ENABLED(DisablesDoubleTap) ? NO : %orig; }
// Disable long hold
- (BOOL)allowLongPressGestureRecognizerInView:(id)arg { return IS_ENABLED(DisablesLongHold) ? NO : %orig; }
// Copy timestamp on pause
- (void)didPressPause:(id)arg {
    %orig;
    if (!IS_ENABLED(CopyWithTimestampOnPause)) return;
    CGFloat mediaTimeIn = self.mediaTime;
    NSString *vidID = self.videoID;
    if (vidID.length) UIPasteboard.generalPasteboard.string = [NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@&t=%lds", vidID, (long)mediaTimeIn];
}
- (BOOL)isZoomEnabled { 
    if (IS_ENABLED(DisablesFreeZoom)) {
        YTMainAppVideoPlayerOverlayView *mainov = [self videoPlayerOverlayView];
        YTVideoFreeZoomOverlayView *vidfreeov = [mainov videoFreeZoomOverlayView];
        vidfreeov.hidden = YES; // Hides the zoom indicator
        return NO;
    }
    return %orig; 
}
- (void)setPaidContentWithPlayerData:(id)data { if (!IS_ENABLED(HidePaidPromoOverlay)) %orig; }
%end

// YTNoPaidPromo (https://github.com/PoomSmart/YTNoPaidPromo)
%hook YTInlineMutedPlaybackPlayerOverlayViewController
- (void)setPaidContentWithPlayerData:(id)data { if (!IS_ENABLED(HidePaidPromoOverlay)) %orig; }
%end

// Seek on feed — swipe left/right to scrub on the inline feed player (SeekOnFeed).
static float YMSeekStartValue;

%hook YTInlineMutedPlaybackPlayerOverlayView
%property (nonatomic, retain) UIPanGestureRecognizer *ymSeekPan;
- (void)didMoveToWindow {
    %orig;
    if (self.window && !self.ymSeekPan && IS_ENABLED(SeekOnFeed)) {
        self.ymSeekPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(YouModHandleSeekPan:)];
        self.ymSeekPan.delegate = (id<UIGestureRecognizerDelegate>)self;
        self.ymSeekPan.cancelsTouchesInView = NO;
        [self addGestureRecognizer:self.ymSeekPan];
    }
}
%new(B@:@)
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gesture != self.ymSeekPan) return YES;
    CGPoint velocity = [(UIPanGestureRecognizer *)gesture velocityInView:self];
    return fabs(velocity.x) > fabs(velocity.y);
}
%new(v@:@)
- (void)YouModHandleSeekPan:(UIPanGestureRecognizer *)gesture {
    UISlider *slider = self.scrubberView.scrubber;
    if (!slider) return;
    float duration = slider.maximumValue - slider.minimumValue;
    if (duration <= 0) return;
    UIGestureRecognizerState state = gesture.state;
    if (state == UIGestureRecognizerStateBegan) {
        YMSeekStartValue = slider.value;
        [slider sendActionsForControlEvents:UIControlEventTouchDown];
    } else if (state != UIGestureRecognizerStateChanged &&
        state != UIGestureRecognizerStateEnded &&
        state != UIGestureRecognizerStateCancelled) return;
    CGFloat dx = [gesture translationInView:self].x;
    float value = YMSeekStartValue + dx / self.bounds.size.width * duration;
    value = fminf(fmaxf(value, slider.minimumValue), slider.maximumValue);
    slider.value = value;
    if (state == UIGestureRecognizerStateChanged) {
        [slider sendActionsForControlEvents:UIControlEventValueChanged];
    } else if (state == UIGestureRecognizerStateEnded) {
        [slider sendActionsForControlEvents:UIControlEventValueChanged];
        [slider sendActionsForControlEvents:UIControlEventTouchUpInside]; // lets the scrub state machine commit + exit
    } else {
        [slider sendActionsForControlEvents:UIControlEventTouchCancel];
    }
}
%end

// Moved out of the overlay VC in 20.21.6; the hook above covers 19.x.
%hook YTPaidContentViewController
- (void)showPaidContentRenderer:(id)renderer { if (!IS_ENABLED(HidePaidPromoOverlay)) %orig; }
%end

// Remove Watermarks
%hook YTAnnotationsViewController
- (void)loadFeaturedChannelWatermark { 
    if (IS_ENABLED(HideWaterMark)) {
        [self setValue:nil forKey:@"_watermarkView"];
        return;
    }
    %orig;
}
- (void)setWatermarkImage:(id)arg1 height:(NSUInteger)arg2 { 
    if (IS_ENABLED(HideWaterMark)) {
        [self setValue:nil forKey:@"_watermarkView"];
        return;
    }
    %orig;
}
%end

// Automatically mute video if user wants to
%hook YTInlineMutedPlaybackStateController // 19.x-20.x
- (BOOL)inlinePlaybackUnmutedAtStart { return IS_ENABLED(AutoFeedMute) || sStartupVideoPlaying ? NO : %orig; }
- (void)setInlinePlaybackUnmutedAtStart:(BOOL)arg { %orig(IS_ENABLED(AutoFeedMute) || sStartupVideoPlaying ? NO : arg); }
%end

%hook YTInlineMutedPlaybackStateControllerImpl // 21.x+
- (BOOL)inlinePlaybackUnmutedAtStart { return IS_ENABLED(AutoFeedMute) || sStartupVideoPlaying ? NO : %orig; }
- (void)setInlinePlaybackUnmutedAtStart:(BOOL)arg { %orig(IS_ENABLED(AutoFeedMute) || sStartupVideoPlaying ? NO : arg); }
%end

// Exit Fullscreen on Finish
%hook YTWatchFlowController
- (BOOL)shouldExitFullScreenOnFinish { return IS_ENABLED(AutoExitFullScreen) ? YES : %orig; }
%end

%hook YTPlayerBarController
- (void)setActiveSingleVideo:(YTSingleVideoController *)singleVideoController {
    %orig;
    if (IS_ENABLED(AlwaysShowRemaining) && !IS_ENABLED(DisablesShowRemaining)) {
        YTInlinePlayerBarContainerView *playerBar = self.playerBar;
        if (playerBar) playerBar.shouldDisplayTimeRemaining = YES;
    }
    YouModConfigureRemoteSkipCommands();
}
%end

static void YouModApplyAutoAudioTrack(id switchController) {
    NSArray <YTIAudioTrack *> *availableTracks = [switchController valueForKey:@"_availableAudioTracks"];
    if (!availableTracks || availableTracks.count == 0) return;
    BOOL ignoreDubbed = IS_ENABLED(NoDubbedAudioTrack);
    // Original track (".4" id suffix); also the fallback when auto-dubbed tracks are ignored.
    NSUInteger originalIndex = [availableTracks indexOfObjectPassingTest:^BOOL(YTIAudioTrack *track, NSUInteger idx, BOOL *stop) {
        return [track.id_p hasSuffix:@".4"];
    }];
    YTIAudioTrack *originalTrack = originalIndex == NSNotFound ? nil : availableTracks[originalIndex];
    YTIAudioTrack *matchedTrack = nil;

    if (INTFORVAL(AudioTrack) == 1) {
        matchedTrack = originalTrack;
    } else if (INTFORVAL(AudioTrack) == 2) {
        // First preferred language with an acceptable track wins.
        for (NSString *lang in [YMLanguageStore codesForKey:AudioTrackLangs]) {
            NSUInteger index = [availableTracks indexOfObjectPassingTest:^BOOL(YTIAudioTrack *track, NSUInteger idx, BOOL *stop) {
                return [track.id_p hasPrefix:lang] && !(ignoreDubbed && [track isAutoDubbed]);
            }];
            if (index != NSNotFound) {
                matchedTrack = availableTracks[index];
                break;
            }
        }
        if (!matchedTrack && ignoreDubbed) matchedTrack = originalTrack;
    } else if (ignoreDubbed) {
        NSUInteger index = [availableTracks indexOfObjectPassingTest:^BOOL(YTIAudioTrack *track, NSUInteger idx, BOOL *stop) {
            return track.audioIsDefault;
        }];
        if (index != NSNotFound && [availableTracks[index] isAutoDubbed]) matchedTrack = originalTrack;
    }

    if (matchedTrack) [switchController switchToAudioTrack:matchedTrack source:0];
}

// A flag keeps later format updates from overriding a manual pick;
// setActiveVideo: resets it per video. 21.x+.
%hook YTAudioTrackSwitchControllerImpl
%property (nonatomic, assign) BOOL ymAutoTrackApplied;
- (void)setActiveVideo:(id)video {
    self.ymAutoTrackApplied = NO;
    %orig;
}
- (void)singleVideo:(id)video selectableAudioFormatsDidChange:(id)formats {
    %orig;
    if (self.ymAutoTrackApplied) return;
    if (INTFORVAL(AudioTrack) == 0 && !IS_ENABLED(NoDubbedAudioTrack)) return;
    self.ymAutoTrackApplied = YES;
    YouModApplyAutoAudioTrack(self);
}
%end

// 20.x and earlier (no-op on 21.x+, where the class doesn't exist).
%hook YTAudioTrackSwitchController
%property (nonatomic, assign) BOOL ymAutoTrackApplied;
- (void)setActiveVideo:(id)video {
    self.ymAutoTrackApplied = NO;
    %orig;
}
- (void)singleVideo:(id)video selectableAudioFormatsDidChange:(id)formats {
    %orig;
    if (self.ymAutoTrackApplied) return;
    if (INTFORVAL(AudioTrack) == 0 && !IS_ENABLED(NoDubbedAudioTrack)) return;
    self.ymAutoTrackApplied = YES;
    YouModApplyAutoAudioTrack(self);
}
%end

// Auto fullscreen is one-shot per video: armed when the watch page loads a new
// video, consumed on the first expansion retry or as soon as the player
// actually goes fullscreen (YTWatchViewController setFullscreen: below).
// didExpandWatchFlowWithGestureType: fires for every completed expansion —
// including small drag gestures — so it must not re-enter fullscreen.
static BOOL sYMAutoFullScreenPending = NO;
// Armed when the Shorts player closes: the watch flow re-expanding right after
// that is a return from Shorts, not a new video — don't auto fullscreen.
static BOOL sYMSuppressAutoFullScreen = NO;

// "Did this video come from Shorts?" — the watch transition keeps the
// navigation command that opened the video; reel commands mean Shorts.
static BOOL YMWatchTransitionIsFromShorts(YTWatchController *watchController) {
    YTICommand *navigationEndpoint = watchController.watchTransition.playerTransition.navigationEndpoint;
    return navigationEndpoint.hasReelWatchEndpoint
        || [navigationEndpoint isReelPivotEndpoint]
        || [navigationEndpoint isReelInspirationEndpoint];
}

// The watch page's player loaded with playback data: the video opened.
%hook YTWatchController
- (void)watchPlaybackController:(id)controller didLoadPlayerWithPlaybackData:(id)data {
    %orig;
    sYMAutoFullScreenPending = IS_ENABLED(AutoFullScreen)
        && !sYMSuppressAutoFullScreen
        && !YMWatchTransitionIsFromShorts(self);
    if (sYMAutoFullScreenPending) [self showFullScreen];
}
%end

// The watch flow finished expanding: canPresentFullScreen is now true
// (watchView stopped animating, the floating miniplayer finished expanding).
// presentFullScreenAnimated: silently drops requests made before this point,
// which is why auto fullscreen retries here when the request above was dropped
// during the open animation — but only once per video.
%hook YTWatchLayerViewController
- (void)didExpandWatchFlowWithGestureType:(int)gestureType {
    %orig;
    if (sYMSuppressAutoFullScreen) {
        // The watch flow came back from Shorts.
        sYMSuppressAutoFullScreen = NO;
        sYMAutoFullScreenPending = NO;
        return;
    }
    if (!sYMAutoFullScreenPending) return;
    sYMAutoFullScreenPending = NO;
    if (YMWatchTransitionIsFromShorts((YTWatchController *)self.currentWatchController)) return;
    [(YTWatchController *)self.currentWatchController showFullScreen];
}
%end

// Shorts excursion tracking (21.x+ and the 20.x twin class): closing Shorts
// suppresses the one auto fullscreen its hand-off would otherwise trigger;
// a real video tap ("inception") clears it so normal video opens still
// fullscreen.
%hook YTInlineMutedPlaybackStateControllerImpl
- (void)notifyDidDismissShortsPlayer { sYMSuppressAutoFullScreen = YES; %orig; }
- (void)notifyWillInceptForVideoID:(id)videoID { sYMSuppressAutoFullScreen = NO; %orig; }
%end

%hook YTInlineMutedPlaybackStateController
- (void)notifyDidDismissShortsPlayer { sYMSuppressAutoFullScreen = YES; %orig; }
- (void)notifyWillInceptForVideoID:(id)videoID { sYMSuppressAutoFullScreen = NO; %orig; }
%end

// Disable Fullscreen Actions
%hook YTFullscreenActionsView
- (CGSize)sizeThatFits:(CGSize)size { 
    if (IS_ENABLED(HideFullAction)) self.hidden = YES;
    return IS_ENABLED(HideFullAction) ? CGSizeMake(1, 35) : %orig;
}
%end

// Disable Ambiant mode (Hide the lights)
%hook YTWatchView
- (void)setCinematicContainerView:(UIView *)view { if (!IS_ENABLED(RemoveAmbiant)) %orig; }
- (void)setPlaylistMiniBarView:(UIView *)view { if (!IS_ENABLED(HideRelatedVideos)) %orig; }
%end

// Disable Autoplay 
%hook YTPlaybackConfig
- (BOOL)startPlayback { return IS_ENABLED(StopAutoplayVideo) ? NO : %orig; }
- (void)setStartPlayback:(BOOL)arg { %orig(IS_ENABLED(StopAutoplayVideo) ? NO : arg); }
%end

// Skip Content Warning (https://github.com/qnblackcat/uYouPlus/blob/main/uYouPlus.xm#L452-L454)
%hook YTPlayabilityResolutionUserActionUIController
- (void)showConfirmAlert { IS_ENABLED(HideContentWarning) ? [self confirmAlertDidPressConfirm] : %orig; }
- (void)showElementsInterstitialOverlay { IS_ENABLED(HideContentWarning) ? [self confirmAlertDidPressConfirm] : %orig; }
%end

%hook YTPlayabilityResolutionUserActionUIControllerImpl
- (void)showConfirmAlert { IS_ENABLED(HideContentWarning) ? [self confirmAlertDidPressConfirm] : %orig; }
- (void)showModernDialog { IS_ENABLED(HideContentWarning) ? [self confirmAlertDidPressConfirm] : %orig; }
- (void)showElementsInterstitialOverlay { IS_ENABLED(HideContentWarning) ? [self confirmAlertDidPressConfirm] : %orig; }
%end

// Portrait Fullscreen
%hook YTWatchViewController
- (NSUInteger)allowedFullScreenOrientations { return IS_ENABLED(PortFull) ? UIInterfaceOrientationMaskAllButUpsideDown : %orig; }
// Consume the one-shot auto fullscreen as soon as fullscreen actually happens.
- (void)setFullscreen:(BOOL)fullscreen {
    %orig;
    if (fullscreen) sYMAutoFullScreenPending = NO;
}
%end

%group ForceMiniPlayer
%hook YTIMiniplayerRenderer
%new
- (BOOL)hasMinimizedEndpoint { return NO; }
%new
- (BOOL)hasPlaybackMode { return NO; }
%end
%end

// Extra speed - adapted from YouSpeed
#define itemCount 13

// Class on 19.x/20.x, protocol from 21.32.4 where the class is ...Impl. Hook both.
@implementation YouModPlaybackSpeed
+ (void)applyExtraSpeedOptions:(id)controller {
    float speeds[] = {0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 5.0, 7.5, 10.0};
    id options[itemCount];
    Class optionClass = %c(YTVarispeedSwitchControllerOption);
    for (int i = 0; i < itemCount; ++i) {
        NSString *title = [NSString stringWithFormat:@"%.2fx", speeds[i]];
        options[i] = [[optionClass alloc] initWithTitle:title rate:speeds[i]];
    }
    [controller setValue:[NSArray arrayWithObjects:options count:itemCount] forKey:@"_options"];
}

+ (CGFloat)configuredHoldToSpeedRate {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSNumber *storedRate = [defaults objectForKey:HoldToSpeedRate];
    CGFloat rate = storedRate ? [storedRate floatValue] : 2.0;
    if (rate <= 0.0) rate = 2.0;
    rate = fmax(0.25, fmin(rate, 10.0));
    return 0.25 + round((rate - 0.25) / 0.25) * 0.25;
}
@end

%group Speed
%hook YTVarispeedSwitchController
- (id)init {
    self = %orig;
    [YouModPlaybackSpeed applyExtraSpeedOptions:self];
    return self;
}
%end

%hook YTVarispeedSwitchControllerImpl
- (id)init {
    self = %orig;
    [YouModPlaybackSpeed applyExtraSpeedOptions:self];
    return self;
}
%end
%end

%group PlaybackRateLimit
%hook YTIPlayerHotConfig
%new
- (float)maximumPlaybackRate { return 10.0; }
%end

%hook YTIGranularVariableSpeedConfig
%new
- (int)maximumPlaybackRate { return 1000; }
%end
%end

%hook YTMainAppVideoPlayerOverlayView
// setPlayerResponse: sets this directly, so the YTAnnotationsViewController hooks miss it.
- (void)setFeaturedChannelWatermarkImageView:(id)arg { if (!IS_ENABLED(HideWaterMark)) %orig; }
- (void)setLongPressGestureRecognizer:(UILongPressGestureRecognizer *)arg {
    // Keep YouTube's long-press installed: its Speedmaster handler drives hold-to-speed.
    if (IS_ENABLED(DisablesLongHold)) return;
    else if (IS_ENABLED(HoldToSpeedEnabled) && arg) arg.minimumPressDuration = 0.3;
    %orig;
}
// Remove Dark Background in Overlay
- (void)setBackgroundVisible:(BOOL)arg1 isGradientBackground:(BOOL)arg2 { %orig(IS_ENABLED(RemoveDarkOverlay) ? NO : arg1, arg2); }
// Hide Watermarks
- (BOOL)isWatermarkEnabled { return IS_ENABLED(HideWaterMark) ? NO : %orig; }
- (void)setWatermarkEnabled:(BOOL)arg { %orig(IS_ENABLED(HideWaterMark) ? NO : arg); }
- (void)layoutSubviews {
    %orig;
    if (IS_ENABLED(HideCastButtonPlayer) && self.playbackRouteButton != nil) self.playbackRouteButton.hidden = YES;
}
- (void)setFullscreenActionsView:(YTFullscreenActionsView *)actionsView {
    if (IS_ENABLED(HideFullAction) && actionsView == nil) {
        if (self.fullscreenActionsView) return;
        else actionsView = [%c(YTFullscreenActionsView) new];
    }
    %orig(actionsView);
}
%end

// Hide related videos in fullscreen
%hook YTFullscreenEngagementOverlayController
- (void)setEnabled:(BOOL)enabled { %orig(IS_ENABLED(HideRelatedVideos) ? NO : enabled); }
%end

// Original codes are from YCQ: https://github.com/PoomSmart/YouChooseQuality/blob/main/Tweak.x
static BOOL ymVidQuality_isExternal = NO;
static NSInteger getTargetQualityIndex() {
    if ([NSProcessInfo processInfo].lowPowerModeEnabled) {
        return INTFORVAL(LowPowerQualityIndex);
    }
    int networkType = [YouModNetworkMonitor networkType];
    if (networkType == 1) {
        return INTFORVAL(WifiQualityIndex);
    } else if (networkType == 2) {
        return INTFORVAL(CellQualityIndex);
    }
    return -1;
}

static NSString *getClosestQualityLabel(NSArray<MLFormat *> *videoFormats) {
    NSInteger kQualityIndex = getTargetQualityIndex();
    if (kQualityIndex <= 0) return nil;

    NSString *bestQualityLabel = nil;
    int highestResolution = 0;
    for (MLFormat *format in videoFormats) {
        int reso = format.singleDimensionResolution;
        if (reso > highestResolution) {
            highestResolution = reso;
            bestQualityLabel = format.qualityLabel;
        }
    }

    NSArray *qualityLabels = @[@"Default", bestQualityLabel, @"2160p", @"1440p", @"1080p", @"720p", @"480p", @"360p", @"240p", @"144p"];
    NSString *qualityLabel = qualityLabels[kQualityIndex];

    if (![qualityLabel isEqualToString:bestQualityLabel]) {
        BOOL exactMatch = NO;
        NSString *closestQualityLabel = qualityLabel;
        for (MLFormat *format in videoFormats) {
            if ([format.qualityLabel isEqualToString:qualityLabel]) {
                exactMatch = YES;
                break;
            }
        }
        if (!exactMatch) {
            NSInteger bestQualityDifference = NSIntegerMax;
            for (MLFormat *format in videoFormats) {
                NSArray *formatComponents = [format.qualityLabel componentsSeparatedByString:@"p"];
                NSArray *targetComponents = [qualityLabel componentsSeparatedByString:@"p"];
                if (formatComponents.count == 2) {
                    NSInteger formatQuality = [formatComponents.firstObject integerValue];
                    NSInteger targetQuality = [targetComponents.firstObject integerValue];
                    NSInteger difference = labs(formatQuality - targetQuality);
                    if (difference < bestQualityDifference) {
                        bestQualityDifference = difference;
                        closestQualityLabel = format.qualityLabel;
                    }
                }
            }
            qualityLabel = closestQualityLabel;
        }
    }
    return qualityLabel;
}

static MLQuickMenuVideoQualitySettingFormatConstraint *getConstraint(NSString *qualityLabel) {
    return [[%c(MLQuickMenuVideoQualitySettingFormatConstraint) alloc] initWithVideoQualitySetting:3 formatSelectionReason:2 qualityLabel:qualityLabel];
}

// A mid-playback video-only format change leaves Shorts audio running and the picture stalled.
// YouTube restarts the short after a manual quality change. Do that once per video.
static char kShortsPlayerKey;
static char kShortsVideoKey;
static NSString *replayedVideoID;

static void linkShortItem(MLHAMPlayerItem *item, YTSingleVideoController *video) {
    if (item && video)
        objc_setAssociatedObject(item, &kShortsVideoKey, video, OBJC_ASSOCIATION_ASSIGN);
}

static void applyShortQuality(YTSingleVideoController *video, NSArray<MLFormat *> *formats) {
    if (formats.count == 0) return;
    YTPlayerViewController *player = objc_getAssociatedObject(video, &kShortsPlayerKey);
    if (!player || player.isPlayingAd) return;
    NSString *qualityLabel = getClosestQualityLabel(formats); // nil when no quality is configured
    NSString *videoID = [[video singleVideo] videoId];
    if (!qualityLabel || !videoID.length) return;
    linkShortItem(video.playerItem, video);
    if ([replayedVideoID isEqualToString:videoID]) return;
    if ([[[video selectedVideoFormat] qualityLabel] isEqualToString:qualityLabel]) return;

    MLQuickMenuVideoQualitySettingFormatConstraint *constraint = getConstraint(qualityLabel);
    MLHAMPlayerItem *item = video.playerItem;
    if (item.itemState == 0) {
        [video setVideoFormatConstraint:constraint];
        replayedVideoID = [videoID copy];
        __weak YTSingleVideoController *weakVideo = video;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            YTSingleVideoController *strongVideo = weakVideo;
            if (!strongVideo) return;
            if (![[[strongVideo singleVideo] videoId] isEqualToString:videoID]) return;
            MLHAMPlayerItem *nowItem = strongVideo.playerItem;
            if (!nowItem || nowItem.itemState == 0) {
                if ([replayedVideoID isEqualToString:videoID]) replayedVideoID = nil;
                return;
            }
            if ([[[strongVideo selectedVideoFormat] qualityLabel] isEqualToString:qualityLabel]) return;
            [strongVideo setVideoFormatConstraint:constraint];
            YTPlayerViewController *nowPlayer = objc_getAssociatedObject(strongVideo, &kShortsPlayerKey);
            [nowPlayer replayWithSeekSource:0];
        });
        return;
    }
    replayedVideoID = [videoID copy];
    [video setVideoFormatConstraint:constraint];
    [player replayWithSeekSource:0];
}

%hook MLHAMPlayerItem
- (void)onSelectableVideoFormats:(NSArray <MLFormat *> *)formats {
    %orig;
    YTSingleVideoController *shortVideo = objc_getAssociatedObject(self, &kShortsVideoKey);
    if (shortVideo) {
        applyShortQuality(shortVideo, formats);
        return;
    }
    NSString *qualityLabel = getClosestQualityLabel(formats);
    if (qualityLabel) self.videoFormatConstraint = getConstraint(qualityLabel);
}
%end

%group ShortsFix

%hook YTReelPlayerViewController

- (void)playbackControllerDidActivateVideo:(YTSingleVideoController *)video withPlayerResponse:(id)response {
    %orig;
    if (!video || !self.player) return;
    objc_setAssociatedObject(video, &kShortsPlayerKey, self.player, OBJC_ASSOCIATION_ASSIGN);
    linkShortItem(video.playerItem, video);
    applyShortQuality(video, [video selectableVideoFormats]);
}

%end

%hook YTSingleVideoController

- (void)setPlayerItem:(MLHAMPlayerItem *)item {
    %orig;
    if (objc_getAssociatedObject(self, &kShortsPlayerKey))
        linkShortItem(item, self);
}

- (void)playerItem:(id)item hasSelectableVideoFormats:(NSArray<MLFormat *> *)formats {
    %orig;
    if (objc_getAssociatedObject(self, &kShortsPlayerKey))
        applyShortQuality(self, formats);
}

%end

%end

%hook MLAVPlayer
- (void)streamSelectorHasSelectableVideoFormats:(NSArray <MLFormat *> *)formats {
    %orig;
    NSString *qualityLabel = getClosestQualityLabel(formats);
    if (qualityLabel) self.videoFormatConstraint = getConstraint(qualityLabel);
}
%end

%hook MLAVAssetPlayer
- (void)playerExternalPlaybackActiveDidChange:(NSDictionary *)change {
    %orig;
    BOOL multipleScreens = [UIScreen screens].count > 1;
    if (ymVidQuality_isExternal != multipleScreens) {
        ymVidQuality_isExternal = multipleScreens;
        MLAVPlayer *player = (MLAVPlayer *)self.delegate;
        NSString *qualityLabel = getClosestQualityLabel([player selectableVideoFormats]);
        if (qualityLabel) player.videoFormatConstraint = getConstraint(qualityLabel);
    }
}
%end

%hook YTSingleVideoController
%property (nonatomic, strong) MLHAMPlayerItem *ymAutoCaptionAppliedItem;
- (void)playerItem:(id)item availableCaptionTracksDidChange:(id)change {
    %orig;
    if (INTFORVAL(CaptionTrack) != 0) [self YouModAutoCaptions];
}
%new
- (void)YouModAutoCaptions {
    // Auto-apply once per video (keyed by the player item): repeated track
    // updates — or a manual "captions off" — must not be overridden.
    MLHAMPlayerItem *item = self.playerItem;
    if (item && self.ymAutoCaptionAppliedItem == item) return;
    NSArray *allTracks = self.availableCaptionTracks;
    if (!allTracks || allTracks.count == 0) return;
    self.ymAutoCaptionAppliedItem = item;
    MLInnerTubeCaptionTrack *currentTrack = self.activeCaptionTrack;

    if (INTFORVAL(CaptionTrack) == 1) {
        [item.captionController loadCaptionsWithTrack:nil selectionReason:0];
        return;
    }
    BOOL skipAutoGenerated = IS_ENABLED(DisablesCaptionTrack);
    MLInnerTubeCaptionTrack *matchedTrack = nil;
    // First preferred language with an acceptable track wins.
    for (NSString *lang in [YMLanguageStore codesForKey:CaptionTrackLangs]) {
        NSUInteger index = [allTracks indexOfObjectPassingTest:^BOOL(MLInnerTubeCaptionTrack *track, NSUInteger idx, BOOL *stop) {
            if (![track.languageCode isEqualToString:lang]) return NO;
            if (!skipAutoGenerated) return YES;
            NSString *vssid = track.VSSID;
            return !([vssid hasPrefix:@"a."] || [vssid hasPrefix:@"ta."] || [vssid hasPrefix:@"t."]);
        }];
        if (index != NSNotFound) {
            matchedTrack = allTracks[index];
            break;
        }
    }

    if (!matchedTrack && skipAutoGenerated) {
        [item.captionController loadCaptionsWithTrack:nil selectionReason:0];
        return;
    }
    if (matchedTrack && matchedTrack != currentTrack) [item setActiveCaptionTrack:matchedTrack selectionReason:2];
}
%end

%hook MLInnerTubeCaptionController
- (void)enableCaptionsIfAvailableWithReason:(long long)reason {
    if (INTFORVAL(CaptionTrack) == 1) return;
    %orig;
}
- (void)loadUserCaptionsWithSelectionReason:(long long)reason {
    if (INTFORVAL(CaptionTrack) == 1) return;
    %orig;
}
- (void)loadCaptionsWithDefaultOrFirstUserVisibleTrackWithSelectionReason:(long long)reason {
    if (INTFORVAL(CaptionTrack) == 1) return;
    %orig;
}
%end

// YTClassicVideoQuality (https://github.com/PoomSmart/YTClassicVideoQuality)
%group OldVideoQuality
%hook YTIMediaQualitySettingsHotConfig
%new(B@:)
- (BOOL)enableQuickMenuVideoQualitySettings { return NO; }
%end

%hook YTVideoQualitySwitchOriginalController
%property (retain, nonatomic) YTVideoQualitySwitchRedesignedController *redesignedController;
- (void)setUserSelectableFormats:(NSArray <MLFormat *> *)formats {
    if (self.redesignedController == nil) self.redesignedController = [[%c(YTVideoQualitySwitchRedesignedController) alloc] initWithServiceRegistryScope:nil parentResponder:nil];
    [self.redesignedController setValue:[self valueForKey:@"_video"] forKey:@"_video"];
    NSArray <MLFormat *> *newFormats = [self.redesignedController addRestrictedFormats:formats];
    %orig(newFormats);
}
- (void)dealloc {
    self.redesignedController = nil;
    %orig;
}
%end
%end

@implementation YouModPlayerGestures

+ (void)requireAncestorPansToFail:(UIView *)playerView gesture:(UIGestureRecognizer *)gesture {
    for (UIView *view = playerView.superview; view && ![view isKindOfClass:[UIWindow class]]; view = view.superview) {
        for (UIGestureRecognizer *other in view.gestureRecognizers) {
            if ([other isKindOfClass:[UIPanGestureRecognizer class]]) [other requireGestureRecognizerToFail:gesture];
        }
    }
}

+ (NSArray<UIGestureRecognizer *> *)gesturesAroundPlayer:(UIView *)playerView {
    NSMutableArray<UIGestureRecognizer *> *gestures = [NSMutableArray array];
    for (UIView *view = playerView; view && ![view isKindOfClass:[UIWindow class]]; view = view.superview) {
        [gestures addObjectsFromArray:view.gestureRecognizers];
    }
    NSMutableArray<UIView *> *queue = [playerView.subviews mutableCopy];
    while (queue.count) {
        UIView *view = queue.lastObject;
        [queue removeLastObject];
        [gestures addObjectsFromArray:view.gestureRecognizers];
        [queue addObjectsFromArray:view.subviews];
    }
    return gestures;
}

+ (void)suspendGesturesForHold:(YTPlayerViewController *)player hold:(UIGestureRecognizer *)hold {
    NSMutableArray<UIGestureRecognizer *> *suspended = [NSMutableArray array];
    for (UIGestureRecognizer *gesture in [YouModPlayerGestures gesturesAroundPlayer:player.playerView]) {
        if (gesture == hold || !gesture.enabled) continue;
        gesture.enabled = NO; // Disabling cancels any in-flight recognition.
        [suspended addObject:gesture];
    }
    player.YouModGesturesSuspendedByHold = suspended;
}

+ (void)restoreGesturesSuspendedByHold:(YTPlayerViewController *)player {
    for (UIGestureRecognizer *gesture in player.YouModGesturesSuspendedByHold) gesture.enabled = YES;
    player.YouModGesturesSuspendedByHold = nil;
}

+ (YTMainAppVideoPlayerOverlayView *)mainVideoOverlayForPlayer:(YTPlayerViewController *)player {
    YTMainAppVideoPlayerOverlayViewController *ovcon = [player activeVideoPlayerOverlay];
    return [ovcon videoPlayerOverlayView];
}

+ (BOOL)isRelatedVideosPanelEnabled:(YTPlayerViewController *)player {
    YTMainAppVideoPlayerOverlayView *ov = [YouModPlayerGestures mainVideoOverlayForPlayer:player];
    YTFullscreenEngagementOverlayView *fullov = [ov valueForKey:@"_fullscreenEngagementOverlayView"];
    if (fullov) {
        YTRelatedVideosView *relatedview = [fullov valueForKey:@"_relatedVideosView"];
        YTRelatedVideosViewController *relatedcon = [relatedview valueForKey:@"_delegate"];
        return [relatedcon isExpanded];
    }
    return NO;
}

+ (CGFloat)remainingOverlayWidth:(YTPlayerViewController *)player fullWidth:(CGFloat)fullWidth {
    YTMainAppVideoPlayerOverlayView *ov = [YouModPlayerGestures mainVideoOverlayForPlayer:player];
    YTEngagementPanelContainerView *engagecontainer = [ov valueForKey:@"_engagementPanelContainerView"];
    if (engagecontainer) {
        if (engagecontainer.engagementPanelState == 3) {
            UIView *mainpanel = nil;
            for (UIView *sub in engagecontainer.subviews) {
                if ([sub isKindOfClass:%c(UILayoutContainerView)]) {
                    mainpanel = sub;
                    break;
                }
            }
            if (mainpanel) {
                CGFloat panelWidth = mainpanel.bounds.size.width;
                if (panelWidth > 0 && panelWidth < fullWidth) {
                    CGFloat remainingWidth = fullWidth - panelWidth;
                    return remainingWidth;
                }
            }
        }
    }
    return fullWidth;
}

+ (UISlider *)volumeSlider {
    static MPVolumeView *volumeView;
    if (!volumeView) volumeView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-4000, -4000, 1, 1)];
    if (!volumeView.superview) {
        UIWindow *keyWindow = [YMHelpers keyWindow];
        if (keyWindow) {
            [keyWindow addSubview:volumeView];
            [volumeView layoutIfNeeded];
        }
    }
    for (UIView *v in volumeView.subviews)
        if ([v isKindOfClass:UISlider.class]) return (UISlider *)v;
    return nil;
}

@end

%hook YTWatchLayerViewController
// invoked when the player view controller is either created or destroyed
- (void)watchController:(YTWatchController *)watchController didSetPlayerViewController:(YTPlayerViewController *)playerViewController {
    if (playerViewController) {
        YTPlayerView *pv = playerViewController.playerView;
        if (!playerViewController.YouModPanGesture && (IS_ENABLED(GestureControls) || IS_ENABLED(SeekOnOverlay))) {
            playerViewController.YouModPanGesture = [[UIPanGestureRecognizer alloc] initWithTarget:playerViewController action:@selector(YouModHandlePanGesture:)];
            playerViewController.YouModPanGesture.delegate = playerViewController;
            [pv addGestureRecognizer:playerViewController.YouModPanGesture];
            UIPanGestureRecognizer *pan = playerViewController.YouModPanGesture;
            dispatch_async(dispatch_get_main_queue(), ^{
                [YouModPlayerGestures requireAncestorPansToFail:pv gesture:pan];
            });
        }
        if (!playerViewController.YouModTapGesture && IS_ENABLED(PauseTwoFingers)) {
            playerViewController.YouModTapGesture = [[UITapGestureRecognizer alloc] initWithTarget:playerViewController action:@selector(YouModHandleTapGesture:)];
            playerViewController.YouModTapGesture.numberOfTouchesRequired = 2;
            playerViewController.YouModTapGesture.delegate = playerViewController;
            [pv addGestureRecognizer:playerViewController.YouModTapGesture];
        }
    }
    %orig;
}
%end

// YouTube's own long-press ("Speedmaster") drives hold-to-speed — its activation
// flow (isSpeedmasterActivated etc.) runs untouched via %orig; only the speed and
// the dialog (toast) are ours. Player VC = parentResponder.parentViewController.
static BOOL sYMHoldSpeedActive = NO;

%hook YTSpeedmasterController
- (void)speedmasterDidLongPressWithRecognizer:(UILongPressGestureRecognizer *)recognizer {
    if (IS_ENABLED(HoldToSpeedEnabled) && !IS_ENABLED(DisablesLongHold)) {
        UIViewController *host = (UIViewController *)self.parentResponder;
        YTPlayerViewController *player = (YTPlayerViewController *)host.parentViewController;
        [player YouModHoldToSpeed:recognizer];
    } else %orig;
}
%end

%hook YTPlayerViewController
%property (nonatomic, retain) UIPanGestureRecognizer *YouModPanGesture;
%property (nonatomic, retain) UITapGestureRecognizer *YouModTapGesture;
%property (nonatomic, retain) UILabel *YouModGestureHUD;
%property (nonatomic, strong) UIView *YouModSpeedToastView;
%property (nonatomic, strong) UILabel *YouModSpeedToastLabel;
%property (nonatomic, strong) NSArray *YouModGesturesSuspendedByHold;
%new
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == self.YouModPanGesture) {
        if (sYMHoldSpeedActive) {
            return NO;
        }

        if ([YouModPlayerGestures isRelatedVideosPanelEnabled:self]) return NO;          

        UIPanGestureRecognizer *panGesture = (UIPanGestureRecognizer *)gestureRecognizer;
        CGPoint startLocation = [panGesture locationInView:self.view];
        CGPoint velocity = [panGesture velocityInView:self.view];
        CGFloat activeWidth = [YouModPlayerGestures remainingOverlayWidth:self fullWidth:self.view.bounds.size.width];
        
        if (startLocation.x > activeWidth) return NO;

        BOOL isHorizontal = fabs(velocity.x) > fabs(velocity.y);

        if (isHorizontal) {
            YTMainAppVideoPlayerOverlayView *ov = [YouModPlayerGestures mainVideoOverlayForPlayer:self];
            YTVideoFreeZoomOverlayView *vidfreeov = ov.videoFreeZoomOverlayView;
            YTVideoFreeZoomOverlayController *vidfreecon = [vidfreeov valueForKey:@"_delegate"];
            return IS_ENABLED(SeekOnOverlay) && vidfreecon.state != 4;
        } else {
            if (!IS_ENABLED(GestureControls)) return NO;

            float areaPercent = 0.15;
            int areaSetting = INTFORVAL(GestureActivationArea);
            if (areaSetting == 0) areaPercent = 0.10;
            else if (areaSetting == 2) areaPercent = 0.20;
            else if (areaSetting == 3) areaPercent = 0.25;
            else if (areaSetting == 4) areaPercent = 0.30;
            else if (areaSetting == 5) areaPercent = 0.35;
            else if (areaSetting == 6) areaPercent = 0.40;
            else if (areaSetting == 7) areaPercent = 0.45;
            else if (areaSetting == 8) areaPercent = 0.50;

            int leftAction = [[NSUserDefaults standardUserDefaults] objectForKey:LeftSideGesture] ? INTFORVAL(LeftSideGesture) : 1;
            int rightAction = [[NSUserDefaults standardUserDefaults] objectForKey:RightSideGesture] ? INTFORVAL(RightSideGesture) : 2;

            if (startLocation.x > activeWidth * areaPercent && startLocation.x < activeWidth * (1.0 - areaPercent)) return NO;
            if (startLocation.x <= activeWidth * areaPercent && leftAction == 0) return NO;
            if (startLocation.x >= activeWidth * (1.0 - areaPercent) && rightAction == 0) return NO;

            return YES;
        }
    }
    return YES;
}
#pragma mark - Fake brightness

// Dim below the system brightness floor (issue #225): a black overlay over the
// app whose opacity grows past zero brightness. Virtual brightness
// vb = system brightness - dim spans [-maxDim, 1]; the gesture slides vb and the
// pair is decoded on every change, so sliding up burns off the dim before the
// system brightness rises again.
static UIWindow *YMFakeDimWindowHandle;
static UIView *YMFakeDimView;

static UIWindow *YMFakeDimWindow(void) {
    if (!YMFakeDimWindowHandle) {
        UIWindowScene *scene = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
        }
        if (!scene) return nil;
        UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
        window.windowLevel = UIWindowLevelStatusBar + 100;
        window.userInteractionEnabled = NO;
        window.backgroundColor = [UIColor clearColor];
        // The dim lives in its own subview so anything else hosted on this
        // window (the gesture HUD) is never faded together with it.
        UIView *dimView = [[UIView alloc] initWithFrame:window.bounds];
        dimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        dimView.backgroundColor = [UIColor blackColor];
        dimView.alpha = 0;
        [window addSubview:dimView];
        window.hidden = NO;
        YMFakeDimView = dimView;
        YMFakeDimWindowHandle = window;
    }
    return YMFakeDimWindowHandle;
}

// Current dim level, the in-memory truth between gestures.
static float YMFakeDimCurrent = 0.0f;

static float YMFakeDimMax(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults objectForKey:FakeBrightnessMaxOpacity]) return 0.7f;
    return (float)fmin(fmax([defaults doubleForKey:FakeBrightnessMaxOpacity], 0.1), 0.9);
}

static void YMFakeDimApply(float alpha) {
    YMFakeDimCurrent = alpha;
    if (YMFakeDimWindow()) YMFakeDimView.alpha = alpha;
}

%new
- (void)YouModHandlePanGesture:(UIPanGestureRecognizer *)panGestureRecognizer {
    // 0 = None, 1 = Vertical (Bright/Vol/Speed), 2 = Horizontal (Scrub)
    static int currentPanMode = 0; 
    
    static float initialVolume;
    static float initialBrightness;
    static float initialDim;
    static float initialSpeed;
    static int controlType = 0;
    static CGFloat deadzoneStartingTranslation;
    static CGFloat sensitivityFactor = 1.0;

    YTMainAppVideoPlayerOverlayViewController *ovcon = [self activeVideoPlayerOverlay];

    if (IS_ENABLED(GestureHUD)) {
        if (!self.YouModGestureHUD) {
            self.YouModGestureHUD = [[UILabel alloc] initWithFrame:CGRectZero];
            self.YouModGestureHUD.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.5];
            self.YouModGestureHUD.textColor = [UIColor colorWithWhite:1.0 alpha:0.75];
            self.YouModGestureHUD.tintColor = [UIColor colorWithWhite:1.0 alpha:0.75];
            self.YouModGestureHUD.textAlignment = NSTextAlignmentCenter;
            self.YouModGestureHUD.layer.masksToBounds = YES;
            self.YouModGestureHUD.alpha = 0.0;
            [self.view addSubview:self.YouModGestureHUD];
        }
    }

    if (panGestureRecognizer.state == UIGestureRecognizerStateBegan) {
        CGPoint velocity = [panGestureRecognizer velocityInView:self.view];
        BOOL isHorizontal = fabs(velocity.x) > fabs(velocity.y);

        if (isHorizontal && IS_ENABLED(SeekOnOverlay)) {
            currentPanMode = 2;
        } else if (!isHorizontal && IS_ENABLED(GestureControls)) {
            currentPanMode = 1;
        }

        if (currentPanMode == 2) {
            YTMainAppVideoPlayerOverlayView *ovview = [ovcon videoPlayerOverlayView];
            YTInlinePlayerBarContainerView *wth = ovview.playerBar;
            YTPlayerBarController *playerbarcon = [wth valueForKey:@"_delegate"];
            [playerbarcon didScrub:panGestureRecognizer];
        } else if (currentPanMode == 1) {
            CGPoint startLocation = [panGestureRecognizer locationInView:self.view];
            CGFloat activeWidth = [YouModPlayerGestures remainingOverlayWidth:self fullWidth:self.view.bounds.size.width];

            float areaPercent = 0.15;
            int areaSetting = INTFORVAL(GestureActivationArea);
            if (areaSetting == 0) areaPercent = 0.10;
            else if (areaSetting == 2) areaPercent = 0.20;
            else if (areaSetting == 3) areaPercent = 0.25;
            else if (areaSetting == 4) areaPercent = 0.30;
            else if (areaSetting == 5) areaPercent = 0.35;
            else if (areaSetting == 6) areaPercent = 0.40;
            else if (areaSetting == 7) areaPercent = 0.45;
            else if (areaSetting == 8) areaPercent = 0.50;

            int leftAction = [[NSUserDefaults standardUserDefaults] objectForKey:LeftSideGesture] ? INTFORVAL(LeftSideGesture) : 1;
            int rightAction = [[NSUserDefaults standardUserDefaults] objectForKey:RightSideGesture] ? INTFORVAL(RightSideGesture) : 2;

            if (startLocation.x <= activeWidth * areaPercent) {
                controlType = leftAction; 
            } else if (startLocation.x >= activeWidth * (1.0 - areaPercent)) {
                controlType = rightAction;
            } else {
                controlType = 0;
            }
            
            deadzoneStartingTranslation = [panGestureRecognizer translationInView:self.view].y;
            
            if (controlType == 1) {
                initialBrightness = [UIScreen mainScreen].brightness;
                if (IS_ENABLED(FakeBrightness)) {
                    initialDim = YMFakeDimCurrent;
                } else {
                    // Feature off: legacy behavior, and clear any dim left over.
                    initialDim = 0.0f;
                    if (YMFakeDimCurrent > 0.0f) YMFakeDimApply(0.0f);
                }
            }
            else if (controlType == 2) initialVolume = [[AVAudioSession sharedInstance] outputVolume];
            else if (controlType == 3) initialSpeed = [ovcon currentPlaybackRate];

            if (IS_ENABLED(GestureHUD) && controlType != 0) {
                int sizeSetting = [[NSUserDefaults standardUserDefaults] objectForKey:GestureHUDSize] ? (int)[[NSUserDefaults standardUserDefaults] integerForKey:GestureHUDSize] : 1;
                CGFloat fontSize = 14.0 + (sizeSetting * 2.0);
                CGFloat hudWidth = 74.0 + (sizeSetting * 10.0);
                CGFloat hudHeight = 30.0 + (sizeSetting * 4.0);
                
                self.YouModGestureHUD.frame = CGRectMake(0, 0, hudWidth, hudHeight);
                self.YouModGestureHUD.layer.cornerRadius = hudHeight / 2.0;
                self.YouModGestureHUD.font = [UIFont boldSystemFontOfSize:fontSize];

                int posSetting = [[NSUserDefaults standardUserDefaults] objectForKey:GestureHUDPosition] ? (int)[[NSUserDefaults standardUserDefaults] integerForKey:GestureHUDPosition] : 0;
                CGFloat viewHeight = self.view.bounds.size.height;
                CGFloat centerY = viewHeight / 6.0;
                if (posSetting == 1) centerY = viewHeight / 2.0;
                else if (posSetting == 2) centerY = viewHeight * 5.0 / 6.0;

                // Keep the HUD readable above the fake-brightness dim layer.
                if (controlType == 1 && IS_ENABLED(FakeBrightness)) {
                    UIWindow *dimWindow = YMFakeDimWindow();
                    if (dimWindow) [dimWindow addSubview:self.YouModGestureHUD];
                } else if (self.YouModGestureHUD.superview != self.view) {
                    [self.view addSubview:self.YouModGestureHUD];
                }
                [self.YouModGestureHUD.superview bringSubviewToFront:self.YouModGestureHUD];
                self.YouModGestureHUD.center = CGPointMake(activeWidth / 2, centerY);
            }
        }
    }

    if (panGestureRecognizer.state == UIGestureRecognizerStateChanged) {
        if (currentPanMode == 2) {
            YTMainAppVideoPlayerOverlayView *ovview = [ovcon videoPlayerOverlayView];
            YTInlinePlayerBarContainerView *wth = ovview.playerBar;
            YTPlayerBarController *playerbarcon = [wth valueForKey:@"_delegate"];
            [playerbarcon didScrub:panGestureRecognizer];
        } else if (currentPanMode == 1 && controlType != 0) {
            CGPoint translation = [panGestureRecognizer translationInView:self.view];
            CGFloat adjustedTranslation = translation.y - deadzoneStartingTranslation;
            float delta = (-adjustedTranslation / self.view.bounds.size.height) * sensitivityFactor;
            
            NSString *symbolName = nil;
            NSString *percentString = nil;

            if (controlType == 1) {
                float maxDim = IS_ENABLED(FakeBrightness) ? YMFakeDimMax() : 0.0f;
                // Slide the virtual brightness; decode the (brightness, dim) pair.
                float vb = fmaxf(fminf(initialBrightness - initialDim + delta, 1.0), -maxDim);
                float newBrightness = fmaxf(vb, 0.0f);
                float newDim = fmaxf(-vb, 0.0f);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[UIScreen mainScreen] setBrightness:newBrightness];
                    if (IS_ENABLED(FakeBrightness)) YMFakeDimApply(newDim);
                });
                
                if (newBrightness <= 0.5f || newDim > 0.0f) {
                    symbolName = @"sun.min.fill";
                } else {
                    symbolName = @"sun.max.fill";
                }
                
                if (maxDim > 0.01f) {
                    // -100% at full dim, 0% at the brightness floor, +100% at full brightness.
                    int percent = vb >= 0.0f ? (int)(vb * 100) : (int)(vb / maxDim * 100);
                    percentString = [NSString stringWithFormat:@" %d%%", percent];
                } else {
                    percentString = [NSString stringWithFormat:@" %d%%", (int)(newBrightness * 100)];
                }
            } else if (controlType == 2) {
                float newVolume = fmaxf(fminf(initialVolume + delta, 1.0), 0.0);
                UISlider *volumeSlider = [YouModPlayerGestures volumeSlider];
                if (volumeSlider) dispatch_async(dispatch_get_main_queue(), ^{
                    volumeSlider.value = newVolume;
                });
                
                if (newVolume == 0.0f) {
                    symbolName = @"speaker.slash.fill";
                } else if (newVolume <= 0.25f) {
                    symbolName = @"speaker.fill";
                } else if (newVolume <= 0.50f) {
                    symbolName = @"speaker.wave.1.fill";
                } else if (newVolume <= 0.75f) {
                    symbolName = @"speaker.wave.2.fill";
                } else {
                    symbolName = @"speaker.wave.3.fill";
                }
                
                percentString = [NSString stringWithFormat:@" %d%%", (int)(newVolume * 100)];
            } else if (controlType == 3) {
                float speedSensitivity = 8.0; 
                float speedDelta = (-adjustedTranslation / self.view.bounds.size.height) * speedSensitivity;
                float rawSpeed = initialSpeed + speedDelta;
                float clampedSpeed = fmaxf(fminf(rawSpeed, 10.0), 0.25);
                float steppedSpeed = roundf(clampedSpeed * 4.0) / 4.0;

                static float lastUpdatedSpeed = 0;
                if (steppedSpeed != lastUpdatedSpeed) {
                    [self setPlaybackRate:steppedSpeed];
                    lastUpdatedSpeed = steppedSpeed;
                }
                
                if (steppedSpeed < 1.0f) {
                    symbolName = @"tortoise.fill";
                } else if (steppedSpeed == 1.0f) {
                    symbolName = @"speedometer";
                } else if (steppedSpeed <= 5.0f) {
                    symbolName = @"hare.fill";
                } else {
                    symbolName = @"bolt.fill";
                }
                
                percentString = [NSString stringWithFormat:@" %.2fx", steppedSpeed];
            }

            if (IS_ENABLED(GestureHUD) && symbolName) {
                NSTextAttachment *attachment = [[NSTextAttachment alloc] init];
                UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:self.YouModGestureHUD.font.pointSize - 1];
                UIImage *icon = [UIImage systemImageNamed:symbolName withConfiguration:config];
                attachment.image = [icon imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
                CGFloat iconY = (self.YouModGestureHUD.font.capHeight - attachment.image.size.height) / 2.0;
                attachment.bounds = CGRectMake(0, iconY, attachment.image.size.width, attachment.image.size.height);
                NSMutableAttributedString *attributedString = [[NSMutableAttributedString alloc] initWithAttributedString:[NSAttributedString attributedStringWithAttachment:attachment]];
                NSAttributedString *textString = [[NSAttributedString alloc] initWithString:percentString attributes:@{NSFontAttributeName: self.YouModGestureHUD.font, NSForegroundColorAttributeName: self.YouModGestureHUD.textColor}];
                [attributedString appendAttributedString:textString];
                self.YouModGestureHUD.attributedText = attributedString;
                self.YouModGestureHUD.alpha = 1.0;
            }
        }
    } 
    
    if (panGestureRecognizer.state == UIGestureRecognizerStateEnded || panGestureRecognizer.state == UIGestureRecognizerStateCancelled || panGestureRecognizer.state == UIGestureRecognizerStateFailed) {
        if (currentPanMode == 2) {
            YTMainAppVideoPlayerOverlayView *ovview = [ovcon videoPlayerOverlayView];
            YTInlinePlayerBarContainerView *wth = ovview.playerBar;
            YTPlayerBarController *playerbarcon = [wth valueForKey:@"_delegate"];
            [playerbarcon didScrub:panGestureRecognizer];
        } else if (currentPanMode == 1) {
            if (controlType == 1 && IS_ENABLED(FakeBrightness)) {
                // Persist the dim so it survives relaunches like real brightness.
                [[NSUserDefaults standardUserDefaults] setDouble:YMFakeDimCurrent forKey:FakeBrightnessAlpha];
            }
            if (IS_ENABLED(GestureHUD)) {
                [UIView animateWithDuration:0.3 delay:0.5 options:UIViewAnimationOptionCurveEaseOut animations:^{
                    self.YouModGestureHUD.alpha = 0.0;
                } completion:nil];
            }
        }
        currentPanMode = 0;
        controlType = 0;
    }
}
%new
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // Only player-internal pans must fail first; ancestor page-scroll pans are
    // handled by requireAncestorPansToFail:gesture:, so vertical swipes aren't blocked.
    if (gestureRecognizer == self.YouModPanGesture && [otherGestureRecognizer isKindOfClass:[UIPanGestureRecognizer class]] && [otherGestureRecognizer.view isDescendantOfView:self.playerView]) {
        return YES;
    }
    return NO;
}
%new
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    if (gestureRecognizer == self.YouModPanGesture) return NO;
    return YES;
}
// Pause using Two fingers
%new
- (void)YouModHandleTapGesture:(UITapGestureRecognizer *)tapGestureRecognizer {
    if ([YouModPlayerGestures isRelatedVideosPanelEnabled:self]) return;  

    CGPoint startLocation = [tapGestureRecognizer locationInView:self.view];
    CGFloat remainingWidth = [YouModPlayerGestures remainingOverlayWidth:self fullWidth:self.view.bounds.size.width];
    if (startLocation.x > remainingWidth) return;

    if (tapGestureRecognizer.state == UIGestureRecognizerStateEnded) {
        NSInteger state = self.playerState;
        if (state == 3) {
            [self pause];
        } else if (state == 4) {
            [self play];
        } else if (self.isPlaybackFinished) {
            [self didPressReplay];
        }
    }
}
%new
- (void)YouModSetAutoSpeed {
    if (sYMHoldSpeedActive) {
        return;
    }
    if (IS_ENABLED(GlobalSpeedLocked)) {
        if (IS_ENABLED(HoldToSpeedEnabled)) {
            CGFloat speed = [YouModPlaybackSpeed configuredHoldToSpeedRate];
            [self setPlaybackRate:speed];
            return;
        }
        CGFloat savedNormal = FLOAT_FOR_KEY(GlobalSavedNormalRate);
        if (savedNormal >= 0.25) [self setPlaybackRate:savedNormal];
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:GlobalSpeedLocked];
    }
    NSInteger speedIndex = [self.parentViewController isKindOfClass:%c(YTShortsPlayerViewController)] 
                            || [self.parentViewController isKindOfClass:%c(YTReelContainerViewController)] ? INTFORVAL(ShortsAutoSpeedIndex) : INTFORVAL(AutoSpeedIndex);
    if (speedIndex == 0) return;
    NSArray *speedLabels = @[@0.01, @0.25, @0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0, @3.0, @4.0, @5.0];
    [self setPlaybackRate:[speedLabels[speedIndex] floatValue]];
}
- (void)setMuted:(BOOL)muted { 
    if ([self.activeVideoPlayerOverlay isKindOfClass:%c(YTMainAppVideoPlayerOverlayViewController)]
        && YMIsOverlayButtonEnabled(@"mute.video")) muted = IS_ENABLED(KeepMutedKey);
    %orig(muted);
}
%new
- (void)YouModAutoCaptions {
    // Kept for legacy callers (Shorts.x); the exact hook lives on
    // YTSingleVideoController playerItem:availableCaptionTracksDidChange:.
    if (INTFORVAL(CaptionTrack) != 0) [self.activeVideo YouModAutoCaptions];
}
%new
- (void)YouModHideSpeedToast {
    [UIView animateWithDuration:0.2 animations:^{
        self.YouModSpeedToastView.alpha = 0.0;
    }];
}
%new
- (void)YouModShowSpeedToast:(CGFloat)speed isLocked:(BOOL)isLocked {
    UIColor *themeTextColor = [UIColor labelColor];
    UIColor *toastBgColor = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traitCollection) {
        return (traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) ? 
            [UIColor colorWithWhite:0.1 alpha:0.95] : [UIColor colorWithWhite:0.95 alpha:0.95];
    }];

    if (!self.YouModSpeedToastView) {
        self.YouModSpeedToastView = [[UIView alloc] init];
        self.YouModSpeedToastView.clipsToBounds = YES;
        self.YouModSpeedToastView.alpha = 0.0;

        self.YouModSpeedToastLabel = [[UILabel alloc] init];
        self.YouModSpeedToastLabel.textAlignment = NSTextAlignmentCenter;
        self.YouModSpeedToastLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        self.YouModSpeedToastLabel.numberOfLines = 2;
        [self.YouModSpeedToastView addSubview:self.YouModSpeedToastLabel];
        
        [self.playerView addSubview:self.YouModSpeedToastView];
    }
    
    self.YouModSpeedToastView.backgroundColor = toastBgColor;
    self.YouModSpeedToastLabel.textColor = themeTextColor;

    NSTextAttachment *topAttachment = [[NSTextAttachment alloc] init];
    topAttachment.image = [[UIImage systemImageNamed:@"hare.fill"] imageWithTintColor:themeTextColor];
    topAttachment.bounds = CGRectMake(0, -2, 14, 14);
    
    NSTextAttachment *lockAttachment = nil;
    if (IS_ENABLED(LockSpeed)) {
        lockAttachment = [[NSTextAttachment alloc] init];
        NSString *lockIconName = isLocked ? @"lock.fill" : @"lock.open.fill";
        lockAttachment.image = [[UIImage systemImageNamed:lockIconName] imageWithTintColor:themeTextColor];
        lockAttachment.bounds = CGRectMake(0, -1, 12, 12);
    }
    
    NSMutableParagraphStyle *paragraphStyle = [[NSMutableParagraphStyle alloc] init];
    paragraphStyle.alignment = NSTextAlignmentCenter;
    paragraphStyle.lineSpacing = 3.0;

    NSMutableAttributedString *attrString = [[NSMutableAttributedString alloc] initWithString:[NSString stringWithFormat:@" %@\n", LOC(@"PLAYBACK_SPEED")]];
    
    if (topAttachment.image) {
        NSAttributedString *topIconString = [NSAttributedString attributedStringWithAttachment:topAttachment];
        [attrString insertAttributedString:topIconString atIndex:0];
    }
    
    if (lockAttachment && lockAttachment.image) {
        NSAttributedString *lockIconString = [NSAttributedString attributedStringWithAttachment:lockAttachment];
        [attrString appendAttributedString:lockIconString];
        [attrString appendAttributedString:[[NSAttributedString alloc] initWithString:@" "]];
    }
    
    NSAttributedString *speedText = [[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"%gx", speed]];
    [attrString appendAttributedString:speedText];
    [attrString addAttribute:NSParagraphStyleAttributeName value:paragraphStyle range:NSMakeRange(0, attrString.length)];
    
    self.YouModSpeedToastLabel.attributedText = attrString;

    CGFloat activeWidth = [YouModPlayerGestures remainingOverlayWidth:self fullWidth:self.playerView.bounds.size.width];
    CGFloat maxAvailableWidth = activeWidth * 0.8;
    CGSize maxLabelSize = CGSizeMake(maxAvailableWidth, CGFLOAT_MAX);
    
    CGRect boundingBox = [attrString boundingRectWithSize:maxLabelSize 
                                                  options:(NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading) 
                                                  context:nil];
    CGSize textSize = CGSizeMake(ceilf(boundingBox.size.width), ceilf(boundingBox.size.height));
    
    CGFloat paddingY = 16.0;
    CGFloat toastHeight = textSize.height + paddingY;
    
    // Pad horizontally so text sits inside the pill's flat region (radius = toastHeight / 2)
    CGFloat paddingX = toastHeight + 24.0;
    CGFloat calculatedWidth = textSize.width + paddingX;
    CGFloat toastWidth = fminf(fmaxf(calculatedWidth, toastHeight * 2.2), maxAvailableWidth + 24.0);
    
    self.YouModSpeedToastView.frame = CGRectMake(0, 0, toastWidth, toastHeight);
    self.YouModSpeedToastView.layer.cornerRadius = toastHeight / 2.0;
    self.YouModSpeedToastLabel.frame = self.YouModSpeedToastView.bounds;

    self.YouModSpeedToastView.center = CGPointMake(activeWidth / 2.0, 36.0);
    self.YouModSpeedToastView.layer.zPosition = 999;
    [self.playerView bringSubviewToFront:self.YouModSpeedToastView];

    [UIView animateWithDuration:0.2 animations:^{
        self.YouModSpeedToastView.alpha = 1.0;
    }];
}
%new
- (void)YouModHoldToSpeed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled || gesture.state == UIGestureRecognizerStateFailed) {
        [YouModPlayerGestures restoreGesturesSuspendedByHold:self];
    }
    if (!IS_ENABLED(HoldToSpeedEnabled) || IS_ENABLED(DisablesLongHold)) return;
    if ([YouModPlayerGestures isRelatedVideosPanelEnabled:self]) return;

    CGPoint touchLocation = [gesture locationInView:self.view];
    CGFloat activeWidth = [YouModPlayerGestures remainingOverlayWidth:self fullWidth:self.view.bounds.size.width];
    if (touchLocation.x > activeWidth) return;

    CGFloat speed = [YouModPlaybackSpeed configuredHoldToSpeedRate];
    
    static CGPoint startLocation;
    static BOOL initialLockState;
    static BOOL isPendingToggle;

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    if (gesture.state == UIGestureRecognizerStateBegan) {
        if (self.playerState != 3) return;
        YTMainAppVideoPlayerOverlayViewController *con = [self activeVideoPlayerOverlay];
        CGFloat currentRate = [con currentPlaybackRate];
        CGFloat savedNormal = FLOAT_FOR_KEY(GlobalSavedNormalRate);
        
        if (savedNormal <= 0) {
            savedNormal = (currentRate > 0) ? currentRate : 1.0;
            [defaults setFloat:savedNormal forKey:GlobalSavedNormalRate];
            [defaults setBool:NO forKey:GlobalSpeedLocked];
        }

        initialLockState = IS_ENABLED(GlobalSpeedLocked);
        isPendingToggle = NO;
        startLocation = [gesture locationInView:self.playerView];
        
        if (!initialLockState) {
            if (currentRate != speed) {
                savedNormal = (currentRate > 0) ? currentRate : 1.0;
                [defaults setFloat:savedNormal forKey:GlobalSavedNormalRate];
            }
            [self setPlaybackRate:speed];
            [self YouModShowSpeedToast:speed isLocked:NO];
        } else {
            [self setPlaybackRate:speed];
            [self YouModShowSpeedToast:speed isLocked:YES];
        }
        sYMHoldSpeedActive = YES;
        [YouModPlayerGestures suspendGesturesForHold:self hold:gesture];
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        if (!sYMHoldSpeedActive || !IS_ENABLED(LockSpeed)) return;
        
        CGPoint currentLocation = [gesture locationInView:self.playerView];
        CGFloat dragDistanceY = currentLocation.y - startLocation.y;
        
        BOOL stateChanged = NO;
        
        if (!isPendingToggle && dragDistanceY > 40.0) {
            isPendingToggle = YES;
            stateChanged = YES;
        } else if (isPendingToggle && dragDistanceY < 20.0) {
            isPendingToggle = NO;
            stateChanged = YES;
        }
        
        if (stateChanged) {
            UIImpactFeedbackStyle feedbackStyle = isPendingToggle ? UIImpactFeedbackStyleMedium : UIImpactFeedbackStyleLight;
            UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:feedbackStyle];
            [feedback impactOccurred];

            BOOL previewLockState = initialLockState ? !isPendingToggle : isPendingToggle;
            
            if (previewLockState) {
                [self YouModShowSpeedToast:speed isLocked:YES];
            } else {
                CGFloat toastSpeed;
                if (initialLockState) {
                    CGFloat savedNormal = [defaults floatForKey:GlobalSavedNormalRate];
                    toastSpeed = (savedNormal >= 0.25) ? savedNormal : 1.0;
                } else {
                    toastSpeed = speed;
                }
                [self YouModShowSpeedToast:toastSpeed isLocked:NO];
            }
        }
    } else if (gesture.state == UIGestureRecognizerStateEnded || 
               gesture.state == UIGestureRecognizerStateCancelled || 
               gesture.state == UIGestureRecognizerStateFailed) {

        // If Began never ran, nothing was applied; touching the rate now would flash the speed on touch-up
        if (!sYMHoldSpeedActive) return;

        BOOL finalLockState = initialLockState;
        if (gesture.state == UIGestureRecognizerStateEnded || (gesture.state == UIGestureRecognizerStateCancelled && isPendingToggle)) {
            if (IS_ENABLED(LockSpeed) && isPendingToggle) {
                finalLockState = !initialLockState;
                [defaults setBool:finalLockState forKey:GlobalSpeedLocked];
            }
        }
        if (finalLockState) {
            [self setPlaybackRate:speed];
        } else {
            CGFloat savedNormal = [defaults floatForKey:GlobalSavedNormalRate];
            CGFloat targetRate = (savedNormal >= 0.25) ? savedNormal : 1.0;
            [self setPlaybackRate:targetRate];
        }
        isPendingToggle = NO;
        sYMHoldSpeedActive = NO;
        [self YouModHideSpeedToast];
    }
}
%new
- (void)YouModAutoDRCAudio {
    BOOL value = NO;
    if (INTFORVAL(AutoDRCAudioIndex) == 1) value = YES;
    [self setAudioDRCEnabled:value];
}
- (void)playbackController:(id)controller didActivateVideo:(id)video withPlaybackData:(id)data {
    %orig;
    if (INTFORVAL(AutoDRCAudioIndex) != 0) [self YouModAutoDRCAudio];
    if (INTFORVAL(AutoSpeedIndex) != 0) [self YouModSetAutoSpeed];
}
%end

void YouModRemoveFullscreenActionsButtons(YTELMViewController *controller) {
    _ASDisplayView *view = (_ASDisplayView *)controller.view.subviews[0];
    ASDisplayNode *node = view.keepalive_node;
    NSDictionary *buttonsList = @{
        @"id.video.like.button": @(IS_ENABLED(RemoveVideoLikeButton)),
        @"id.video.dislike.button": @(IS_ENABLED(RemoveVideoDislikeButton)),
        @"id.video.share.button": @(IS_ENABLED(RemoveVideoShareButton)),
        @"id.video.add_to.button": @(IS_ENABLED(RemoveVideoSaveButton)),
        @"clip_button.eml": @(IS_ENABLED(RemoveVideoClipButton)),
        @"id.video.remix.button": @(IS_ENABLED(RemoveVideoRemixButton)),
        @"id.ui.add_to.offline.button": @(IS_ENABLED(RemoveVideoDownloadButton)),
        @"id.player.chat.toggle.button" : @(IS_ENABLED(RemoveVideoLiveChatButton))
    };
    for (NSString *button in buttonsList) {
        if ([buttonsList[button] boolValue]) {
            for (UIView *sub in view.subviews) {
                if ([sub.accessibilityIdentifier isEqualToString:button]) {
                    [sub removeFromSuperview];
                    break;
                }
            }    
            BOOL found = NO;
            for (ASDisplayNode *child in node.yogaChildren) {
                for (id child2 in child.yogaChildren) {
                    if ([[child2 description] containsString:button]) {
                        [node removeYogaChild:child];
                        found = YES;
                        break;
                    }
                }
                if (found) break;
            }
        }
    }
    if (IS_ENABLED(HideRelatedVideos) && view.superview.subviews.count > 1) {
        int count = 0;
        for (UIView *sub in view.superview.subviews) {
            if (count == 0) {
                count++;
                continue;
            }
            sub.hidden = YES;
        }
    }
}

%hook YTMenuController
- (NSMutableArray <YTActionSheetAction *> *)actionsForRenderers:(NSMutableArray <YTIMenuItemSupportedRenderers *> *)renderers fromView:(UIView *)fromView entry:(id)entry shouldLogItems:(BOOL)shouldLogItems firstResponder:(YTMainAppVideoPlayerOverlayViewController *)firstResponder {
    NSMutableArray <YTActionSheetAction *> *actions = %orig;
    if (!IS_ENABLED(ExtraSpeed) && !IS_ENABLED(OldQualityPicker) && INTFORVAL(SleepTimerEntry) == 0) return actions;
    NSUInteger speedIndex = [renderers indexOfObjectPassingTest:^BOOL(YTIMenuItemSupportedRenderers *renderer, NSUInteger idx, BOOL *stop) {
        YTIMenuItemSupportedRenderersElementRendererCompatibilityOptionsExtension *extension = (YTIMenuItemSupportedRenderersElementRendererCompatibilityOptionsExtension *)[renderer.elementRenderer.compatibilityOptions messageForFieldNumber:396644439];
        BOOL isVideoSpeed = [extension.menuItemIdentifier isEqualToString:@"menu_item_playback_speed"];
        if (isVideoSpeed) *stop = YES;
        return isVideoSpeed;
    }];
    NSUInteger qualityIndex = [renderers indexOfObjectPassingTest:^BOOL(YTIMenuItemSupportedRenderers *renderer, NSUInteger idx, BOOL *stop) {
        YTIMenuItemSupportedRenderersElementRendererCompatibilityOptionsExtension *extension = (YTIMenuItemSupportedRenderersElementRendererCompatibilityOptionsExtension *)[renderer.elementRenderer.compatibilityOptions messageForFieldNumber:396644439];
        BOOL isVideoQuality = [extension.menuItemIdentifier isEqualToString:@"menu_item_video_quality"];
        if (isVideoQuality) *stop = YES;
        return isVideoQuality;
    }];
    NSUInteger sleepTimerIndex = [renderers indexOfObjectPassingTest:^BOOL(YTIMenuItemSupportedRenderers *renderer, NSUInteger idx, BOOL *stop) {
        YTIMenuItemSupportedRenderersElementRendererCompatibilityOptionsExtension *extension = (YTIMenuItemSupportedRenderersElementRendererCompatibilityOptionsExtension *)[renderer.elementRenderer.compatibilityOptions messageForFieldNumber:396644439];
        BOOL isSleepTimer = [extension.menuItemIdentifier isEqualToString:@"menu_item_sleep_timer"];
        if (isSleepTimer) *stop = YES;
        return isSleepTimer;
    }];
    if (speedIndex != NSNotFound && IS_ENABLED(ExtraSpeed)) {
        YTActionSheetAction *action = actions[speedIndex];
        action.handler = ^{
            [firstResponder didPressVarispeed:fromView];
        };
        UIView *elementView = [action.button valueForKey:@"_elementView"];
        elementView.userInteractionEnabled = NO;
    }
    if (qualityIndex != NSNotFound && IS_ENABLED(OldQualityPicker)) {
        YTActionSheetAction *action = actions[qualityIndex];
        action.handler = ^{
            [firstResponder didPressVideoQuality:fromView];
        };
        UIView *elementView = [action.button valueForKey:@"_elementView"];
        elementView.userInteractionEnabled = NO;
    }
    if (sleepTimerIndex != NSNotFound && INTFORVAL(SleepTimerEntry) != 0) [actions removeObjectAtIndex:sleepTimerIndex];
    return actions;
}
%end

%ctor {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        FakeBrightness: @YES,
        FakeBrightnessMaxOpacity: @0.7,
        FakeBrightnessAlpha: @0.0
    }];
    %init;
    // Shorts quality fix (YCQ); the reel player is absent on some YouTube builds.
    if (objc_getClass("YTReelPlayerViewController"))
        %init(ShortsFix);
    // Restore the fake-brightness dim once scenes are up (the window needs one).
    // Only when player gestures are enabled, otherwise the overlay stays on screen forever.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        float alpha = (float)[[NSUserDefaults standardUserDefaults] doubleForKey:FakeBrightnessAlpha];
        if (IS_ENABLED(GestureControls) && IS_ENABLED(FakeBrightness) && alpha > 0.001f) YMFakeDimApply(alpha);
    });
    YouModConfigureRemoteSkipCommands();
    if (INTFORVAL(WifiQualityIndex) != 0 || INTFORVAL(CellQualityIndex) != 0) {
        [YouModNetworkMonitor startMonitoring];
    }
    if (IS_ENABLED(OldQualityPicker)) {
        %init(OldVideoQuality);
    }
    if (IS_ENABLED(HoldToSpeedEnabled) || IS_ENABLED(ExtraSpeed) || IS_ENABLED(GestureControls) || INTFORVAL(AutoSpeedIndex) >= 9 || INTFORVAL(ShortsAutoSpeedIndex) >= 9) {
        %init(PlaybackRateLimit);
    }
    if (IS_ENABLED(ExtraSpeed) || IS_ENABLED(GestureControls) || INTFORVAL(AutoSpeedIndex) >= 9 || INTFORVAL(ShortsAutoSpeedIndex) >= 9) {
        %init(Speed);
    }
    if (IS_ENABLED(ForceMiniPlayer)) {
        %init(ForceMiniPlayer);
    }
}
