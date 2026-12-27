// Play queue without Premium: "Play next/last in queue" add to a local queue
// that plays after the current video instead of showing the Premium upsell.

#import "Headers.h"

@interface MDXSessionManager : NSObject
+ (instancetype)sharedInstance;
- (BOOL)hasActiveSession;
@end

@interface YTPlaylistPanelController : NSObject
- (id)watchNextResponse;
- (void)setPlaylistPanelRenderer:(id)renderer;
- (void)refreshPlaylistCollectionViewController;
- (void)updateWithWatchNextResponse:(id)response;
- (BOOL)shouldShowPlaylist;
@end

@interface YTPlaylistPanelSectionController : NSObject
- (id)renderer;
- (void)moveEntryAtIndex:(NSInteger)from toIndex:(NSInteger)to;
@end

@interface YTPlaylistPanelProminentThumbnailVideoCellController : NSObject
- (id)entry;
@end

@interface YTWatchViewController : UIViewController
- (void)showPlaylistMiniBar;
- (void)refreshEngagementPanelRenderersWithWatchNextResponse:(id)response;
@end

static NSString *YMPQLoc(NSString *key, NSString *fallback) {
    NSString *s = LOC(key);
    return (s.length == 0 || [s isEqualToString:key]) ? fallback : s;
}

static NSString * const kYMPQChanged = @"YMPlayQueueChanged";

static NSMutableArray<NSMutableDictionary *> *gEntries;   // the whole queue; watched videos stay in it
static NSString *gCurrentID;                               // the entry now playing
static CFAbsoluteTime gLastAdvance;

static void YMPQRefreshPanel(void);

#pragma mark - Storage

// The queue lasts as long as the app runs, like YouTube's own.
static void YMPQLoad(void) {
    if (gEntries) return;
    gEntries = [NSMutableArray array];
    [[NSNotificationCenter defaultCenter] addObserverForName:kYMPQChanged object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        YMPQRefreshPanel();
    }];
}

static void YMPQChangedNow(void) {
    [[NSNotificationCenter defaultCenter] postNotificationName:kYMPQChanged object:nil];
}

// --- queue order ---

static NSUInteger YMPQIndexOf(NSString *videoID) {
    return [gEntries indexOfObjectPassingTest:^BOOL(NSMutableDictionary *e, NSUInteger i, BOOL *stop) { return [e[@"id"] isEqualToString:videoID]; }];
}

// The row after the one playing
static NSUInteger YMPQNextIndex(void) {
    NSUInteger current = YMPQIndexOf(gCurrentID);
    return current == NSNotFound ? 0 : current + 1;
}

// A video that isn't queued yet goes right after the one that was playing.
static void YMPQMakeCurrent(NSString *videoID) {
    if (YMPQIndexOf(videoID) == NSNotFound) [gEntries insertObject:[@{@"id": videoID} mutableCopy] atIndex:YMPQNextIndex()];
    gCurrentID = videoID;
}

// "Play next" (op 2) or "Play last". An already queued video moves, the playing one stays put.
static NSMutableDictionary *YMPQAdd(NSString *videoID, int op) {
    NSUInteger existing = YMPQIndexOf(videoID);
    if ([videoID isEqualToString:gCurrentID] && existing != NSNotFound) return gEntries[existing];
    NSMutableDictionary *entry = existing != NSNotFound ? gEntries[existing] : [@{@"id": videoID} mutableCopy];
    if (existing != NSNotFound) [gEntries removeObjectAtIndex:existing];
    if (op == 2) [gEntries insertObject:entry atIndex:YMPQNextIndex()];
    else [gEntries addObject:entry];
    return entry;
}

// --- end of queue order ---

static void YMPQFetchTitle(NSString *videoID) {
    NSString *watch = [NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@", videoID];
    NSURLComponents *c = [NSURLComponents componentsWithString:@"https://www.youtube.com/oembed"];
    c.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:watch], [NSURLQueryItem queryItemWithName:@"format" value:@"json"]];
    [[NSURLSession.sharedSession dataTaskWithURL:c.URL completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *title = [json isKindOfClass:NSDictionary.class] ? json[@"title"] : nil;
        NSString *author = [json isKindOfClass:NSDictionary.class] ? json[@"author_name"] : nil;
        if (![title isKindOfClass:NSString.class] || title.length == 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSUInteger i = YMPQIndexOf(videoID);
            if (i == NSNotFound) return;
            gEntries[i][@"title"] = title;
            if ([author isKindOfClass:NSString.class] && author.length) gEntries[i][@"channel"] = author;
            YMPQChangedNow();
        });
    }] resume];
}

NSUInteger YMPlayQueueCount(void) { YMPQLoad(); return gEntries.count; }

#pragma mark - Playback

static BOOL YMPQIsCasting(void) {
    Class mgr = %c(MDXSessionManager);
    if (![mgr respondsToSelector:@selector(sharedInstance)]) return NO;
    id session = [mgr sharedInstance];
    return [session respondsToSelector:@selector(hasActiveSession)] && [session hasActiveSession];
}

static BOOL YMPQActive(void) {
    YMPQLoad();
    return IS_ENABLED(PlayQueueWithoutPremium) && YMPQNextIndex() < gEntries.count && !YMPQIsCasting();
}

static void YMPQOpenVideo(NSString *videoID, id responder) {
    id command = nil;
    Class cmdClass = %c(YTICommand), evClass = %c(YTCommandResponderEvent);
    if ([cmdClass respondsToSelector:@selector(watchNavigationEndpointWithVideoID:)])
        command = [cmdClass watchNavigationEndpointWithVideoID:videoID];
    if (command && responder && [evClass respondsToSelector:@selector(eventWithCommand:fromView:entry:sendClick:firstResponder:)]) {
        @try {
            [[evClass eventWithCommand:command fromView:nil entry:nil sendClick:NO firstResponder:responder] send];
            NSLog(@"[YouMod] queue: opened %@ via watch command (responder %@)", videoID, NSStringFromClass([responder class]));
            return;
        } @catch (NSException *ex) {
            NSLog(@"[YouMod] queue: watch command failed for %@: %@", videoID, ex);
        }
    }
    NSLog(@"[YouMod] queue: opening %@ via youtube:// URL", videoID);
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"youtube://%@", videoID]];
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

