// Download queue: runs saved downloads one after another. Each job resolves its
// own player response (PlayerResolver.x), so videos don't have to be playing.

#import "Headers.h"

static NSString *YMQLoc(NSString *key, NSString *fallback) {
    NSString *s = LOC(key);
    return (s.length == 0 || [s isEqualToString:key]) ? fallback : s;
}

static NSString * const kYMQueueChanged = @"YMDownloadQueueChanged";
static NSString * const kYMQueuePrefKey = @"YMDownloadQueueLastPreference";
// A failed download is restarted from the beginning this many times before the row shows the error.
static const int kYMQueueAutoRetries = 2;

typedef NS_ENUM(NSInteger, YMQueueState) { YMQueueStateQueued, YMQueueStateRunning, YMQueueStateDone, YMQueueStateFailed, YMQueueStateCancelled };

@interface YMQueueJob : NSObject
@property (nonatomic, copy) NSString *videoID, *title, *channel, *error;
@property (nonatomic, strong) NSURL *thumbnailURL;
@property (nonatomic, assign) YMDownloadDestination destination;
@property (nonatomic, assign) BOOL isShorts;
@property (nonatomic, copy) NSDictionary *preference;   // height, vcodec, acodec, audioOnly
@property (nonatomic, copy) NSArray<NSString *> *audioKeys;          // "itag|xtags" of the chosen soundtracks (empty = pick by preference)
@property (nonatomic, copy) NSDictionary *capture;                     // the playing video's SABR request when queued (body, headers)
@property (nonatomic, copy) NSArray<YMCaptionTrack *> *captions;      // chosen subtitle tracks, muxed in after the download
@property (nonatomic, assign) YMQueueState state;
@property (nonatomic, assign) float progress;
@property (nonatomic, assign) int autoRetries;          // automatic restarts used after a failed download
@property (nonatomic, copy) NSString *stage;            // "Preparing…" / "Downloading"
@end
@implementation YMQueueJob @end

#pragma mark - Preference

NSDictionary *YMDownloadQueuePreference(YMFormat *video, YMFormat *audio, BOOL audioOnly) {
    NSDictionary *pref = @{@"height": @(video.height), @"vcodec": video.codec ?: @"", @"acodec": audio.codec ?: @"", @"audioOnly": @(audioOnly)};
    [[NSUserDefaults standardUserDefaults] setObject:pref forKey:kYMQueuePrefKey];
    return pref;
}

static NSDictionary *YMDefaultPreference(void) {
    NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kYMQueuePrefKey];
    return saved ?: @{@"height": @1080, @"vcodec": @"avc1", @"acodec": @"mp4a", @"audioOnly": @NO};
}

// Best video for the preference: same codec (else any), tallest not above the
// wanted height (else the smallest above it).
static YMFormat *YMPickVideo(NSArray<YMFormat *> *formats, NSDictionary *pref) {
    NSString *codec = pref[@"vcodec"];
    int want = [(NSNumber *)pref[@"height"] intValue] ?: 1080;
    NSArray<YMFormat *> *rows = codec.length ? YMVideoFormatsForCodec(formats, codec) : @[];
    if (rows.count == 0) {
        NSString *any = YMVideoCodecsInFormats(formats).firstObject;
        rows = any ? YMVideoFormatsForCodec(formats, any) : @[];
    }
    YMFormat *best = nil;   // rows are sorted tallest first
    for (YMFormat *f in rows) if (f.height <= want) { best = f; break; }
    return best ?: rows.lastObject;
}

static NSString *YMAudioKey(YMFormat *f) { return [NSString stringWithFormat:@"%d|%@", f.itag, f.xtags ?: @""]; }

static YMFormat *YMPickAudio(NSArray<YMFormat *> *formats, NSDictionary *pref) {
    NSString *codec = pref[@"acodec"];
    NSArray<YMFormat *> *tracks = codec.length ? YMAudioTracksForCodec(formats, codec) : @[];
    if (tracks.count == 0) tracks = YMAudioTracksInFormats(formats);
    return tracks.firstObject;   // original soundtrack sorts first
}

