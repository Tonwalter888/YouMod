#import "Headers.h"

@interface YTInnerTubeCollectionViewController (YMAiSList)
- (NSString *)browseID;
@end

// Hides videos from channels on AiSList (https://github.com/Override92/AiSList, CC BY-NC 4.0).
// Options follow Morphe's (https://github.com/MorpheApp/morphe-patches): blocklist (high confidence) and warnlist (moderate), each for Home and Search.
// The lists hold @handles. Items that carry the channel's /@handle path are matched directly. For the rest the handle is looked up from the video ID through oEmbed and cached.

static NSSet<NSString *> *ymBlocklist = nil; // lowercase handles, with "@"
static NSSet<NSString *> *ymWarnlist = nil;
static NSMutableDictionary<NSString *, NSString *> *ymVideoHandles = nil; // videoID -> handle
static NSMutableSet<NSString *> *ymPendingVideos = nil;
static NSURLSession *ymAiSession = nil;

static NSString *ymAiSListFile(NSString *name) {
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"YouMod"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:name];
}

static NSSet<NSString *> *ymParseAiSList(NSString *text) {
    NSMutableSet<NSString *> *handles = [NSMutableSet set];
    [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        if ([line hasPrefix:@"@"]) [handles addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString];
    }];
    return handles;
}

static void ymLoadList(NSString *name, void (^assign)(NSSet *handles)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *path = ymAiSListFile([NSString stringWithFormat:@"AiSList-%@.txt", name]);
        NSSet *stored = ymParseAiSList([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]);
        if (stored.count) dispatch_async(dispatch_get_main_queue(), ^{ assign(stored); });

        NSDate *modified = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil].fileModificationDate;
        if (stored.count && -modified.timeIntervalSinceNow < 24 * 3600) return;

        NSString *url = [NSString stringWithFormat:@"https://raw.githubusercontent.com/Override92/AiSList/main/AiSList/aislist_%@.txt", name];
        [[ymAiSession dataTaskWithURL:[NSURL URLWithString:url] completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error || ((NSHTTPURLResponse *)response).statusCode != 200) return;
            NSSet *fresh = ymParseAiSList([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
            if (!fresh.count) return;
            [data writeToFile:path atomically:YES];
            dispatch_async(dispatch_get_main_queue(), ^{ assign(fresh); });
        }] resume];
    });
}

static void ymLoadEnabledLists(void) {
    static BOOL blockRequested = NO, warnRequested = NO;
    if (!blockRequested && (IS_ENABLED(AiSListBlockHome) || IS_ENABLED(AiSListBlockSearch) || IS_ENABLED(AiSListReportMenu))) {
        blockRequested = YES;
        ymLoadList(@"blocklist", ^(NSSet *handles) { ymBlocklist = handles; });
    }
    if (!warnRequested && (IS_ENABLED(AiSListWarnHome) || IS_ENABLED(AiSListWarnSearch) || IS_ENABLED(AiSListReportMenu))) {
        warnRequested = YES;
        ymLoadList(@"warnlist", ^(NSSet *handles) { ymWarnlist = handles; });
    }
}

static NSString *ymSingleVideoID(NSData *data) {
    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"i\\.ytimg\\.com/vi(?:_webp)?/([A-Za-z0-9_-]{11})/" options:0 error:nil];
    });
    NSString *text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    NSString *videoID = nil;
    for (NSTextCheckingResult *match in [regex matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        NSString *found = [text substringWithRange:[match rangeAtIndex:1]];
        if (videoID && ![videoID isEqualToString:found]) return nil;
        videoID = found;
    }
    return videoID;
}

