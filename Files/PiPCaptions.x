// PiPCaptions.x — captions in Picture-in-Picture, including Legacy PiP. Adapted
// from PoomSmart's YouPiP (MIT, https://github.com/PoomSmart/YouPiP) Captions.x
// to YouMod's naming and settings keys.
#import "Headers.h"
#import <objc/runtime.h>

static __weak AVPictureInPictureController *ActivePiP;
static __weak UIView *ActiveCaptionView;
static __weak UIView *PiPVideoView;
static int PiPCaptionMode; // 0 unknown, 1 sample buffer, 2 other
static BOOL RenderScheduled;
static BOOL PiPSessionActive;
static BOOL PiPSettling; // a start/stop transition is still in flight
static NSTimeInterval PiPTransitionAt = 0; // when the latest transition started
static BOOL CaptionUserHidden; // the controller's _captionsHidden flag
static BOOL CaptionTrackActive; // active caption track != nil (the CC toggle)
static BOOL CaptionStateKnown; // saw at least one track state (else show as before)
static __weak id ActiveCaptionController; // MLInnerTubeCaptionController

// Touching AVKit while a start/stop transition is in flight deadlocks it.
// Stamp every transition; caption work waits ~1.5s until it settles.
static void YMPiPNoteTransition(void) {
    PiPTransitionAt = [NSDate timeIntervalSinceReferenceDate];
    PiPSettling = YES;
}

static BOOL YMPiPSettled(void) {
    if (PiPSettling && [NSDate timeIntervalSinceReferenceDate] - PiPTransitionAt >= 1.5)
        PiPSettling = NO;
    return !PiPSettling;
}

@interface YMPiPCaptionOverlay : UIView
@property (nonatomic, strong) UIImageView *imageView;
// Cue band in source-canvas coords (0..1), recorded at render time so the lift
// keeps the 9 caption layouts (top/middle/bottom × left/center/right).
@property (nonatomic, assign) CGRect normalizedBand;
@end

@implementation YMPiPCaptionOverlay

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        // Clip so a lifted caption image never spills outside the video rect.
        self.clipsToBounds = YES;
        _imageView = [[UIImageView alloc] initWithFrame:self.bounds];
        // Shown at exact point size — never scaled (scaling blurred it).
        // Flexible margins only re-center; the frame is set on every render.
        _imageView.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                                      UIViewAutoresizingFlexibleRightMargin |
                                      UIViewAutoresizingFlexibleTopMargin;
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        _imageView.backgroundColor = [UIColor clearColor];
        _imageView.opaque = NO;
        [self addSubview:_imageView];
    }
    return self;
}

@end

static YMPiPCaptionOverlay *CaptionOverlay;

@interface NSObject (YMPiPCaptions)
- (UIViewController *)pictureInPictureViewController;
@end

@interface UIView (YMPiPCaptions)
- (UIView *)sbdlHostView;
@end

@interface UIViewController (YMPiPCaptions)
- (UIView *)pictureInPicturePlayerLayerView;
@end

static BOOL YMPiPViewIsPiPVideo(UIView *view) {
    if (!view) return NO;
    NSString *name = NSStringFromClass(view.class);
    // Only AVKit's PiP window views — a substring match on
    // "SampleBufferDisplay" also hit the in-app player's HAM views.
    if ([name hasPrefix:@"AVPictureInPicture"] && [name hasSuffix:@"LayerView"]) return YES;
    // sbdlHostView exists only on AVKit's sample-buffer PiP view.
    if ([view respondsToSelector:@selector(sbdlHostView)]) return YES;
    return NO;
}

static UIView *YMPiPFindPiPVideoView(UIView *view) {
    if (YMPiPViewIsPiPVideo(view)) return view;
    for (UIView *subview in view.subviews) {
        UIView *found = YMPiPFindPiPVideoView(subview);
        if (found) return found;
    }
    return nil;
}

static void YMPiPEnumerateWindows(void (^block)(UIWindow *window)) {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows)
                block(window);
        }
        return;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *window in [UIApplication sharedApplication].windows)
        block(window);
#pragma clang diagnostic pop
}