static NSURL *YMBestThumbnail(id playerData) {
    id details = nil; @try { details = [playerData valueForKey:@"videoDetails"]; } @catch (id ex) {}
    NSArray *thumbs = nil; @try { thumbs = [[details valueForKey:@"thumbnail"] valueForKey:@"thumbnailsArray"]; } @catch (id ex) {}
    NSString *best = nil; NSUInteger maxPx = 0;
    for (id t in thumbs) {
        NSUInteger px = 0; NSString *u = nil;
        @try { px = (NSUInteger)[[t valueForKey:@"width"] unsignedIntegerValue] * (NSUInteger)[[t valueForKey:@"height"] unsignedIntegerValue]; u = [t valueForKey:@"URL"]; } @catch (id ex) {}
        if (u && px >= maxPx) { maxPx = px; best = u; }
    }
    return best ? [NSURL URLWithString:best] : nil;
}

#pragma mark - Manager

@interface YMDownloadQueueManager : NSObject
@property (nonatomic, strong, readonly) NSMutableArray<YMQueueJob *> *jobs;
@property (nonatomic, assign) BOOL paused;
@property (nonatomic, strong) YMQueueJob *running;
+ (instancetype)shared;
- (BOOL)isPending:(NSString *)videoID;
- (void)addJob:(YMQueueJob *)job;
- (void)removeJob:(YMQueueJob *)job;
- (void)retryJob:(YMQueueJob *)job;
- (void)clearFinished;
- (void)setPaused:(BOOL)paused;
@end

@implementation YMDownloadQueueManager

+ (instancetype)shared {
    static YMDownloadQueueManager *m; static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [YMDownloadQueueManager new]; m->_jobs = [NSMutableArray array]; });
    return m;
}

- (void)changed { [[NSNotificationCenter defaultCenter] postNotificationName:kYMQueueChanged object:nil]; }

// Waiting or downloading (finished and failed rows don't count).
- (BOOL)isPending:(NSString *)videoID {
    for (YMQueueJob *j in self.jobs)
        if ([j.videoID isEqualToString:videoID] && (j.state == YMQueueStateQueued || j.state == YMQueueStateRunning)) return YES;
    return NO;
}

- (void)addJob:(YMQueueJob *)job {
    if ([self isPending:job.videoID]) return;
    // A new attempt takes the place of an earlier failed row.
    [self.jobs filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(YMQueueJob *j, NSDictionary *b) {
        return !((j.state == YMQueueStateFailed || j.state == YMQueueStateCancelled) && [j.videoID isEqualToString:job.videoID]);
    }]];
    [self.jobs addObject:job];
    [self changed];
    [self pump];
}

- (void)removeJob:(YMQueueJob *)job {
    BOOL wasRunning = job == self.running;
    [self.jobs removeObject:job];
    if (wasRunning) {
        // May still be preparing, with no download to report back, so free the slot here.
        YMDownloadCancel();
        [YMSABR useResolvedResponse:nil capture:nil];
        self.running = nil;
    }
    [self changed];
    if (wasRunning) [self pump];
}

- (void)retryJob:(YMQueueJob *)job {
    if (job.state != YMQueueStateFailed && job.state != YMQueueStateCancelled) return;
    job.state = YMQueueStateQueued; job.error = nil; job.progress = 0; job.autoRetries = 0;
    [self changed]; [self pump];
}

- (void)clearFinished {
    NSIndexSet *idx = [self.jobs indexesOfObjectsPassingTest:^BOOL(YMQueueJob *j, NSUInteger i, BOOL *stop) { return j.state == YMQueueStateDone || j.state == YMQueueStateCancelled; }];
    [self.jobs removeObjectsAtIndexes:idx];
    [self changed];
}

- (void)setPaused:(BOOL)paused {
    _paused = paused;
    [self changed];
    if (!paused) [self pump];
}

- (void)finishJob:(YMQueueJob *)job success:(BOOL)ok error:(NSString *)err {
    [YMSABR useResolvedResponse:nil capture:nil];
    if (self.running == job) self.running = nil;
    job.state = ok ? YMQueueStateDone : YMQueueStateFailed;
    job.error = ok ? nil : err; job.progress = ok ? 1 : job.progress;
    [self changed];
    [self pump];
}

