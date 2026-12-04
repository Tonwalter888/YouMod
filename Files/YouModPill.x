#import "Headers.h"

extern BOOL useBackwardIconForButton;

#pragma mark - Toast stack

// Toasts stack upward from the bottom of the overlay instead of replacing each other:
// persistent ones (download progress) lowest, then the rest. A new toast goes on top; when
// a lower one goes away, the ones above move down.
static const void *kYMToastListKey = &kYMToastListKey;
static const void *kYMToastBottomKey = &kYMToastBottomKey;
static const void *kYMToastPersistentKey = &kYMToastPersistentKey;
static const NSUInteger kYMToastMaxTransient = 3;
static const CGFloat kYMToastSpacing = 8.0;
static const CGFloat kYMToastSpacingLarge = 16.0;   // above taller toasts (download progress)

static NSMutableArray<UIView *> *YMToastList(UIView *parent) {
    NSMutableArray *list = objc_getAssociatedObject(parent, kYMToastListKey);
    if (!list) {
        list = [NSMutableArray array];
        objc_setAssociatedObject(parent, kYMToastListKey, list, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [list filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(UIView *v, NSDictionary *b) { return v.superview == parent; }]];
    return list;
}

static BOOL YMToastIsDismissing(UIView *v) {
    return [v respondsToSelector:@selector(isDismissing)] && [(id)v isDismissing];
}

static void YMToastDismiss(UIView *v) {
    if ([v respondsToSelector:@selector(dismiss)]) [(id)v dismiss];
    else [v removeFromSuperview];
}

static CGFloat YMToastHeight(UIView *v) {
    CGFloat h = v.bounds.size.height;
    return h > 0 ? h : [v systemLayoutSizeFittingSize:UILayoutFittingCompressedSize].height;
}

static void YMToastApplyPositions(UIView *parent) {
    NSArray<UIView *> *list = [YMToastList(parent) copy];
    CGFloat cursor = 12.0;
    for (NSInteger pass = 0; pass < 2; pass++) {
        if (pass == 1) cursor = MAX(cursor, 60.0);   // plain toasts keep their old spot above the tab bar
        for (UIView *v in list) {   // oldest lowest
            BOOL persistent = [objc_getAssociatedObject(v, kYMToastPersistentKey) boolValue];
            if (persistent != (pass == 0)) continue;
            NSLayoutConstraint *bottom = objc_getAssociatedObject(v, kYMToastBottomKey);
            bottom.constant = -cursor;
            CGFloat h = YMToastHeight(v);
            cursor += h + (h > 50.0 ? kYMToastSpacingLarge : kYMToastSpacing);
        }
    }
}

void YMToastRelayout(UIView *parent) {
    if (!parent) return;
    YMToastApplyPositions(parent);
    [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0.3
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ [parent layoutIfNeeded]; } completion:nil];
}