// Plays the next queued video. Several YouTube callbacks fire for one finished
// video, so automatic advances within 2s of the last one are swallowed.
static BOOL YMPQAdvance(NSString *reason, BOOL manual) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // Checked first, so repeat callbacks don't fall through to autoplay after the last entry.
    if (!manual && gEntries.count && now - gLastAdvance < 2.0) {
        NSLog(@"[YouMod] queue: %@ ignored, just advanced", reason);
        return YES;
    }
    if (!YMPQActive()) return NO;
    gLastAdvance = now;
    NSString *next = gEntries[YMPQNextIndex()][@"id"];
    gCurrentID = next;
    YMPQChangedNow();
    NSLog(@"[YouMod] queue: advancing (%@) to %@", reason, next);
    YMPQOpenVideo(next, YouModCurrentPlayerViewController);
    return YES;
}

static void YMPQPlayEntryNow(NSUInteger index) {
    if (index >= gEntries.count) return;
    NSString *vid = gEntries[index][@"id"];
    gCurrentID = vid;
    gLastAdvance = CFAbsoluteTimeGetCurrent();
    YMPQChangedNow();
    NSLog(@"[YouMod] queue: playing %@ now from the queue sheet", vid);
    YMPQOpenVideo(vid, YouModCurrentPlayerViewController);
}

static NSInteger YMPQLoopMode(id autonav) {
    if (![autonav respondsToSelector:@selector(loopMode)]) return 0;
    return (NSInteger)[autonav loopMode];
}

#pragma mark - Menu tap

static BOOL YMPQReadVarint(const uint8_t *b, NSUInteger len, NSUInteger *pos, uint64_t *out) {
    uint64_t v = 0;
    for (int shift = 0; shift < 64 && *pos < len; shift += 7) {
        uint8_t byte = b[(*pos)++];
        v |= (uint64_t)(byte & 0x7F) << shift;
        if (!(byte & 0x80)) { *out = v; return YES; }
    }
    return NO;
}

// Walks one protobuf message; returns NO if the bytes are not a valid message.
static BOOL YMPQEachField(NSData *data, void (^block)(uint64_t field, int wire, uint64_t varint, NSData *bytes)) {
    const uint8_t *b = data.bytes; NSUInteger len = data.length, pos = 0;
    while (pos < len) {
        uint64_t tag, v = 0;
        if (!YMPQReadVarint(b, len, &pos, &tag) || (tag >> 3) == 0) return NO;
        int wire = tag & 7; NSData *bytes = nil;
        switch (wire) {
            case 0: if (!YMPQReadVarint(b, len, &pos, &v)) return NO; break;
            case 1: if (pos + 8 > len) return NO; pos += 8; break;
            case 5: if (pos + 4 > len) return NO; pos += 4; break;
            case 2:
                if (!YMPQReadVarint(b, len, &pos, &v) || v > len - pos) return NO;
                bytes = [data subdataWithRange:NSMakeRange(pos, (NSUInteger)v)];
                pos += (NSUInteger)v;
                break;
            default: return NO;
        }
        if (block) block(tag >> 3, wire, v, bytes);
    }
    return YES;
}

static NSData *YMPQField(NSData *msg, uint64_t field) {
    __block NSData *found = nil;
    if (!YMPQEachField(msg, ^(uint64_t f, int w, uint64_t v, NSData *bytes) { if (f == field && w == 2 && !found) found = bytes; })) return nil;
    return found;
}