- (void)pump {
    if (self.paused || self.running) return;
    YMQueueJob *job = nil;
    for (YMQueueJob *j in self.jobs) if (j.state == YMQueueStateQueued) { job = j; break; }
    if (!job) {
        if (!self.running) [YMDownloadProgressView setUserHidden:NO];   // queue finished: show progress again next time
        return;
    }
    if (YMDownloadIsBusy()) {   // a manual download is running; try again shortly
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self pump]; });
        return;
    }
    self.running = job; job.state = YMQueueStateRunning; job.progress = 0;
    job.stage = YMQLoc(@"QUEUE_PREPARING", @"Preparing…");
    [self changed];

    if (![YMPlayerResolver templateReady]) {
        [self finishJob:job success:NO error:YMQLoc(@"QUEUE_NEED_PLAYBACK", @"Play any video once, then retry")];
        return;
    }
    [YMPlayerResolver resolveVideoID:job.videoID completion:^(id response, NSError *error) {
        if (self.running != job) return;   // removed while resolving
        if (!response) { [self finishJob:job success:NO error:error.localizedDescription ?: @"Could not load video"]; return; }
        [self startJob:job response:response];
    }];
}

- (void)startJob:(YMQueueJob *)job response:(id)response {
    id playerData = [response respondsToSelector:@selector(playerData)] ? [response playerData] : response;
    @try {
        id details = [playerData valueForKey:@"videoDetails"];
        NSString *t = [details valueForKey:@"title"], *a = [details valueForKey:@"author"];
        if ([t isKindOfClass:NSString.class] && t.length) job.title = t;
        if ([a isKindOfClass:NSString.class] && a.length) job.channel = a;
        id live = [details valueForKey:@"isLive"];
        if ([live respondsToSelector:@selector(boolValue)] && [live boolValue]) { [self finishJob:job success:NO error:YMQLoc(@"QUEUE_LIVE", @"Live streams can't be downloaded")]; return; }
    } @catch (id ex) {}
    if (!job.thumbnailURL) job.thumbnailURL = YMBestThumbnail(playerData);

    NSArray<YMFormat *> *formats = YMFormatsFromResponse(response);
    if (job.destination == YMDownloadDestinationPhotos) formats = YMPhotosCompatibleFormats(formats);
    BOOL audioOnly = [(NSNumber *)job.preference[@"audioOnly"] boolValue];
    YMFormat *video = audioOnly ? nil : YMPickVideo(formats, job.preference);
    YMFormat *audio = YMPickAudio(formats, job.preference);
    // The soundtracks picked in the sheet, matched against this response's formats.
    NSMutableArray<YMFormat *> *audios = [NSMutableArray array];
    for (NSString *key in job.audioKeys) {
        for (YMFormat *f in formats) {
            if (f.isAudio && [YMAudioKey(f) isEqualToString:key] && ![audios containsObject:f]) { [audios addObject:f]; break; }
        }
    }
    if (audios.count == 0 && audio) [audios addObject:audio];
    if (!audio || (!audioOnly && !video && job.destination != YMDownloadDestinationFiles)) {
        [self finishJob:job success:NO error:YMQLoc(@"QUEUE_NO_FORMATS", @"No downloadable formats")];
        return;
    }
    NSString *fileName = job.title.length ? [NSString stringWithFormat:@"%@ [%@]", job.title, job.videoID] : job.videoID;
    job.stage = YMQLoc(@"QUEUE_DOWNLOADING", @"Downloading");
    [self changed];

    [YMSABR useResolvedResponse:response capture:job.capture];
    __weak YMQueueJob *weakJob = job;
    YMDownloadSetHandlers(^(float f) {
        YMQueueJob *j = weakJob; if (!j) return;
        j.progress = f; [self changed];
    }, ^(BOOL ok, NSString *err) {
        YMQueueJob *j = weakJob; if (!j) return;
        BOOL cancelled = [err isEqualToString:LOC(@"DOWNLOAD_CANCELLED")] || [err isEqualToString:@"cancelled"];
        if (cancelled) {
            [YMSABR useResolvedResponse:nil capture:nil];
            if (self.running == j) self.running = nil;
            j.state = YMQueueStateCancelled; j.error = nil; j.progress = 0;
            [self changed];
            [self pump];
            return;
        }
        if (!ok && j.autoRetries < kYMQueueAutoRetries && [self.jobs containsObject:j]) {
            // Same as tapping retry: resolve again and start over.
            j.autoRetries++;
            [YMPlayerResolver appendLog:[NSString stringWithFormat:@"queue: %@ failed (%@), automatic retry %d/%d", j.videoID, err, j.autoRetries, kYMQueueAutoRetries]];
            [YMSABR useResolvedResponse:nil capture:nil];
            if (self.running == j) self.running = nil;
            j.state = YMQueueStateQueued; j.progress = 0;
            [self changed];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self pump]; });
            return;
        }
        YMDownloadSetQuietFailure(NO);
        [self finishJob:j success:ok error:err];
    });
    YMDownloadSetQuietFailure(job.autoRetries < kYMQueueAutoRetries);
    UIViewController *presenter = [YMHelpers topViewController:nil];
    YMDownloadStart(video, audios, job.captions ?: @[], fileName, job.destination, job.thumbnailURL, job.isShorts, presenter);
}