void YMToastNoteHeight(UIView *toast) {
    static const void *kHeightKey = &kHeightKey;
    CGFloat height = toast.bounds.size.height;
    CGFloat last = [objc_getAssociatedObject(toast, kHeightKey) doubleValue];
    if (height <= 0 || fabs(height - last) < 0.5) return;
    objc_setAssociatedObject(toast, kHeightKey, @(height), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView *parent = toast.superview;
    if (parent) dispatch_async(dispatch_get_main_queue(), ^{ YMToastRelayout(parent); });
}

void YMToastPresent(UIView *parent, UIView *toast, BOOL persistent, NSArray<NSLayoutConstraint *> *constraints) {
    if (!parent || !toast) return;
    NSMutableArray<UIView *> *list = YMToastList(parent);
    // The same message twice replaces the older copy instead of stacking.
    if ([toast isKindOfClass:[YouModPillView class]]) {
        NSString *text = ((YouModPillView *)toast).messageLabel.text;
        for (UIView *v in [list copy])
            if ([v isKindOfClass:[YouModPillView class]] && [((YouModPillView *)v).messageLabel.text isEqualToString:text]) YMToastDismiss(v);
    }
    objc_setAssociatedObject(toast, kYMToastPersistentKey, @(persistent), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [parent addSubview:toast];
    [list addObject:toast];
    NSLayoutConstraint *bottom = [toast.bottomAnchor constraintEqualToAnchor:parent.safeAreaLayoutGuide.bottomAnchor constant:persistent ? -12.0 : -60.0];
    objc_setAssociatedObject(toast, kYMToastBottomKey, bottom, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [NSLayoutConstraint activateConstraints:[constraints arrayByAddingObject:bottom]];

    // Too many plain toasts: the oldest goes.
    NSMutableArray<UIView *> *transient = [NSMutableArray array];
    for (UIView *v in list)
        if (![objc_getAssociatedObject(v, kYMToastPersistentKey) boolValue] && !YMToastIsDismissing(v)) [transient addObject:v];
    while (transient.count > kYMToastMaxTransient) { YMToastDismiss(transient.firstObject); [transient removeObjectAtIndex:0]; }

    // Place the new toast without animating its frame, then move the others aside.
    [UIView performWithoutAnimation:^{
        YMToastApplyPositions(parent);
        [parent layoutIfNeeded];
    }];
}

#pragma mark - YouModPillView Implementation

static NSInteger YouModPillSequence = 0;

@implementation YouModPillView

+ (NSInteger)nextAnimationSequence {
    return ++YouModPillSequence;
}

+ (NSInteger)currentAnimationSequence {
    return YouModPillSequence;
}

+ (void)dismissExistingPillsInView:(UIView *)parentView completion:(void (^)(void))completion {
    if (!parentView) {
        if (completion) completion();
        return;
    }
    NSMutableArray<UIView *> *existingPills = [NSMutableArray array];
    for (UIView *sub in [parentView.subviews copy]) {
        if ([sub isKindOfClass:[YouModPillView class]] || [sub isKindOfClass:[YMDownloadProgressView class]]) {
            [existingPills addObject:sub];
        }
    }

    if (existingPills.count == 0) {
        if (completion) completion();
        return;
    }

    __block NSInteger remaining = existingPills.count;
    void (^didDismiss)(void) = ^{
        remaining--;
        if (remaining <= 0 && completion) completion();
    };
    for (UIView *pill in existingPills) {
        if ([pill isKindOfClass:[YouModPillView class]]) {
            [(YouModPillView *)pill dismissWithCompletion:didDismiss];
        } else if ([pill isKindOfClass:[YMDownloadProgressView class]]) {
            [(YMDownloadProgressView *)pill dismissWithCompletion:didDismiss];
        } else {
            [pill removeFromSuperview];
            didDismiss();
        }
    }
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(appDidEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(appDidEnterBackground) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(appDidEnterBackground) name:UISceneDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(appDidEnterBackground) name:UISceneWillDeactivateNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    UIView *oldParent = self.superview;
    if (!newSuperview && oldParent) dispatch_async(dispatch_get_main_queue(), ^{ YMToastRelayout(oldParent); });
}

- (void)appDidEnterBackground {
    self.isDismissing = YES;
    [self.progressOverlay.layer removeAllAnimations];
    [self.layer removeAllAnimations];
    self.alpha = 0.0;
    [self removeFromSuperview];
}

+ (instancetype)showInView:(UIView *)parentView message:(NSString *)message buttonTitle:(NSString *)buttonTitle action:(void (^)(void))action duration:(NSTimeInterval)duration {
    if (!parentView || [UIApplication sharedApplication].applicationState == UIApplicationStateBackground) return nil;

    YouModPillView *view = [[YouModPillView alloc] initWithFrame:CGRectZero];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    view.clipsToBounds = YES;
    view.layer.cornerRadius = 22.0;
    view.onAction = action;
    view.totalDuration = duration;
    view.remainingDuration = duration;
    view.isPaused = NO;
    // Plain pills carry the info icon; success/error variants add their own.
    view.showsInfoIcon = YES;

    // Base layer (revealed as progress depletes): frosted light gray.
    YouModApplyFrostedPanelBackgroundToView(view);

    // Progress overlay (shrinks from right to left)
    UIView *progressOverlay = [[UIView alloc] initWithFrame:CGRectZero];
    progressOverlay.translatesAutoresizingMaskIntoConstraints = YES;
    progressOverlay.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:0.12];
    progressOverlay.userInteractionEnabled = NO;
    progressOverlay.layer.anchorPoint = CGPointMake(0, 0.5);
    progressOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    view.progressOverlay = progressOverlay;
    [view addSubview:progressOverlay];

    // Message label
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = message;
    label.textColor = [UIColor labelColor];
    label.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    label.numberOfLines = 2;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    view.messageLabel = label;
    [view addSubview:label];

    // Info icon (trailing side): fills the reserved gap when there is no action
    // or status icon; hidden in layoutSubviews for success/error variants.
    UIImageSymbolConfiguration *infoConfig = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    UIImageView *infoIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"info.circle" withConfiguration:infoConfig]];
    infoIcon.tintColor = [UIColor secondaryLabelColor];
    infoIcon.hidden = YES;
    infoIcon.translatesAutoresizingMaskIntoConstraints = NO;
    view.infoIconView = infoIcon;
    [view addSubview:infoIcon];

    // Icon button (right side)
    BOOL showButton = (buttonTitle != nil || action != nil);
    UIButton *button = nil;

    if (showButton) {
        button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.translatesAutoresizingMaskIntoConstraints = NO;

        NSString *iconName = useBackwardIconForButton ? @"backward.fill" : @"forward.end.fill";
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightMedium];
        UIImage *icon = [UIImage systemImageNamed:iconName withConfiguration:config];
        [button setImage:icon forState:UIControlStateNormal];
        button.tintColor = [UIColor labelColor];
        button.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:0.12];
        button.layer.cornerRadius = 16.0;
        button.clipsToBounds = YES;
        [button addTarget:view action:@selector(actionButtonTapped) forControlEvents:UIControlEventTouchUpInside];
        view.actionButton = button;
        [view addSubview:button];
    }

    // Internal layout
    if (showButton) {
        [NSLayoutConstraint activateConstraints:@[
            [label.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:16.0],
            [label.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
            [label.trailingAnchor constraintEqualToAnchor:button.leadingAnchor constant:-10.0],

            [button.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-8.0],
            [button.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
            [button.widthAnchor constraintEqualToConstant:32.0],
            [button.heightAnchor constraintEqualToConstant:32.0]
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [label.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:16.0],
            [label.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
            [label.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-40.0],

            [infoIcon.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-12.0],
            [infoIcon.centerYAnchor constraintEqualToAnchor:view.centerYAnchor]
        ]];
    }

    // Pan gesture for interactive dismissal
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:view action:@selector(handlePan:)];
    [view addGestureRecognizer:pan];

    // Stack above whatever is already showing (YMToastPresent), centered horizontally.
    [view presentInView:parentView widthMultiplier:0.85];

    return view;
}

- (void)presentInView:(UIView *)parentView widthMultiplier:(CGFloat)multiplier {
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) return;
    YMToastPresent(parentView, self, NO, @[
        [self.centerXAnchor constraintEqualToAnchor:parentView.centerXAnchor],
        [self.heightAnchor constraintEqualToConstant:44.0],
        [self.widthAnchor constraintLessThanOrEqualToAnchor:parentView.widthAnchor multiplier:multiplier],
    ]);
    // Rise into place on top of the stack
    self.transform = CGAffineTransformMakeTranslation(0, 16);
    self.alpha = 0.0;
    [UIView animateWithDuration:0.4 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0.5 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.alpha = 1.0;
        self.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        if (self.totalDuration > 0 && !self.isDismissing) [self startProgressAnimation];
    }];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    YMToastNoteHeight(self);
    // The info icon only has reserved space on button-less pills; hide it
    // whenever an action button is present.
    self.infoIconView.hidden = self.actionButton != nil || !self.showsInfoIcon;
    if (self.progressOverlay.layer.animationKeys.count == 0 || self.isPaused) {
        self.progressOverlay.frame = CGRectMake(0, 0, self.bounds.size.width, self.bounds.size.height);
    }
}

