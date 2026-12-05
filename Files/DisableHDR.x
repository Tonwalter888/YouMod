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
- (NSArray *)getSelectableFormatDataAndReturnError:(NSError **)error {
    [self setValue:@(NO) forKey:@"_postponePreferredFormatFiltering"];
    return filteredFormats(%orig);
}
- (void)setFormats:(NSArray *)formats {
    [self setValue:@(YES) forKey:@"_postponePreferredFormatFiltering"];
    %orig(filteredFormats(formats));
}
%end

%hook YTHotConfig
- (BOOL)iosPlayerClientSharedConfigDisableServerDrivenAbr { return YES; }
- (BOOL)iosPlayerClientSharedConfigPostponeCabrPreferredFormatFiltering { return YES; }
%end

%ctor {
    if (!IS_ENABLED(DisablesHDR)) return;
    %init;
}