static UIView *YMPiPPiPVideoView(AVPictureInPictureController *pip) {
    id adapter = nil;
    @try {
        adapter = [pip valueForKey:@"_platformAdapter"];
    } @catch (id ex) {}
    if (!adapter) {
        @try {
            adapter = [pip valueForKey:@"platformAdapter"];
        } @catch (id ex) {}
    }

    UIViewController *pipViewController = nil;
    if ([adapter respondsToSelector:@selector(pictureInPictureViewController)])
        pipViewController = [adapter pictureInPictureViewController];
    if (!pipViewController && adapter) {
        @try {
            pipViewController = [adapter valueForKey:@"pictureInPictureViewController"];
        } @catch (id ex) {}
    }

    UIView *layerView = nil;
    if ([pipViewController respondsToSelector:@selector(pictureInPicturePlayerLayerView)])
        layerView = [pipViewController pictureInPicturePlayerLayerView];
    if (YMPiPViewIsPiPVideo(layerView)) return layerView;
    if (pipViewController.view) {
        UIView *found = YMPiPFindPiPVideoView(pipViewController.view);
        if (found) return found;
    }

    __block UIView *found = nil;
    YMPiPEnumerateWindows(^(UIWindow *window) {
        if (!found) found = YMPiPFindPiPVideoView(window);
    });
    return found;
}

static BOOL YMPiPIsSampleBufferContent(AVPictureInPictureController *pip) {
    id source = nil;
    @try {
        source = [pip valueForKey:@"contentSource"];
    } @catch (id ex) {}
    if (!source) return NO;
    @try {
        return [source valueForKey:@"sampleBufferDisplayLayer"] != nil;
    } @catch (id ex) {
        return NO;
    }
}

static UIView *YMPiPVideoHost(UIView *pipView) {
    if ([pipView respondsToSelector:@selector(sbdlHostView)]) {
        UIView *host = [pipView sbdlHostView];
        if ([host isKindOfClass:[UIView class]]) return host;
    }
    @try {
        UIView *host = [pipView valueForKey:@"sbdlHostView"];
        if ([host isKindOfClass:[UIView class]]) return host;
    } @catch (id ex) {}
    @try {
        UIView *host = [pipView valueForKey:@"simplePlayerLayerView"];
        if ([host isKindOfClass:[UIView class]]) return host;
    } @catch (id ex) {}
    return nil;
}

static CGRect YMPiPVideoRect(UIView *pipView) {
    UIView *host = YMPiPVideoHost(pipView);
    if (host && !CGRectIsEmpty(host.bounds))
        return [host convertRect:host.bounds toView:pipView];
    return pipView.bounds;
}

static void YMPiPApplyCaptionLift(void);
static void YMPiPScheduleRender(void);
static void YMPiPDetachCaptions(void);

// The library's AVPlayerViewController PiP (non-YouTube player) renders its own
// embedded subtitles; YouTube's caption overlay must stay out of that session.
static BOOL YMPiPNonYTPiP(void) { return YMLibraryPlayerPiPIsActive(); }

// it's so slop that i dont want to touch anything

// YouTube sizes caption text for the current player layout, so it lands too
// big or too small in PiP. Measure one text line (line labels; pixel fallback)
// and scale it to one fixed point size. Render once at final size — vectors at
// display resolution stay crisp (snapshot-then-scale blurred it).
static const CGFloat kYMPiPCaptionLineHeight = 22;    // points; one caption line (text ≈ 15pt)
static const CGFloat kYMPiPCaptionMinLineHeight = 18; // guardrails around it
static const CGFloat kYMPiPCaptionMaxLineHeight = 26;