@end

void YMDownloadQueueAdd(NSString *videoID, NSString *title, NSString *channel, NSURL *thumbnailURL,
                        YMDownloadDestination destination, BOOL isShorts, NSDictionary *preference,
                        NSArray<YMFormat *> *audios, NSArray<YMCaptionTrack *> *captions, BOOL fromPlayer) {
    if (videoID.length == 0) return;
    NSString *alreadyQueued = YMQLoc(@"QUEUE_ALREADY_ADDED", @"This video is already in the queue");
    if ([[YMDownloadQueueManager shared] isPending:videoID]) { YouModSendToast(alreadyQueued); return; }
    YMQueueJob *job = [YMQueueJob new];
    job.videoID = videoID; job.title = title.length ? title : videoID; job.channel = channel;
    job.thumbnailURL = thumbnailURL; job.destination = destination; job.isShorts = isShorts;
    job.preference = preference ?: YMDefaultPreference();
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (YMFormat *a in audios) [keys addObject:YMAudioKey(a)];
    job.audioKeys = keys; job.captions = captions;
    void (^add)(void) = ^{
        // Only say "added" when the job has to wait; one that starts now shows its progress pill.
        YMDownloadQueueManager *m = [YMDownloadQueueManager shared];
        BOOL waits = m.paused || m.running || YMDownloadIsBusy();
        for (YMQueueJob *j in m.jobs) if (j.state == YMQueueStateQueued) waits = YES;
        [m addJob:job];
        if (waits) YouModSendSuccess(YMQLoc(@"QUEUE_ADDED", @"Added to download queue"));
    };
    // Already in the library: cancel, or delete the old file(s) and download again.
    // Photos downloads can't be checked, only the library.
    void (^confirm)(void) = ^{
        NSString *tag = [NSString stringWithFormat:@"v [%@]", videoID];   // matched by the " [videoID]" suffix
        NSArray<NSURL *> *existing = destination == YMDownloadDestinationFiles ? [YMDownloadHelpers existingDownloadsForFileName:tag] : @[];
        if (existing.count == 0) { add(); return; }
        YTAlertView *alert = [%c(YTAlertView) confirmationDialogWithAction:^{
            // Queued from somewhere else while the prompt was up: keep the old file.
            if ([[YMDownloadQueueManager shared] isPending:videoID]) { YouModSendToast(alreadyQueued); return; }
            for (NSURL *url in existing) {
                [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                [YMLibraryHelpers deleteThumbnailsForFile:url];
                [YMLibraryHelpers setMetadataForURL:url entry:nil];
            }
            add();
        } actionTitle:LOC(@"DUPLICATE_DOWNLOAD_REPLACE") cancelTitle:LOC(@"CANCEL")];
        alert.title = LOC(@"DUPLICATE_DOWNLOAD_TITLE");
        alert.subtitle = LOC(@"DUPLICATE_DOWNLOAD_MESSAGE");
        [alert show];
    };
    if (!fromPlayer) { confirm(); return; }
    [YMSABR currentCapture:^(NSDictionary *capture) { job.capture = capture; confirm(); }];
}

NSUInteger YMDownloadQueueCount(void) {
    NSUInteger n = 0;
    for (YMQueueJob *j in [YMDownloadQueueManager shared].jobs) if (j.state == YMQueueStateQueued || j.state == YMQueueStateRunning) n++;
    return n;
}

#pragma mark - Video ID parsing

static NSString *YMVideoIDFromText(NSString *text) {
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRegularExpression *url = [NSRegularExpression regularExpressionWithPattern:@"(?:[?&]v=|youtu\\.be/|/shorts/|/embed/|/live/)([A-Za-z0-9_-]{11})" options:0 error:nil];
    NSTextCheckingResult *m = [url firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (m) return [text substringWithRange:[m rangeAtIndex:1]];
    NSRegularExpression *bare = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z0-9_-]{11}$" options:0 error:nil];
    return [bare firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] ? text : nil;
}

#pragma mark - UI

static UIImage *YMQSymbol(NSString *name, UIColor *color) {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightRegular];
    return [[UIImage systemImageNamed:name withConfiguration:cfg] imageWithTintColor:color renderingMode:UIImageRenderingModeAlwaysOriginal];
}