static NSSet<NSString *> *ymHandlesInData(NSData *data) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSMutableSet<NSString *> *handles = [NSMutableSet set];
    for (NSUInteger i = 1; i + 2 < data.length; i++) {
        if (bytes[i] != '/' || bytes[i + 1] != '@') continue;
        NSUInteger length = bytes[i - 1];
        if (i >= 2 && bytes[i - 2] >= 0x80 && length > 0 && length < 8) length = (bytes[i - 2] & 0x7f) | (length << 7);
        if (length < 3 || length > data.length - i) continue;
        NSString *handle = [[NSString alloc] initWithBytes:bytes + i + 1 length:length - 1 encoding:NSUTF8StringEncoding];
        if (!handle || [handle rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/? "]].location != NSNotFound) continue;
        [handles addObject:(handle.stringByRemovingPercentEncoding ?: handle).lowercaseString];
    }
    return handles;
}

static void ymFetchHandle(NSString *videoID, void (^completion)(NSString *handle)) {
    NSString *url = [NSString stringWithFormat:@"https://www.youtube.com/oembed?format=json&url=https%%3A%%2F%%2Fwww.youtube.com%%2Fwatch%%3Fv%%3D%@", videoID];
    [[ymAiSession dataTaskWithURL:[NSURL URLWithString:url] completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSString *handle = nil;
        if (!error && ((NSHTTPURLResponse *)response).statusCode == 200) {
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSString *author = [json isKindOfClass:[NSDictionary class]] ? json[@"author_url"] : nil;
            if ([author isKindOfClass:[NSString class]]) {
                NSString *last = [author componentsSeparatedByString:@"/"].lastObject;
                handle = last.stringByRemovingPercentEncoding ?: last;
            }
        }
        completion(handle);
    }] resume];
}

static void ymLookUpHandle(NSString *videoID, dispatch_group_t group) {
    [ymPendingVideos addObject:videoID];
    dispatch_group_enter(group);
    ymFetchHandle(videoID, ^(NSString *handle) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [ymPendingVideos removeObject:videoID];
            if (handle) ymVideoHandles[videoID] = handle.lowercaseString;
            dispatch_group_leave(group);
        });
    });
}

#pragma mark - Statistics

static NSString *const kYMCountHome = @"YouModAiSListCountHome";
static NSString *const kYMCountSearch = @"YouModAiSListCountSearch";
static NSString *const kYMHides = @"YouModAiSListHides24h";