// discovery_params: URL-encoded base64url of {3: {1: op, 2: {1: {1: videoID}}}}.
static BOOL YMPQDecodeParams(NSString *params, int *op, NSString **videoID) {
    NSString *s = [params stringByRemovingPercentEncoding] ?: params;
    s = [[s stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (s.length % 4) s = [s stringByAppendingString:@"="];
    NSData *raw = [[NSData alloc] initWithBase64EncodedString:s options:0];
    NSData *inner = raw ? YMPQField(raw, 3) : nil;
    if (!inner) return NO;
    __block uint64_t opValue = 0;
    if (!YMPQEachField(inner, ^(uint64_t f, int w, uint64_t v, NSData *bytes) { if (f == 1 && w == 0) opValue = v; })) return NO;
    NSData *idData = YMPQField(YMPQField(YMPQField(inner, 2) ?: [NSData data], 1) ?: [NSData data], 1);
    NSString *vid = idData ? [[NSString alloc] initWithData:idData encoding:NSUTF8StringEncoding] : nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z0-9_-]{11}$" options:0 error:nil];
    if ((opValue != 2 && opValue != 3) || !vid || ![re firstMatchInString:vid options:0 range:NSMakeRange(0, vid.length)]) return NO;
    *op = (int)opValue; *videoID = vid;
    return YES;
}

static BOOL YMPQLooksLikeParams(NSData *d) {
    if (d.length < 8 || d.length > 4096) return NO;
    const uint8_t *b = d.bytes;
    for (NSUInteger i = 0; i < d.length; i++) {
        uint8_t c = b[i];
        if (!isalnum(c) && c != '-' && c != '_' && c != '%' && c != '=' && c != '+' && c != '/') return NO;
    }
    return YES;
}

// Searches the requestMdxDeviceDiscoveryCommand extension (field 1610) for a
// string field that decodes as queue params.
static BOOL YMPQSearch(NSData *msg, int depth, int *op, NSString **videoID) {
    if (depth > 5) return NO;
    __block BOOL ok = NO;
    __block int foundOp = 0;
    __block NSString *foundID = nil;
    YMPQEachField(msg, ^(uint64_t f, int w, uint64_t v, NSData *bytes) {
        if (ok || w != 2) return;
        int o = 0; NSString *vid = nil;
        if (YMPQLooksLikeParams(bytes)) {
            NSString *str = [[NSString alloc] initWithData:bytes encoding:NSASCIIStringEncoding];
            ok = str && YMPQDecodeParams(str, &o, &vid);
        }
        if (!ok) ok = YMPQSearch(bytes, depth + 1, &o, &vid);
        if (ok) { foundOp = o; foundID = vid; }
    });
    if (ok) { *op = foundOp; *videoID = foundID; }
    return ok;
}

static BOOL YMPQDecodeCommand(id command, int *op, NSString **videoID) {
    NSData *data = nil;
    @try { data = [command respondsToSelector:@selector(data)] ? [command data] : nil; } @catch (id ex) {}
    NSData *ext = data ? YMPQField(data, 1610) : nil;
    return ext && YMPQSearch(ext, 0, op, videoID);
}

static void YMPQHandleTap(int op, NSString *videoID, id fallbackResponder) {
    YMPQLoad();
    YTPlayerViewController *player = YouModCurrentPlayerViewController;
    NSString *playing = [player respondsToSelector:@selector(currentVideoID)] ? [player currentVideoID] : nil;
    if (playing.length == 0) {
        NSLog(@"[YouMod] queue: nothing playing, starting %@ now", videoID);
        YMPQMakeCurrent(videoID);
        gLastAdvance = CFAbsoluteTimeGetCurrent();
        YMPQChangedNow();
        YMPQOpenVideo(videoID, [fallbackResponder respondsToSelector:@selector(parentResponder)] ? fallbackResponder : nil);
        return;
    }
    if (![player.parentViewController isKindOfClass:%c(YTInlineMutedPlaybackWatchViewController)]) YMPQMakeCurrent(playing);
    NSMutableDictionary *entry = YMPQAdd(videoID, op);
    YMPQChangedNow();
    NSLog(@"[YouMod] queue: %@ %@, %lu in queue", op == 2 ? @"play next" : @"play last", videoID, (unsigned long)gEntries.count);
    if (!entry[@"title"]) YMPQFetchTitle(videoID);
    YouModSendSuccess(op == 2 ? YMPQLoc(@"PLAY_QUEUE_PLAYING_NEXT", @"Playing next") : YMPQLoc(@"PLAY_QUEUE_ADDED", @"Added to queue"));
}

%hook MDXRequestDeviceDiscoveryCommandHandlerImpl
- (void)executeWithCommand:(id)command entry:(id)entry fromView:(id)fromView sender:(id)sender {
    if (!IS_ENABLED(PlayQueueWithoutPremium) || YMPQIsCasting()) { %orig; return; }
    int op = 0; NSString *videoID = nil;
    if (!YMPQDecodeCommand(command, &op, &videoID)) { %orig; return; }
    NSLog(@"[YouMod] queue: intercepted tap op=%d video=%@", op, videoID);
    YMPQHandleTap(op, videoID, sender);
}
%end

#pragma mark - Advancing

%hook YTAutoplayAutonavController
- (void)playbackDidFinish {
    if (YMPQLoopMode(self) == 0 && YMPQAdvance(@"finished", NO)) return;
    %orig;
}
- (void)playAutonav {
    if (YMPQLoopMode(self) == 0 && YMPQAdvance(@"autonav", NO)) return;
    %orig;
}
- (void)playAutoplay {
    if (YMPQLoopMode(self) == 0 && YMPQAdvance(@"autoplay", NO)) return;
    %orig;
}
- (void)playAutonavEndscreenCountdown {
    if (YMPQLoopMode(self) == 0 && YMPQAdvance(@"endscreen countdown", NO)) return;
    %orig;
}
- (void)playNext {
    if (YMPQAdvance(@"playNext", NO)) return;
    %orig;
}
%end

%hook YTPlayerViewController
- (void)playbackControllerDidFinishPlayback:(id)controller {
    %orig;
    if (self != YouModCurrentPlayerViewController) return;   // inline feed players
    id autonav = nil;
    @try { autonav = [[self activeVideoPlayerOverlay] valueForKey:@"_autonavController"]; } @catch (id ex) {}
    if (YMPQLoopMode(autonav) == 0) YMPQAdvance(@"player finished", NO);
}
%end

%hook YTMainAppVideoPlayerOverlayViewController
- (void)didPressNext:(id)sender {
    if (YMPQAdvance(@"next button", YES)) return;
    %orig;
}
%end

%hook YTWatchLayerViewController
- (void)didDismissMiniBar {
    %orig;
    YMPQLoad();
    if (!gEntries.count) return;
    NSLog(@"[YouMod] queue: player closed, cleared %lu queued", (unsigned long)gEntries.count);
    [gEntries removeAllObjects];
    gCurrentID = nil;
    YMPQChangedNow();
}
%end

#pragma mark - Playlist panel

// The queue is shown as a client-built YTIPlaylistPanelRenderer placed in
// response.contents.singleColumnWatchNextResults.playlist.playlist, the field
// YouTube reads for playlists and Mixes. playlist_id stays empty, so
// YTPlaylistPanelController clears its next/prev endpoints and the phase 1
// hooks stay in charge of what plays next.

static id gLastResponse;                       // last response we injected into
static NSString *gLastResponseVideoID;
static __weak id gPanelController;             // YTPlaylistPanelController showing it
static BOOL gPreparing;
static __weak id gWatchVC;                     // main watch page and the response it last got
static __weak id gWatchResponse;
static NSString *gWatchResponseVideoID;

static id YMPQGet(id obj, NSString *key) {
    if (!obj || ![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try { return [obj valueForKey:key]; } @catch (id ex) { return nil; }
}

static BOOL YMPQSet(id obj, NSString *key, id value) {
    NSString *setter = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]];
    if (!obj || ![obj respondsToSelector:NSSelectorFromString(setter)]) return NO;
    @try { [obj setValue:value forKey:key]; return YES; } @catch (id ex) { return NO; }
}

static id YMPQText(NSString *s) {
    Class fs = %c(YTIFormattedString);
    return [fs respondsToSelector:@selector(formattedStringWithString:)] ? [fs formattedStringWithString:s ?: @""] : nil;
}

static id YMPQMessage(NSString *className) {
    Class c = NSClassFromString(className);
    return [c respondsToSelector:@selector(message)] ? [c message] : nil;
}

static id YMPQPanelWrapper(id response) {
    id contents = YMPQGet(response, @"contents");
    return YMPQGet(YMPQGet(contents, @"singleColumnWatchNextResults"), @"playlist");
}

static NSString *YMPQResponseVideoID(id response) {
    id endpoint = YMPQGet(YMPQGet(response, @"currentVideoEndpoint"), @"activeOnlineOrOfflineWatchEndpoint");
    NSString *vid = YMPQGet(endpoint, @"videoId");
    return [vid isKindOfClass:NSString.class] && vid.length ? vid : nil;
}

static NSString * const kYMPQSwipeTarget = @"youmod-queue-remove";

// Same shape as a real Mix row's swipe_buttons (STYLE_BLACK_FILLED, SIZE_DEFAULT);
// targetId marks the row as ours. The press is intercepted, its command never sent.
static void YMPQAddSwipeButton(id item) {
    id button = YMPQMessage(@"YTIButtonRenderer");
    id holder = YMPQMessage(@"YTIPlaylistPanelVideoSwipeToRevealButtonSupportedRenderers");
    NSMutableArray *buttons = YMPQGet(item, @"swipeButtonsArray");
    if (!button || !holder || ![buttons isKindOfClass:NSMutableArray.class]) return;
    if (!YMPQSet(button, @"targetId", kYMPQSwipeTarget)) return;
    YMPQSet(button, @"style", @35);
    YMPQSet(button, @"size", @1);
    YMPQSet(button, @"text", YMPQText(YMPQLoc(@"PLAY_QUEUE_REMOVE", @"Remove")));
    YMPQSet(button, @"serviceEndpoint", YMPQMessage(@"YTICommand"));
    if (YMPQSet(holder, @"buttonRenderer", button)) [buttons addObject:holder];
}

static BOOL YMPQIsOurItem(id renderer) {
    if (![renderer isKindOfClass:NSClassFromString(@"YTIPlaylistPanelVideoRenderer")]) return NO;
    NSArray *buttons = YMPQGet(renderer, @"swipeButtonsArray");
    if (![buttons isKindOfClass:NSArray.class]) return NO;
    for (id holder in buttons)
        if ([YMPQGet(YMPQGet(holder, @"buttonRenderer"), @"targetId") isEqual:kYMPQSwipeTarget]) return YES;
    return NO;
}

static id YMPQPanelItem(NSDictionary *entry, BOOL selected) {
    NSString *vid = entry[@"id"];
    id item = YMPQMessage(@"YTIPlaylistPanelVideoRenderer");
    id wrapper = YMPQMessage(@"YTIPlaylistPanelRenderer_PlaylistPanelVideoSupportedRenderers");
    if (!item || !wrapper) return nil;
    NSString *title = [entry[@"title"] length] ? entry[@"title"] : vid;
    YMPQSet(item, @"title", YMPQText(title));
    if ([entry[@"channel"] length]) {
        YMPQSet(item, @"shortBylineText", YMPQText(entry[@"channel"]));
        YMPQSet(item, @"longBylineText", YMPQText(entry[@"channel"]));
    }
    if ([entry[@"length"] length]) YMPQSet(item, @"lengthText", YMPQText(entry[@"length"]));
    YMPQSet(item, @"videoId", vid);
    YMPQSet(item, @"selected", @(selected));
    YMPQSet(item, @"canReorder", @(!selected));   // drag handle; the playing row stays put
    if (!selected) YMPQAddSwipeButton(item);
    // mainAppStyle.value 2 selects YTPlaylistPanelProminentThumbnailVideoCell
    // (-[YTInnerTubeCellFactory isPlaylistPanelVideoProminentThumbnailTypeWithEntry:]), the cell real Mix rows use.
    YMPQSet(YMPQGet(item, @"mainAppStyle"), @"value", @2);

    id thumb = YMPQMessage(@"YTIThumbnailDetails_Thumbnail");
    NSString *url = [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid];
    if (thumb && (YMPQSet(thumb, @"URL", url) || YMPQSet(thumb, @"url", url))) {
        YMPQSet(thumb, @"width", @480);
        YMPQSet(thumb, @"height", @360);
        id details = YMPQGet(item, @"thumbnail");
        NSMutableArray *thumbs = YMPQGet(details, @"thumbnailsArray");
        if ([thumbs isKindOfClass:NSMutableArray.class]) [thumbs addObject:thumb];
    }
    Class cmdClass = %c(YTICommand);
    if ([cmdClass respondsToSelector:@selector(watchNavigationEndpointWithVideoID:)])
        YMPQSet(item, @"navigationEndpoint", [cmdClass watchNavigationEndpointWithVideoID:vid]);
    if (!YMPQSet(wrapper, @"playlistPanelVideoRenderer", item)) return nil;
    return wrapper;
}

static id YMPQBuildPanel(void) {
    id panel = YMPQMessage(@"YTIPlaylistPanelRenderer");
    NSMutableArray *contents = YMPQGet(panel, @"contentsArray");
    if (![contents isKindOfClass:NSMutableArray.class]) return nil;
    NSUInteger current = YMPQIndexOf(gCurrentID);
    if (current == NSNotFound) return nil;
    for (NSUInteger i = 0; i < gEntries.count; i++) {
        id item = YMPQPanelItem(gEntries[i], i == current);
        if (!item) return nil;
        [contents addObject:item];
    }
    NSString *title = YMPQLoc(@"PLAY_QUEUE", @"Queue");
    NSString *count = [NSString stringWithFormat:YMPQLoc(@"PLAY_QUEUE_VIDEOS", @"%lu videos"), (unsigned long)gEntries.count];
    YMPQSet(panel, @"title", title);
    YMPQSet(panel, @"titleText", YMPQText(title));
    YMPQSet(panel, @"shortBylineText", YMPQText(count));
    YMPQSet(panel, @"currentIndex", @(current));
    YMPQSet(panel, @"localCurrentIndex", @(current));
    YMPQSet(panel, @"isInfinite", @NO);
    YMPQSet(panel, @"isEditable", @NO);
    return panel;
}

// The current video's details: our stored entry, else the response's own endpoint metadata.
static NSMutableDictionary<NSString *, NSDictionary *> *gInfoCache;   // videoID -> {title, channel}
static NSMutableSet<NSString *> *gInfoFetching;

static void YMPQRememberInfo(NSString *vid, NSString *title, NSString *channel) {
    if (!gInfoCache) gInfoCache = [NSMutableDictionary dictionary];
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:title forKey:@"title"];
    if (channel.length) info[@"channel"] = channel;
    gInfoCache[vid] = info;
    NSUInteger i = YMPQIndexOf(vid);
    if (i != NSNotFound) [gEntries[i] addEntriesFromDictionary:info];
}

