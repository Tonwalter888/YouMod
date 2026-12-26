// SponsorBlockSettings.x — Custom UITableViewController matching YTLite's SponsorBlock UI
#import "Headers.h"
#import <objc/runtime.h>
#import <objc/message.h>

extern UIColor *SBColorFromHex(NSString *hexString);

// Tag base for a slider row's value label, offset by the row index so each slider finds its label via viewWithTag:.
static const NSInteger SBSliderValueLabelTagBase = 100;

@implementation SBToggleRow
+ (instancetype)key:(NSString *)key title:(NSString *)titleKey desc:(NSString *)descKey {
    SBToggleRow *row = [SBToggleRow new];
    row.key = key; row.titleKey = titleKey; row.descKey = descKey;
    return row;
}
@end

// Page helpers (see YMSBSettingsHelpers.h).
@implementation YMSBSettingsHelpers

+ (UIColor *)controlTintColor {
    return [YMHelpers accentColor];
}

+ (NSString *)actionLocKey:(SBSegmentAction)action {
    switch (action) {
        case SBSegmentActionAutoSkip: return @"SB_ACTION_AUTO_SKIP";
        case SBSegmentActionAlwaysSkip: return @"SB_ACTION_ALWAYS_SKIP";
        case SBSegmentActionAsk:      return @"SB_ACTION_ASK";
        case SBSegmentActionDisplay:  return @"SB_ACTION_DISPLAY";
        case SBSegmentActionSkipTo:   return @"SB_ACTION_SKIP_TO";
        default:                      return @"SB_ACTION_DISABLE";
    }
}

+ (NSArray<SBToggleRow *> *)toggleRows {
    return @[
        [SBToggleRow key:SBEnabled title:@"SB_ENABLE" desc:@"SB_ENABLE_DESC"],
        [SBToggleRow key:SBShowButton title:@"SB_SHOW_BUTTON" desc:@"SB_SHOW_BUTTON_DESC"],
        [SBToggleRow key:SBShowNotifications title:@"SB_SHOW_NOTIFICATIONS" desc:@"SB_SHOW_NOTIFICATIONS_DESC"],
        [SBToggleRow key:SBShowFullVideoLabel title:@"SB_SHOW_FULL_VIDEO_LABEL" desc:@"SB_SHOW_FULL_VIDEO_LABEL_DESC"],
        [SBToggleRow key:SBReshowHighlightPill title:@"SB_RESHOW_HIGHLIGHT" desc:@"SB_RESHOW_HIGHLIGHT_DESC"],
        [SBToggleRow key:SBSegmentsInPlayer title:@"SB_SEGMENTS_IN_PLAYER" desc:@"SB_SEGMENTS_IN_PLAYER_DESC"],
        [SBToggleRow key:SBSegmentsInFeed title:@"SB_SEGMENTS_IN_FEED" desc:@"SB_SEGMENTS_IN_FEED_DESC"],
        [SBToggleRow key:SBSegmentsInMiniPlayer title:@"SB_SEGMENTS_IN_MINIPLAYER" desc:@"SB_SEGMENTS_IN_MINIPLAYER_DESC"],
        [SBToggleRow key:SBAudioNotification title:@"SB_HAPTIC_FEEDBACK" desc:@"SB_HAPTIC_FEEDBACK_DESC"],
        [SBToggleRow key:SBShowDuration title:@"SB_SHOW_DURATION" desc:@"SB_SHOW_DURATION_DESC"],
    ];
}

+ (NSString *)actionName:(NSInteger)action {
    return LOC([YMSBSettingsHelpers actionLocKey:(SBSegmentAction)action]);
}

+ (NSString *)hexFromColor:(UIColor *)color {
    CGFloat r, g, b, a;
    [color getRed:&r green:&g blue:&b alpha:&a];
    return [NSString stringWithFormat:@"#%02X%02X%02X", (int)(r * 255), (int)(g * 255), (int)(b * 255)];
}

@end

#pragma mark - Color Circle View (filled center + rainbow ring)

@implementation SBColorCircleView