static NSMutableDictionary *ymRecentHides(void) {
    NSMutableDictionary *hides = [[[NSUserDefaults standardUserDefaults] dictionaryForKey:kYMHides] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSTimeInterval cutoff = NSDate.date.timeIntervalSince1970 - 24 * 3600;
    for (NSString *videoID in hides.allKeys) {
        if ([[hides[videoID] firstObject] doubleValue] < cutoff) [hides removeObjectForKey:videoID];
    }
    return hides;
}

static void ymRecordHides(NSSet<NSString *> *videoIDs, BOOL search) {
    if (!videoIDs.count) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *hides = ymRecentHides();
    NSInteger added = 0;
    for (NSString *videoID in videoIDs) {
        if (hides[videoID]) continue;
        hides[videoID] = @[@(NSDate.date.timeIntervalSince1970), @(search)];
        added++;
    }
    if (!added) return;
    NSString *key = search ? kYMCountSearch : kYMCountHome;
    [defaults setInteger:[defaults integerForKey:key] + added forKey:key];
    [defaults setObject:hides forKey:kYMHides];
}

#pragma mark - Filtering

static BOOL ymIsListed(NSString *handle, NSArray<NSSet *> *lists) {
    if (!handle) return NO;
    for (NSSet *list in lists) if ([list containsObject:handle]) return YES;
    return NO;
}

static BOOL ymIsAiElement(YTIElementRenderer *elementRenderer, NSArray<NSSet *> *lists, NSMutableSet<NSString *> *unknown, NSMutableSet<NSString *> *hidden) {
    NSData *data = [elementRenderer data];
    if (!data.length) return NO;
    NSString *videoID = ymSingleVideoID(data);
    if (!videoID) return NO;
    NSSet<NSString *> *handles = ymHandlesInData(data);
    if (handles.count) {
        for (NSString *handle in handles) {
            if (!ymIsListed(handle, lists)) continue;
            [hidden addObject:videoID];
            return YES;
        }
        return NO;
    }
    if (!ymVideoHandles[videoID] && ![ymPendingVideos containsObject:videoID]) [unknown addObject:videoID];
    if (!ymIsListed(ymVideoHandles[videoID], lists)) return NO;
    [hidden addObject:videoID];
    return YES;
}

static NSArray<NSSet *> *ymListsForController(YTInnerTubeCollectionViewController *controller, BOOL *isSearch) {
    BOOL search = NO;
    for (UIViewController *vc = controller; vc && !search; vc = vc.parentViewController) {
        search = [vc isKindOfClass:%c(YTSearchResultsViewController)];
    }
    if (!search) {
        BOOL underVideo = [controller isKindOfClass:%c(YTWatchNextResultsViewController)] || [controller isKindOfClass:%c(YTRelatedVideosCollectionViewController)];
        BOOL home = [controller respondsToSelector:@selector(browseID)] && [[controller browseID] isEqualToString:@"FEwhat_to_watch"];
        if (!underVideo && !home) return nil;
    }
    *isSearch = search;
    NSMutableArray<NSSet *> *lists = [NSMutableArray array];
    if (ymBlocklist && (search ? IS_ENABLED(AiSListBlockSearch) : IS_ENABLED(AiSListBlockHome))) [lists addObject:ymBlocklist];
    if (ymWarnlist && (search ? IS_ENABLED(AiSListWarnSearch) : IS_ENABLED(AiSListWarnHome))) [lists addObject:ymWarnlist];
    return lists.count ? lists : nil;
}

NSArray *YouModFilterAiSList(YTInnerTubeCollectionViewController *controller, NSArray *sectionRenderers) {
    ymLoadEnabledLists();
    BOOL search = NO;
    NSArray<NSSet *> *lists = ymListsForController(controller, &search);
    if (!lists) return sectionRenderers;

    NSMutableArray *result = [sectionRenderers mutableCopy];
    NSMutableSet<NSString *> *unknown = [NSMutableSet set];
    NSMutableSet<NSString *> *hidden = [NSMutableSet set];

    [result removeObjectsAtIndexes:[result indexesOfObjectsPassingTest:^BOOL(id section, NSUInteger idx, BOOL *stop) {
        NSMutableArray *items = nil;
        if ([section isKindOfClass:%c(YTIItemSectionRenderer)]) items = ((YTIItemSectionRenderer *)section).contentsArray;
        else if ([section isKindOfClass:%c(YTIShelfRenderer)]) items = ((YTIShelfRenderer *)section).content.horizontalListRenderer.itemsArray;
        if (!items.count) return NO;
        [items removeObjectsAtIndexes:[items indexesOfObjectsPassingTest:^BOOL(id item, NSUInteger idx2, BOOL *stop2) {
            return ymIsAiElement([(YTIItemSectionSupportedRenderers *)item elementRenderer], lists, unknown, hidden);
        }]];
        return items.count == 0;
    }]];

    ymRecordHides(hidden, search);

    if (unknown.count) {
        __weak YTInnerTubeCollectionViewController *weakController = controller;
        dispatch_group_t group = dispatch_group_create();
        for (NSString *videoID in unknown) ymLookUpHandle(videoID, group);
        dispatch_group_notify(group, dispatch_get_main_queue(), ^{
            [ymVideoHandles writeToFile:ymAiSListFile(@"AiSListVideos.plist") atomically:YES];
            for (NSString *videoID in unknown) {
                if (!ymIsListed(ymVideoHandles[videoID], lists)) continue;
                [weakController displaySectionsWithReloadingSectionControllerByRenderer:nil];
                break;
            }
        });
    }
    return result;
}

#pragma mark - Reporting

static void ymShowAlert(NSString *title, NSString *message, NSArray<UIAlertAction *> *actions) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    for (UIAlertAction *action in actions) [alert addAction:action];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(actions.count ? @"CANCEL" : @"AISLIST_OK") style:UIAlertActionStyleCancel handler:nil]];
    [[YMHelpers topViewController:nil] presentViewController:alert animated:YES completion:nil];
}

static void ymReportMessage(NSString *key) {
    ymShowAlert(LOC(@"AISLIST_REPORT"), LOC(key), @[]);
}

