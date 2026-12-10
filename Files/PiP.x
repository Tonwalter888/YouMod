// PiP.x — native picture-in-picture for the player, adapted from PoomSmart's
// YouPiP (https://github.com/PoomSmart/YouPiP) to YouMod's overlay button and
// settings systems. Every class/selector/ivar was verified against the YouTube
// 20.21.6 (iOS 15) and 21.49.5 class dumps: PiP is enabled through the media hot
// config and playability status, starts only from the overlay button, is
// disabled in the miniplayer, and can cover non-backgroundable videos.
#import "Headers.h"

#pragma mark - State

static BOOL YMFromUser = NO;
static BOOL YMPiPDisabled = NO;
static BOOL YMSingleVideoLiveOverride = NO;

#pragma mark - Activation

// Prepares YouTube's PiP pipeline and starts the system PiP player. The chain
// covers the selector drift across YouTube versions (maybe*/canInvoke* exist on
// older builds; canEnable*/activatePiPController on 20.21.6 and 21.49.5).
static BOOL YMActivatePiPBase(YTPlayerPIPController *controller) {
    if (!controller) return NO;
    id <YTBackgroundabilityPolicy> backgroundability = [controller valueForKey:@"_backgroundabilityPolicy"];
    if (!backgroundability.playableInPiPByUserSettings) return NO;
    MLPIPController *pip = [controller valueForKey:@"_pipController"];
    if ([controller respondsToSelector:@selector(maybeEnablePictureInPicture)])
        [controller maybeEnablePictureInPicture];
    else if ([controller respondsToSelector:@selector(maybeInvokePictureInPicture)])
        [controller maybeInvokePictureInPicture];
    else {
        BOOL canPiP = [controller respondsToSelector:@selector(canEnablePictureInPicture)] && [controller canEnablePictureInPicture];
        if (!canPiP)
            canPiP = [controller respondsToSelector:@selector(canInvokePictureInPicture)] && [controller canInvokePictureInPicture];
        if (canPiP) {
            if ([pip respondsToSelector:@selector(activatePiPController)])
                [pip activatePiPController];
            else
                [pip startPictureInPicture];
        }
    }
    AVPictureInPictureController *avpip = [pip valueForKey:@"_pictureInPictureController"];
    if (avpip.pictureInPicturePossible) [avpip startPictureInPicture];
    return YES;
}

// Starts PiP for the tapped player's video.
static void YMActivatePiP(YTPlayerViewController *player) {
    YTLocalPlaybackController *playback = [player valueForKey:@"_playbackController"];
    if (![playback isKindOfClass:%c(YTLocalPlaybackController)]) {
        YouModShowPill(LOC(@"PIP_UNAVAILABLE"), NO);
        return;
    }
    YTPlayerPIPController *controller = [playback valueForKey:@"_playerPIPController"];
    if (!YMActivatePiPBase(controller)) YouModShowPill(LOC(@"PIP_UNAVAILABLE"), NO);
}

#pragma mark - Enabling PiP

%hook YTIIosMediaHotConfig

- (BOOL)enablePictureInPicture {
    return YES;
}

- (BOOL)enablePipForNonBackgroundableContent {
    return IS_ENABLED(NonBackgroundPip);
}

- (BOOL)enablePipForNonPremiumUsers {
    return YES;
}

%end

// Every video reports PiP capability.
%hook YTIPlayabilityStatus

- (BOOL)isPlayableInPictureInPicture {
    return YES;
}

- (BOOL)hasPictureInPicture {
    return YES;
}

%end

%hook YTHotConfig

- (BOOL)iosPlayerClientSharedConfigSkipPipToggleOnStateChange {
    return NO;
}

- (BOOL)iosPlayerClientSharedConfigOffsetPipControllerTimeRangeWithSbdlCurrentTime {
    return NO;
}

%end

// With "PiP button only" on (the default), PiP starts from the overlay button
// only: never by dismissing the app. YouTube passes an argument to
// appWillResignActive: on older builds and none on newer ones, so both selectors
// are hooked.
%hook YTPlayerPIPController

- (void)appWillResignActive:(id)arg {
    if (IS_ENABLED(PiPButtonOnly) && !YMFromUser) return;
    %orig;
}

- (void)appWillResignActive {
    if (IS_ENABLED(PiPButtonOnly) && !YMFromUser) return;
    %orig;
}

- (void)didStopPictureInPicture {
    YMFromUser = NO;
    %orig;
}

// Live videos: suppress YouTube's own live check while it decides PiP eligibility.
- (BOOL)canEnablePictureInPicture {
    YMSingleVideoLiveOverride = YES;
    BOOL value = %orig;
    YMSingleVideoLiveOverride = NO;
    return value;
}

- (BOOL)canInvokePictureInPicture {
    YMSingleVideoLiveOverride = YES;
    BOOL value = %orig;
    YMSingleVideoLiveOverride = NO;
    return value;
}

%end

%hook YTSingleVideo

