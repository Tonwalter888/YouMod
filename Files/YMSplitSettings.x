// YMSplitSettings.x — iPad two-pane YouMod settings page (sidebar rows + detail pane), a plain UIViewController inside the settings navigation created by YMPresentSettingsPage.
// Windows too narrow for a detail pane wider than the 380pt sidebar (e.g. Stage Manager resized toward iPhone widths) would leave the right-side settings unreachable, so the page collapses into the iPhone single-stack layout there (see -ymApplyLayoutMode:).
#import "Headers.h"

#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Associated state

static const void *kYMSplitSidebarItemsKey = &kYMSplitSidebarItemsKey;
static const void *kYMSplitSidebarVCKey = &kYMSplitSidebarVCKey;
static const void *kYMSplitResultsVCKey = &kYMSplitResultsVCKey;
static const void *kYMSplitDetailNavKey = &kYMSplitDetailNavKey;
static const void *kYMSplitGroupRootKey = &kYMSplitGroupRootKey;
static const void *kYMSplitDetailContainerKey = &kYMSplitDetailContainerKey;
static const void *kYMSplitCurrentTitleKey = &kYMSplitCurrentTitleKey;
static const void *kYMSplitCurrentItemsKey = &kYMSplitCurrentItemsKey;
static const void *kYMSplitCurrentKindKey = &kYMSplitCurrentKindKey;
static const void *kYMSplitSearchQueryKey = &kYMSplitSearchQueryKey;
static const void *kYMSplitSidebarPaneKey = &kYMSplitSidebarPaneKey;
static const void *kYMSplitDetailPaneKey = &kYMSplitDetailPaneKey;
static const void *kYMSplitSeparatorKey = &kYMSplitSeparatorKey;
static const void *kYMSplitPhoneLayoutKey = &kYMSplitPhoneLayoutKey;
static const void *kYMSplitSidebarWidthKey = &kYMSplitSidebarWidthKey;
static const void *kYMSplitSidebarFullWidthKey = &kYMSplitSidebarFullWidthKey;
static const void *kYMSplitWindowProbeKey = &kYMSplitWindowProbeKey;

// Window-level resize watcher. While a page pushed by the iPhone layout covers
// the settings page (or while it resizes in Stage Manager), the page's own view
// can leave the window and stop receiving layout callbacks — so the mode check
// also runs from this probe, which tracks the window's bounds in its place.
@interface YMSplitResizeProbe : UIView
@property (nonatomic, weak) YMSplitSettingsViewController *target;
@end

@implementation YMSplitSettingsViewController

#define YMSplitGetter(name, type, key) \
    - (type)name { return objc_getAssociatedObject(self, key); }
#define YMSplitSetter(name, type, key) \
    - (void)set##name:(type)value { objc_setAssociatedObject(self, key, value, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }

YMSplitGetter(sidebarItems, NSArray<YMSettingsItem *> *, kYMSplitSidebarItemsKey)
YMSplitSetter(SidebarItems, NSArray<YMSettingsItem *> *, kYMSplitSidebarItemsKey)
YMSplitGetter(sidebarVC, YMSubSettingsViewController *, kYMSplitSidebarVCKey)
YMSplitSetter(SidebarVC, YMSubSettingsViewController *, kYMSplitSidebarVCKey)
YMSplitGetter(resultsVC, YMSubSettingsViewController *, kYMSplitResultsVCKey)
YMSplitSetter(ResultsVC, YMSubSettingsViewController *, kYMSplitResultsVCKey)
YMSplitGetter(detailNav, UINavigationController *, kYMSplitDetailNavKey)
YMSplitSetter(DetailNav, UINavigationController *, kYMSplitDetailNavKey)
YMSplitGetter(groupRootVC, UIViewController *, kYMSplitGroupRootKey)
YMSplitSetter(GroupRootVC, UIViewController *, kYMSplitGroupRootKey)
YMSplitGetter(detailContainer, UIView *, kYMSplitDetailContainerKey)
YMSplitSetter(DetailContainer, UIView *, kYMSplitDetailContainerKey)
YMSplitGetter(currentTitle, NSString *, kYMSplitCurrentTitleKey)
YMSplitSetter(CurrentTitle, NSString *, kYMSplitCurrentTitleKey)
YMSplitGetter(currentItems, NSArray<YMSettingsItem *> *, kYMSplitCurrentItemsKey)
YMSplitSetter(CurrentItems, NSArray<YMSettingsItem *> *, kYMSplitCurrentItemsKey)
YMSplitGetter(sidebarPane, UIView *, kYMSplitSidebarPaneKey)
YMSplitSetter(SidebarPane, UIView *, kYMSplitSidebarPaneKey)
YMSplitGetter(detailPane, UIView *, kYMSplitDetailPaneKey)
YMSplitSetter(DetailPane, UIView *, kYMSplitDetailPaneKey)
YMSplitGetter(separatorView, UIView *, kYMSplitSeparatorKey)
YMSplitSetter(SeparatorView, UIView *, kYMSplitSeparatorKey)
YMSplitGetter(sidebarWidthConstraint, NSLayoutConstraint *, kYMSplitSidebarWidthKey)
YMSplitSetter(SidebarWidthConstraint, NSLayoutConstraint *, kYMSplitSidebarWidthKey)
YMSplitGetter(sidebarFullWidthConstraint, NSLayoutConstraint *, kYMSplitSidebarFullWidthKey)
YMSplitSetter(SidebarFullWidthConstraint, NSLayoutConstraint *, kYMSplitSidebarFullWidthKey)