// Collects the line labels (YTCaptionLineLabel, one UILabel per line; verified
// in the 21.51.1 dump) into the union text rect + one-line height. Labels beat
// pixels: a top-layout window's big background box counted as "one line" and
// shrank the text. Plain C recursion (self-referencing blocks need __block).
static void YMPiPCollectTextLines(UIView *view, UIView *captionView, Class lineClass, CGRect *textRect, CGFloat *lineHeight) {
    for (UIView *sub in view.subviews)
        YMPiPCollectTextLines(sub, captionView, lineClass, textRect, lineHeight);
    // Prefer the caption line labels; any UILabel in the surface will do.
    BOOL isLine = lineClass ? [view isKindOfClass:lineClass] : [view isKindOfClass:[UILabel class]];
    if (!isLine) return;
    UILabel *label = (UILabel *)view;
    if (label.hidden || label.alpha <= 0.01 || CGRectIsEmpty(label.bounds)) return;
    if (label.text.length == 0 && label.attributedText.length == 0) return;
    // Bounds include the label's own text padding; crop to the glyphs so the
    // rendered box hugs the text.
    CGRect textBounds = label.bounds;
    @try {
        CGFloat v = [[label valueForKey:@"verticalPadding"] doubleValue];
        CGFloat h = [[label valueForKey:@"horizontalPadding"] doubleValue];
        CGRect inset = CGRectInset(textBounds, h, v);
        if (!CGRectIsEmpty(inset)) textBounds = inset;
    } @catch (id ex) {}
    CGRect frame = [label convertRect:textBounds toView:captionView];
    if (CGRectIsEmpty(frame)) return;
    *textRect = CGRectIsNull(*textRect) ? frame : CGRectUnion(*textRect, frame);
    // Size unit = one text line. A label can hold several lines (hard break),
    // so divide its height by the line count from the font's line height.
    CGFloat labelH = label.bounds.size.height;
    CGFloat oneLine = labelH;
    UIFont *font = nil;
    if (label.attributedText.length > 0)
        font = [label.attributedText attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
    if (!font) font = label.font;
    if (font && font.lineHeight > 0) {
        NSInteger lines = (NSInteger)(labelH / font.lineHeight + 0.5);
        lines = MAX(1, MIN(4, lines));
        if (lines > 1) oneLine = labelH / (CGFloat)lines;
    }
    if (oneLine > *lineHeight) *lineHeight = oneLine;
}

static CGRect YMPiPCaptionTextRect(UIView *captionView, CGFloat *outLineHeight) {
    if (outLineHeight) *outLineHeight = 0;
    Class lineClass = NSClassFromString(@"YTCaptionLineLabel");
    CGRect textRect = CGRectNull;
    CGFloat lineH = 0;
    YMPiPCollectTextLines(captionView, captionView, lineClass, &textRect, &lineH);
    if (CGRectIsNull(textRect)) return CGRectNull;
    if (outLineHeight) *outLineHeight = lineH;
    return textRect;
}

// Pixel fallback when no line labels are found: bounding box of the painted
// ink, plus one line = the tallest contiguous run of painted probe rows.
static CGRect YMPiPCaptionInkRect(UIView *captionView, CGSize size, CGFloat *outLineHeight) {
    if (outLineHeight) *outLineHeight = 0;
    // Cheap low-resolution probe pass just for measuring.
    CGFloat probeScale = 360.0 / MAX(size.width, size.height);
    if (!(probeScale > 0) || !(size.width > 0) || !(size.height > 0)) return CGRectNull;
    if (probeScale > 1) probeScale = 1;
    UIGraphicsBeginImageContextWithOptions(size, NO, probeScale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (ctx) [captionView.layer renderInContext:ctx];
    UIImage *probe = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    CGImageRef cg = probe.CGImage;
    if (!cg) return CGRectNull;

    CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(cg));
    if (!data) return CGRectNull;
    const uint8_t *bytes = CFDataGetBytePtr(data);
    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    size_t bpr = CGImageGetBytesPerRow(cg);
    size_t bpp = CGImageGetBitsPerPixel(cg) / 8;
    if (w == 0 || h == 0 || bpp == 0) {
        CFRelease(data);
        return CGRectNull;
    }

    // Premultiplied transparent pixels are all-zero; any channel > 24 is ink.
    // The threshold keeps faint noise from ballooning the measured band.
    BOOL *rowLit = calloc(h, sizeof(BOOL));
    size_t minX = w, minY = h, maxX = 0, maxY = 0;
    BOOL found = NO;
    for (size_t y = 0; y < h; y++) {
        const uint8_t *row = bytes + y * bpr;
        for (size_t x = 0; x < w; x++) {
            const uint8_t *px = row + x * bpp;
            BOOL lit = NO;
            for (size_t c = 0; c < bpp; c++) {
                if (px[c] > 24) { lit = YES; break; }
            }
            if (!lit) continue;
            if (rowLit) rowLit[y] = YES;
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
            if (y < minY) minY = y;
            if (y > maxY) maxY = y;
            found = YES;
        }
    }
    CFRelease(data);
    if (!found) {
        free(rowLit);
        return CGRectNull;
    }
    CGFloat s = 1.0 / probeScale;
    if (outLineHeight && rowLit) {
        // Tallest contiguous painted-row run ≈ one line (text + its box).
        size_t run = 0, runMax = 0;
        for (size_t y = 0; y < h; y++) {
            if (rowLit[y]) {
                run += 1;
                if (run > runMax) runMax = run;
            } else {
                run = 0;
            }
        }
        if (runMax > 0) *outLineHeight = (CGFloat)runMax * s;
    }
    free(rowLit);
    return CGRectMake((CGFloat)minX * s, (CGFloat)minY * s,
                      (CGFloat)(maxX - minX + 1) * s, (CGFloat)(maxY - minY + 1) * s);
}

// Cue swaps briefly empty the surface — painting that flashes blank frames.
// Keep the previous image; clear only if it stays empty.
static NSUInteger YMPiPCaptionEpoch = 0;      // bumped on every committed render
static BOOL YMPiPCaptionClearPending = NO;

static void YMPiPDebouncedClear(void) {
    if (!CaptionOverlay || !CaptionOverlay.imageView.image) return;
    if (YMPiPCaptionClearPending) return;
    YMPiPCaptionClearPending = YES;
    NSUInteger epoch = YMPiPCaptionEpoch;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        YMPiPCaptionClearPending = NO;
        if (epoch != YMPiPCaptionEpoch) return; // newer content landed
        CaptionOverlay.imageView.image = nil;
        YMPiPApplyCaptionLift();
    });
}