// Last resort for the current row's title: oembed, then refresh the panel.
static void YMPQFetchCurrentInfo(NSString *vid) {
    if (!gInfoFetching) gInfoFetching = [NSMutableSet set];
    if ([gInfoFetching containsObject:vid]) return;
    [gInfoFetching addObject:vid];
    NSURLComponents *c = [NSURLComponents componentsWithString:@"https://www.youtube.com/oembed"];
    c.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:[NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@", vid]],
                     [NSURLQueryItem queryItemWithName:@"format" value:@"json"]];
    [[NSURLSession.sharedSession dataTaskWithURL:c.URL completionHandler:^(NSData *data, NSURLResponse *r, NSError *err) {
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *title = [json isKindOfClass:NSDictionary.class] ? json[@"title"] : nil;
        NSString *author = [json isKindOfClass:NSDictionary.class] ? json[@"author_name"] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [gInfoFetching removeObject:vid];
            if (![title isKindOfClass:NSString.class] || title.length == 0) return;
            YMPQRememberInfo(vid, title, [author isKindOfClass:NSString.class] ? author : nil);
            NSLog(@"[YouMod] queue: fetched title for current %@, refreshing panel", vid);
            YMPQRefreshPanel();
        });
    }] resume];
}

static void YMPQFillCurrentInfo(NSString *vid, id response) {
    NSUInteger index = YMPQIndexOf(vid);
    if (index == NSNotFound) return;
    NSMutableDictionary *e = gEntries[index];
    if (gInfoCache[vid]) [e addEntriesFromDictionary:gInfoCache[vid]];
    id endpoint = YMPQGet(YMPQGet(response, @"currentVideoEndpoint"), @"activeOnlineOrOfflineWatchEndpoint");
    NSString *title = YMPQGet(endpoint, @"videoTitle"), *owner = YMPQGet(endpoint, @"ownerDisplayName");
    if (![title isKindOfClass:NSString.class] || title.length == 0) {
        title = nil; owner = nil;
        YTPlayerViewController *player = YouModCurrentPlayerViewController;
        @try {
            if (player && [YouModVideoIDForPlayer(player) isEqualToString:vid]) {
                title = YouModTitleForPlayer(player);
                owner = YouModAuthorForPlayer(player);
            }
        } @catch (id ex) {}
    }
    if ([title isKindOfClass:NSString.class] && title.length) {
        e[@"title"] = title;
        if ([owner isKindOfClass:NSString.class] && owner.length) e[@"channel"] = owner;
        YMPQRememberInfo(vid, title, e[@"channel"]);
    } else if (![e[@"title"] length]) {
        YMPQFetchCurrentInfo(vid);
    }
}