- (BOOL)isLivePlayback {
    return YMSingleVideoLiveOverride ? NO : %orig;
}

%end

#pragma mark - Button-only startup

// MLPIPController is the concrete class on older YouTube and a protocol backed by
// MLPIPControllerImpl on newer ones; hook both and never auto-start PiP.
%hook MLPIPControllerImpl

- (void)activatePiPController {
    %orig;
    BOOL buttonOnly = IS_ENABLED(PiPButtonOnly);
    AVPictureInPictureController *avpip = [self valueForKey:@"_pictureInPictureController"];
    if (buttonOnly) avpip.canStartPictureInPictureAutomaticallyFromInline = NO;
    avpip.canStartAutomaticallyWhenEnteringBackground = !buttonOnly;
}

// Newer delegate signatures forward to YouTube's own playback helpers.
%new(B@:@)
- (BOOL)pictureInPictureControllerPlaybackPaused:(AVPictureInPictureController *)pictureInPictureController {
    return [self pictureInPictureControllerIsPlaybackPaused:pictureInPictureController];
}

%new(v@:@)
- (void)pictureInPictureControllerStartPlayback:(AVPictureInPictureController *)pictureInPictureController {
    [self pictureInPictureControllerStartPlayback];
}

%new(v@:@)
- (void)pictureInPictureControllerStopPlayback:(AVPictureInPictureController *)pictureInPictureController {
    [self pictureInPictureControllerStopPlayback];
}

%end

%hook MLPIPController

- (void)activatePiPController {
    %orig;
    BOOL buttonOnly = IS_ENABLED(PiPButtonOnly);
    AVPictureInPictureController *avpip = [self valueForKey:@"_pictureInPictureController"];
    if (buttonOnly) avpip.canStartPictureInPictureAutomaticallyFromInline = NO;
    avpip.canStartAutomaticallyWhenEnteringBackground = !buttonOnly;
}

%new(B@:@)
- (BOOL)pictureInPictureControllerPlaybackPaused:(AVPictureInPictureController *)pictureInPictureController {
    return [self pictureInPictureControllerIsPlaybackPaused:pictureInPictureController];
}

%new(v@:@)
- (void)pictureInPictureControllerStartPlayback:(AVPictureInPictureController *)pictureInPictureController {
    [self pictureInPictureControllerStartPlayback];
}

%new(v@:@)
- (void)pictureInPictureControllerStopPlayback:(AVPictureInPictureController *)pictureInPictureController {
    [self pictureInPictureControllerStopPlayback];
}

%end

#pragma mark - Miniplayer

%hook YTSingleVideoController

- (void)playerStatusDidChange:(YTPlayerStatus *)playerStatus {
    %orig;
    YMPiPDisabled = IS_ENABLED(DisablePipMiniplayer) && playerStatus.visibility == 1;
}

%end

%hook AVPictureInPicturePlatformAdapter

- (BOOL)isSystemPictureInPicturePossible {
    return YMPiPDisabled ? NO : %orig;
}

%end

#pragma mark - Settings rows

NSArray<YMSettingsItem *> *YMPiPSettingsItems(void) {
    return @[
        YMToggle(LOC(@"ENABLE_PIP"), LOC(@"ENABLE_PIP_DESC"), EnablePiP),
        [YMToggle(LOC(@"PIP_BUTTON_ONLY"), LOC(@"PIP_BUTTON_ONLY_DESC"), PiPButtonOnly) visibleWhenBoolKey:EnablePiP],
        [YMToggle(LOC(@"DISABLES_PIP_MINIPLAYER"), LOC(@"DISABLES_PIP_MINIPLAYER_DESC"), DisablePipMiniplayer) visibleWhenBoolKey:EnablePiP],
        [YMToggle(LOC(@"NONBACKGROUND_PIP"), LOC(@"NONBACKGROUND_PIP_DESC"), NonBackgroundPip) visibleWhenBoolKey:EnablePiP],
    ];
}

#pragma mark - Constructor

%ctor {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        EnablePiP: @YES,
        DisablePipMiniplayer: @YES,
        NonBackgroundPip: @YES
    }];
    YMOverlayButtonSpec *pipButton = [[YMOverlayButtonSpec alloc] init];
    pipButton.identifier = @"pip.video";
    pipButton.symbolName = @"pip";
    pipButton.settingsSymbolName = @"pip";
    pipButton.displayName = LOC(@"PIP_BUTTON");
    pipButton.sortOrder = 1000;
    pipButton.isVisible = ^BOOL(YTPlayerViewController *player) {
        return IS_ENABLED(EnablePiP) && YMIsOverlayButtonEnabled(@"pip.video");
    };
    pipButton.onTap = ^(YTPlayerViewController *player, YTQTMButton *button) {
        if (!player) return;
        YMFromUser = YES;
        YMActivatePiP(player);
    };
    YMRegisterOverlayButton(pipButton);
    if (!IS_ENABLED(EnablePiP)) return;
    %init;
}