// Explicit off (CC toggle, teardown): clear at once. The debounce above is
// only for transient cue-swap gaps.
static void YMPiPDismissCaptions(void) {
    YMPiPCaptionEpoch++; // cancel any pending debounced clear
    YMPiPCaptionClearPending = NO;
    if (!CaptionOverlay) return;
    CaptionOverlay.imageView.image = nil;
    YMPiPApplyCaptionLift();
}

// Live re-read of the CC toggle (activeCaptionTrack is nil when off): toggling
// off quiets all caption callbacks, so the state must be read, not awaited.
static void YMPiPRefreshCaptionState(void) {
    id controller = ActiveCaptionController;
    if (!controller) return;
    @try {
        CaptionTrackActive = [controller valueForKey:@"activeCaptionTrack"] != nil;
        CaptionStateKnown = YES;
    } @catch (id ex) {}
}

static void YMPiPRenderCaptions(void) {
    if (!CaptionOverlay) return;
    // Follow the CC toggle (caption track nil = off). The view's hidden state
    // is NOT this — the mini player hides it too, where we keep rendering.
    if (CaptionStateKnown && (!CaptionTrackActive || CaptionUserHidden)) {
        YMPiPDismissCaptions();
        return;
    }
    UIView *captionView = ActiveCaptionView;
    if (!captionView) {
        // Same debounced clear when the view is transiently gone.
        YMPiPDebouncedClear();
        return;
    }

    // Minimized to the mini player, YouTube hides this surface and draws its
    // own. We still snapshot it: reveal just for the render, then restore
    // (text stays current via the controller's separate _captionsHidden flag).
    BOOL wasHidden = captionView.hidden;
    CGFloat wasAlpha = captionView.alpha;
    CGRect wasBounds = captionView.bounds;
    BOOL relaidOut = NO;
    captionView.hidden = NO;
    if (wasAlpha <= 0.01) captionView.alpha = 1.0;

    CGSize size = captionView.bounds.size;
    if (size.width <= 0 || size.height <= 0) {
        // Collapsed watch view: lay the caption surface out to the PiP video
        // rect so it has a canvas to draw on.
        CGSize target = CaptionOverlay.bounds.size;
        if (target.width > 0 && target.height > 0) {
            captionView.bounds = (CGRect){captionView.bounds.origin, target};
            size = captionView.bounds.size;
            relaidOut = YES;
        }
    }
    // Lay out before measuring: at a cue swap new labels can be pending layout
    // (CA commit runs after our async render) and a stale crop blinks a frame.
    [captionView setNeedsLayout];
    [captionView layoutIfNeeded];

    UIImage *image = nil;
    BOOL hasContent = NO;
    if (size.width > 0 && size.height > 0) {
        // Measure one text line and the band; scale the line to the fixed
        // target (lines are the unit — bands grow with cue lines/rows).
        CGFloat lineHeight = 0;
        CGRect band = YMPiPCaptionTextRect(captionView, &lineHeight);
        if (!CGRectIsNull(band)) {
            // Tight pad: just the caption box chrome around the text.
            CGFloat padX = lineHeight * 0.3;
            CGFloat padY = lineHeight * 0.12;
            band = CGRectIntersection(CGRectInset(band, -padX, -padY), (CGRect){CGPointZero, size});
        } else {
            // No line labels (unknown surface): pixel fallback.
            band = YMPiPCaptionInkRect(captionView, size, &lineHeight);
            if (!CGRectIsNull(band))
                band = CGRectIntersection(CGRectInset(band, -4, -4), (CGRect){CGPointZero, size});
        }
        hasContent = !CGRectIsNull(band) && !CGRectIsEmpty(band);

        if (hasContent) {
            // Remember where the cue sat so the lift keeps its row/column.
            CaptionOverlay.normalizedBand = CGRectMake(band.origin.x / size.width,
                                                       band.origin.y / size.height,
                                                       band.size.width / size.width,
                                                       band.size.height / size.height);

            CGFloat videoWidth = CaptionOverlay.bounds.size.width;
            // One fixed point size for every window (min/max as guardrails).
            CGFloat targetLine = MAX(kYMPiPCaptionMinLineHeight, MIN(kYMPiPCaptionMaxLineHeight, kYMPiPCaptionLineHeight));
            CGFloat refHeight = lineHeight > 0 ? lineHeight : band.size.height;
            if (!(refHeight > 0)) refHeight = targetLine;
            CGFloat scale = targetLine / refHeight;
            // Never render wider than the video rect itself.
            if (videoWidth > 0 && band.size.width * scale > videoWidth)
                scale = videoWidth / band.size.width;

            // Render once into the final-size canvas: vectors at display
            // resolution, no resampling anywhere — stays crisp.
            CGFloat outW = band.size.width * scale;
            CGFloat outH = band.size.height * scale;
            CGFloat screenScale = UIScreen.mainScreen.scale;
            UIGraphicsBeginImageContextWithOptions(CGSizeMake(outW, outH), NO, screenScale);
            CGContextRef ctx = UIGraphicsGetCurrentContext();
            if (ctx) {
                CGContextScaleCTM(ctx, scale, scale);
                CGContextTranslateCTM(ctx, -band.origin.x, -band.origin.y);
                [captionView.layer renderInContext:ctx];
            }
            image = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
        }
    }

    // Restore the in-app presentation state.
    if (relaidOut) {
        captionView.bounds = wasBounds;
        [captionView setNeedsLayout];
    }
    captionView.hidden = wasHidden;
    captionView.alpha = wasAlpha;
    if (hasContent && image) {
        // Commit: invalidate any pending clear, swap the image in one go.
        YMPiPCaptionEpoch++;
        CaptionOverlay.imageView.image = image;
        // Re-position: the rendered size can change between cues.
        YMPiPApplyCaptionLift();
    } else {
        // Empty (cue swap or real gap): keep the previous image briefly.
        YMPiPDebouncedClear();
    }
}