- (void)startProgressAnimation {
    if (self.remainingDuration <= 0 || self.isDismissing) return;

    self.progressOverlay.frame = CGRectMake(0, 0, self.bounds.size.width, self.bounds.size.height);

    [UIView animateWithDuration:self.remainingDuration delay:0 options:UIViewAnimationOptionCurveLinear animations:^{
        self.progressOverlay.transform = CGAffineTransformMakeScale(0.001, 1.0);
        self.progressOverlay.alpha = 0.0;
    } completion:^(BOOL finished) {
        if (finished && !self.isPaused && self.superview && !self.isDismissing) {
            [self dismiss];
        }
    }];
}

- (void)pauseProgress {
    if (self.isPaused || self.isDismissing) return;
    self.isPaused = YES;

    CALayer *presentationLayer = self.progressOverlay.layer.presentationLayer;
    CGFloat currentScaleX = 1.0;
    if (presentationLayer) {
        CATransform3D t = presentationLayer.transform;
        currentScaleX = t.m11;
    }

    [self.progressOverlay.layer removeAllAnimations];
    currentScaleX = MAX(0.001, MIN(currentScaleX, 1.0));
    self.progressOverlay.transform = CGAffineTransformMakeScale(currentScaleX, 1.0);
    self.progressOverlay.alpha = currentScaleX;
    self.remainingDuration = self.totalDuration * currentScaleX;
}

