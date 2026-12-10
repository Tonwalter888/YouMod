#import "Headers.h"

static NSArray <MLFormat *> *filteredFormats(NSArray <MLFormat *> *formats) {
    NSPredicate *predicate = [NSPredicate predicateWithBlock:^BOOL(MLFormat *format, NSDictionary *bindings) {
        if (![format isKindOfClass:%c(MLFormat)]) return YES;
        return ![format.qualityLabel hasSuffix:@" HDR"];
    }];
    return [formats filteredArrayUsingPredicate:predicate];
}

%hook YTIHamplayerServerABRConfig
%new(B@:)
- (BOOL)skipFilterPreferredVideoFormats { return NO; }
%end

%hook MLABRPolicy
- (void)setFormats:(NSArray *)formats { %orig(filteredFormats(formats)); }
%end

%hook HAMDefaultABRPolicy
- (void)setFormats:(NSArray *)formats { %orig(filteredFormats(formats)); }
%end

%hook AVPlayer
+ (BOOL)eligibleForHDRPlayback { return NO; }
+ (NSInteger)availableHDRModes { return 0; }
%end

%ctor {
    if (!IS_ENABLED(DisablesHDR)) return;
    %init;
}