// Controls-strip classes, watched once each: AVKit fades its controls and
// nothing notifies us, so setAlpha:/setHidden: are swizzled per class (found
// by the scan — no name guessing, no global UIView hook) to re-lift captions
// the moment the seekbar shows or hides.
static Class YMPiPWatchedClasses[8];

static void YMPiPWatchControlsClass(Class cls) {
    if (!cls) return;
    NSUInteger slot = 8;
    for (NSUInteger i = 0; i < 8; i++) {
        if (YMPiPWatchedClasses[i] == cls) return;
        if (slot == 8 && !YMPiPWatchedClasses[i]) slot = i;
    }
    if (slot == 8) return;
    YMPiPWatchedClasses[slot] = cls;

    SEL alphaSel = @selector(setAlpha:);
    Method alphaMethod = class_getInstanceMethod(cls, alphaSel);
    if (alphaMethod) {
        IMP orig = method_getImplementation(alphaMethod);
        class_replaceMethod(cls, alphaSel, imp_implementationWithBlock(^(id view, CGFloat alpha) {
            ((void (*)(id, SEL, CGFloat))orig)(view, alphaSel, alpha);
            if (PiPSessionActive) YMPiPApplyCaptionLift();
        }), method_getTypeEncoding(alphaMethod));
    }
    SEL hiddenSel = @selector(setHidden:);
    Method hiddenMethod = class_getInstanceMethod(cls, hiddenSel);
    if (hiddenMethod) {
        IMP orig = method_getImplementation(hiddenMethod);
        class_replaceMethod(cls, hiddenSel, imp_implementationWithBlock(^(id view, BOOL hidden) {
            ((void (*)(id, SEL, BOOL))orig)(view, hiddenSel, hidden);
            if (PiPSessionActive) YMPiPApplyCaptionLift();
        }), method_getTypeEncoding(hiddenMethod));
    }
}