- (void)resumeProgress {
    if (!self.isPaused || self.isDismissing) return;
    self.isPaused = NO;

    if (self.remainingDuration <= 0) {
        [self dismiss];
        return;
    }

    [UIView animateWithDuration:self.remainingDuration delay:0 options:UIViewAnimationOptionCurveLinear animations:^{
        self.progressOverlay.transform = CGAffineTransformMakeScale(0.001, 1.0);
        self.progressOverlay.alpha = 0.0;
    } completion:^(BOOL finished) {
        if (finished && !self.isPaused && self.superview && !self.isDismissing) {
            [self dismiss];
        }
    }];
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    if (self.alpha < 1.0 || self.isDismissing) {
        gesture.enabled = NO;
        gesture.enabled = YES;
        return;
    }

    CGPoint translation = [gesture translationInView:self.superview];
    CGPoint velocity = [gesture velocityInView:self.superview];

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            [self pauseProgress];
            break;

        case UIGestureRecognizerStateChanged:
            self.transform = CGAffineTransformMakeTranslation(0, translation.y);
            break;

        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            CGFloat distanceThreshold = 30.0;
            CGFloat velocityThreshold = 500.0;
            BOOL shouldDismiss = (fabs(translation.y) > distanceThreshold) || (fabs(velocity.y) > velocityThreshold);

            if (shouldDismiss) {
                CGFloat direction = (translation.y < 0) ? -1.0 : 1.0;
                [self dismissInDirection:direction velocity:fabs(velocity.y)];
            } else {
                // Snap back
                [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.5 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
                    self.transform = CGAffineTransformIdentity;
                } completion:^(BOOL finished) {
                    [self resumeProgress];
                }];
            }
            break;
        }
        default:
            break;
    }
}

- (void)dismissInDirection:(CGFloat)direction velocity:(CGFloat)velocity {
    if (self.isDismissing) return;
    self.isDismissing = YES;
    [self.progressOverlay.layer removeAllAnimations];
    [self.layer removeAllAnimations];
    CGFloat offscreenY = direction < 0 ? -(self.frame.size.height + 80) : (self.frame.size.height + 80);
    CGFloat animDuration = velocity > 500 ? 0.2 : 0.35;

    [UIView animateWithDuration:animDuration delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self.transform = CGAffineTransformMakeTranslation(0, offscreenY);
        self.alpha = 0.0;
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
    }];
}

- (void)actionButtonTapped {
    if (self.onAction) self.onAction();
    [self dismiss];
}

- (void)dismissWithCompletion:(void (^)(void))completion {
    if (self.isDismissing) {
        if (completion) completion();
        return;
    }
    self.isDismissing = YES;
    [self.progressOverlay.layer removeAllAnimations];
    [self.layer removeAllAnimations];
    [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self.transform = CGAffineTransformMakeTranslation(0, 60);
        self.alpha = 0.0;
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
        if (completion) completion();
    }];
}

- (void)dismiss {
    [self dismissWithCompletion:nil];
}

+ (instancetype)showSuccessInView:(UIView *)parentView message:(NSString *)message duration:(NSTimeInterval)duration {
    YouModPillView *view = [self showInView:parentView message:message buttonTitle:nil action:nil duration:duration];
    if (view) {
        view.showsInfoIcon = NO;
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
        UIImageView *iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle.fill" withConfiguration:config]];
        iconView.tintColor = [UIColor systemGreenColor];
        iconView.translatesAutoresizingMaskIntoConstraints = NO;
        [view addSubview:iconView];
        [NSLayoutConstraint activateConstraints:@[
            [iconView.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-12.0],
            [iconView.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        ]];
    }
    return view;
}

+ (instancetype)showErrorInView:(UIView *)parentView message:(NSString *)message duration:(NSTimeInterval)duration {
    YouModPillView *view = [self showInView:parentView message:message buttonTitle:nil action:nil duration:duration];
    if (view) {
        view.showsInfoIcon = NO;
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
        UIImageView *iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"xmark.circle.fill" withConfiguration:config]];
        iconView.tintColor = [UIColor systemRedColor];
        iconView.translatesAutoresizingMaskIntoConstraints = NO;
        [view addSubview:iconView];
        [NSLayoutConstraint activateConstraints:@[
            [iconView.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-12.0],
            [iconView.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        ]];
    }
    return view;
}