// Small thumbnails, cached for the life of the app.
static void YMQLoadThumbnail(NSString *videoID, void (^completion)(UIImage *image)) {
    static NSCache<NSString *, UIImage *> *cache; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; });
    UIImage *hit = [cache objectForKey:videoID];
    if (hit) { completion(hit); return; }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", videoID]];
    [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        UIImage *img = data ? [UIImage imageWithData:data] : nil;
        if (img) [cache setObject:img forKey:videoID];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(img); });
    }] resume];
}

// Rough wrapped-line count of a label's text. Rows are self-sizing, so the view
// controller uses it to notice when a row has to be re-measured.
static NSInteger YMQLines(NSString *text, UILabel *label) {
    if (text.length == 0) return 0;
    UIFont *font = label.font ?: [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    CGFloat width = CGRectGetWidth(label.bounds);
    if (width < 1) width = 240;
    CGRect r = [text boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                  options:NSStringDrawingUsesLineFragmentOrigin
                               attributes:@{NSFontAttributeName: font}
                                  context:nil];
    return MAX(1, (NSInteger)ceil(CGRectGetHeight(r) / font.lineHeight));
}

@interface YMQueueCell : UITableViewCell
@property (nonatomic, strong) UIImageView *thumb, *stateIcon;
@property (nonatomic, strong) UILabel *titleLabel, *statusLabel;
@property (nonatomic, strong) UIProgressView *bar;
@property (nonatomic, copy) NSString *videoID;
// Line counts and bar visibility from the last configure — when they change, the row height changes.
@property (nonatomic, assign) NSInteger titleLines, statusLines;
@property (nonatomic, assign) BOOL barShown;
// Fills the row; returns YES when the row height changed and it must be re-measured.
- (BOOL)configureWithJob:(YMQueueJob *)j paused:(BOOL)paused;
@end

@implementation YMQueueCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    if (!(self = [super initWithStyle:style reuseIdentifier:rid])) return nil;
    _thumb = [UIImageView new];
    _thumb.contentMode = UIViewContentModeScaleAspectFill;
    _thumb.clipsToBounds = YES;
    _thumb.layer.cornerRadius = 6;
    _thumb.backgroundColor = UIColor.tertiarySystemFillColor;
    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    _titleLabel.textColor = [UIColor labelColor];
    _titleLabel.numberOfLines = 2;
    _statusLabel = [UILabel new];
    _statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _statusLabel.numberOfLines = 2;
    _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _stateIcon = [UIImageView new];
    _stateIcon.contentMode = UIViewContentModeCenter;
    [_stateIcon setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _statusLabel, _bar]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 4;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_thumb, text, _stateIcon]];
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
        [_stateIcon.widthAnchor constraintEqualToConstant:24],
    ]];
    return self;
}