- (instancetype)initWithFrame:(CGRect)frame color:(UIColor *)color {
    self = [super initWithFrame:frame];
    if (self) {
        self.fillColor = color;
        self.backgroundColor = [UIColor clearColor];
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGFloat size = MIN(rect.size.width, rect.size.height);
    CGRect square = CGRectMake((rect.size.width - size) / 2, (rect.size.height - size) / 2, size, size);
    CGFloat cx = CGRectGetMidX(square), cy = CGRectGetMidY(square);
    CGFloat ringWidth = 3.0;
    CGFloat radius = (size - ringWidth) / 2.0;

    // Draw rainbow ring by stroking arc segments at varying hues
    NSInteger segments = 64;
    CGFloat anglePerSegment = (2.0 * M_PI) / segments;
    for (NSInteger i = 0; i < segments; i++) {
        CGFloat startAngle = i * anglePerSegment - M_PI_2;
        CGFloat endAngle = startAngle + anglePerSegment + 0.02; // slight overlap to avoid gaps
        CGFloat hue = (CGFloat)i / segments;
        UIColor *color = [UIColor colorWithHue:hue saturation:1.0 brightness:1.0 alpha:1.0];
        CGContextSetStrokeColorWithColor(ctx, color.CGColor);
        CGContextSetLineWidth(ctx, ringWidth);
        CGContextAddArc(ctx, cx, cy, radius, startAngle, endAngle, 0);
        CGContextStrokePath(ctx);
    }

    // Filled center circle
    CGRect innerRect = CGRectInset(square, ringWidth + 2, ringWidth + 2);
    UIBezierPath *innerPath = [UIBezierPath bezierPathWithOvalInRect:innerRect];
    [self.fillColor setFill];
    [innerPath fill];
}

- (void)setFillColor:(UIColor *)fillColor {
    _fillColor = fillColor;
    [self setNeedsDisplay];
}

@end

#pragma mark - SBSettingsViewController

// Flat list of all SB settings as search rows (defined in the Settings Search section below).
extern NSArray<YMSearchRow *> *sbFlatRowsWithRenderer(SBSettingsViewController *renderer);

static const void *kSBTableViewKey = &kSBTableViewKey;
static const void *kSBSearchBarKey = &kSBSearchBarKey;
static const void *kSBColorKeyKey = &kSBColorKeyKey;
static const void *kSBColorIndexPathKey = &kSBColorIndexPathKey;
static const void *kSBPageFilterKey = &kSBPageFilterKey;
static const void *kSBAllFlatRowsKey = &kSBAllFlatRowsKey;

// Closest whole second to a slider's value — the "option" a free drag lands on
// once the gesture ends. The thumb moves freely while the finger is down and
// only snaps in -sliderTouchEnded: (see below).
static float SBSnappedSliderValue(UISlider *slider) {
    return fminf(slider.maximumValue, fmaxf(slider.minimumValue, roundf(slider.value)));
}

// "12s" style reading for the slider value labels.
static NSString *SBFormattedSliderDuration(float value) {
    NSDateComponentsFormatter *formatter = [[NSDateComponentsFormatter alloc] init];
    formatter.allowedUnits = NSCalendarUnitSecond;
    formatter.unitsStyle = NSDateComponentsFormatterUnitsStyleAbbreviated;
    return [formatter stringFromTimeInterval:value] ?: @"";
}

// Stored key for a section-1 slider row.
static NSString *SBSliderKeyForRow(NSInteger row) {
    if (row == 0) return SBSkipAlertDuration;
    if (row == 1) return SBUnskipAlertDuration;
    return SBMinDuration;
}

@implementation SBSettingsViewController

- (UITableView *)tableView { return objc_getAssociatedObject(self, kSBTableViewKey); }
- (void)setTableView:(UITableView *)tv { objc_setAssociatedObject(self, kSBTableViewKey, tv, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
- (UISearchBar *)searchBar { return objc_getAssociatedObject(self, kSBSearchBarKey); }
- (void)setSearchBar:(UISearchBar *)sb { objc_setAssociatedObject(self, kSBSearchBarKey, sb, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
- (NSString *)activeColorKey { return objc_getAssociatedObject(self, kSBColorKeyKey); }
- (void)setActiveColorKey:(NSString *)key { objc_setAssociatedObject(self, kSBColorKeyKey, key, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
- (NSIndexPath *)activeColorIndexPath { return objc_getAssociatedObject(self, kSBColorIndexPathKey); }
- (void)setActiveColorIndexPath:(NSIndexPath *)ip { objc_setAssociatedObject(self, kSBColorIndexPathKey, ip, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }

// Per-page search state: pageFilter is the active query (nil/empty = not filtering); while filtering, the page collapses to one flat section of matches.
- (NSString *)pageFilter { return objc_getAssociatedObject(self, kSBPageFilterKey); }
- (void)setPageFilter:(NSString *)f { objc_setAssociatedObject(self, kSBPageFilterKey, f, OBJC_ASSOCIATION_COPY_NONATOMIC); }
- (NSArray<YMSearchRow *> *)allFlatRows { return objc_getAssociatedObject(self, kSBAllFlatRowsKey); }
- (void)setAllFlatRows:(NSArray<YMSearchRow *> *)r { objc_setAssociatedObject(self, kSBAllFlatRowsKey, r, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }

- (BOOL)isFiltering { return self.pageFilter.length > 0; }

- (NSArray<YMSearchRow *> *)filteredFlatRows {
    NSString *q = self.pageFilter;
    if (q.length == 0) return @[];
    NSMutableArray<YMSearchRow *> *matches = [NSMutableArray array];
    NSStringCompareOptions opts = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    for (YMSearchRow *row in self.allFlatRows) {
        if ([row.searchText rangeOfString:q options:opts].location != NSNotFound) [matches addObject:row];
    }
    return matches;
}

- (void)updateSearchBarTheme {
    UISearchBar *sb = self.searchBar;
    if (!sb) return;
    BOOL glassAvailable = YMHostBundleSupportsLiquidGlass();
    UIColor *bgColor = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark)
        ? [%c(YTColor) black3]
        : [UIColor systemBackgroundColor];
    sb.backgroundColor = glassAvailable ? UIColor.clearColor : bgColor;
    sb.barTintColor = glassAvailable ? UIColor.clearColor : bgColor;
    if ([sb respondsToSelector:@selector(searchTextField)]) {
        UITextField *tf = sb.searchTextField;
        if (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
            tf.textColor = [UIColor whiteColor];
        } else {
            tf.textColor = [UIColor labelColor];
        }
        if (glassAvailable) {
            // Keep the field clear so the system's flexible glass background shows through.
            tf.backgroundColor = UIColor.clearColor;
            YouModApplyLiquidGlassToView(tf, NO);
        } else {
            // Older hosts keep the existing adaptive gray fill.
            tf.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
                return (trait.userInterfaceStyle == UIUserInterfaceStyleDark) ? [UIColor secondarySystemBackgroundColor] : [UIColor systemGray5Color];
            }];
        }
        tf.layer.masksToBounds = YES;
        tf.layer.borderWidth = 0.0;
        tf.layer.borderColor = nil;
        tf.layer.cornerRadius = CGRectGetHeight(tf.bounds) / 2.0;
        tf.layer.cornerCurve = kCACornerCurveContinuous;
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"SponsorBlock";

    UIColor *bgColor = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark)
        ? [%c(YTColor) black3]
        : [UIColor systemBackgroundColor];

    self.view.backgroundColor = bgColor;

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleGrouped];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.estimatedRowHeight = 60;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.backgroundColor = bgColor;

    [self.view addSubview:self.tableView];

    // Pinned per-page search bar filtering this page's rows; the flat row list is built once with self as the renderer (its cells write straight to NSUserDefaults).
    self.allFlatRows = sbFlatRowsWithRenderer(self);
    UISearchBar *sb = [[UISearchBar alloc] initWithFrame:CGRectZero];
    sb.translatesAutoresizingMaskIntoConstraints = NO;
    sb.placeholder = LOC(@"SEARCH");
    sb.searchBarStyle = UISearchBarStyleMinimal;
    sb.tintColor = [YMSBSettingsHelpers controlTintColor];
    sb.delegate = self;
    sb.backgroundImage = [[UIImage alloc] init];
    [self.view addSubview:sb];
    self.searchBar = sb;
    [self updateSearchBarTheme];

    [NSLayoutConstraint activateConstraints:@[
        [sb.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [sb.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [sb.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [self.tableView.topAnchor constraintEqualToAnchor:sb.bottomAnchor],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle) {
        YMAnimateThemeChange(self.view, ^{
            UIColor *bgColor = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark)
                ? [%c(YTColor) black3]
                : [UIColor systemBackgroundColor];
            self.view.backgroundColor = bgColor;
            self.tableView.backgroundColor = bgColor;
            [self updateSearchBarTheme];
            [self.tableView reloadData];
        });
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // Re-measure the capsule radius once Auto Layout gives the field its real height.
    UITextField *tf = self.searchBar.searchTextField;
    if (tf) {
        tf.layer.cornerRadius = CGRectGetHeight(tf.bounds) / 2.0;
        tf.layer.cornerCurve = kCACornerCurveContinuous;
    }
}

#pragma mark - UISearchBarDelegate

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.pageFilter = [searchText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    [self.tableView reloadData];
}

- (void)searchBarTextDidBeginEditing:(UISearchBar *)searchBar {
    [searchBar setShowsCancelButton:YES animated:YES];
}

- (void)searchBarTextDidEndEditing:(UISearchBar *)searchBar {
    [searchBar setShowsCancelButton:NO animated:YES];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    self.pageFilter = @"";
    [searchBar resignFirstResponder];
    [self.tableView reloadData];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
}

- (UIColor *)navBarForegroundColor {
    if (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
        return [UIColor whiteColor];
    }
    // Light mode: a concrete colour, since nil would let YouTube tint the nav-bar foreground (back chevron + title) its default system blue.
    return [UIColor labelColor];
}

- (UIColor *)sbTextColor {
    return (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark)
        ? [UIColor whiteColor] : [UIColor labelColor];
}

- (UIColor *)sbSecondaryTextColor {
    return [UIColor colorWithWhite:0.55 alpha:1.0];
}

#pragma mark - Sections

enum { SBSectionMain, SBSectionSliders, SBSectionDeArrow, SBSectionSegments, SBSectionUserID, SBSectionCount };

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.isFiltering ? 1 : SBSectionCount;  // one flat section of matches while searching
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.isFiltering) return self.filteredFlatRows.count;
    if (section == SBSectionMain) return [YMSBSettingsHelpers toggleRows].count;
    if (section == SBSectionSliders) return 3;  // skip alert, unskip alert, min duration
    if (section == SBSectionDeArrow) return 2;  // thumbnails, titles
    if (section == SBSectionUserID) return 2;  // private / public
    return sbAllCategories().count * 2;  // action + color per category
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    if (self.isFiltering) return nil;  // headers dropped in the flat filtered list
    NSString *title = nil;
    if (section == SBSectionMain) title = LOC(@"SB_SECTION_MAIN");
    else if (section == SBSectionDeArrow) title = @"DeArrow";
    else if (section == SBSectionSegments) title = LOC(@"SB_CATEGORIES_HEADER");
    else if (section == SBSectionUserID) title = LOC(@"SB_USERID_HEADER");
    if (!title) return nil;

    UIView *header = [[UIView alloc] init];
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    // Match the main YouMod settings section headers (ymSecondaryColor / size 14).
    label.textColor = [UIColor colorWithWhite:0.55 alpha:1.0];
    label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [label.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-6],
    ]];
    return header;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    if (self.isFiltering) return 0;
    if (section == SBSectionSliders) return 16;
    return 36;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.isFiltering) {
        CGFloat h = self.filteredFlatRows[indexPath.row].cellHeight;
        return h > 0 ? h : UITableViewAutomaticDimension;
    }
    if (indexPath.section == SBSectionSliders) return 70;
    if (indexPath.section == SBSectionUserID) return 48;
    if (indexPath.section == SBSectionSegments) {
        BOOL isActionRow = (indexPath.row % 2 == 0);
        NSInteger catIndex = indexPath.row / 2;
        if (isActionRow && catIndex > 0) return 64; // extra top spacing between groups
        return 48;
    }
    return UITableViewAutomaticDimension;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.isFiltering) return self.filteredFlatRows[indexPath.row].makeCell(tableView);
    if (indexPath.section == SBSectionMain) return [self toggleCellForRow:indexPath.row tableView:tableView];
    if (indexPath.section == SBSectionSliders) return [self sliderCellForRow:indexPath.row tableView:tableView];
    if (indexPath.section == SBSectionDeArrow) return [self deArrowCellForRow:indexPath.row tableView:tableView];
    if (indexPath.section == SBSectionUserID) return [self userIdCellForRow:indexPath.row tableView:tableView];
    return [self segmentCellForRow:indexPath.row tableView:tableView];
}

#pragma mark - Toggle Cells (Section 0)

- (UITableViewCell *)toggleCellForRow:(NSInteger)row tableView:(UITableView *)tableView {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = [self sbTextColor];
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    cell.detailTextLabel.textColor = [self sbSecondaryTextColor];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:13];
    cell.detailTextLabel.numberOfLines = 0;

    SBToggleRow *def = [YMSBSettingsHelpers toggleRows][row];

    cell.textLabel.text = LOC(def.titleKey);
    cell.detailTextLabel.text = LOC(def.descKey);

    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = [[NSUserDefaults standardUserDefaults] boolForKey:def.key];
    sw.onTintColor = [YMSBSettingsHelpers controlTintColor];
    sw.tag = row;
    [sw addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;

    return cell;
}

- (void)toggleChanged:(UISwitch *)sender {
    NSArray<SBToggleRow *> *rows = [YMSBSettingsHelpers toggleRows];
    if (sender.tag < 0 || sender.tag >= (NSInteger)rows.count) return;
    NSString *key = rows[sender.tag].key;
    [[NSUserDefaults standardUserDefaults] setBool:sender.on forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
    if ([key isEqualToString:SBShowButton] || [key isEqualToString:SBEnabled]) {
        [[NSNotificationCenter defaultCenter] postNotificationName:@"YouModUpdateOverlayButtons" object:nil];
    }
}

#pragma mark - Slider Cells (Section 1)

- (UITableViewCell *)sliderCellForRow:(NSInteger)row tableView:(UITableView *)tableView {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    NSString *title;
    NSString *key;
    float minVal = SBAlertDurationMin;
    float maxVal = SBAlertDurationMax;
    float currentVal = 0;

    if (row == 0) {
        title = LOC(@"SB_SKIP_ALERT_DURATION");
        key = SBSkipAlertDuration;
        currentVal = [[NSUserDefaults standardUserDefaults] floatForKey:key];
        if (currentVal <= 0) currentVal = SBAlertDurationDefault;
    } else if (row == 1) {
        title = LOC(@"SB_UNSKIP_ALERT_DURATION");
        key = SBUnskipAlertDuration;
        currentVal = [[NSUserDefaults standardUserDefaults] floatForKey:key];
        if (currentVal <= 0) currentVal = SBAlertDurationDefault;
    } else {
        title = LOC(@"SB_MIN_DURATION_SLIDER");
        key = SBMinDuration;
        minVal = 0.0;
        maxVal = 60.0;
        currentVal = [[NSUserDefaults standardUserDefaults] floatForKey:key];
    }

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = title;
    titleLabel.textColor = [self sbSecondaryTextColor];
    titleLabel.font = [UIFont systemFontOfSize:13];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UISlider *slider = [[UISlider alloc] init];
    slider.minimumValue = minVal;
    slider.maximumValue = maxVal;
    slider.value = currentVal;
    slider.minimumTrackTintColor = [YMSBSettingsHelpers controlTintColor];
    slider.maximumTrackTintColor = [UIColor colorWithWhite:0.3 alpha:1.0];
    slider.translatesAutoresizingMaskIntoConstraints = NO;
    slider.tag = row;
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    // The gesture end (release or cancel) is what snaps the thumb to a whole second.
    [slider addTarget:self action:@selector(sliderTouchEnded:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.text = SBFormattedSliderDuration(currentVal);
    valueLabel.textColor = [self sbSecondaryTextColor];
    valueLabel.font = [UIFont systemFontOfSize:13];
    valueLabel.textAlignment = NSTextAlignmentRight;
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    valueLabel.tag = SBSliderValueLabelTagBase + row;

    [cell.contentView addSubview:titleLabel];
    [cell.contentView addSubview:slider];
    [cell.contentView addSubview:valueLabel];

    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8],
        [titleLabel.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],

        [slider.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:8],
        [slider.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [slider.trailingAnchor constraintEqualToAnchor:valueLabel.leadingAnchor constant:-8],
        [slider.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8],

        [valueLabel.centerYAnchor constraintEqualToAnchor:slider.centerYAnchor],
        [valueLabel.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [valueLabel.widthAnchor constraintEqualToConstant:50],
    ]];

    return cell;
}

// While the finger is down the thumb tracks it freely — no whole-second jumping —
// and the label previews the raw value. The rounded value is stored right away so
// changes made without a touch gesture (VoiceOver, external keyboard) still stick;
// only the thumb waits for -sliderTouchEnded: to glide onto its step.
- (void)sliderChanged:(UISlider *)sender {
    NSString *key = SBSliderKeyForRow(sender.tag);
    [[NSUserDefaults standardUserDefaults] setFloat:SBSnappedSliderValue(sender) forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];

    UILabel *valueLabel = (UILabel *)[sender.superview viewWithTag:SBSliderValueLabelTagBase + sender.tag];
    NSString *formattedValue = SBFormattedSliderDuration(sender.value);
    if (valueLabel && ![valueLabel.text isEqualToString:formattedValue]) {
        [UIView transitionWithView:valueLabel
                          duration:0.12
                           options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionBeginFromCurrentState
                        animations:^{ valueLabel.text = formattedValue; }
                        completion:nil];
    }
}

// Gesture finished (released or cancelled) → animate the thumb onto the closest
// whole second and commit that value as the shown and saved one.
- (void)sliderTouchEnded:(UISlider *)sender {
    NSString *key = SBSliderKeyForRow(sender.tag);
    float snapped = SBSnappedSliderValue(sender);
    // setValue:animated: is the documented way to glide the thumb; it sends no
    // action events, so the label and stored value are updated explicitly below.
    [sender setValue:snapped animated:(fabsf(sender.value - snapped) > 0.0001f)];
    [[NSUserDefaults standardUserDefaults] setFloat:snapped forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];

    UILabel *valueLabel = (UILabel *)[sender.superview viewWithTag:SBSliderValueLabelTagBase + sender.tag];
    NSString *formattedValue = SBFormattedSliderDuration(snapped);
    if (valueLabel && ![valueLabel.text isEqualToString:formattedValue]) {
        [UIView transitionWithView:valueLabel
                          duration:0.12
                           options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionBeginFromCurrentState
                        animations:^{ valueLabel.text = formattedValue; }
                        completion:nil];
    }
}

#pragma mark - Segment Cells (Section 2)

- (UITableViewCell *)segmentCellForRow:(NSInteger)row tableView:(UITableView *)tableView {
    NSInteger catIndex = row / 2;
    BOOL isColorRow = (row % 2 == 1);
    NSString *category = sbAllCategories()[catIndex];
    NSBundle *bundle = [YMHelpers bundle];
    NSString *catLocKey = [NSString stringWithFormat:@"SB_CAT_%@", category];
    NSString *catName = [bundle localizedStringForKey:catLocKey value:category table:nil];

    if (isColorRow) {
        return [self colorCellForCategory:category name:catName tableView:tableView];
    } else {
        return [self actionCellForCategory:category name:catName tableView:tableView];
    }
}

- (void)updateSBActionButton:(UIButton *)menuButton category:(NSString *)category catName:(NSString *)catName {
    BOOL isHighlight = [category isEqualToString:@"poi_highlight"];
    NSString *actionKey = SB_ACTION_KEY(category);
    NSInteger currentAction = [[NSUserDefaults standardUserDefaults] integerForKey:actionKey];
    NSString *currentTitle = [YMSBSettingsHelpers actionName:currentAction];

    if ([UIButtonConfiguration class] && [menuButton respondsToSelector:@selector(setConfiguration:)]) {
        UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
        config.title = currentTitle;
        config.image = [UIImage systemImageNamed:@"chevron.up.chevron.down" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightMedium]];
        config.imagePlacement = NSDirectionalRectEdgeTrailing;
        config.imagePadding = 6.0;
        config.baseForegroundColor = [self sbSecondaryTextColor];
        config.contentInsets = NSDirectionalEdgeInsetsMake(6, 8, 6, 8);
        menuButton.configuration = config;
    } else {
        [menuButton setTitle:currentTitle forState:UIControlStateNormal];
        [menuButton setTitleColor:[self sbSecondaryTextColor] forState:UIControlStateNormal];
        menuButton.titleLabel.font = [UIFont systemFontOfSize:15];
        [menuButton setImage:[UIImage systemImageNamed:@"chevron.up.chevron.down"] forState:UIControlStateNormal];
        menuButton.tintColor = [self sbSecondaryTextColor];
        menuButton.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
        // Unreachable on the iOS 15.0 floor (UIButtonConfiguration always exists); kept as a legacy fallback, so silence the iOS 15 deprecation.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        menuButton.imageEdgeInsets = UIEdgeInsetsMake(0, 6, 0, -6);
#pragma clang diagnostic pop
    }

    NSArray<NSNumber *> *actionOptions;
    if ([category isEqualToString:@"exclusive_access"]) {
        actionOptions = @[@(SBSegmentActionDisable), @(SBSegmentActionDisplay)];
    } else if (isHighlight) {
        actionOptions = @[@(SBSegmentActionDisable), @(SBSegmentActionSkipTo), @(SBSegmentActionAsk), @(SBSegmentActionDisplay)];
    } else {
        actionOptions = @[@(SBSegmentActionDisable), @(SBSegmentActionAutoSkip), @(SBSegmentActionAlwaysSkip), @(SBSegmentActionAsk), @(SBSegmentActionDisplay)];
    }

    NSMutableArray<UIMenuElement *> *menuActions = [NSMutableArray array];
    NSBundle *bundle = [YMHelpers bundle];
    __weak typeof(self) weakSelf = self;
    __weak typeof(menuButton) weakButton = menuButton;
    for (NSNumber *option in actionOptions) {
        NSInteger actionVal = [option integerValue];
        NSString *actionTitle = [bundle localizedStringForKey:[YMSBSettingsHelpers actionLocKey:(SBSegmentAction)actionVal] value:nil table:nil];

        UIAction *action = [UIAction actionWithTitle:actionTitle image:nil identifier:nil handler:^(__kindof UIAction *a) {
            [[NSUserDefaults standardUserDefaults] setInteger:actionVal forKey:actionKey];
            if (weakButton) {
                [weakSelf updateSBActionButton:weakButton category:category catName:catName];
            }
        }];
        action.state = (actionVal == currentAction) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [menuActions addObject:action];
    }

    menuButton.menu = [UIMenu menuWithTitle:catName ?: @"" children:menuActions];
}

- (UITableViewCell *)actionCellForCategory:(NSString *)category name:(NSString *)catName tableView:(UITableView *)tableView {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = catName;
    titleLabel.textColor = [self sbTextColor];
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:titleLabel];

    UIButton *menuButton = [UIButton buttonWithType:UIButtonTypeSystem];
    menuButton.translatesAutoresizingMaskIntoConstraints = NO;
    menuButton.showsMenuAsPrimaryAction = YES;
    [menuButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [menuButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [cell.contentView addSubview:menuButton];

    [self updateSBActionButton:menuButton category:category catName:catName];

    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [titleLabel.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [titleLabel.topAnchor constraintGreaterThanOrEqualToAnchor:cell.contentView.topAnchor constant:12],
        [titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:cell.contentView.bottomAnchor constant:-12],

        [menuButton.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleLabel.trailingAnchor constant:12],
        [menuButton.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [menuButton.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [menuButton.topAnchor constraintGreaterThanOrEqualToAnchor:cell.contentView.topAnchor constant:8],
        [menuButton.bottomAnchor constraintLessThanOrEqualToAnchor:cell.contentView.bottomAnchor constant:-8]
    ]];

    return cell;
}

- (UITableViewCell *)colorCellForCategory:(NSString *)category name:(NSString *)catName tableView:(UITableView *)tableView {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %@", catName, LOC(@"SB_SEGMENT_COLOR_SUFFIX")];
    cell.textLabel.textColor = [self sbTextColor];
    cell.textLabel.font = [UIFont systemFontOfSize:15];

    NSString *colorKey = SB_COLOR_KEY(category);
    NSString *hex = [[NSUserDefaults standardUserDefaults] stringForKey:colorKey];
    UIColor *color = SBColorFromHex(hex);

    SBColorCircleView *circle = [[SBColorCircleView alloc] initWithFrame:CGRectMake(0, 0, 34, 34) color:color];
    cell.accessoryView = circle;

    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.isFiltering) {
        // In the flat filtered list the row carries its own tap handler (colour rows open the picker).
        YMSearchRow *row = self.filteredFlatRows[indexPath.row];
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        __weak typeof(self) weakSelf = self;
        if (row.onSelect) row.onSelect(self, ^{ [weakSelf.tableView reloadData]; });
        return;
    }
    if (indexPath.section == SBSectionUserID) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        [self sbPresentUserIDDialogForRow:indexPath.row];
        return;
    }
    if (indexPath.section != SBSectionSegments) return;
    if (indexPath.row % 2 != 1) return; // only color rows are tappable

    NSInteger catIndex = indexPath.row / 2;
    NSString *category = sbAllCategories()[catIndex];
    NSString *colorKey = SB_COLOR_KEY(category);

    self.activeColorKey = colorKey;
    self.activeColorIndexPath = indexPath;

    UIColorPickerViewController *picker = [[UIColorPickerViewController alloc] init];
    NSString *catName = [[YMHelpers bundle] localizedStringForKey:[NSString stringWithFormat:@"SB_CAT_%@", category] value:category table:nil];
    picker.title = [NSString stringWithFormat:@"%@ %@", catName, LOC(@"SB_SEGMENT_COLOR_SUFFIX")];
    NSString *currentHex = [[NSUserDefaults standardUserDefaults] stringForKey:colorKey];
    if (currentHex) picker.selectedColor = SBColorFromHex(currentHex);
    picker.supportsAlpha = NO;
    picker.delegate = self;

    [self presentViewController:picker animated:YES completion:nil];
}

#pragma mark - User ID Cells

- (UITableViewCell *)userIdCellForRow:(NSInteger)row tableView:(UITableView *)tableView {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = [self sbTextColor];
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    cell.detailTextLabel.textColor = [self sbSecondaryTextColor];
    cell.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;

    BOOL isPublic = (row == 1);
    cell.textLabel.text = LOC(isPublic ? @"SB_PUBLIC_ID" : @"SB_PRIVATE_ID");
    if (!isPublic) {
        // Private ID stays masked in the row; it is revealed inside the dialog.
        cell.detailTextLabel.text = LOC(@"SB_TAP_TO_SHOW");
        return cell;
    }
    NSString *userID = sbPublicUserID();
    NSString *detail = userID;
    if (detail.length > 16) {
        detail = [NSString stringWithFormat:@"%@…%@", [userID substringToIndex:10], [userID substringFromIndex:userID.length - 4]];
    }
    cell.detailTextLabel.text = detail;
    return cell;
}

// All user-ID actions live in one system alert: a text field with the Cancel / Copy / Save actions.
- (void)sbPresentUserIDDialogForRow:(NSInteger)row {
    BOOL isPublic = (row == 1);
    NSString *userID = isPublic ? sbPublicUserID() : sbLocalUserID();
    __weak typeof(self) weakSelf = self;

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(isPublic ? @"SB_PUBLIC_ID" : @"SB_PRIVATE_ID")
                                                                  message:nil
                                                           preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = userID;
        field.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightRegular];
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.spellCheckingType = UITextSpellCheckingTypeNo;
        field.keyboardType = UIKeyboardTypeASCIICapable;
        field.returnKeyType = UIReturnKeyDone;
    }];

    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];

    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"SB_COPY_ID") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = userID;
        YouModShowPill(LOC(@"SB_ID_COPIED"), YES);
    }]];

    UIAlertAction *saveAction = [UIAlertAction actionWithTitle:LOC(@"SB_ID_SAVE") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *newValue = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (newValue.length < 30) {
            YouModShowPill(LOC(@"SB_ID_INVALID"), NO);
            return;
        }
        if (isPublic) {
            sbSetPublicUserIDManual(newValue);
        } else {
            sbSetPrivateUserID(newValue);
        }
        YouModShowPill(LOC(@"SB_ID_SAVED"), YES);
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf.tableView reloadData];
    }];
    [alert addAction:saveAction];
    alert.preferredAction = saveAction;

    [self presentViewController:alert animated:YES completion:nil];

    // Focus the field once the alert has finished fading in.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [alert.textFields.firstObject becomeFirstResponder];
    });
}

