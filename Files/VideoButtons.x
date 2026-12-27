#import "Headers.h"

// Hides buttons under the video and in fullscreen by removing them from the element's data before
// it is laid out. Both bars (video_action_bar.eml, quick_actions.eml) keep their buttons in a
// repeated protobuf field.

typedef struct {
    BOOL like, dislike, share, save, download, clip, remix, liveChat, ask, comments, thanks, hype, stopAds, report;
} YMHiddenButtons;

static const uint64_t kYMDownloadButtonType = 33561776; // downloadButtonViewModel, which has no identifier
static const uint64_t kYMOverflowType = 37098;

// --- protobuf filtering (pure Foundation) ---

static BOOL ymReadVarint(const uint8_t *bytes, NSUInteger length, NSUInteger *offset, uint64_t *value) {
    uint64_t result = 0;
    for (int shift = 0; shift < 64 && *offset < length; shift += 7) {
        uint8_t byte = bytes[(*offset)++];
        result |= (uint64_t)(byte & 0x7f) << shift;
        if (byte < 0x80) {
            *value = result;
            return YES;
        }
    }
    return NO;
}

static void ymAppendVarint(NSMutableData *data, uint64_t value) {
    do {
        uint8_t byte = value & 0x7f;
        value >>= 7;
        if (value) byte |= 0x80;
        [data appendBytes:&byte length:1];
    } while (value);
}

// Each field as @[number, whole field, payload (length-delimited only)]; nil if not a message.
static NSArray<NSArray *> *ymFields(NSData *data) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSMutableArray<NSArray *> *fields = [NSMutableArray array];
    NSUInteger offset = 0;
    while (offset < data.length) {
        NSUInteger start = offset;
        uint64_t key = 0, size = 0;
        if (!ymReadVarint(bytes, data.length, &offset, &key) || !(key >> 3)) return nil;
        NSData *payload = nil;
        switch (key & 7) {
            case 0: if (!ymReadVarint(bytes, data.length, &offset, &size)) return nil; break;
            case 1: offset += 8; break;
            case 5: offset += 4; break;
            case 2:
                if (!ymReadVarint(bytes, data.length, &offset, &size) || size > data.length - offset) return nil;
                payload = [data subdataWithRange:NSMakeRange(offset, (NSUInteger)size)];
                offset += (NSUInteger)size;
                break;
            default: return nil;
        }
        if (offset > data.length) return nil;
        NSData *raw = [data subdataWithRange:NSMakeRange(start, offset - start)];
        [fields addObject:payload ? @[@(key >> 3), raw, payload] : @[@(key >> 3), raw]];
    }
    return fields;
}

static void ymAppendMessage(NSMutableData *data, uint64_t number, NSData *payload) {
    ymAppendVarint(data, number << 3 | 2);
    ymAppendVarint(data, payload.length);
    [data appendData:payload];
}