- (BOOL)configureWithJob:(YMQueueJob *)j paused:(BOOL)paused {
    NSString *title = j.title.length ? j.title : j.videoID;
    if (![self.videoID isEqualToString:j.videoID]) {
        self.videoID = j.videoID;
        self.thumb.image = nil;
        NSString *vid = j.videoID;
        YMQLoadThumbnail(vid, ^(UIImage *img) { if ([self.videoID isEqualToString:vid]) self.thumb.image = img; });
    }
    self.titleLabel.text = title;
    NSString *status, *icon = nil; UIColor *color = UIColor.secondaryLabelColor, *iconColor = UIColor.secondaryLabelColor;
    switch (j.state) {
        case YMQueueStateQueued:
            status = paused ? YMQLoc(@"QUEUE_PAUSED", @"Paused") : YMQLoc(@"QUEUE_WAITING", @"Waiting");
            icon = paused ? @"pause.circle" : @"clock";
            break;
        case YMQueueStateRunning:
            status = j.progress > 0 ? [NSString stringWithFormat:@"%@ (%.0f%%)", j.stage, j.progress * 100] : j.stage;
            if (j.progress > 0 && YMDownloadRemainingString()) status = [NSString stringWithFormat:@"%@ · %@", status, YMDownloadRemainingString()];
            break;
        case YMQueueStateDone:
            status = YMQLoc(@"QUEUE_DONE", @"Done");
            icon = @"checkmark.circle.fill"; iconColor = UIColor.systemGreenColor;
            break;
        case YMQueueStateCancelled:
            status = YMQLoc(@"QUEUE_CANCELLED", @"Cancelled");
            icon = @"arrow.clockwise.circle";
            break;
        default:
            status = [NSString stringWithFormat:@"%@: %@", YMQLoc(@"QUEUE_FAILED", @"Failed"), j.error ?: @""];
            color = UIColor.systemRedColor;
            icon = @"arrow.clockwise.circle"; iconColor = UIColor.systemRedColor;
            break;
    }
    self.statusLabel.text = status;
    self.statusLabel.textColor = color;
    self.stateIcon.image = icon ? YMQSymbol(icon, iconColor) : nil;
    self.stateIcon.hidden = icon == nil;   // collapses in the stack view
    BOOL barShown = j.state == YMQueueStateRunning;
    self.bar.hidden = !barShown;
    self.bar.progress = j.progress;
    // The row is self-sizing: report when its height has to be re-measured.
    NSInteger titleLines = YMQLines(title, self.titleLabel);
    NSInteger statusLines = YMQLines(status, self.statusLabel);
    BOOL resized = titleLines != self.titleLines || statusLines != self.statusLines || barShown != self.barShown;
    self.titleLines = titleLines; self.statusLines = statusLines; self.barShown = barShown;
    return resized;
}
@end

@interface YMDownloadQueueViewController : UITableViewController <UISearchResultsUpdating>
// The rows currently on screen (after the search filter); the table is updated
// by diffing against it, never with reloadData (which kills open swipes).
@property (nonatomic, copy) NSArray<YMQueueJob *> *visibleJobs;
@property (nonatomic, copy) NSString *query;
@property (nonatomic, assign) NSInteger barState;   // paused/done flags the nav menu was built for
@end

@implementation YMDownloadQueueViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = YMQLoc(@"DOWNLOAD_QUEUE", @"Download queue");
    // Standalone sheet — keep the title labelColor instead of YouTube's bar style.
    UINavigationBarAppearance *titleAppearance = [[UINavigationBarAppearance alloc] init];
    [titleAppearance configureWithDefaultBackground];
    titleAppearance.titleTextAttributes = @{NSForegroundColorAttributeName: [UIColor labelColor]};
    titleAppearance.largeTitleTextAttributes = @{NSForegroundColorAttributeName: [UIColor labelColor]};
    self.navigationItem.standardAppearance = titleAppearance;
    self.navigationItem.scrollEdgeAppearance = titleAppearance;
    self.navigationItem.compactAppearance = titleAppearance;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 76;
    [self.tableView registerClass:YMQueueCell.class forCellReuseIdentifier:@"job"];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];

    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.hidesNavigationBarDuringPresentation = NO;
    search.searchBar.placeholder = YMQLoc(@"QUEUE_SEARCH", @"Search videos");
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:kYMQueueChanged object:nil];
    [self refresh];
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