static BOOL ymIsValidHandle(NSString *handle) {
    NSUInteger length = [handle lengthOfBytesUsingEncoding:NSUTF32StringEncoding] / 4;
    if (![handle hasPrefix:@"@"] || length < 4 || length > 31) return NO;
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowed addCharactersInString:@"_-.·"];
    return [[handle substringFromIndex:1] rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

static void ymSubmitReport(NSString *handle, NSString *videoID, NSString *username) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://api.aisloplist.com"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
        @"channel_handle": handle,
        @"video_url": [@"https://youtu.be/" stringByAppendingString:videoID],
        @"username": username,
    } options:0 error:nil];
    [[ymAiSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = error ? 0 : ((NSHTTPURLResponse *)response).statusCode;
        NSString *key = status == 200 ? @"AISLIST_REPORT_SENT"
            : status == 409 ? @"AISLIST_REPORT_CONFLICT"
            : status == 429 ? @"AISLIST_REPORT_RATE_LIMIT"
            : status == 400 ? @"AISLIST_REPORT_REJECTED" : @"AISLIST_REPORT_FAILED";
        dispatch_async(dispatch_get_main_queue(), ^{ ymReportMessage(key); });
    }] resume];
}

static void ymStartReport(NSString *videoID) {
    NSString *username = [[[NSUserDefaults standardUserDefaults] stringForKey:AiSListUsername] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!username.length) { ymReportMessage(@"AISLIST_REPORT_NO_NAME"); return; }
    ymLoadEnabledLists();
    ymFetchHandle(videoID, ^(NSString *handle) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!handle || !ymIsValidHandle(handle)) ymReportMessage(@"AISLIST_REPORT_NO_CHANNEL");
            else if ([ymBlocklist containsObject:handle.lowercaseString]) ymReportMessage(@"AISLIST_REPORT_ON_BLOCKLIST");
            else if ([ymWarnlist containsObject:handle.lowercaseString]) ymReportMessage(@"AISLIST_REPORT_ON_WARNLIST");
            else ymShowAlert(LOC(@"AISLIST_REPORT"), [NSString stringWithFormat:LOC(@"AISLIST_REPORT_CONFIRM"), handle], @[
                [UIAlertAction actionWithTitle:LOC(@"AISLIST_REPORT_SEND") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                    ymSubmitReport(handle, videoID, username);
                }]
            ]);
        });
    });
}

static NSString *ymMenuVideoID(NSArray *renderers) {
    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"(?:/vi(?:_webp)?/|watch\\?v=|\\x0a\\x0b)([A-Za-z0-9_-]{11})" options:0 error:nil];
    });
    NSCountedSet<NSString *> *found = [NSCountedSet set];
    NSCharacterSet *notWord = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"];
    for (GPBMessage *renderer in renderers) {
        NSString *text = [[NSString alloc] initWithData:[renderer data] encoding:NSISOLatin1StringEncoding];
        for (NSTextCheckingResult *match in [regex matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
            NSString *candidate = [text substringWithRange:[match rangeAtIndex:1]];
            // Skips identifiers such as "menu_button".
            if ([candidate rangeOfCharacterFromSet:notWord].location != NSNotFound) [found addObject:candidate];
        }
    }
    NSString *best = nil;
    for (NSString *candidate in found) if (!best || [found countForObject:candidate] > [found countForObject:best]) best = candidate;
    return best;
}

%hook YTMenuController
- (NSMutableArray <YTActionSheetAction *> *)actionsForRenderers:(NSMutableArray <YTIMenuItemSupportedRenderers *> *)renderers fromView:(UIView *)fromView entry:(id)entry shouldLogItems:(BOOL)shouldLogItems firstResponder:(YTMainAppVideoPlayerOverlayViewController *)firstResponder {
    NSMutableArray <YTActionSheetAction *> *actions = %orig;
    if (!IS_ENABLED(AiSListReportMenu)) return actions;
    NSString *videoID = ymMenuVideoID(renderers);
    if (!videoID) return actions;
    [actions addObject:[%c(YTActionSheetAction) actionWithTitle:LOC(@"AISLIST_REPORT") iconImage:[UIImage systemImageNamed:@"exclamationmark.bubble"] style:0 handler:^(__unused YTActionSheetAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ymStartReport(videoID); });
    }]];
    return actions;
}
%end

#pragma mark - Settings page

static NSString *ymBreakdown(NSInteger home, NSInteger search) {
    return [NSString stringWithFormat:LOC(@"AISLIST_STATS_BREAKDOWN"), (long)home, (long)search, (long)(home + search)];
}