static BOOL ymContains(NSData *data, const char *text) {
    return [data rangeOfData:[NSData dataWithBytesNoCopy:(void *)text length:strlen(text) freeWhenDone:NO] options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}

static BOOL ymShouldHide(NSData *button, NSData *typed, YMHiddenButtons hide) {
    if (hide.share && ymContains(button, "id.video.share.button")) return YES;
    if (hide.save && ymContains(button, "id.video.add_to.button")) return YES;
    if (hide.clip && ymContains(button, "clip_button.eml")) return YES;
    if (hide.remix && ymContains(button, "id.video.remix.button")) return YES;
    if (hide.liveChat && ymContains(button, "id.player.chat.toggle.button")) return YES;
    if (hide.ask && ymContains(button, "youchat")) return YES;
    if (hide.comments && ymContains(button, "text_bubble_24pt")) return YES;
    if (hide.thanks && ymContains(button, "dollar_sign_heart")) return YES;
    if (hide.hype && ymContains(button, "hype_24pt")) return YES;
    if (hide.stopAds && ymContains(button, "id.video.remove_ads.button")) return YES;
    if (hide.report && ymContains(button, "flag_24pt")) return YES;
    if (!hide.download) return NO;
    if (ymContains(button, "id.ui.add_to.offline.button")) return YES;
    NSArray *type = typed ? ymFields(typed).firstObject : nil;
    return [type[0] unsignedLongLongValue] == kYMDownloadButtonType;
}

static NSData *ymReplaceFirst(NSArray<NSArray *> *fields, NSData *payload) {
    NSMutableData *result = [NSMutableData data];
    ymAppendMessage(result, [fields[0][0] unsignedLongLongValue], payload);
    for (NSUInteger i = 1; i < fields.count; i++) [result appendData:fields[i][1]];
    return result;
}

static NSData *ymFilterOverflow(NSData *entry, YMHiddenButtons hide) {
    NSArray<NSArray *> *outer = ymFields(entry);
    if (outer.firstObject.count < 3) return entry;
    NSArray<NSArray *> *wrapper = ymFields(outer[0][2]);
    if (wrapper.firstObject.count < 3 || [wrapper[0][0] unsignedLongLongValue] != kYMOverflowType) return entry;

    BOOL changed = NO;
    NSUInteger kept = 0;
    NSMutableData *menu = [NSMutableData data];
    for (NSArray *field in ymFields(wrapper[0][2])) {
        NSData *item = field.count > 2 && ([field[0] isEqual:@2] || [field[0] isEqual:@3]) ? field[2] : nil;
        if (item && ymShouldHide(item, item, hide)) {
            changed = YES;
            continue;
        }
        if (item) kept++;
        [menu appendData:field[1]];
    }
    if (!changed) return entry;
    return kept ? ymReplaceFirst(outer, ymReplaceFirst(wrapper, menu)) : nil;
}

// The entry to keep in the button list: unchanged, rewritten, or nil to remove it.
static NSData *ymFilterEntry(NSData *entry, YMHiddenButtons hide) {
    // It embeds other buttons' data, so matching the whole entry would remove the menu.
    if (ymContains(entry, "overflow_horizontal")) return ymFilterOverflow(entry, hide);
    BOOL like = ymContains(entry, "id.video.like.button");
    BOOL dislike = ymContains(entry, "id.video.dislike.button");
    if (like && dislike) return hide.like && hide.dislike ? nil : entry;
    if ((like && hide.like) || (dislike && hide.dislike)) return nil;
    NSArray *wrapper = ymFields(entry).firstObject;
    return ymShouldHide(entry, wrapper.count > 2 ? wrapper[2] : nil, hide) ? nil : entry;
}

// Returns the rewritten message, or nil when nothing changed.
static NSData *ymFilterButtons(NSData *data, YMHiddenButtons hide, int depth) {
    NSArray<NSArray *> *fields = ymFields(data);
    if (!fields || depth > 24) return nil;

    // The button list is the field repeated 3+ times with identified buttons in 2+ of them.
    NSCountedSet *repeats = [NSCountedSet set], *buttons = [NSCountedSet set];
    for (NSArray *field in fields) {
        if (field.count < 3) continue;
        [repeats addObject:field[0]];
        if (ymContains(field[2], "id.video.")) [buttons addObject:field[0]];
    }

    BOOL changed = NO;
    NSMutableData *result = [NSMutableData data];
    for (NSArray *field in fields) {
        NSData *payload = field.count > 2 ? field[2] : nil;
        NSData *replacement = nil;
        if (payload && [repeats countForObject:field[0]] >= 3 && [buttons countForObject:field[0]] >= 2) {
            replacement = ymFilterEntry(payload, hide);
            if (!replacement) { changed = YES; continue; }
            if (replacement == payload) replacement = nil;
        } else if (payload && ymContains(payload, "id.video.")) {
            replacement = ymFilterButtons(payload, hide, depth + 1);
        }
        if (replacement) {
            ymAppendMessage(result, [field[0] unsignedLongLongValue], replacement);
            changed = YES;
        } else {
            [result appendData:field[1]];
        }
    }
    return changed ? result : nil;
}

static NSData *ymFilterTopBar(NSData *data, int depth) {
    NSArray<NSArray *> *fields = ymFields(data);
    if (!fields || depth > 24) return nil;

    NSNumber *row = nil;
    NSCountedSet *repeats = [NSCountedSet set];
    for (NSArray *field in fields) {
        if (field.count < 3) continue;
        [repeats addObject:field[0]];
        if (ymContains(field[2], "id.reel_more_button")) row = field[0];
    }
    if ([repeats countForObject:row] < 2) row = nil;

    BOOL changed = NO;
    NSMutableData *result = [NSMutableData data];
    for (NSArray *field in fields) {
        NSData *payload = field.count > 2 ? field[2] : nil;
        NSData *replacement = nil;
        if (payload && ymContains(payload, "id.reel_more_button")) {
            replacement = ymFilterTopBar(payload, depth + 1);
        } else if (payload && [field[0] isEqual:row] && ymContains(payload, "spark")) {
            changed = YES;
            continue;
        }
        if (replacement) {
            ymAppendMessage(result, [field[0] unsignedLongLongValue], replacement);
            changed = YES;
        } else {
            [result appendData:field[1]];
        }
    }
    return changed ? result : nil;
}

typedef struct {
    BOOL avatar, name, subscribe, join, title;
} YMHiddenShortsInfo;

static const uint64_t kYMShortsPanelPath[] = {1, 168777401, 5, 413471385, 1, 2041, 1, 1198};
static const uint64_t kYMShortsChannelBarType = 1213;
static const uint64_t kYMShortsTitleType = 1080;

static NSData *ymFilterShortsItem(NSData *item, YMHiddenShortsInfo hide) {
    NSArray<NSArray *> *fields = ymFields(item);
    NSMutableData *result = [NSMutableData data];
    BOOL changed = NO;
    for (NSArray *field in fields) {
        uint64_t type = [field[0] unsignedLongLongValue];
        if (hide.title && type == kYMShortsTitleType) return nil;
        if (type != kYMShortsChannelBarType || field.count < 3) {
            [result appendData:field[1]];
            continue;
        }
        NSMutableData *bar = [NSMutableData data];
        NSUInteger kept = 0;
        BOOL removed = NO;
        for (NSArray *part in ymFields(field[2])) {
            uint64_t number = [part[0] unsignedLongLongValue];
            if ((number == 1 && hide.avatar) || (number == 2 && hide.name) || (number == 3 && hide.subscribe) || (number == 4 && hide.join)) {
                removed = YES;
                continue;
            }
            if (number <= 4) kept++;
            [bar appendData:part[1]];
        }
        if (!removed) return item;
        if (!kept) return nil;
        ymAppendMessage(result, type, bar);
        changed = YES;
    }
    return changed ? result : item;
}

static NSData *ymFilterShortsInfo(NSData *data, YMHiddenShortsInfo hide, NSUInteger depth) {
    NSArray<NSArray *> *fields = ymFields(data);
    BOOL inPanel = depth == sizeof(kYMShortsPanelPath) / sizeof(kYMShortsPanelPath[0]);
    NSMutableData *result = [NSMutableData data];
    BOOL changed = NO;
    for (NSArray *field in fields) {
        NSData *payload = field.count > 2 ? field[2] : nil;
        NSData *replacement = nil;
        if (payload && inPanel && [field[0] isEqual:@1]) {
            replacement = ymFilterShortsItem(payload, hide);
            if (!replacement) { changed = YES; continue; }
            if (replacement == payload) replacement = nil;
        } else if (payload && !inPanel && [field[0] unsignedLongLongValue] == kYMShortsPanelPath[depth]) {
            replacement = ymFilterShortsInfo(payload, hide, depth + 1);
        }
        if (replacement) {
            ymAppendMessage(result, [field[0] unsignedLongLongValue], replacement);
            changed = YES;
        } else {
            [result appendData:field[1]];
        }
    }
    return changed ? result : nil;
}

// --- end of protobuf filtering ---

static YMHiddenButtons ymHidden;
static BOOL ymHideShortsAsk;
static YMHiddenShortsInfo ymShortsInfo;
static BOOL ymHideShortsInfo;

static NSArray *ymSingleSegmentChildren(NSArray *children) {
    if (children.count != 3) return nil;
    ASDisplayNode *first = children[0], *last = children[2];
    if (![first.accessibilityIdentifier isEqualToString:@"id.video.like.button"] ||
        ![last.accessibilityIdentifier isEqualToString:@"id.video.dislike.button"]) return nil;
    return @[ymHidden.like ? last : first];
}

%group SingleSegment
%hook ASDisplayNode
- (void)insertYogaChild:(id)child atIndex:(NSUInteger)index {
    %orig;
    NSArray *children = [self.yogaChildren copy];
    NSArray *kept = ymSingleSegmentChildren(children);
    if (!kept) return;
    for (id node in children) {
        if (node != kept.firstObject) [self removeYogaChild:node];
    }
}
// Re-render after tapping
- (void)setYogaChildren:(NSArray *)children {
    %orig(ymSingleSegmentChildren(children) ?: children);
}
%end
%end

%hook YTIElementRenderer
- (NSData *)elementData {
    NSData *data = %orig;
    if (ymHideShortsAsk && data && ymContains(data, "top_bar.eml")) return ymFilterTopBar(data, 0) ?: data;
    if (ymHideShortsInfo && data && ymContains(data, "reel_player_overlay.eml")) return ymFilterShortsInfo(data, ymShortsInfo, 0) ?: data;
    if (!data || !(ymContains(data, "video_action_bar.eml") || ymContains(data, "quick_actions.eml"))) return data;
    return ymFilterButtons(data, ymHidden, 0) ?: data;
}
%end

%ctor {
    ymHidden = (YMHiddenButtons){
        IS_ENABLED(RemoveVideoLikeButton), IS_ENABLED(RemoveVideoDislikeButton),
        IS_ENABLED(RemoveVideoShareButton), IS_ENABLED(RemoveVideoSaveButton),
        IS_ENABLED(RemoveVideoDownloadButton), IS_ENABLED(RemoveVideoClipButton),
        IS_ENABLED(RemoveVideoRemixButton), IS_ENABLED(RemoveVideoLiveChatButton),
        IS_ENABLED(RemoveVideoAskButton), IS_ENABLED(RemoveVideoCommentsButton),
        IS_ENABLED(RemoveVideoThanksButton), IS_ENABLED(RemoveVideoHypeButton),
        IS_ENABLED(RemoveVideoStopAdsButton), IS_ENABLED(RemoveVideoReportButton),
    };
    ymHideShortsAsk = IS_ENABLED(RemoveShortsAskButton);
    ymShortsInfo = (YMHiddenShortsInfo){
        IS_ENABLED(RemoveShortsChannelProfile), IS_ENABLED(RemoveShortsChannelName),
        IS_ENABLED(RemoveShortsSubButton), IS_ENABLED(RemoveShortsJoinButton), IS_ENABLED(RemoveShortsVideoTitle),
    };
    ymHideShortsInfo = ymShortsInfo.avatar || ymShortsInfo.name || ymShortsInfo.subscribe || ymShortsInfo.join || ymShortsInfo.title;
    if (ymHideShortsInfo || ymHideShortsAsk || ymHidden.like || ymHidden.dislike || ymHidden.share || ymHidden.save || ymHidden.download || ymHidden.clip || ymHidden.remix || ymHidden.liveChat
        || ymHidden.ask || ymHidden.comments || ymHidden.thanks || ymHidden.hype || ymHidden.stopAds || ymHidden.report) {
        %init;
    }
    if (ymHidden.like != ymHidden.dislike) {
        %init(SingleSegment);
    }
}