// Walks the PiP window for the controls strip: wide, thin-to-medium views
// near the overlay's bottom edge (AVKit's ~3pt track and ~44pt row — not in
// the dump, so match structurally). best = topmost visible match's rise.
// Plain C recursion (self-referencing blocks need __block).
static void YMPiPScanControlsStrip(UIView *view, UIView *root, UIView *overlay, CGFloat bottom, CGFloat refWidth, CGFloat *best) {
    // Skip the caption overlay's own subtree — its imageView would match and
    // lift captions forever.
    if (!view || view == overlay) return;
    CGRect frame = [view convertRect:view.bounds toView:root];
    CGFloat height = frame.size.height;
    CGFloat width = frame.size.width;
    if (height >= 1 && height <= 48 && width >= refWidth * 0.35) {
        CGFloat bottomGap = bottom - CGRectGetMaxY(frame);
        if (bottomGap >= -8 && bottomGap <= 60) {
            // Hidden controls don't lift (captions drop near the bottom), but
            // their class is still watched so fading back in re-lifts at once.
            if (!view.hidden && view.alpha > 0.05) {
                CGFloat inset = bottom - CGRectGetMinY(frame);
                if (inset > *best) *best = inset;
            }
            YMPiPWatchControlsClass([view class]);
        }
    }
    for (UIView *sub in view.subviews)
        YMPiPScanControlsStrip(sub, root, overlay, bottom, refWidth, best);
}

static CGFloat YMPiPScrubberInset(UIView *overlay) {
    if (!overlay) return 0;
    UIView *root = overlay;
    while (root.superview) root = root.superview;
    CGSize rootSize = root.bounds.size;
    if (rootSize.height <= 0 || rootSize.width <= 0) return 0;
    CGRect overlayFrame = [overlay convertRect:overlay.bounds toView:root];
    CGFloat bottom = CGRectGetMaxY(overlayFrame);
    if (bottom <= 0) return 0;

    CGFloat best = 0;
    YMPiPScanControlsStrip(root, root, overlay, bottom, rootSize.width, &best);
    return best;
}

// Places the caption at its cue's layout (9 positions) from where it sat in
// the source canvas. Bottom rows — and anything overlapping the strip — lift
// above the seekbar. Exact point size, clamped inside the video rect.
static void YMPiPApplyCaptionLift(void) {
    if (!CaptionOverlay) return;
    UIImage *image = CaptionOverlay.imageView.image;
    if (!image) {
        CaptionOverlay.imageView.frame = CGRectZero;
        return;
    }
    CGFloat inset = YMPiPScrubberInset(CaptionOverlay);
    // No visible strip: small bottom gap (lift only when there is a seekbar).
    if (inset <= 0) inset = 8;
    // Never lift more than half of the video height.
    CGFloat maxInset = CaptionOverlay.bounds.size.height / 2.0;
    if (inset > maxInset) inset = maxInset;

    CGSize overlaySize = CaptionOverlay.bounds.size;
    CGSize imgSize = image.size; // exact point size; must not be scaled
    CGRect band = CaptionOverlay.normalizedBand;
    BOOL hasBand = !CGRectIsNull(band) && !CGRectIsEmpty(band) &&
                   band.size.width > 0 && band.size.height > 0;

    // Column: keep the cue's alignment (left/center/right).
    CGFloat leftPad = hasBand ? CGRectGetMinX(band) : 0;
    CGFloat rightPad = hasBand ? 1 - CGRectGetMaxX(band) : 0;
    CGFloat x;
    if (hasBand && leftPad + 0.02 < rightPad) {
        x = leftPad * overlaySize.width;
    } else if (hasBand && rightPad + 0.02 < leftPad) {
        x = overlaySize.width - rightPad * overlaySize.width - imgSize.width;
    } else {
        x = (overlaySize.width - imgSize.width) / 2;
    }

    // Row: keep the cue's row (top/middle/bottom); bottom clears the scrubber.
    CGFloat topPad = hasBand ? CGRectGetMinY(band) : 0;
    CGFloat bottomPad = hasBand ? 1 - CGRectGetMaxY(band) : 0;
    CGFloat y;
    if (hasBand && topPad + 0.02 < bottomPad) {
        y = topPad * overlaySize.height;
    } else if (hasBand && bottomPad + 0.02 < topPad) {
        y = overlaySize.height - inset - imgSize.height - 2;
    } else if (hasBand) {
        y = (overlaySize.height - imgSize.height) / 2;
    } else {
        y = overlaySize.height - inset - imgSize.height - 2;
    }

    // Keep the captions inside the video rect and off the scrubber strip.
    CGFloat maxY = overlaySize.height - inset - imgSize.height - 2;
    if (y > maxY) y = maxY;
    if (y < 0) y = 0;
    if (x + imgSize.width > overlaySize.width) x = overlaySize.width - imgSize.width;
    if (x < 0) x = 0;
    CaptionOverlay.imageView.frame = CGRectMake(x, y, imgSize.width, imgSize.height);
}