static BOOL YMPQInject(id response, NSString *vid) {
    id wrapper = YMPQPanelWrapper(response);
    YMPQMakeCurrent(vid);
    YMPQFillCurrentInfo(vid, response);
    id panel = YMPQBuildPanel();
    if (!wrapper || !panel || !YMPQSet(wrapper, @"playlist", panel)) return NO;
    return [response respondsToSelector:@selector(hasSingleColumnPlaylistPanelRenderer)] && [response hasSingleColumnPlaylistPanelRenderer];
}

// Show the panel whenever there is a queue.
static BOOL YMPQWantsPanel(void) {
    return IS_ENABLED(PlayQueueWithoutPremium) && !YMPQIsCasting() && gEntries.count > 0;
}

static NSString *YMPQPlayingVideoID(void) {
    YTPlayerViewController *p = YouModCurrentPlayerViewController;
    NSString *vid = [p respondsToSelector:@selector(currentVideoID)] ? [p currentVideoID] : nil;
    return vid.length ? vid : nil;
}

static id YMPQIvar(id obj, const char *name) {
    Ivar iv = obj ? class_getInstanceVariable([obj class], name) : NULL;
    return iv ? object_getIvar(obj, iv) : nil;
}

static void YMPQPrepareResponse(id watchVC, id response) {
    if (!IS_ENABLED(PlayQueueWithoutPremium)) return;
    YMPQLoad();
    NSString *vid = YMPQResponseVideoID(response);
    if (!vid || response == gLastResponse) return;
    // Only the watch page response for the video that is playing (or that we are opening);
    // the window check is logged only, a freshly opened watch page may not be on screen yet.
    UIViewController *vc = watchVC;
    NSString *playing = YMPQPlayingVideoID();
    BOOL onScreen = [vc isKindOfClass:UIViewController.class] && vc.isViewLoaded && vc.view.window;
    if (!([vid isEqualToString:playing] || [vid isEqualToString:gCurrentID])) {
        NSLog(@"[YouMod] queue: response for %@ ignored (on screen %d, playing %@, queue current %@)", vid, onScreen, playing, gCurrentID);
        return;
    }

    if (gEntries.count) {
        gPreparing = YES;
        YMPQMakeCurrent(vid);
        YMPQChangedNow();
        gPreparing = NO;
    }

    BOOL hasReal = [response respondsToSelector:@selector(hasSingleColumnPlaylistPanelRenderer)] && [response hasSingleColumnPlaylistPanelRenderer];
    BOOL singleColumn = ![response respondsToSelector:@selector(hasSingleColumnWatchNextResultsRenderer)] || [response hasSingleColumnWatchNextResultsRenderer];
    if (hasReal) { NSLog(@"[YouMod] queue: panel skipped for %@ (real playlist panel present)", vid); return; }
    if (!singleColumn) { NSLog(@"[YouMod] queue: panel skipped for %@ (no single-column results)", vid); return; }
    // Kept so a later queue change can add the panel to this page.
    gWatchVC = watchVC;
    gWatchResponse = response;
    gWatchResponseVideoID = vid;
    if (!YMPQWantsPanel()) { NSLog(@"[YouMod] queue: panel skipped for %@ (%@)", vid, YMPQIsCasting() ? @"casting" : @"queue empty"); return; }
    @try {
        if (YMPQInject(response, vid)) {
            gLastResponse = response;
            gLastResponseVideoID = vid;
            NSLog(@"[YouMod] queue: injected panel for %@ with %lu items", vid, (unsigned long)gEntries.count);
        } else NSLog(@"[YouMod] queue: panel injection failed for %@", vid);
    } @catch (NSException *ex) {
        NSLog(@"[YouMod] queue: panel injection threw for %@: %@", vid, ex);
    }
}

static void YMPQRegisterEngagementPanel(id watchVC, id playlistController, id response) {
    NSMutableArray *panels = YMPQGet(response, @"engagementPanelsArray");
    id panel = YMPQGet(playlistController, @"playlistEngagementPanelSupportedRenderers");
    if (!panel || ![panels isKindOfClass:NSMutableArray.class] || ![watchVC respondsToSelector:@selector(refreshEngagementPanelRenderersWithWatchNextResponse:)]) return;
    for (id other in panels)
        if ([YMPQGet(YMPQGet(other, @"engagementPanelSectionListRenderer"), @"panelIdentifier") isEqual:@"engagement-panel-playlist"]) return;
    [panels addObject:panel];
    [watchVC refreshEngagementPanelRenderersWithWatchNextResponse:response];
}

