#import "Headers.h"
#import <CommonCrypto/CommonDigest.h>

@interface ASTextNode : NSObject
@property (nonatomic, copy) NSAttributedString *attributedText;
- (id)supernode;
- (void)invalidateCalculatedLayout;
- (void)setNeedsLayout;
@end

@interface YMOriginalTitles : NSObject
+ (void)scanResponse:(NSData *)data;
+ (void)addCandidates:(NSDictionary<NSString *, NSSet<NSString *> *> *)found;
+ (NSAttributedString *)replacementFor:(NSAttributedString *)text node:(id)node;
@end

#pragma mark - Response scanning

static BOOL ymIsVideoIDByte(uint8_t c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
}

static void ymCollectVideoIDs(const uint8_t *b, size_t len, NSMutableSet<NSString *> *ids) {
    static const char *const markers[] = {"/vi/", "/vi_webp/", "shorts-shelf-item-"};
    for (size_t m = 0; m < 3; m++) {
        size_t markerLen = strlen(markers[m]);
        const uint8_t *p = b, *end = b + len;
        while ((p = memmem(p, end - p, markers[m], markerLen))) {
            p += markerLen;
            if (end - p < 11) break;
            size_t n = 0;
            while (n < 11 && ymIsVideoIDByte(p[n])) n++;
            if (n != 11 || (end - p > 11 && ymIsVideoIDByte(p[11]))) continue;
            [ids addObject:[[NSString alloc] initWithBytes:p length:11 encoding:NSASCIIStringEncoding]];
        }
    }
}

static BOOL ymReadVarint(const uint8_t *b, size_t *i, size_t end, uint64_t *out) {
    uint64_t v = 0;
    for (int shift = 0; *i < end && shift < 64; shift += 7) {
        uint8_t c = b[(*i)++];
        v |= (uint64_t)(c & 0x7f) << shift;
        if (!(c & 0x80)) { *out = v; return YES; }
    }
    return NO;
}

static NSArray<NSValue *> *ymSubmessages(const uint8_t *b, size_t start, size_t end) {
    NSMutableArray<NSValue *> *out = [NSMutableArray array];
    size_t i = start;
    while (i < end) {
        uint64_t tag, v;
        if (!ymReadVarint(b, &i, end, &tag) || tag >> 3 == 0) return nil;
        switch (tag & 7) {
            case 0: if (!ymReadVarint(b, &i, end, &v)) return nil; break;
            case 1: i += 8; break;
            case 5: i += 4; break;
            case 2:
                if (!ymReadVarint(b, &i, end, &v) || v > end - i) return nil;
                [out addObject:[NSValue valueWithRange:NSMakeRange(i, v)]];
                i += v;
                break;
            default: return nil;
        }
        if (i > end) return nil;
    }
    return out;
}

// An element doesn't say which of its strings is the title, but its accessibility label starts with it: "Title, 12 million views, 15 years ago".
static NSSet<NSString *> *ymTitleCandidates(NSArray<NSString *> *texts) {
    static NSRegularExpression *separator;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        separator = [NSRegularExpression regularExpressionWithPattern:@", | [-–—] |\\s*\\n" options:0 error:nil];
    });
    NSSet<NSString *> *all = [NSSet setWithArray:texts];
    NSMutableSet<NSString *> *out = [NSMutableSet set];
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    for (NSString *label in all) {
        [separator enumerateMatchesInString:label options:0 range:NSMakeRange(0, label.length) usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
            if (match.range.location > 300) { *stop = YES; return; }
            NSString *prefix = [[label substringToIndex:match.range.location] stringByTrimmingCharactersInSet:space];
            if (prefix.length < 3 || ![all containsObject:prefix]) return;
            if ([prefix rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location == NSNotFound) return;
            if (prefix.length < 20 && [NSCharacterSet.decimalDigitCharacterSet characterIsMember:[prefix characterAtIndex:0]]) return;
            if (prefix.length < 25 && [prefix rangeOfCharacterFromSet:space].location == NSNotFound) return;
            [out addObject:prefix];
        }];
    }
    return out;
}

// The watch page and player overlay titles have no video ID or label, so the general scan misses them.
static void ymCollectOpenedTitle(NSArray<NSString *> *texts, NSMutableSet<NSString *> *opened) {
    if (texts.count > 16) return;
    BOOL isTitleElement = NO;
    NSString *title = nil;
    for (NSString *text in texts) {
        NSRange bar = [text rangeOfString:@"|"];
        BOOL identifier = bar.location != NSNotFound && [text rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet].location == NSNotFound;
        if (identifier) {
            if ([text containsString:@"video_title_header.e"] || [text containsString:@"player_overlay_video_heading.e"]) isTitleElement = YES;
        } else if (!title) {
            title = text;
        }
    }
    if (isTitleElement && title.length) [opened addObject:title];
}