#pragma mark - UIColorPickerViewControllerDelegate

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)viewController {
    UIColor *color = viewController.selectedColor;
    NSString *hex = [YMSBSettingsHelpers hexFromColor:color];
    [[NSUserDefaults standardUserDefaults] setObject:hex forKey:self.activeColorKey];
    [self.tableView reloadRowsAtIndexPaths:@[self.activeColorIndexPath] withRowAnimation:UITableViewRowAnimationFade];
}

- (void)colorPickerViewController:(UIColorPickerViewController *)viewController didSelectColor:(UIColor *)color continuously:(BOOL)continuously {
    if (!continuously) {
        NSString *hex = [YMSBSettingsHelpers hexFromColor:color];
        [[NSUserDefaults standardUserDefaults] setObject:hex forKey:self.activeColorKey];
        [self.tableView reloadRowsAtIndexPaths:@[self.activeColorIndexPath] withRowAnimation:UITableViewRowAnimationFade];
    }
}

#pragma mark - Footers

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    if (section == SBSectionSegments) return 0;
    if (!self.isFiltering && (section == SBSectionSliders || section == SBSectionDeArrow)) return 44;
    return 16;
}

// Both databases ask for attribution.
- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    UIView *footer = [[UIView alloc] init];
    if (self.isFiltering || (section != SBSectionSliders && section != SBSectionDeArrow)) return footer;

    BOOL deArrow = section == SBSectionDeArrow;
    UIButton *link = [UIButton buttonWithType:UIButtonTypeSystem];
    [link setTitle:LOC(deArrow ? @"DEARROW_ATTRIBUTION" : @"SB_ATTRIBUTION") forState:UIControlStateNormal];
    link.tintColor = [self sbSecondaryTextColor];
    link.titleLabel.font = [UIFont systemFontOfSize:13];
    link.titleLabel.numberOfLines = 0;
    link.tag = section;
    [link addTarget:self action:@selector(attributionTapped:) forControlEvents:UIControlEventTouchUpInside];
    link.translatesAutoresizingMaskIntoConstraints = NO;
    [footer addSubview:link];
    [NSLayoutConstraint activateConstraints:@[
        [link.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor constant:16],
        [link.trailingAnchor constraintLessThanOrEqualToAnchor:footer.trailingAnchor constant:-16],
        [link.centerYAnchor constraintEqualToAnchor:footer.centerYAnchor],
    ]];
    return footer;
}