// Jobs matching the search box (title, channel or video ID); everything when empty.
- (NSArray<YMQueueJob *> *)filteredJobs {
    NSArray<YMQueueJob *> *jobs = [YMDownloadQueueManager shared].jobs;
    NSString *q = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (q.length == 0) return jobs;
    NSMutableArray<YMQueueJob *> *out = [NSMutableArray array];
    NSStringCompareOptions o = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    for (YMQueueJob *j in jobs) {
        for (NSString *s in @[j.title ?: @"", j.channel ?: @"", j.videoID ?: @""]) {
            if ([s rangeOfString:q options:o].location != NSNotFound) { [out addObject:j]; break; }
        }
    }
    return out;
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *text = searchController.searchBar.text ?: @"";
    if ([text isEqualToString:self.query ?: @""]) return;
    self.query = text;
    [self refresh];
}

- (void)updateEmptyState {
    UITableView *tv = self.tableView;
    if (self.visibleJobs.count > 0) { tv.backgroundView = nil; return; }
    UILabel *l = (UILabel *)tv.backgroundView;
    if (![l isKindOfClass:UILabel.class]) {
        l = [UILabel new];
        l.textColor = UIColor.secondaryLabelColor;
        l.textAlignment = NSTextAlignmentCenter;
        tv.backgroundView = l;
    }
    UIListContentConfiguration *c = [UIListContentConfiguration cellConfiguration];
    l.font = c.textProperties.font;
    BOOL searching = self.query.length > 0 && [YMDownloadQueueManager shared].jobs.count > 0;
    l.text = searching ? YMQLoc(@"QUEUE_NO_RESULTS", @"No matching videos") : YMQLoc(@"QUEUE_EMPTY", @"The queue is empty");
}

- (void)updateBarButtons {
    YMDownloadQueueManager *m = [YMDownloadQueueManager shared];
    BOOL anyDone = NO;
    for (YMQueueJob *j in m.jobs) if (j.state == YMQueueStateDone || j.state == YMQueueStateCancelled) { anyDone = YES; break; }
    NSInteger state = (m.paused ? 1 : 0) | (anyDone ? 2 : 0);
    if (state == self.barState && self.navigationItem.rightBarButtonItems.count > 0) return;   // progress ticks land here too
    self.barState = state;
    __weak typeof(self) weakSelf = self;
    UIAction *pause = [UIAction actionWithTitle:m.paused ? YMQLoc(@"QUEUE_RESUME", @"Resume") : YMQLoc(@"QUEUE_PAUSE", @"Pause")
                                          image:[UIImage systemImageNamed:m.paused ? @"play" : @"pause"] identifier:nil
                                        handler:^(UIAction *a) { [weakSelf togglePause]; }];
    UIAction *clear = [UIAction actionWithTitle:YMQLoc(@"QUEUE_CLEAR_DONE", @"Clear done")
                                          image:[UIImage systemImageNamed:@"checkmark.circle"] identifier:nil
                                        handler:^(UIAction *a) { [[YMDownloadQueueManager shared] clearFinished]; }];
    if (!anyDone) clear.attributes = UIMenuElementAttributesDisabled;
    UIBarButtonItem *more = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] menu:[UIMenu menuWithChildren:@[pause, clear]]];
    UIBarButtonItem *add = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addTapped)];
    self.navigationItem.rightBarButtonItems = @[more, add];
}

