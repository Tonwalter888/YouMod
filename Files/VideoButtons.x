#import "Headers.h"

// Hides buttons under the video and in fullscreen by removing them from the element's data before
// it is laid out. Both bars (video_action_bar.eml, quick_actions.eml) keep their buttons in a
// repeated protobuf field.

typedef struct {
    BOOL like, dislike, share, save, download, clip, remix, liveChat;
} YMHiddenButtons;

static const uint64_t kYMDownloadButtonType = 33561776; // downloadButtonViewModel, which has no identifier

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

// The entry to keep in the button list: unchanged, rewritten, or nil to remove it.
static NSData *ymFilterEntry(NSData *entry, YMHiddenButtons hide) {
    BOOL like = ymContains(entry, "id.video.like.button");
    BOOL dislike = ymContains(entry, "id.video.dislike.button");
    if (like && dislike) return hide.like && hide.dislike ? nil : entry;
    if ((like && hide.like) || (dislike && hide.dislike)) return nil;
    if (hide.share && ymContains(entry, "id.video.share.button")) return nil;
    if (hide.save && ymContains(entry, "id.video.add_to.button")) return nil;
    if (hide.clip && ymContains(entry, "clip_button.eml")) return nil;
    if (hide.remix && ymContains(entry, "id.video.remix.button")) return nil;
    if (hide.liveChat && ymContains(entry, "id.player.chat.toggle.button")) return nil;
    if (hide.download) {
        if (ymContains(entry, "id.ui.add_to.offline.button")) return nil;
        // entry -> wrapper field -> button type
        NSArray *wrapper = ymFields(entry).firstObject;
        NSArray *type = wrapper.count > 2 ? ymFields(wrapper[2]).firstObject : nil;
        if ([type[0] unsignedLongLongValue] == kYMDownloadButtonType) return nil;
    }
    return entry;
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

// --- end of protobuf filtering ---

static YMHiddenButtons ymHidden;
static BOOL ymHideShortsAsk;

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
    };
    ymHideShortsAsk = IS_ENABLED(RemoveShortsAskButton);
    if (ymHideShortsAsk || ymHidden.like || ymHidden.dislike || ymHidden.share || ymHidden.save || ymHidden.download || ymHidden.clip || ymHidden.remix || ymHidden.liveChat) {
        %init;
    }
    if (ymHidden.like != ymHidden.dislike) {
        %init(SingleSegment);
    }
}