static void YMPiPInstallOverlay(UIView *videoView) {
    if (!videoView) return;
    if (YMPiPNonYTPiP()) { YMPiPDetachCaptions(); return; }   // another player owns this PiP
    PiPVideoView = videoView;
    if (!CaptionOverlay)
        CaptionOverlay = [[YMPiPCaptionOverlay alloc] initWithFrame:CGRectZero];
    if (CaptionOverlay.superview != videoView)
        [videoView addSubview:CaptionOverlay];
    CaptionOverlay.frame = YMPiPVideoRect(videoView);
    YMPiPApplyCaptionLift();
    [videoView bringSubviewToFront:CaptionOverlay];
}

static void YMPiPDetachCaptions(void) {
    YMPiPCaptionEpoch++; // invalidate any pending debounced clear
    [CaptionOverlay removeFromSuperview];
    CaptionOverlay.imageView.image = nil;
    PiPVideoView = nil;
}

static void YMPiPResolveMode(AVPictureInPictureController *pip) {
    if (PiPCaptionMode != 0) return;
    if (YMPiPIsSampleBufferContent(pip) || YMPiPPiPVideoView(pip))
        PiPCaptionMode = 1;
}

static void YMPiPAttachCaptions(AVPictureInPictureController *pip) {
    if (!pip) return;
    YMPiPResolveMode(pip);
    if (PiPCaptionMode != 1) return;
    UIView *videoView = PiPVideoView;
    if (!videoView)
        videoView = YMPiPPiPVideoView(pip);
    YMPiPInstallOverlay(videoView);
}

// Runs after the transition settles: all AVKit probes and rasterization
// happen here, never inside a start/stop transition.
static void YMPiPPerformRender(AVPictureInPictureController *pip) {
    if (!PiPSessionActive || ActivePiP != pip) {
        RenderScheduled = NO;
        return;
    }
    // Transition in flight: touching AVKit now can deadlock. Wait, then render.
    if (!YMPiPSettled()) {
        NSTimeInterval remaining = 1.5 - ([NSDate timeIntervalSinceReferenceDate] - PiPTransitionAt);
        if (remaining > 0) {
            RenderScheduled = YES; // keep this chain exclusive while it waits
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                YMPiPPerformRender(pip);
            });
        } else {
            RenderScheduled = NO;
        }
        return;
    }
    RenderScheduled = NO;
    // A transition is not a real session yet; wait until PiP is truly active.
    if (!pip.isPictureInPictureActive) return;
    if (!IS_ENABLED(PiPCaptions) || YMPiPNonYTPiP()) {
        YMPiPDetachCaptions();
        return;
    }
    YMPiPRefreshCaptionState();
    YMPiPAttachCaptions(pip);
    if (PiPCaptionMode == 1)
        YMPiPRenderCaptions();
}

static void YMPiPScheduleRender(void) {
    if (RenderScheduled || !ActivePiP) return;
    RenderScheduled = YES;
    AVPictureInPictureController *pip = ActivePiP;
    dispatch_async(dispatch_get_main_queue(), ^{
        YMPiPPerformRender(pip);
    });
}

static void YMPiPCaptionControllerDidUpdate(id controller) {
    if ([controller respondsToSelector:@selector(captionView)])
        ActiveCaptionView = [controller captionView];
    // Refresh the app's CC toggle state (KVC falls back to the _captionsHidden
    // ivar; the setter is not the only writer).
    @try {
        CaptionUserHidden = [[controller valueForKey:@"captionsHidden"] boolValue];
    } @catch (id ex) {}
    if (!PiPSessionActive) return;
    YMPiPScheduleRender();
}

static void YMPiPPiPDidStart(AVPictureInPictureController *pip) {
    ActivePiP = pip;
    PiPSessionActive = YES;
    // Transition already stamped; the render waits for it to settle.
    YMPiPScheduleRender();
}

static void YMPiPPiPDidStop(void) {
    PiPSessionActive = NO;
    PiPCaptionMode = 0;
    PiPSettling = YES;
    PiPTransitionAt = [NSDate timeIntervalSinceReferenceDate];
    ActivePiP = nil;
    YMPiPDetachCaptions();
}