static void ymShowStatistics(void) {
    NSInteger home = 0, search = 0;
    for (NSArray *hide in ymRecentHides().allValues) {
        if ([hide.lastObject boolValue]) search++;
        else home++;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *(^size)(NSSet *) = ^(NSSet *list) {
        return list ? [NSString stringWithFormat:@"%lu", (unsigned long)list.count] : LOC(@"AISLIST_STATS_NOT_LOADED");
    };
    NSString *message = [NSString stringWithFormat:@"%@\n%@\n\n%@\n%@\n\n%@: %@\n%@: %@",
        LOC(@"AISLIST_STATS_24H"), ymBreakdown(home, search),
        LOC(@"AISLIST_STATS_ALL"), ymBreakdown([defaults integerForKey:kYMCountHome], [defaults integerForKey:kYMCountSearch]),
        LOC(@"AISLIST_STATS_BLOCKLIST"), size(ymBlocklist),
        LOC(@"AISLIST_STATS_WARNLIST"), size(ymWarnlist)];
    ymShowAlert(LOC(@"AISLIST_STATS"), message, @[
        [UIAlertAction actionWithTitle:LOC(@"AISLIST_STATS_RESET") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            for (NSString *key in @[kYMCountHome, kYMCountSearch, kYMHides]) [defaults removeObjectForKey:key];
        }]
    ]);
}

static void ymEditUsername(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"AISLIST_USERNAME") message:LOC(@"AISLIST_USERNAME_DESC") preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = [[NSUserDefaults standardUserDefaults] stringForKey:AiSListUsername];
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"AISLIST_OK") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [[NSUserDefaults standardUserDefaults] setObject:weakAlert.textFields.firstObject.text forKey:AiSListUsername];
    }]];
    [[YMHelpers topViewController:nil] presentViewController:alert animated:YES completion:nil];
}

NSArray<YMSettingsItem *> *YouModAiSListSettingsItems(void) {
    return @[
        YMHeader(LOC(@"AISLIST_BLOCKLIST")),
        YMToggle(LOC(@"AISLIST_HIDE_HOME"), LOC(@"AISLIST_HIDE_HOME_DESC"), AiSListBlockHome),
        YMToggle(LOC(@"AISLIST_HIDE_SEARCH"), nil, AiSListBlockSearch),
        YMHeader(LOC(@"AISLIST_WARNLIST")),
        YMToggle(LOC(@"AISLIST_HIDE_HOME"), LOC(@"AISLIST_HIDE_HOME_DESC"), AiSListWarnHome),
        YMToggle(LOC(@"AISLIST_HIDE_SEARCH"), nil, AiSListWarnSearch),
        YMHeader(LOC(@"AISLIST_REPORT_CATEGORY")),
        YMToggle(LOC(@"AISLIST_REPORT_MENU"), LOC(@"AISLIST_REPORT_MENU_DESC"), AiSListReportMenu),
        [YMAction(LOC(@"AISLIST_USERNAME"), LOC(@"AISLIST_USERNAME_DESC"), ^(UIViewController *vc) { ymEditUsername(); }) visibleWhenBoolKey:AiSListReportMenu],
        YMHeader(@""),
        YMAction(LOC(@"AISLIST_STATS"), nil, ^(UIViewController *vc) { ymShowStatistics(); }),
        YMAction(LOC(@"AISLIST_ABOUT"), LOC(@"AISLIST_ABOUT_DESC"), ^(UIViewController *vc) {
            ymShowAlert(LOC(@"AISLIST_ABOUT"), LOC(@"AISLIST_ABOUT_TEXT"), @[
                [UIAlertAction actionWithTitle:@"GitHub" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                    [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://github.com/Override92/AiSList"] options:@{} completionHandler:nil];
                }]
            ]);
        }),
    ];
}

%ctor {
    %init;
    ymVideoHandles = [NSMutableDictionary dictionaryWithContentsOfFile:ymAiSListFile(@"AiSListVideos.plist")] ?: [NSMutableDictionary dictionary];
    if (ymVideoHandles.count > 20000) [ymVideoHandles removeAllObjects];
    ymPendingVideos = [NSMutableSet set];
    ymAiSession = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    ymLoadEnabledLists();
}