- (void)attributionTapped:(UIButton *)sender {
    NSString *url = sender.tag == SBSectionDeArrow ? @"https://dearrow.ajay.app" : @"https://sponsor.ajay.app";
    [%c(YTUIUtils) openURL:[NSURL URLWithString:url]];
}

#pragma mark - DeArrow Cells

- (UITableViewCell *)deArrowCellForRow:(NSInteger)row tableView:(UITableView *)tableView {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.backgroundColor = [UIColor clearColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = [self sbTextColor];
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    cell.detailTextLabel.textColor = [self sbSecondaryTextColor];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:13];
    cell.detailTextLabel.numberOfLines = 0;
    cell.textLabel.text = LOC(row == 0 ? @"DEARROW_THUMBNAILS" : @"DEARROW_TITLES");
    cell.detailTextLabel.text = LOC(row == 0 ? @"DEARROW_THUMBNAILS_DESC" : @"DEARROW_TITLES_DESC");

    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = [[NSUserDefaults standardUserDefaults] boolForKey:row == 0 ? DeArrowEnabled : DeArrowTitles];
    sw.onTintColor = [YMSBSettingsHelpers controlTintColor];
    sw.tag = row;
    [sw addTarget:self action:@selector(deArrowToggled:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;
    return cell;
}

- (void)deArrowToggled:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.on forKey:sender.tag == 0 ? DeArrowEnabled : DeArrowTitles];
}