// Rows that appear or leave do it with the system animation; the rows that stay
// are reconfigured in place. A reloadData would abort every open swipe, which is
// why swiping to delete broke while a download was ticking away.
- (void)refresh {
    [self updateBarButtons];
    NSArray<YMQueueJob *> *jobs = [self filteredJobs];
    NSArray<YMQueueJob *> *shown = self.visibleJobs;
    self.visibleJobs = jobs;
    [self updateEmptyState];

    UITableView *tv = self.tableView;
    if (!shown) { [tv reloadData]; return; }   // first load

    NSMutableArray<NSIndexPath *> *deleted = [NSMutableArray array], *inserted = [NSMutableArray array];
    NSMutableArray<YMQueueJob *> *keptOld = [NSMutableArray array], *keptNew = [NSMutableArray array];
    for (NSUInteger i = 0; i < shown.count; i++) {
        if ([jobs containsObject:shown[i]]) [keptOld addObject:shown[i]];
        else [deleted addObject:[NSIndexPath indexPathForRow:i inSection:0]];
    }
    for (NSUInteger i = 0; i < jobs.count; i++) {
        if ([shown containsObject:jobs[i]]) [keptNew addObject:jobs[i]];
        else [inserted addObject:[NSIndexPath indexPathForRow:i inSection:0]];
    }
    if (![keptOld isEqualToArray:keptNew]) { [tv reloadData]; return; }   // reordered (never happens; safety net)

    if (deleted.count || inserted.count) {
        [tv performBatchUpdates:^{
            if (deleted.count) [tv deleteRowsAtIndexPaths:deleted withRowAnimation:UITableViewRowAnimationAutomatic];
            if (inserted.count) [tv insertRowsAtIndexPaths:inserted withRowAnimation:UITableViewRowAnimationAutomatic];
        } completion:nil];
    }

    BOOL resized = NO;
    for (NSUInteger i = 0; i < jobs.count; i++) {
        if (![shown containsObject:jobs[i]]) continue;   // new rows are configured by cellForRowAtIndexPath
        YMQueueCell *cell = (YMQueueCell *)[tv cellForRowAtIndexPath:[NSIndexPath indexPathForRow:i inSection:0]];
        if (cell && [cell configureWithJob:jobs[i] paused:[YMDownloadQueueManager shared].paused]) resized = YES;
    }
    if (resized) [tv performBatchUpdates:^{} completion:nil];   // re-measure rows whose text wrapped differently
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)togglePause { YMDownloadQueueManager *m = [YMDownloadQueueManager shared]; [m setPaused:!m.paused]; }

- (void)addTapped {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:YMQLoc(@"QUEUE_ADD_URL", @"Add video")
                                                              message:YMQLoc(@"QUEUE_ADD_URL_PROMPT", @"Paste a YouTube link or video ID")
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        NSString *clip = UIPasteboard.generalPasteboard.string;
        if (clip.length && YMVideoIDFromText(clip)) tf.text = clip;
        tf.placeholder = @"https://youtu.be/…";
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [a addAction:[UIAlertAction actionWithTitle:YMQLoc(@"CANCEL", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:YMQLoc(@"QUEUE_ADD", @"Add") style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *vid = YMVideoIDFromText(a.textFields.firstObject.text ?: @"");
        if (!vid) { YouModSendError(YMQLoc(@"QUEUE_INVALID_URL", @"Not a YouTube link or video ID")); return; }
        NSString *text = a.textFields.firstObject.text ?: @"";
        YMDownloadQueueAdd(vid, nil, nil, nil, YMDownloadDestinationFiles, [text containsString:@"/shorts/"], nil, nil, nil, NO);
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return self.visibleJobs.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    YMQueueCell *cell = [tv dequeueReusableCellWithIdentifier:@"job" forIndexPath:ip];
    [cell configureWithJob:self.visibleJobs[ip.row] paused:[YMDownloadQueueManager shared].paused];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    YMQueueJob *job = self.visibleJobs[ip.row];
    if (job.state != YMQueueStateFailed && job.state != YMQueueStateCancelled) return;
    if (job.error.length) UIPasteboard.generalPasteboard.string = [NSString stringWithFormat:@"%@\n\n%@", job.error, [YMPlayerResolver recentLog]];   // full text, the row truncates it
    [[YMDownloadQueueManager shared] retryJob:job];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.row >= (NSInteger)self.visibleJobs.count) return nil;
    YMQueueJob *job = self.visibleJobs[ip.row];
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:nil
                                                                      handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        // The row itself slides out through refresh, which diffs the queue and
        // animates the deletion (same as PlayQueue's swipe-to-delete).
        [[YMDownloadQueueManager shared] removeJob:job];
        done(YES);
    }];
    remove.image = [UIImage systemImageNamed:@"trash"];
    return [UISwipeActionsConfiguration configurationWithActions:@[remove]];
}

@end

void YMDownloadQueuePresent(UIViewController *presenter) {
    YMDownloadQueueViewController *vc = [[YMDownloadQueueViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [presenter presentViewController:nav animated:YES completion:nil];
}