#undef YMSplitGetter
#undef YMSplitSetter

// YES in the collapsed iPhone layout (detail pane would not be wider than the
// sidebar); stored as NSNumber — nil means no layout has been applied yet.
- (BOOL)ymPhoneLayout {
    NSNumber *phone = objc_getAssociatedObject(self, kYMSplitPhoneLayoutKey);
    return phone ? phone.boolValue : NO;
}
- (void)setYmPhoneLayout:(BOOL)phone {
    objc_setAssociatedObject(self, kYMSplitPhoneLayoutKey, @(phone), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (NSInteger)currentKind {
    NSNumber *kind = objc_getAssociatedObject(self, kYMSplitCurrentKindKey);
    return kind ? kind.integerValue : YMSubmenuKindSettings;
}
- (void)setCurrentKind:(NSInteger)kind {
    objc_setAssociatedObject(self, kYMSplitCurrentKindKey, @(kind), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (NSString *)searchQuery {
    return objc_getAssociatedObject(self, kYMSplitSearchQueryKey) ?: @"";
}
- (void)setSearchQuery:(NSString *)query {
    objc_setAssociatedObject(self, kYMSplitSearchQueryKey, query ?: @"", OBJC_ASSOCIATION_COPY_NONATOMIC);
}

#pragma mark - Colors

- (UIColor *)ymBackgroundColor {
    return (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark)
        ? [%c(YTColor) black3]
        : [UIColor systemBackgroundColor];
}

#pragma mark - Layout

- (void)viewDidLoad {
    [super viewDidLoad];

    // Page title in the settings navigation bar (next to the close button).
    self.title = @"YouMod";

    UIColor *bg = [self ymBackgroundColor];
    self.view.backgroundColor = bg;

    // Left pane: fixed-width sidebar with the home rows. In the iPhone layout
    // (-ymApplyLayoutMode:) it spans the full width instead — exactly one of
    // the two width rules below is active at a time.
    UIView *sidebarPane = [[UIView alloc] init];
    sidebarPane.translatesAutoresizingMaskIntoConstraints = NO;
    sidebarPane.backgroundColor = bg;
    [self.view addSubview:sidebarPane];
    self.sidebarPane = sidebarPane;

    // Hairline divider between the panes.
    UIView *separator = [[UIView alloc] init];
    separator.translatesAutoresizingMaskIntoConstraints = NO;
    separator.backgroundColor = [UIColor separatorColor];
    [self.view addSubview:separator];
    self.separatorView = separator;

    // Right pane: the selected group's page (or the search results).
    UIView *detailPane = [[UIView alloc] init];
    detailPane.translatesAutoresizingMaskIntoConstraints = NO;
    detailPane.backgroundColor = bg;
    [self.view addSubview:detailPane];
    self.detailPane = detailPane;

    UIView *detailContainer = [[UIView alloc] init];
    detailContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [detailPane addSubview:detailContainer];
    self.detailContainer = detailContainer;

    // Exactly one width rule is active at a time: 380pt sidebar in the two-pane
    // layout, full-width sidebar in the collapsed iPhone layout (-ymApplyLayoutMode:).
    NSLayoutConstraint *sidebarWidth = [sidebarPane.widthAnchor constraintEqualToConstant:380];
    NSLayoutConstraint *sidebarFullWidth = [sidebarPane.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor];
    sidebarFullWidth.active = NO;
    self.sidebarWidthConstraint = sidebarWidth;
    self.sidebarFullWidthConstraint = sidebarFullWidth;

    [NSLayoutConstraint activateConstraints:@[
        [sidebarPane.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [sidebarPane.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [sidebarPane.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        sidebarWidth,

        [separator.leadingAnchor constraintEqualToAnchor:sidebarPane.trailingAnchor],
        [separator.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [separator.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [separator.widthAnchor constraintEqualToConstant:1.0 / UIScreen.mainScreen.scale],

        [detailPane.leadingAnchor constraintEqualToAnchor:separator.trailingAnchor],
        [detailPane.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [detailPane.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [detailPane.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [detailContainer.topAnchor constraintEqualToAnchor:detailPane.topAnchor],
        [detailContainer.leadingAnchor constraintEqualToAnchor:detailPane.leadingAnchor],
        [detailContainer.trailingAnchor constraintEqualToAnchor:detailPane.trailingAnchor],
        [detailContainer.bottomAnchor constraintEqualToAnchor:detailPane.bottomAnchor],
    ]];

    // The detail pane owns its stack: group pages (Manage tabs, …) push inside it, and the pane's bar shows only above pushed pages (see the delegate below).
    UINavigationController *detailNav = [[UINavigationController alloc] init];
    detailNav.delegate = self;
    BOOL dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    UINavigationBarAppearance *barAppearance = YMNavBarAppearance(bg, dark ? [UIColor whiteColor] : [UIColor labelColor]);
    detailNav.navigationBar.standardAppearance = barAppearance;
    detailNav.navigationBar.scrollEdgeAppearance = barAppearance;
    detailNav.navigationBar.compactAppearance = barAppearance;
    detailNav.navigationBar.tintColor = dark ? [UIColor whiteColor] : [UIColor labelColor];
    [self embedChild:detailNav in:detailContainer];
    self.detailNav = detailNav;

    // Sidebar content: the home rows as an embedded settings page, with taps and search routed here instead of pushed/filtered there.
    YMSubSettingsViewController *sidebar = (YMSubSettingsViewController *)YMNewSubSettings(nil, self.sidebarItems);
    sidebar.showsVersionFooter = YES;
    sidebar.ymIsSplitSidebar = YES; // its selected section row carries the YouMod accent color
    __weak typeof(self) weakSelf = self;
    sidebar.groupHandler = ^BOOL(NSString *title, NSArray<YMSettingsItem *> *items, NSInteger kind) {
        if (weakSelf.ymPhoneLayout) {
            // iPhone layout: remember the group (shown in the detail pane again
            // when the window widens) and return NO so the tap pushes its page
            // like the stock phone home page.
            weakSelf.currentTitle = title;
            weakSelf.currentItems = items;
            weakSelf.currentKind = kind;
            return NO;
        }
        [weakSelf selectGroup:title items:items kind:kind];
        return YES;
    };
    [self embedChild:sidebar in:sidebarPane];
    self.sidebarVC = sidebar;
    [self ymWireSplitSearchHandler];

    // Open the first section by default.
    for (YMSettingsItem *item in self.sidebarItems) {
        if (item.submenuItems.count > 0 || item.submenuKind == YMSubmenuKindSponsorBlock) {
            [self selectGroup:item.title items:item.submenuItems kind:item.submenuKind];
            break;
        }
    }
}

// Adds a settings page as a child filling the given pane.
- (void)embedChild:(UIViewController *)child in:(UIView *)pane {
    [self addChildViewController:child];
    [pane addSubview:child.view];
    child.view.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [child.view.topAnchor constraintEqualToAnchor:pane.topAnchor],
        [child.view.leadingAnchor constraintEqualToAnchor:pane.leadingAnchor],
        [child.view.trailingAnchor constraintEqualToAnchor:pane.trailingAnchor],
        [child.view.bottomAnchor constraintEqualToAnchor:pane.bottomAnchor],
    ]];
    [child didMoveToParentViewController:self];
}

// Swaps the detail pane's page (resets the stack: switching sections or search results starts fresh).
- (void)showDetailChild:(UIViewController *)child {
    UINavigationController *nav = self.detailNav;
    if (!nav) return;
    if (child && nav.viewControllers.count == 1 && nav.topViewController == child) return;
    [nav setViewControllers:child ? @[child] : @[] animated:NO];
}

// The pane's bar (‹ chevron-only back, so the group's name never shows) appears only above pages pushed from inside a group; the root starts at the very top.
- (void)navigationController:(UINavigationController *)navigationController willShowViewController:(UIViewController *)viewController animated:(BOOL)animated {
    BOOL isRoot = navigationController.viewControllers.firstObject == viewController;
    [navigationController setNavigationBarHidden:isRoot animated:animated];
    if (!isRoot) {
        viewController.navigationItem.backButtonDisplayMode = UINavigationItemBackButtonDisplayModeMinimal;
    }
}

#pragma mark - Layout mode

// The mode check: the two-pane layout needs a detail pane wider than the 380pt
// sidebar, and when a window resize (Stage Manager) leaves less than that, the
// right-side settings become unreachable — so the whole page collapses into the
// single-stack iPhone layout instead. Driven by the page's own layout callbacks
// plus YMSplitResizeProbe (the pages the iPhone layout pushes cover the page's
// view, taking it out of the window's layout until they pop).
- (void)ymCheckLayoutModeForWidth:(CGFloat)width {
    if (width <= 0) return;
    CGFloat detailWidth = width - 380 - (1.0 / UIScreen.mainScreen.scale); // minus the hairline separator
    [self ymApplyLayoutMode:detailWidth <= 380];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self ymCheckLayoutModeForWidth:CGRectGetWidth(self.view.bounds)];
    [self ymInstallWindowProbe];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Catch up after being covered (e.g. popping back from a pushed page): the
    // window may have been resized in the meantime.
    [self ymCheckLayoutModeForWidth:CGRectGetWidth(self.view.bounds)];
    [self ymInstallWindowProbe];
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [self ymCheckLayoutModeForWidth:size.width];
}

// Attaches the window-level resize probe once per page (see YMSplitResizeProbe).
- (void)ymInstallWindowProbe {
    UIWindow *window = self.view.window;
    if (!window) return;
    if (objc_getAssociatedObject(self, kYMSplitWindowProbeKey)) return;
    YMSplitResizeProbe *probe = [[YMSplitResizeProbe alloc] initWithFrame:window.bounds];
    probe.target = self;
    probe.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    probe.userInteractionEnabled = NO; // invisible to touches; layout is all it does
    probe.backgroundColor = [UIColor clearColor];
    [window addSubview:probe];
    objc_setAssociatedObject(self, kYMSplitWindowProbeKey, probe, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)dealloc {
    [(UIView *)objc_getAssociatedObject(self, kYMSplitWindowProbeKey) removeFromSuperview];
}

// Switches between the two-pane iPad layout and the iPhone layout (full-width
// home list whose rows push into the settings navigation, like the stock phone
// home page). The first call just applies the matching wiring; later calls also
// carry the open group/search across the switch.
- (void)ymApplyLayoutMode:(BOOL)phone {
    NSNumber *previous = objc_getAssociatedObject(self, kYMSplitPhoneLayoutKey);
    if (previous && previous.boolValue == phone) return;
    BOOL isResize = previous != nil;
    self.ymPhoneLayout = phone;

    YMSubSettingsViewController *sidebar = self.sidebarVC;
    if (phone) {
        self.sidebarWidthConstraint.active = NO;
        self.sidebarFullWidthConstraint.active = YES;
        self.separatorView.hidden = YES;
        self.detailPane.hidden = YES;

        // The sidebar becomes the stock iPhone home page: taps push normally
        // (groupHandler returns NO in this mode), the search bar filters every
        // group right here.
        sidebar.ymIsSplitSidebar = NO;
        sidebar.selectedGroupTitle = nil;
        sidebar.searchTextHandler = nil;
        sidebar.globalSearch = YES;
        sidebar.pageFilter = [sidebar.searchBar.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] ?: @"";
        [sidebar updateGlobalSearchResults];
        [sidebar.tableView reloadData];

        if (isResize) [self ymKeepGroupOpenInPhoneLayout];
    } else {
        self.sidebarFullWidthConstraint.active = NO;
        self.sidebarWidthConstraint.active = YES;
        self.separatorView.hidden = NO;
        self.detailPane.hidden = NO;

        NSString *query = [sidebar.searchBar.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] ?: @"";
        sidebar.ymIsSplitSidebar = YES;
        sidebar.selectedGroupTitle = self.currentTitle;
        sidebar.globalSearch = NO;
        sidebar.pageFilter = @"";
        [self ymWireSplitSearchHandler];
        [sidebar updateDisplayedItemsAnimated:NO]; // home rows back (selected row re-highlighted)

        if (isResize) [self ymTakeOverInSplitLayoutWithQuery:query];
    }
}

// Collapsing to the iPhone layout keeps the open group reachable: its root page
// is pushed onto the settings stack (sub-page depth is not preserved). An
// active search needs nothing — it already mirrors into the home list's own
// global search in -ymApplyLayoutMode:.
- (void)ymKeepGroupOpenInPhoneLayout {
    if (self.searchQuery.length > 0) return; // the search results are what's showing
    if (self.currentTitle.length == 0) return;
    UINavigationController *outer = self.navigationController;
    if (!outer || outer.viewControllers.firstObject != self) return;
    UIViewController *page = [self ymCurrentGroupPage];
    // Deferred: this can fire from the window probe in the middle of a resize
    // pass, where navigation stack changes don't belong. The mode is re-checked
    // in case the width fluttered back first.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.ymPhoneLayout) return;
        UINavigationController *outerNow = self.navigationController;
        if (!outerNow || outerNow.viewControllers.count != 1 || outerNow.viewControllers.firstObject != self) return;
        [outerNow setViewControllers:@[self, page] animated:NO];
    });
}

// Widening back to two panes: the pages the iPhone layout pushed are dropped (the
// detail pane takes over again) — the open group keeps its place there, or an
// active search keeps showing as the detail pane's global results.
- (void)ymTakeOverInSplitLayoutWithQuery:(NSString *)query {
    BOOL groupWasPushed = self.navigationController.viewControllers.count > 1; // set before the deferred pop below
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.ymPhoneLayout) return; // fluttered back to the phone layout first
        UINavigationController *outer = self.navigationController;
        if (outer && outer.viewControllers.count > 1 && outer.viewControllers.firstObject == self) {
            [outer setViewControllers:@[self] animated:NO];
        }
        if (groupWasPushed || query.length == 0) {
            [self showCurrentGroup];
        } else {
            self.searchQuery = query;
            [self showSearchResults];
        }
    });
}

#pragma mark - Selection

// A sidebar row (or search result) picked a group: clear the search and show it; tapping the group you're already in pops to its main page instead of resetting.
- (void)selectGroup:(NSString *)title items:(NSArray<YMSettingsItem *> *)items kind:(NSInteger)kind {
    if (!title) return;
    UINavigationController *nav = self.detailNav;
    BOOL sameGroup = [title isEqualToString:self.currentTitle] && kind == self.currentKind;
    BOOL groupRootIsShowing = nav && nav.viewControllers.firstObject == self.groupRootVC;

    self.searchQuery = @"";
    YMSubSettingsViewController *sidebar = self.sidebarVC;
    sidebar.selectedGroupTitle = title;
    sidebar.pageFilter = @"";
    if (sidebar.searchBar.text.length > 0) sidebar.searchBar.text = @"";
    [sidebar.tableView reloadData];

    if (sameGroup && groupRootIsShowing) {
        // E.g. tapping the Player row while in "Manage overlay buttons" slides back to the group's main page.
        if (nav.viewControllers.count > 1) [nav popToRootViewControllerAnimated:YES];
        return;
    }

    self.currentTitle = title;
    self.currentItems = items;
    self.currentKind = kind;
    [self showCurrentGroup];
}

// The page for the currently remembered group — shared by the detail pane
// (two-pane layout) and the pushed page of the iPhone layout.
- (UIViewController *)ymCurrentGroupPage {
    if (self.currentKind == YMSubmenuKindSponsorBlock) return YMNewSponsorBlockSettings();
    return YMNewSubSettings(self.currentTitle, self.currentItems);
}

- (void)showCurrentGroup {
    NSString *title = self.currentTitle;
    if (!title) return;
    UIViewController *child = [self ymCurrentGroupPage];
    self.groupRootVC = child;
    [self showDetailChild:child];
}

// Routes the sidebar's search bar into the detail pane (two-pane layout). The
// iPhone layout clears the handler instead, so the sidebar filters its own rows.
- (void)ymWireSplitSearchHandler {
    __weak typeof(self) weakSelf = self;
    self.sidebarVC.searchTextHandler = ^(NSString *text) {
        [weakSelf searchTextChanged:text];
    };
}

// Search text changed: show global results (every registered group) in the detail pane, or the current group when cleared.
- (void)searchTextChanged:(NSString *)text {
    self.searchQuery = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] ?: @"";
    if (self.searchQuery.length == 0) {
        [self showCurrentGroup];
        return;
    }
    [self showSearchResults];
}

- (void)showSearchResults {
    YMSubSettingsViewController *results = self.resultsVC;
    if (!results) {
        results = (YMSubSettingsViewController *)YMNewSubSettings(nil, @[]);
        results.globalSearch = YES;
        results.hideSearchBar = YES; // the query comes from the sidebar search bar
        __weak typeof(self) weakSelf = self;
        results.groupHandler = ^BOOL(NSString *title, NSArray<YMSettingsItem *> *items, NSInteger kind) {
            // Tapping a result enters its group (and clears the search).
            [weakSelf selectGroup:title items:items kind:kind];
            return YES;
        };
        self.resultsVC = results;
    }
    results.pageFilter = self.searchQuery;
    [results updateGlobalSearchResults];
    [self showDetailChild:results];
    [results.tableView reloadData];
}

#pragma mark - Theme

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle) {
        YMAnimateThemeChange(self.view, ^{
            UIColor *bg = [self ymBackgroundColor];
            BOOL dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
            self.view.backgroundColor = bg;
            self.sidebarPane.backgroundColor = bg;
            self.detailPane.backgroundColor = bg;
            self.separatorView.backgroundColor = [UIColor separatorColor];

            UINavigationBar *bar = self.detailNav.navigationBar;
            UINavigationBarAppearance *appearance = YMNavBarAppearance(bg, dark ? [UIColor whiteColor] : [UIColor labelColor]);
            bar.standardAppearance = appearance;
            bar.scrollEdgeAppearance = appearance;
            bar.compactAppearance = appearance;
            bar.tintColor = dark ? [UIColor whiteColor] : [UIColor labelColor];
        });
    }
}

@end

#pragma mark - Resize probe

@implementation YMSplitResizeProbe

// The window autoresizes this probe with its own bounds (flexible width/height),
// so both the frame change and the following layout pass report resizes — even
// while the settings page's own view is out of the window.
- (void)setFrame:(CGRect)frame {
    [super setFrame:frame];
    [self ymReportWidth];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self ymReportWidth];
}

- (void)ymReportWidth {
    YMSplitSettingsViewController *target = self.target;
    if (target) {
        [target ymCheckLayoutModeForWidth:CGRectGetWidth(self.bounds)];
    } else {
        [self removeFromSuperview]; // the settings page is gone: stop watching this window
    }
}

@end

#pragma mark - Entry Point

// Builds the iPad split settings page without presenting it (sidebarItems = the home rows); presented by Settings.x on iPad hardware only. Narrow windows (Stage Manager resized toward iPhone widths) show the iPhone single-stack layout instead (see -ymApplyLayoutMode:).
UIViewController *YMNewSplitSettings(NSArray<YMSettingsItem *> *sidebarItems) {
    YMSplitSettingsViewController *vc = [[YMSplitSettingsViewController alloc] init];
    vc.sidebarItems = sidebarItems;
    return vc;
}