static void ymWalk(const uint8_t *b, size_t start, size_t end, int depth,
                   NSMutableSet<NSString *> *ids, NSMutableArray<NSString *> *texts,
                   NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *found,
                   NSMutableSet<NSString *> *opened) {
    size_t len = end - start;
    if (len == 0) return;

    BOOL printable = YES;
    for (size_t i = start; i < end; i++) {
        if (b[i] < 0x20 && b[i] != '\n' && b[i] != '\t') { printable = NO; break; }
    }
    NSString *text = printable ? [[NSString alloc] initWithBytes:b + start length:len encoding:NSUTF8StringEncoding] : nil;
    NSArray<NSValue *> *children = ((!text || b[start] == '\n') && depth < 48) ? ymSubmessages(b, start, end) : nil;
    if (children.count) text = nil;
    if (!children.count) {
        ymCollectVideoIDs(b + start, len, ids);
        if (text.length && text.length < 1000) {
            [texts addObject:[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
        }
        return;
    }

    NSMutableArray<NSMutableSet<NSString *> *> *childIDs = [NSMutableArray array];
    NSMutableArray<NSMutableArray<NSString *> *> *childTexts = [NSMutableArray array];
    for (NSValue *value in children) {
        NSRange range = value.rangeValue;
        NSMutableSet<NSString *> *cIDs = [NSMutableSet set];
        NSMutableArray<NSString *> *cTexts = [NSMutableArray array];
        ymWalk(b, range.location, NSMaxRange(range), depth + 1, cIDs, cTexts, found, opened);
        [childIDs addObject:cIDs];
        [childTexts addObject:cTexts];
        [ids unionSet:cIDs];
        [texts addObjectsFromArray:cTexts];
    }

    ymCollectOpenedTitle(texts, opened);

    void (^emit)(NSSet<NSString *> *, NSArray<NSString *> *) = ^(NSSet<NSString *> *one, NSArray<NSString *> *its) {
        NSSet<NSString *> *candidates = ymTitleCandidates(its);
        if (!candidates.count) return;
        NSString *videoID = one.anyObject;
        if (!found[videoID]) found[videoID] = [NSMutableSet set];
        [found[videoID] unionSet:candidates];
    };
    if (ids.count > 1) {
        for (NSUInteger i = 0; i < childIDs.count; i++) {
            if (childIDs[i].count == 1) emit(childIDs[i], childTexts[i]);
        }
    } else if (ids.count == 1 && depth == 0) {
        emit(ids, texts);
    }
}

// Nothing marks which video was opened, but it is mentioned far more than any related one.
static NSString *ymDominantVideoID(NSData *data, NSSet<NSString *> *ids) {
    NSString *best = nil;
    NSUInteger bestCount = 0;
    for (NSString *videoID in ids) {
        const uint8_t *p = data.bytes, *end = p + data.length;
        NSUInteger count = 0;
        while ((p = memmem(p, end - p, videoID.UTF8String, 11))) {
            count++;
            p += 11;
        }
        if (count > bestCount) {
            bestCount = count;
            best = videoID;
        }
    }
    return best;
}

#pragma mark - Titles

static dispatch_queue_t ymQueue;
static NSMutableDictionary<NSString *, NSString *> *ymTranslations;
static NSMutableSet<NSString *> *ymAmbiguous;
static NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *ymCandidates;
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *ymOriginals;
static NSMutableSet<NSString *> *ymRequested;
static NSMapTable<id, NSString *> *ymNodes;
static NSTimeInterval ymPausedUntil;
// videoID -> community title, or @"" when there is none.
static NSMutableDictionary<NSString *, NSString *> *ymDeArrowTitles;
static NSMutableSet<NSString *> *ymDeArrowRequested;

static BOOL ymTitlesEnabled(void) {
    return IS_ENABLED(NoTranslatedTitles) || IS_ENABLED(DeArrowTitles);
}

// The API orders titles by quality and only the first may be used. An "original" entry votes for keeping the video's own.
static NSString *ymPickDeArrowTitle(NSDictionary *branding) {
    NSArray *titles = [branding isKindOfClass:NSDictionary.class] ? branding[@"titles"] : nil;
    NSDictionary *first = [titles isKindOfClass:NSArray.class] ? titles.firstObject : nil;
    if (![first isKindOfClass:NSDictionary.class] || [first[@"original"] boolValue]) return @"";
    if (![first[@"locked"] boolValue] && [first[@"votes"] integerValue] < 0) return @"";
    NSString *title = first[@"title"];
    if (![title isKindOfClass:NSString.class]) return @"";
    // ">" before a word tells auto-formatters to leave it alone; it is not part of the title.
    title = [title stringByReplacingOccurrencesOfString:@"(^|\\s)>(?=\\S)" withString:@"$1" options:NSRegularExpressionSearch range:NSMakeRange(0, title.length)];
    return [title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

@implementation YMOriginalTitles

+ (NSString *)cachePath {
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [appSupport stringByAppendingPathComponent:@"YouMod"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"OriginalTitles.plist"];
}

+ (void)setUp {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:[self cachePath]];
        @synchronized (ymTranslations) {
            if (disk.count < 5000) [ymOriginals addEntriesFromDictionary:disk];
        }
    });
}

+ (void)scheduleSave {
    static BOOL pending = NO;
    @synchronized (ymTranslations) {
        if (pending) return;
        pending = YES;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), ymQueue, ^{
        NSDictionary *snapshot;
        @synchronized (ymTranslations) {
            snapshot = [ymOriginals copy];
            pending = NO;
        }
        [snapshot writeToFile:[self cachePath] atomically:YES];
    });
}