// Rebuilds the visible panel after a queue change, or adds one to the current
// page if it had none.
static void YMPQRefreshPanel(void) {
    if (gPreparing) return;
    NSString *playing = YMPQPlayingVideoID();
    if (!playing || !YMPQWantsPanel()) return;
    id controller = gPanelController, response = gLastResponse;
    if (controller && response && [playing isEqualToString:gLastResponseVideoID]
        && [controller respondsToSelector:@selector(watchNextResponse)] && [controller watchNextResponse] == response) {
        if (![controller respondsToSelector:@selector(setPlaylistPanelRenderer:)] || ![controller respondsToSelector:@selector(refreshPlaylistCollectionViewController)]) return;
        @try {
            YMPQMakeCurrent(playing);
            YMPQFillCurrentInfo(playing, response);
            id panel = YMPQBuildPanel();
            if (!panel || !YMPQSet(YMPQPanelWrapper(response), @"playlist", panel)) { NSLog(@"[YouMod] queue: refresh failed to build panel"); return; }
            [controller setPlaylistPanelRenderer:panel];
            [controller refreshPlaylistCollectionViewController];
            NSLog(@"[YouMod] queue: refreshed panel, %lu items", (unsigned long)gEntries.count);
        } @catch (NSException *ex) {
            NSLog(@"[YouMod] queue: refresh threw: %@", ex);
        }
        return;
    }

    // No live panel: inject into the current page's response, update its panel
    // controller with it and show the mini bar, as -updateWithWatchNextResponse: does.
    id watchVC = gWatchVC, pageResponse = gWatchResponse;
    if (!watchVC || !pageResponse || ![playing isEqualToString:gWatchResponseVideoID]) {
        NSLog(@"[YouMod] queue: refresh skipped (no watch page response for %@)", playing);
        return;
    }
    id pc = YMPQIvar(watchVC, "_playlistPanelController");
    if (![pc respondsToSelector:@selector(updateWithWatchNextResponse:)] || ![pc respondsToSelector:@selector(shouldShowPlaylist)] || ![watchVC respondsToSelector:@selector(showPlaylistMiniBar)]) {
        NSLog(@"[YouMod] queue: refresh skipped (watch page API missing)");
        return;
    }
    @try {
        if (!YMPQInject(pageResponse, playing)) { NSLog(@"[YouMod] queue: late injection failed for %@", playing); return; }
        gLastResponse = pageResponse;
        gLastResponseVideoID = playing;
        [pc updateWithWatchNextResponse:pageResponse];
        YMPQRegisterEngagementPanel(watchVC, pc, pageResponse);
        BOOL show = [pc shouldShowPlaylist];
        if (show) [watchVC showPlaylistMiniBar];
        NSLog(@"[YouMod] queue: late panel for %@ via playlistPanelController updateWithWatchNextResponse: + showPlaylistMiniBar (shouldShowPlaylist %d), %lu items", playing, show, (unsigned long)gEntries.count);
    } @catch (NSException *ex) {
        NSLog(@"[YouMod] queue: late panel threw: %@", ex);
    }
}

%hook YTWatchViewController
- (void)updateWithWatchNextResponse:(id)response {
    YMPQPrepareResponse(self, response);
    %orig;
}
%end

%hook YTPlaylistPanelController
- (void)updateWithWatchNextResponse:(id)response {
    %orig;
    if (response && response == gLastResponse && gPanelController != self) {
        gPanelController = self;
        NSLog(@"[YouMod] queue: panel controller picked up the injected panel");
    }
}
%end

// Dragging a row with canReorder ends here. YouTube moves the row locally,
// then sends a playlist edit for panelPlaylistID (the panel's playlistId).
// Our panel is the only one with an empty playlistId: apply the move to the
// local queue instead and never send the edit.
%hook YTPlaylistPanelSectionController
- (void)didMoveEntryAtIndex:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    id renderer = [self respondsToSelector:@selector(renderer)] ? [self renderer] : nil;
    NSString *pid = YMPQGet(renderer, @"playlistId");
    if (!IS_ENABLED(PlayQueueWithoutPremium) || ![pid isKindOfClass:NSString.class] || pid.length) { %orig; return; }
    YMPQLoad();
    NSInteger f = from.item, t = to.item;
    NSLog(@"[YouMod] queue: intercepted panel move %ld -> %ld (no server edit)", (long)f, (long)t);
    if (f == t) return;
    if (f >= 0 && f < (NSInteger)gEntries.count) {
        NSInteger dest = MAX(0, MIN(t, (NSInteger)gEntries.count - 1));
        NSMutableDictionary *e = gEntries[f];
        [gEntries removeObjectAtIndex:f];
        [gEntries insertObject:e atIndex:dest];
        NSLog(@"[YouMod] queue: panel moved %@ from %ld to %ld", e[@"id"], (long)f, (long)dest);
    }
    @try {
        if ([self respondsToSelector:@selector(moveEntryAtIndex:toIndex:)]) [self moveEntryAtIndex:f toIndex:t];
    } @catch (NSException *ex) {
        NSLog(@"[YouMod] queue: panel local move threw: %@", ex);
    }
    // Save (and rebuild the panel) after the collection view finishes its move.
    dispatch_async(dispatch_get_main_queue(), ^{ YMPQChangedNow(); });
}
%end

#pragma mark - Swipe to remove

// Swipe-to-remove in the panel is gated by two YTColdConfig flags read when a
// cell is created (-[YTPlaylistPanelProminentThumbnailVideoCell initWithFrame:]
// sets _enableSwipeToRemove and builds the slide view) and when its cell
// controller is created (initWithEntry:parentResponder: picks up the swipe
// button). The flags answer YES only while our panel's cells/controllers are
// being created; everywhere else they return YouTube's value.
static int gSwipeScope;
static BOOL gRealSwipeEp2, gRealSwipeQueue;
static const void *kYMPQSwipeCellKey = &kYMPQSwipeCellKey;
static const void *kYMPQSwipeColorKey = &kYMPQSwipeColorKey;