@end

#pragma mark - Settings Search integration

@implementation SBSearchColorDelegate
- (void)applyColor:(UIColor *)color {
    [[NSUserDefaults standardUserDefaults] setObject:[YMSBSettingsHelpers hexFromColor:color] forKey:self.colorKey];
    if (self.reload) self.reload();
}
- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)vc { [self applyColor:vc.selectedColor]; }
- (void)colorPickerViewController:(UIColorPickerViewController *)vc didSelectColor:(UIColor *)color continuously:(BOOL)continuously {
    if (!continuously) [self applyColor:color];
}
@end

static const void *kSBSearchColorDelegateKey = &kSBSearchColorDelegateKey;

// Builds the flat list of every SponsorBlock setting as YMSearchRows rendered by the given SBSettingsViewController's cell builders; shared by the global settings search and this page's filter.
NSArray<YMSearchRow *> *sbFlatRowsWithRenderer(SBSettingsViewController *renderer) {
    NSMutableArray<YMSearchRow *> *rows = [NSMutableArray array];
    // Weak capture: the renderer (the presented VC on the SB page) retains this row list, so a strong capture would cycle; the renderer always outlives cell rendering.
    __weak SBSettingsViewController *renderer_w = renderer;

    // Section 0 — toggles.
    NSArray<SBToggleRow *> *toggles = [YMSBSettingsHelpers toggleRows];
    for (NSInteger i = 0; i < (NSInteger)toggles.count; i++) {
        SBToggleRow *def = toggles[i];
        YMSearchRow *row = [YMSearchRow new];
        row.searchText = [NSString stringWithFormat:@"%@ %@", LOC(def.titleKey), LOC(def.descKey)];
        row.makeCell = ^UITableViewCell *(UITableView *tv) { return [renderer_w toggleCellForRow:i tableView:tv]; };
        row.onSelect = ^(UIViewController *presenter, void (^reload)(void)) {
            (void)reload;
            // Tapping the row (not the switch) enters the SponsorBlock page.
            YMOpenGroupFromHost(presenter, @"SponsorBlock", nil, YMSubmenuKindSponsorBlock);
        };
        [rows addObject:row];
    }

    // Section 1 — the alert-duration sliders & min duration slider.
    for (NSInteger i = 0; i < 3; i++) {
        YMSearchRow *row = [YMSearchRow new];
        if (i == 0) row.searchText = LOC(@"SB_SKIP_ALERT_DURATION");
        else if (i == 1) row.searchText = LOC(@"SB_UNSKIP_ALERT_DURATION");
        else row.searchText = LOC(@"SB_MIN_DURATION_SLIDER");
        row.cellHeight = 70;
        row.makeCell = ^UITableViewCell *(UITableView *tv) { return [renderer_w sliderCellForRow:i tableView:tv]; };
        row.onSelect = ^(UIViewController *presenter, void (^reload)(void)) {
            (void)reload;
            YMOpenGroupFromHost(presenter, @"SponsorBlock", nil, YMSubmenuKindSponsorBlock);
        };
        [rows addObject:row];
    }

    // DeArrow toggles.
    for (NSInteger i = 0; i < 2; i++) {
        YMSearchRow *row = [YMSearchRow new];
        row.searchText = [NSString stringWithFormat:@"%@ %@", LOC(i == 0 ? @"DEARROW_THUMBNAILS" : @"DEARROW_TITLES"), LOC(i == 0 ? @"DEARROW_THUMBNAILS_DESC" : @"DEARROW_TITLES_DESC")];
        row.makeCell = ^UITableViewCell *(UITableView *tv) { return [renderer_w deArrowCellForRow:i tableView:tv]; };
        row.onSelect = ^(UIViewController *presenter, void (^reload)(void)) {
            (void)reload;
            YMOpenGroupFromHost(presenter, @"SponsorBlock", nil, YMSubmenuKindSponsorBlock);
        };
        [rows addObject:row];
    }

    // Per category: an action picker and a colour circle.
    NSBundle *bundle = [YMHelpers bundle];
    for (NSString *category in sbAllCategories()) {
        NSString *catName = [bundle localizedStringForKey:[NSString stringWithFormat:@"SB_CAT_%@", category] value:category table:nil];

        YMSearchRow *actionRow = [YMSearchRow new];
        actionRow.searchText = catName;
        actionRow.cellHeight = 48;
        actionRow.makeCell = ^UITableViewCell *(UITableView *tv) { return [renderer_w actionCellForCategory:category name:catName tableView:tv]; };
        actionRow.onSelect = ^(UIViewController *presenter, void (^reload)(void)) {
            (void)reload;
            YMOpenGroupFromHost(presenter, @"SponsorBlock", nil, YMSubmenuKindSponsorBlock);
        };
        [rows addObject:actionRow];

        YMSearchRow *colorRow = [YMSearchRow new];
        colorRow.searchText = [NSString stringWithFormat:@"%@ %@", catName, LOC(@"SB_SEGMENT_COLOR_SUFFIX")];
        colorRow.cellHeight = 48;
        colorRow.makeCell = ^UITableViewCell *(UITableView *tv) { return [renderer_w colorCellForCategory:category name:catName tableView:tv]; };
        colorRow.onSelect = ^(UIViewController *presenter, void (^reload)(void)) {
            NSString *colorKey = SB_COLOR_KEY(category);
            UIColorPickerViewController *picker = [[UIColorPickerViewController alloc] init];
            picker.title = [NSString stringWithFormat:@"%@ %@", catName, LOC(@"SB_SEGMENT_COLOR_SUFFIX")];
            NSString *currentHex = [[NSUserDefaults standardUserDefaults] stringForKey:colorKey];
            if (currentHex) picker.selectedColor = SBColorFromHex(currentHex);
            picker.supportsAlpha = NO;

            SBSearchColorDelegate *delegate = [SBSearchColorDelegate new];
            delegate.colorKey = colorKey;
            delegate.reload = reload;
            picker.delegate = delegate;
            objc_setAssociatedObject(picker, kSBSearchColorDelegateKey, delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

            [presenter presentViewController:picker animated:YES completion:nil];
        };
        [rows addObject:colorRow];
    }

    return rows;
}

NSArray<YMSearchRow *> *sbSearchRows(UIViewController *host) {
    // One renderer builds every SB result cell. Added as a child VC so cells inherit the host's traits, with its tableView pointed at the search-results table so cell handlers (like the action picker's reload) refresh the visible results.
    SBSettingsViewController *renderer = [[SBSettingsViewController alloc] init];
    [host addChildViewController:renderer];
    [renderer didMoveToParentViewController:host];
    if ([host respondsToSelector:@selector(tableView)]) {
        renderer.tableView = ((UITableView *(*)(id, SEL))objc_msgSend)(host, @selector(tableView));
    }
    return sbFlatRowsWithRenderer(renderer);
}

#pragma mark - Hook entry point

// Builds the SponsorBlock settings page without presenting it; shared by YMPresentSponsorBlockSettings below and the iPad split view's detail pane.
UIViewController *YMNewSponsorBlockSettings(void) {
    return [[SBSettingsViewController alloc] init];
}

// Opens the SponsorBlock settings page as its own settings modal (no YouTube settings chrome); shared by the native section hook below and the YouMod home page.
void YMPresentSponsorBlockSettings(id presenter) {
    YMPresentSettingsPage(YMNewSponsorBlockSettings(), presenter);
}

%hook YTSettingsSectionItemManager

%new(v@:@)
- (void)updateSponsorBlockSectionWithEntry:(id)entry {
    YTSettingsViewController *settingsVC = [self valueForKey:@"_settingsViewControllerDelegate"];
    YMPresentSponsorBlockSettings(settingsVC);
}

%end

%ctor {
    // Per-category default action and seek-bar color. Sponsor is the only category that auto-skips by default; the rest are disabled until the user opts in.
    // Entries are generated from sbAllCategories() below so this table stays the sole per-category source.
    NSDictionary<NSString *, NSArray *> *categoryDefaults = @{
        @"sponsor":        @[@(SBSegmentActionAutoSkip), @"#00D400"],
        @"intro":          @[@(SBSegmentActionDisable),  @"#00FFFF"],
        @"outro":          @[@(SBSegmentActionDisable),  @"#0202ED"],
        @"interaction":    @[@(SBSegmentActionDisable),  @"#FF00F7"],
        @"selfpromo":      @[@(SBSegmentActionDisable),  @"#FFFF00"],
        @"music_offtopic": @[@(SBSegmentActionDisable),  @"#FF9900"],
        @"preview":        @[@(SBSegmentActionDisable),  @"#0084D6"],
        @"hook":           @[@(SBSegmentActionDisable),  @"#395699"],
        @"poi_highlight":  @[@(SBSegmentActionDisable),  @"#FF006A"],
        @"filler":         @[@(SBSegmentActionDisable),  @"#7300FF"],
        @"exclusive_access": @[@(SBSegmentActionDisable), @"#008A5C"],
    };

    NSMutableDictionary *defaults = [@{
        SBEnabled: @YES,
        SBShowButton: @YES,
        SBButtonKey: @YES,
        SBShowNotifications: @YES,
        SBReshowHighlightPill: @YES,
        SBSegmentsInPlayer: @YES,
        SBSegmentsInFeed: @YES,
        SBSegmentsInMiniPlayer: @YES,
        SBSkipAlertDuration: @(SBAlertDurationDefault),
        SBUnskipAlertDuration: @(SBAlertDurationDefault),
    } mutableCopy];

    for (NSString *category in sbAllCategories()) {
        NSArray *def = categoryDefaults[category];
        if (!def) continue;
        defaults[SB_ACTION_KEY(category)] = def[0];
        defaults[SB_COLOR_KEY(category)] = def[1];
    }

    [[NSUserDefaults standardUserDefaults] registerDefaults:defaults];
    %init;
}