+ (instancetype)showDownloadCompleteDialogInView:(UIView *)parentView message:(NSString *)message saveHandler:(void (^)(void))saveHandler shareHandler:(void (^)(void))shareHandler duration:(NSTimeInterval)duration {
    if (!parentView || [UIApplication sharedApplication].applicationState == UIApplicationStateBackground) return nil;

    YouModPillView *view = [[YouModPillView alloc] initWithFrame:CGRectZero];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    view.clipsToBounds = YES;
    view.layer.cornerRadius = 22.0;
    view.totalDuration = duration;
    view.remainingDuration = duration;
    view.isPaused = NO;

    // Base layer (revealed as progress depletes): frosted light gray.
    YouModApplyFrostedPanelBackgroundToView(view);

    // Progress overlay (shrinks from right to left)
    UIView *progressOverlay = [[UIView alloc] initWithFrame:CGRectZero];
    progressOverlay.translatesAutoresizingMaskIntoConstraints = YES;
    progressOverlay.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:0.12];
    progressOverlay.userInteractionEnabled = NO;
    progressOverlay.layer.anchorPoint = CGPointMake(0, 0.5);
    progressOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    view.progressOverlay = progressOverlay;
    [view addSubview:progressOverlay];

    // Message label
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = message;
    label.textColor = [UIColor labelColor];
    label.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    label.numberOfLines = 1;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    view.messageLabel = label;
    [view addSubview:label];

    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightMedium];

    // Save button (left of share button)
    UIButton *saveButton = [UIButton buttonWithType:UIButtonTypeCustom];
    saveButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImage *saveIcon = [UIImage systemImageNamed:@"square.and.arrow.down" withConfiguration:config];
    [saveButton setImage:saveIcon forState:UIControlStateNormal];
    saveButton.tintColor = [UIColor labelColor];
    saveButton.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:0.12];
    saveButton.layer.cornerRadius = 16.0;
    saveButton.clipsToBounds = YES;
    __weak typeof(view) weakView = view;
    [saveButton addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull action) {
        if (saveHandler) saveHandler();
        [weakView dismiss];
    }] forControlEvents:UIControlEventTouchUpInside];
    [view addSubview:saveButton];

    // Share button (rightmost)
    UIButton *shareButton = [UIButton buttonWithType:UIButtonTypeCustom];
    shareButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImage *shareIcon = [UIImage systemImageNamed:@"arrowshape.turn.up.right" withConfiguration:config];
    [shareButton setImage:shareIcon forState:UIControlStateNormal];
    shareButton.tintColor = [UIColor labelColor];
    shareButton.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:0.12];
    shareButton.layer.cornerRadius = 16.0;
    shareButton.clipsToBounds = YES;
    [shareButton addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull action) {
        if (shareHandler) shareHandler();
        [weakView dismiss];
    }] forControlEvents:UIControlEventTouchUpInside];
    [view addSubview:shareButton];

    // Internal layout
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:16.0],
        [label.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [label.trailingAnchor constraintEqualToAnchor:saveButton.leadingAnchor constant:-10.0],

        [saveButton.trailingAnchor constraintEqualToAnchor:shareButton.leadingAnchor constant:-8.0],
        [saveButton.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [saveButton.widthAnchor constraintEqualToConstant:32.0],
        [saveButton.heightAnchor constraintEqualToConstant:32.0],

        [shareButton.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-8.0],
        [shareButton.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [shareButton.widthAnchor constraintEqualToConstant:32.0],
        [shareButton.heightAnchor constraintEqualToConstant:32.0]
    ]];

    // Pan gesture for interactive dismissal
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:view action:@selector(handlePan:)];
    [view addGestureRecognizer:pan];

    // Stack above whatever is already showing (YMToastPresent), centered horizontally.
    [view presentInView:parentView widthMultiplier:0.88];

    return view;
}

@end

void YouModShowPill(NSString *message, BOOL success) {
    UIView *parent = sbGetNotificationParent();
    if (success) {
        [YouModPillView showSuccessInView:parent message:message duration:3.0];
    } else {
        [YouModPillView showErrorInView:parent message:message duration:4.0];
    }
}