static void YMPQFixPlayingRow(UICollectionViewCell *cell) {
    if (![objc_getAssociatedObject(cell, kYMPQSwipeCellKey) boolValue]) return;
    UIView *slide = (UIView *)[(YTCollectionViewCell *)cell slideForActionsView];
    UIColor *saved = objc_getAssociatedObject(cell, kYMPQSwipeColorKey);
    if (cell.selected && slide.backgroundColor) {
        objc_setAssociatedObject(cell, kYMPQSwipeColorKey, slide.backgroundColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        slide.backgroundColor = nil;
    } else if (!cell.selected && saved && !slide.backgroundColor) {
        slide.backgroundColor = saved;
    }
}

static BOOL YMPQIsOurPanelSection(id section) {
    if (!gLastResponse || ![section isKindOfClass:NSClassFromString(@"YTPlaylistPanelSectionController")]) return NO;
    id renderer = [section respondsToSelector:@selector(renderer)] ? [section renderer] : nil;
    NSString *pid = YMPQGet(renderer, @"playlistId");
    return [pid isKindOfClass:NSString.class] && pid.length == 0;
}

%hook YTColdConfig
- (BOOL)clientInfraClientConfigEnableSwipeToRemoveInPlaylistWatchEp2 {
    BOOL real = %orig;
    if (gSwipeScope > 0) return YES;
    gRealSwipeEp2 = real;
    return real;
}
- (BOOL)iosQueueEnableSwipeToRemove {
    BOOL real = %orig;
    if (gSwipeScope > 0) return YES;
    gRealSwipeQueue = real;
    return real;
}
%end

%hook YTCollectionViewController
- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    BOOL ours = NO;
    if (gLastResponse && IS_ENABLED(PlayQueueWithoutPremium)) {
        @try { ours = YMPQIsOurPanelSection([self sectionControllerAtIndexPath:ip]); } @catch (id ex) {}
    }
    if (!ours) return %orig;
    gSwipeScope++;
    UICollectionViewCell *cell = nil;
    @try { cell = %orig; } @finally { gSwipeScope--; }
    return cell;
}
%end

%hook YTPlaylistPanelProminentThumbnailVideoCell
- (id)initWithFrame:(CGRect)frame {
    self = %orig;
    if (self && gSwipeScope > 0) {
        objc_setAssociatedObject(self, kYMPQSwipeCellKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSLog(@"[YouMod] queue: swipe enabled on new panel cell %p", self);
    }
    return self;
}
// A cell created for our panel can later be reused for a real playlist row:
// undo what setEntry: does when _enableSwipeToRemove is on, so the row behaves
// as with the flags off (no swipe button, no right actions).
- (void)updateColors {
    %orig;
    YMPQFixPlayingRow((UICollectionViewCell *)self);
}
- (void)setEntry:(id)entry {
    %orig;
    YMPQFixPlayingRow((UICollectionViewCell *)self);
    if (![objc_getAssociatedObject(self, kYMPQSwipeCellKey) boolValue] || YMPQIsOurItem(entry) || gRealSwipeEp2 || gRealSwipeQueue) return;
    @try {
        YTSlideForActionsView *slide = [(YTCollectionViewCell *)self slideForActionsView];
        if ([slide respondsToSelector:@selector(setActionsEnabledRight:)]) slide.actionsEnabledRight = NO;
        if ([slide respondsToSelector:@selector(setBackgroundColorOverride:)]) [slide setBackgroundColorOverride:nil];
        slide.backgroundColor = nil;
        UIView *button = YMPQIvar(self, "_swipeToRevealButton");
        button.hidden = YES;
    } @catch (NSException *ex) {
        NSLog(@"[YouMod] queue: swipe restore threw: %@", ex);
    }
}
%end

%hook YTPlaylistPanelProminentThumbnailVideoCellController
- (id)initWithEntry:(id)entry parentResponder:(id)responder {
    if (!IS_ENABLED(PlayQueueWithoutPremium) || !YMPQIsOurItem(entry)) return %orig;
    gSwipeScope++;
    id result = nil;
    @try { result = %orig; } @finally { gSwipeScope--; }
    return result;
}
- (void)didPressSwipeToRevealButton {
    id entry = [self respondsToSelector:@selector(entry)] ? [self entry] : nil;
    if (!YMPQIsOurItem(entry)) { %orig; return; }
    YMPQLoad();
    NSString *vid = YMPQGet(entry, @"videoId");
    NSUInteger i = [vid isKindOfClass:NSString.class] ? YMPQIndexOf(vid) : NSNotFound;
    NSLog(@"[YouMod] queue: intercepted panel swipe remove for %@ (no server edit)", vid);
    if (i == NSNotFound || [vid isEqualToString:gCurrentID]) return;
    [gEntries removeObjectAtIndex:i];
    NSLog(@"[YouMod] queue: panel removed %@ (row %lu), %lu left", vid, (unsigned long)i + 1, (unsigned long)gEntries.count);
    dispatch_async(dispatch_get_main_queue(), ^{ YMPQChangedNow(); });   // rebuilds the panel
}
%end

#pragma mark - Queue sheet

@interface YMPQCell : UITableViewCell
@property (nonatomic, strong) UIImageView *thumb;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, copy) NSString *videoID;
@end

@implementation YMPQCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    if (!(self = [super initWithStyle:style reuseIdentifier:rid])) return nil;
    _thumb = [UIImageView new];
    _thumb.contentMode = UIViewContentModeScaleAspectFill;
    _thumb.clipsToBounds = YES;
    _thumb.layer.cornerRadius = 6;
    _thumb.backgroundColor = UIColor.tertiarySystemFillColor;
    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    _titleLabel.numberOfLines = 2;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_thumb, _titleLabel]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:row];
    UILayoutGuide *m = self.contentView.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
        [row.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10],
        [_thumb.widthAnchor constraintEqualToConstant:96],
        [_thumb.heightAnchor constraintEqualToConstant:54],
    ]];
    return self;
}

- (void)configureWithEntry:(NSDictionary *)e {
    NSString *vid = e[@"id"];
    self.titleLabel.text = [e[@"title"] length] ? e[@"title"] : vid;
    if ([self.videoID isEqualToString:vid]) return;
    self.videoID = vid;
    self.thumb.image = nil;
    static NSCache<NSString *, UIImage *> *cache; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; });
    UIImage *hit = [cache objectForKey:vid];
    if (hit) { self.thumb.image = hit; return; }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", vid]];
    [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *r, NSError *err) {
        UIImage *img = data ? [UIImage imageWithData:data] : nil;
        if (!img) return;
        [cache setObject:img forKey:vid];
        dispatch_async(dispatch_get_main_queue(), ^{ if ([self.videoID isEqualToString:vid]) self.thumb.image = img; });
    }] resume];
}
@end

@interface YMPlayQueueViewController : UITableViewController <UISearchResultsUpdating>
// gEntries indices currently on screen (search filtered); table rows map through it.
@property (nonatomic, copy) NSArray<NSNumber *> *rows;
@property (nonatomic, copy) NSString *query;
@end