%hook YTCaptionViewController

- (void)setCurrentMediaTime:(YMCaptionMediaTime)time {
    %orig;
    YMPiPCaptionControllerDidUpdate(self);
}

- (void)setCaptionsHidden:(BOOL)hidden {
    %orig;
    YMPiPCaptionControllerDidUpdate(self);
}

- (void)clearCaptions {
    %orig;
    YMPiPCaptionControllerDidUpdate(self);
}

%end

%hook YTFormat3CaptionViewController

// Overrides the base; hook directly in case super is not called.
- (void)setCaptionsHidden:(BOOL)hidden {
    %orig;
    YMPiPCaptionControllerDidUpdate(self);
}

- (void)updateWithMediaTime:(double)time {
    %orig;
    YMPiPCaptionControllerDidUpdate(self);
}

%end

// The CC toggle is a caption-track selection (nil = off) on MLCaptionController,
// not setCaptionsHidden:. Follow it instantly in both directions.
%hook MLInnerTubeCaptionController

- (void)setActiveCaptionTrack:(id)track selectionReason:(long long)reason {
    %orig;
    ActiveCaptionController = self;
    CaptionTrackActive = (track != nil);
    CaptionStateKnown = YES;
    if (!PiPSessionActive) return;
    if (track) YMPiPScheduleRender(); else YMPiPDismissCaptions();
}

- (void)setSelectedCaptionTrack:(id)track selectionReason:(long long)reason {
    %orig;
    ActiveCaptionController = self;
    CaptionTrackActive = (track != nil);
    CaptionStateKnown = YES;
    if (!PiPSessionActive) return;
    if (track) YMPiPScheduleRender(); else YMPiPDismissCaptions();
}

%end

%hook YTPlayerViewController

- (void)setActiveCaptionTrack:(id)track source:(long long)source {
    %orig;
    CaptionTrackActive = (track != nil);
    CaptionStateKnown = YES;
    if (!PiPSessionActive) return;
    if (track) YMPiPScheduleRender(); else YMPiPDismissCaptions();
}

%end

%hook AVPictureInPictureController

- (void)startPictureInPicture {
    %orig;
    // Returns while the start transition is still in flight — never touch PiP
    // state here (deadlock). Stamp it; the render waits until it settles.
    ActivePiP = self;
    PiPSessionActive = YES;
    YMPiPNoteTransition();
    YMPiPScheduleRender();
}

- (void)stopPictureInPicture {
    YMPiPNoteTransition();
    %orig;
}

%end

%hook MLPIPController

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    %orig;
    YMPiPPiPDidStart(pictureInPictureController);
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    %orig;
    YMPiPPiPDidStop();
}

%end

%hook MLPIPControllerImpl

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    %orig;
    YMPiPPiPDidStart(pictureInPictureController);
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    %orig;
    YMPiPPiPDidStop();
}

%end

%group PlayerLayerCaption

%hook AVPictureInPicturePlayerLayerView

- (void)layoutSubviews {
    %orig;
    if (!PiPSessionActive) return;
    // Layout during the start/stop animation: AVKit re-entry deadlocks. Wait.
    if (!YMPiPSettled()) return;
    if (!IS_ENABLED(PiPCaptions)) {
        YMPiPDetachCaptions();
        return;
    }
    // The sample-buffer subclass lays itself out and hosts a different video view.
    if ([NSStringFromClass(object_getClass(self)) hasPrefix:@"AVPictureInPictureSampleBufferDisplayLayerView"]) return;
    PiPCaptionMode = 1;
    YMPiPInstallOverlay((UIView *)self);
}

%end

%end

%group SBDLCaption

%hook AVPictureInPictureSampleBufferDisplayLayerView

- (void)layoutSubviews {
    %orig;
    if (!PiPSessionActive) return;
    // Layout during the start/stop animation: AVKit re-entry deadlocks. Wait.
    if (!YMPiPSettled()) return;
    if (!IS_ENABLED(PiPCaptions)) {
        YMPiPDetachCaptions();
        return;
    }
    PiPCaptionMode = 1;
    YMPiPInstallOverlay((UIView *)self);
}

%end

%end

%ctor {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{ PiPCaptions: @YES }];
    if (!IS_ENABLED(EnablePiP)) return;
    %init;
    if (objc_getClass("AVPictureInPicturePlayerLayerView"))
        %init(PlayerLayerCaption);
    if (objc_getClass("AVPictureInPictureSampleBufferDisplayLayerView"))
        %init(SBDLCaption);
}