+ (void)scanResponse:(NSData *)data {
    dispatch_async(ymQueue, ^{
        [self setUp];
        NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *found = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *ids = [NSMutableSet set], *opened = [NSMutableSet set];
        ymWalk(data.bytes, 0, data.length, 0, ids, [NSMutableArray array], found, opened);
        NSString *openedID = opened.count ? ymDominantVideoID(data, ids) : nil;
        if (openedID) {
            if (!found[openedID]) found[openedID] = [NSMutableSet set];
            [found[openedID] unionSet:opened];
        }
        [self addCandidates:found];
    });
}

+ (void)addCandidates:(NSDictionary<NSString *, NSSet<NSString *> *> *)found {
    dispatch_async(ymQueue, ^{
        [self setUp];
        for (NSString *videoID in found) {
            BOOL fetch = NO, known = NO;
            @synchronized (ymTranslations) {
                if (!ymCandidates[videoID]) ymCandidates[videoID] = [NSMutableSet set];
                [ymCandidates[videoID] unionSet:found[videoID]];
                known = ymOriginals[videoID] != nil;
                if (!known && ![ymRequested containsObject:videoID] && NSDate.date.timeIntervalSince1970 >= ymPausedUntil) {
                    [ymRequested addObject:videoID];
                    fetch = YES;
                }
            }
            if (IS_ENABLED(DeArrowTitles)) [self fetchDeArrowTitle:videoID];
            if (known) [self resolve:videoID];
            else if (fetch) [self fetch:videoID];
        }
    });
}

+ (void)fetch:(NSString *)videoID {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.HTTPMaximumConnectionsPerHost = 6;
        config.timeoutIntervalForRequest = 10;
        session = [NSURLSession sessionWithConfiguration:config];
    });
    NSURL *url = [NSURL URLWithString:[@"https://www.youtube.com/oembed?format=json&url=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3D" stringByAppendingString:videoID]];
    [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
        NSDictionary *json = (!error && status == 200) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *title = [json isKindOfClass:NSDictionary.class] ? json[@"title"] : nil;
        NSString *channel = [json isKindOfClass:NSDictionary.class] ? json[@"author_name"] : nil;
        if ([title isKindOfClass:NSString.class] && title.length && [channel isKindOfClass:NSString.class]) {
            @synchronized (ymTranslations) {
                ymOriginals[videoID] = @[title, channel];
            }
            [self scheduleSave];
            dispatch_async(ymQueue, ^{ [self resolve:videoID]; });
            return;
        }
        if (error || status == 429 || status >= 500) {
            @synchronized (ymTranslations) {
                [ymRequested removeObject:videoID];
                if (status == 429 || status >= 500) ymPausedUntil = NSDate.date.timeIntervalSince1970 + 30;
            }
        }
    }] resume];
}