@implementation YMPlayQueueViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = YMPQLoc(@"PLAY_QUEUE", @"Queue");
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 76;
    [self.tableView registerClass:YMPQCell.class forCellReuseIdentifier:@"entry"];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
    UIBarButtonItem *clear = [[UIBarButtonItem alloc] initWithTitle:YMPQLoc(@"PLAY_QUEUE_CLEAR", @"Clear queue") style:UIBarButtonItemStylePlain target:self action:@selector(clearTapped)];
    self.navigationItem.rightBarButtonItems = @[self.editButtonItem, clear];

    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.hidesNavigationBarDuringPresentation = NO;
    search.searchBar.placeholder = YMPQLoc(@"QUEUE_SEARCH", @"Search videos");
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:kYMPQChanged object:nil];
    YMPQLoad();
    [self reload];
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (void)refresh { if (!self.tableView.hasActiveDrag && !self.isEditing) [self reload]; }
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

// Rows shown in the table: the whole queue, or the entries matching the search box
// (title, channel or video ID).
- (void)updateRows {
    NSString *q = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray<NSNumber *> *rows = [NSMutableArray arrayWithCapacity:gEntries.count];
    NSStringCompareOptions o = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    for (NSUInteger i = 0; i < gEntries.count; i++) {
        if (q.length == 0) { [rows addObject:@(i)]; continue; }
        NSDictionary *e = gEntries[i];
        for (id v in @[e[@"title"] ?: @"", e[@"channel"] ?: @"", e[@"id"] ?: @""]) {
            NSString *s = [v isKindOfClass:NSString.class] ? v : @"";
            if ([s rangeOfString:q options:o].location != NSNotFound) { [rows addObject:@(i)]; break; }
        }
    }
    self.rows = rows;
}

// The gEntries index behind a table row (NSNotFound when the mapping is stale).
- (NSUInteger)entryIndexForRow:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.rows.count) return NSNotFound;
    NSUInteger i = self.rows[row].unsignedIntegerValue;
    return i < gEntries.count ? i : NSNotFound;
}

- (void)updateEmptyState {
    UITableView *tv = self.tableView;
    if (self.rows.count > 0) { tv.backgroundView = nil; return; }
    UILabel *l = [UILabel new];
    l.numberOfLines = 0;
    l.textColor = UIColor.secondaryLabelColor;
    l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    l.text = gEntries.count == 0
        ? YMPQLoc(@"PLAY_QUEUE_EMPTY", @"Nothing queued. Use \"Play next in queue\" or \"Play last in queue\" in a video's menu.")
        : YMPQLoc(@"QUEUE_NO_RESULTS", @"No matching videos");
    tv.backgroundView = l;
}

- (void)reload {
    [self updateRows];
    [self updateEmptyState];
    [self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *text = searchController.searchBar.text ?: @"";
    if ([text isEqualToString:self.query ?: @""]) return;
    self.query = text;
    [self reload];
}

- (void)clearTapped {
    if (gEntries.count == 0) return;
    [gEntries removeAllObjects];
    gCurrentID = nil;
    YMPQChangedNow();
    NSLog(@"[YouMod] queue: cleared");
    [self reload];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    self.navigationItem.rightBarButtonItems.lastObject.enabled = gEntries.count > 0;
    return self.rows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    YMPQCell *cell = [tv dequeueReusableCellWithIdentifier:@"entry" forIndexPath:ip];
    NSUInteger i = [self entryIndexForRow:ip.row];
    if (i == NSNotFound) return cell;
    NSDictionary *e = gEntries[i];
    [cell configureWithEntry:e];
    cell.accessoryType = [e[@"id"] isEqualToString:gCurrentID] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSUInteger i = [self entryIndexForRow:ip.row];
    if (i == NSNotFound) return;
    if (![gEntries[i][@"id"] isEqualToString:gCurrentID]) YMPQPlayEntryNow(i);
    [self close];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    NSUInteger i = [self entryIndexForRow:ip.row];
    if (i == NSNotFound || [gEntries[i][@"id"] isEqualToString:gCurrentID]) return [UISwipeActionsConfiguration configurationWithActions:@[]];
    NSString *vid = gEntries[i][@"id"];
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:nil
                                                                      handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        NSUInteger idx = YMPQIndexOf(vid);
        if (idx != NSNotFound) {
            NSLog(@"[YouMod] queue: removed %@", vid);
            [gEntries removeObjectAtIndex:idx];
            [self updateRows];   // keep the row mapping in step while the row animates out
            // The change notice goes out when the row is gone, so its system
            // delete animation is not cut short by the reload it triggers.
            [tv performBatchUpdates:^{
                [tv deleteRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationAutomatic];
            } completion:^(BOOL finished) { YMPQChangedNow(); }];
        }
        done(YES);
    }];
    remove.image = [UIImage systemImageNamed:@"trash"];
    return [UISwipeActionsConfiguration configurationWithActions:@[remove]];
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tv editingStyleForRowAtIndexPath:(NSIndexPath *)ip {
    NSUInteger i = [self entryIndexForRow:ip.row];
    return i != NSNotFound && [gEntries[i][@"id"] isEqualToString:gCurrentID] ? UITableViewCellEditingStyleNone : UITableViewCellEditingStyleDelete;
}

// Reordering only makes sense with the whole queue on screen.
- (BOOL)tableView:(UITableView *)tv canMoveRowAtIndexPath:(NSIndexPath *)ip { return self.rows.count == gEntries.count; }

- (void)tableView:(UITableView *)tv moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    NSUInteger f = [self entryIndexForRow:from.row], t = [self entryIndexForRow:to.row];
    if (f == NSNotFound || t == NSNotFound || f == t) return;
    NSMutableDictionary *e = gEntries[f];
    [gEntries removeObjectAtIndex:f];
    [gEntries insertObject:e atIndex:t];
    NSLog(@"[YouMod] queue: moved %@ to %lu", e[@"id"], (unsigned long)t);
    [self updateRows];
    YMPQChangedNow();
}

- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)ip {
    NSUInteger i = [self entryIndexForRow:ip.row];
    if (style != UITableViewCellEditingStyleDelete || i == NSNotFound) return;
    NSLog(@"[YouMod] queue: removed %@", gEntries[i][@"id"]);
    [gEntries removeObjectAtIndex:i];
    [self updateRows];   // keep the row mapping in step while the row animates out
    // The change notice goes out when the row is gone, so its system delete
    // animation is not cut short by the reload it triggers.
    [tv performBatchUpdates:^{
        [tv deleteRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationAutomatic];
    } completion:^(BOOL finished) { YMPQChangedNow(); }];
}

@end

void YMPlayQueuePresent(UIViewController *presenter) {
    YMPlayQueueViewController *vc = [[YMPlayQueueViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [presenter presentViewController:nav animated:YES completion:nil];
}