+ (void)fetchDeArrowTitle:(NSString *)videoID {
    @synchronized (ymTranslations) {
        if ([ymDeArrowRequested containsObject:videoID]) return;
        [ymDeArrowRequested addObject:videoID];
    }
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(videoID.UTF8String, (CC_LONG)strlen(videoID.UTF8String), digest);
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://sponsor.ajay.app/api/branding/%02x%02x", digest[0], digest[1]]];
    [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
        NSDictionary *json = (!error && status == 200) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *title = ymPickDeArrowTitle([json isKindOfClass:NSDictionary.class] ? json[videoID] : nil);
        @synchronized (ymTranslations) {
            ymDeArrowTitles[videoID] = title;
        }
        dispatch_async(ymQueue, ^{ [self resolve:videoID]; });
    }] resume];
}

+ (void)resolve:(NSString *)videoID {
    NSArray<id> *nodes = nil;
    NSString *shown = nil;
    @synchronized (ymTranslations) {
        NSArray<NSString *> *original = ymOriginals[videoID];
        NSSet<NSString *> *candidates = ymCandidates[videoID];
        if (!original || !candidates) return;
        NSString *community = IS_ENABLED(DeArrowTitles) ? ymDeArrowTitles[videoID] : @"";
        if (!community) return;
        NSString *title = [original[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([candidates containsObject:title]) {
            shown = title;
        } else {
            for (NSString *candidate in candidates) {
                if ([candidate caseInsensitiveCompare:original[1]] == NSOrderedSame || [candidate hasPrefix:@"@"]) continue;
                if (candidate.length > shown.length) shown = candidate;
            }
        }
        if (community.length) title = community;
        else if (!IS_ENABLED(NoTranslatedTitles)) return;
        if (!shown || [shown isEqualToString:title] || [ymAmbiguous containsObject:shown]) return;
        NSString *existing = ymTranslations[shown];
        if (existing) {
            if (![existing isEqualToString:title]) {
                [ymAmbiguous addObject:shown];
                [ymTranslations removeObjectForKey:shown];
            }
            return;
        }
        ymTranslations[shown] = title;
        NSMutableArray *waiting = [NSMutableArray array];
        for (id node in ymNodes) {
            if ([[ymNodes objectForKey:node] isEqualToString:shown]) [waiting addObject:node];
        }
        nodes = waiting;
    }
    if (!nodes.count) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (ASTextNode *node in nodes) {
            NSAttributedString *current = node.attributedText;
            if (![current.string isEqualToString:shown]) continue;
            node.attributedText = current;
            for (id n = node; n; n = [n supernode]) {
                [n invalidateCalculatedLayout];
                [n setNeedsLayout];
            }
        }
    });
}

+ (NSAttributedString *)replacementFor:(NSAttributedString *)text node:(id)node {
    NSString *string = text.string;
    if (string.length < 3 || string.length > 300) return text;
    @synchronized (ymTranslations) {
        NSString *original = ymTranslations[string];
        if (!original) {
            [ymNodes setObject:[string copy] forKey:node];
            return text;
        }
        [ymNodes removeObjectForKey:node];
        NSMutableAttributedString *replaced = [text mutableCopy];
        [replaced replaceCharactersInRange:NSMakeRange(0, string.length) withString:original];
        return replaced;
    }
}

@end

#pragma mark - Hooks

%group OriginalTitles

%hook GPBMessage
- (id)initWithData:(NSData *)data extensionRegistry:(id)registry error:(NSError **)error {
    if (ymTitlesEnabled() && data.length > 2048 && [NSStringFromClass(object_getClass(self)) hasSuffix:@"Response"]) {
        [YMOriginalTitles scanResponse:[data copy]];
    }
    return %orig;
}
%end

%hook ASTextNode
- (void)setAttributedText:(NSAttributedString *)text {
    %orig(text && ymTitlesEnabled() ? [YMOriginalTitles replacementFor:text node:self] : text);
}
%end

%end

%ctor {
    ymQueue = dispatch_queue_create("youmod.originaltitles", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    ymTranslations = [NSMutableDictionary dictionary];
    ymAmbiguous = [NSMutableSet set];
    ymCandidates = [NSMutableDictionary dictionary];
    ymOriginals = [NSMutableDictionary dictionary];
    ymRequested = [NSMutableSet set];
    ymNodes = [NSMapTable weakToStrongObjectsMapTable];
    ymDeArrowTitles = [NSMutableDictionary dictionary];
    ymDeArrowRequested = [NSMutableSet set];
    %init(OriginalTitles);
}
