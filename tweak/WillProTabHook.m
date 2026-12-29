#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "WillProWebViewController.h"

static const NSInteger kWppHeaderTag = 98421;
static const NSInteger kWppHeaderIconTag = 98422;
static const NSInteger kWppHeaderLabelTag = 98423;
static char kWppRegisteredFlexHeaderKey;

static IMP gOrigRequestNotifAuth = NULL;
static BOOL gHooksInstalled = NO;
static BOOL gAutoNextHooksInstalled = NO;
static BOOL gInHeaderSync = NO;

// Per-class original IMP storage for dynamically discovered YT*/MDC* header container classes
static NSMutableSet<NSString *> *gSwizzledHeaderClasses = nil;
static CFMutableDictionaryRef gOrigImpMap = NULL;

static void wppStoreOrigImp(Class cls, SEL sel, IMP imp) {
    if (!gOrigImpMap) {
        gOrigImpMap = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, NULL);
    }
    NSString *key = [NSString stringWithFormat:@"%s::%s", class_getName(cls), sel_getName(sel)];
    CFDictionarySetValue(gOrigImpMap, (__bridge const void *)key, (const void *)imp);
}

static IMP wppLookupOrigImp(Class cls, SEL sel) {
    if (!gOrigImpMap) return NULL;
    Class cur = cls;
    while (cur) {
        NSString *key = [NSString stringWithFormat:@"%s::%s", class_getName(cur), sel_getName(sel)];
        const void *val = CFDictionaryGetValue(gOrigImpMap, (__bridge const void *)key);
        if (val) return (IMP)val;
        cur = class_getSuperclass(cur);
    }
    return NULL;
}

static void wppSafeSwizzle(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    if (orig == newImp) return;
    if (origOut) *origOut = orig;
    const char *types = method_getTypeEncoding(m);
    if (!class_addMethod(cls, sel, newImp, types)) {
        method_setImplementation(m, newImp);
    }
}

static void wppSwizzleMethodTracked(Class cls, SEL sel, IMP newImp) {
    if (!cls) return;
    // Only swizzle if this class or a superclass implements the selector; store per-class orig IMP
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    if (orig == newImp) return;
    wppStoreOrigImp(cls, sel, orig);
    const char *types = method_getTypeEncoding(m);
    if (!class_addMethod(cls, sel, newImp, types)) {
        method_setImplementation(m, newImp);
    }
}

@interface WPPHeaderButtonTarget : NSObject
+ (instancetype)shared;
- (void)onTap:(UIButton *)sender;
- (void)onTouchDown:(UIButton *)sender;
- (void)onTouchEnd:(UIButton *)sender;
@end

@implementation WPPHeaderButtonTarget
+ (instancetype)shared {
    static WPPHeaderButtonTarget *t = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ t = [WPPHeaderButtonTarget new]; });
    return t;
}
- (void)onTap:(UIButton *)sender {
    sender.transform = CGAffineTransformIdentity;
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [gen impactOccurred];
    [[WillProWebViewController sharedInstance] presentFromTopController];
}
- (void)onTouchDown:(UIButton *)sender {
    sender.transform = CGAffineTransformMakeScale(0.94, 0.94);
}
- (void)onTouchEnd:(UIButton *)sender {
    sender.transform = CGAffineTransformIdentity;
}
@end

static UIImage *wppLoadTopIconImage(void) {
    NSArray<NSString *> *candidates = @[ @"wpp_top_icon@3x", @"wpp_tab_icon@3x", @"WPPAppIcon60x60@3x" ];
    for (NSString *res in candidates) {
        NSString *path = [[NSBundle mainBundle] pathForResource:res ofType:@"png"];
        if (path) {
            UIImage *raw = [UIImage imageWithContentsOfFile:path];
            if (raw) {
                UIImage *scaled = raw.CGImage
                    ? [UIImage imageWithCGImage:raw.CGImage scale:3.0 orientation:raw.imageOrientation]
                    : raw;
                return [scaled imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
            }
        }
    }
    UIImage *named = [UIImage imageNamed:@"wpp_tab_icon"] ?: [UIImage imageNamed:@"WPPAppIcon60x60"];
    if (named) return [named imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightSemibold];
    return [UIImage systemImageNamed:@"play.tv.fill" withConfiguration:symCfg];
}

// Match YouTube's wordmark typography (Trade Gothic / Alternate Gothic Condensed Bold, ~20pt tall logo,
// cap height ~14.4pt, tight negative tracking) using iOS native HelveticaNeue-CondensedBold.
static UIFont *wppResolveYouTubeWordmarkFont(CGFloat pointSize) {
    UIFont *condensed = [UIFont fontWithName:@"HelveticaNeue-CondensedBold" size:pointSize];
    if (condensed) return condensed;
    UIFont *avenir = [UIFont fontWithName:@"AvenirNextCondensed-Bold" size:pointSize];
    if (avenir) return avenir;
    UIFontDescriptor *baseDesc = [[UIFont systemFontOfSize:pointSize weight:UIFontWeightBold] fontDescriptor];
    UIFontDescriptor *condDesc = [baseDesc fontDescriptorWithSymbolicTraits:(UIFontDescriptorTraitBold | UIFontDescriptorTraitCondensed)];
    if (condDesc) {
        UIFont *f = [UIFont fontWithDescriptor:condDesc size:pointSize];
        if (f) return f;
    }
    return [UIFont systemFontOfSize:pointSize weight:UIFontWeightBold];
}

static BOOL wppColorLuminance(UIColor *color, CGFloat *outLum, CGFloat *outAlpha) {
    if (!color) return NO;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if ([color getRed:&r green:&g blue:&b alpha:&a]) {
        if (outLum) *outLum = 0.299 * r + 0.587 * g + 0.114 * b;
        if (outAlpha) *outAlpha = a;
        return YES;
    }
    CGFloat w = 0;
    if ([color getWhite:&w alpha:&a]) {
        if (outLum) *outLum = w;
        if (outAlpha) *outAlpha = a;
        return YES;
    }
    return NO;
}

static BOOL wppViewHasTextInput(UIView *view) {
    if (!view || view.hidden || view.alpha < 0.05) return NO;
    if ([view isKindOfClass:[UITextField class]] || [view isKindOfClass:[UISearchBar class]]) {
        return YES;
    }
    for (UIView *sub in view.subviews) {
        if (sub.tag == kWppHeaderTag) continue;
        if (wppViewHasTextInput(sub)) return YES;
    }
    return NO;
}

static UIColor *wppFindBarForegroundColor(UIView *hostBar, UIView *rightButtons) {
    UIColor *darkFg = [UIColor whiteColor];
    UIColor *lightFg = [UIColor colorWithRed:0.06 green:0.06 blue:0.06 alpha:1.0];

    // 1. Inspect opaque background of hostBar or its immediate ancestors (tracks YouTube in-app Dark/Light theme)
    UIView *cur = hostBar;
    for (int depth = 0; depth < 6 && cur; depth++, cur = cur.superview) {
        if (cur.backgroundColor) {
            UIColor *resolvedBg = [cur.backgroundColor resolvedColorWithTraitCollection:hostBar.traitCollection];
            CGFloat lum = 0, alpha = 0;
            if (wppColorLuminance(resolvedBg, &lum, &alpha) && alpha > 0.35) {
                return (lum < 0.5) ? darkFg : lightFg;
            }
        }
    }

    // 2. Inspect tintColor of YouTube's own right navigation buttons (Search / Bell / Cast)
    if (rightButtons) {
        for (UIView *sub in rightButtons.subviews) {
            if (sub.hidden || sub.alpha < 0.1) continue;
            UIColor *tc = [sub.tintColor resolvedColorWithTraitCollection:hostBar.traitCollection];
            CGFloat lum = 0, alpha = 0;
            if (wppColorLuminance(tc, &lum, &alpha) && alpha > 0.35) {
                return (lum > 0.5) ? darkFg : lightFg;
            }
        }
    }

    // 3. Final fallback: iOS traitCollection
    if (hostBar.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
        return darkFg;
    }
    return lightFg;
}

static UIButton *wppCreateTopHeaderButton(void) {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.tag = kWppHeaderTag;
    btn.backgroundColor = [UIColor clearColor];
    btn.translatesAutoresizingMaskIntoConstraints = YES;

    // YouTube Play icon in top header is 20pt tall -> WPP square icon 20x20pt (exact 1:1 height proportion)
    UIImage *ico = wppLoadTopIconImage();
    UIImageView *iv = [[UIImageView alloc] initWithImage:ico];
    iv.tag = kWppHeaderIconTag;
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    iv.contentMode = UIViewContentModeScaleAspectFill;
    iv.layer.cornerRadius = 4.5;
    iv.layer.masksToBounds = YES;
    iv.userInteractionEnabled = NO;

    // "Movie" in condensed bold grotesque matching YouTube's wordmark height (capHeight ~14.4pt) & tight tracking
    UILabel *lbl = [[UILabel alloc] init];
    lbl.tag = kWppHeaderLabelTag;
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    UIFont *font = wppResolveYouTubeWordmarkFont(20.0);
    NSAttributedString *attr = [[NSAttributedString alloc] initWithString:@"Movie"
                                                               attributes:@{
                                                                   NSFontAttributeName: font,
                                                                   NSKernAttributeName: @(-0.55)
                                                               }];
    lbl.attributedText = attr;
    lbl.textColor = [UIColor labelColor];
    lbl.lineBreakMode = NSLineBreakByClipping;
    lbl.userInteractionEnabled = NO;

    [btn addSubview:iv];
    [btn addSubview:lbl];
    [NSLayoutConstraint activateConstraints:@[
        [iv.leadingAnchor constraintEqualToAnchor:btn.leadingAnchor constant:2.0],
        [iv.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor],
        [iv.widthAnchor constraintEqualToConstant:20.0],
        [iv.heightAnchor constraintEqualToConstant:20.0],
        [lbl.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:4.0],
        [lbl.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor constant:0.5],
        [lbl.trailingAnchor constraintLessThanOrEqualToAnchor:btn.trailingAnchor constant:-2.0]
    ]];

    WPPHeaderButtonTarget *target = [WPPHeaderButtonTarget shared];
    [btn addTarget:target action:@selector(onTap:) forControlEvents:UIControlEventTouchUpInside];
    [btn addTarget:target action:@selector(onTouchDown:) forControlEvents:UIControlEventTouchDown];
    [btn addTarget:target action:@selector(onTouchEnd:) forControlEvents:(UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    return btn;
}

static BOOL wppIsLikelyYouTubeLogoView(UIView *v, UIView *hostBar, UIView *rightButtons, CGRect rightRect) {
    if (!v || v == rightButtons || v.tag == kWppHeaderTag) return NO;
    if (v.hidden || v.alpha < 0.05) return NO;
    if ([v isDescendantOfView:rightButtons]) return NO;

    CGRect r = [v convertRect:v.bounds toView:hostBar];
    if (CGRectIsEmpty(r)) return NO;
    // Left side of header, to the left of rightButtons, logo-like dimensions (width 64..165pt, height 16..48pt)
    if (r.origin.x < -2.0 || r.origin.x > 48.0) return NO;
    if (r.size.width < 64.0 || r.size.width > 165.0) return NO;
    if (r.size.height < 16.0 || r.size.height > 48.0) return NO;
    if (CGRectGetMaxX(r) > CGRectGetMinX(rightRect) - 20.0) return NO;
    if (fabs((double)(CGRectGetMidY(r) - CGRectGetMidY(rightRect))) > 16.0) return NO;

    // Exclude plain text back buttons or search boxes
    if ([v isKindOfClass:[UITextField class]] || [v isKindOfClass:[UISearchBar class]]) return NO;

    // Prefer views that are UIImageView, contain a UIImageView, or have "Logo"/"Title" in class name
    NSString *clsName = NSStringFromClass([v class]);
    if ([v isKindOfClass:[UIImageView class]] ||
        [clsName containsString:@"Logo"] ||
        [clsName containsString:@"TitleView"]) {
        return YES;
    }
    for (UIView *sub in v.subviews) {
        if ([sub isKindOfClass:[UIImageView class]] && !sub.hidden && sub.bounds.size.width >= 55.0) {
            return YES;
        }
    }
    return NO;
}

static UIView *wppFindYouTubeLogoInView(UIView *root, UIView *hostBar, UIView *rightButtons, CGRect rightRect) {
    if (!root || root == rightButtons || root.tag == kWppHeaderTag) return nil;
    if (wppIsLikelyYouTubeLogoView(root, hostBar, rightButtons, rightRect)) {
        return root;
    }
    for (UIView *sub in root.subviews) {
        if (sub == rightButtons || sub.tag == kWppHeaderTag) continue;
        UIView *found = wppFindYouTubeLogoInView(sub, hostBar, rightButtons, rightRect);
        if (found) return found;
    }
    return nil;
}

static UIView *wppFindHostBarForRightButtons(UIView *rightButtons) {
    UIView *cur = rightButtons.superview;
    for (int depth = 0; depth < 4 && cur; depth++, cur = cur.superview) {
        if (cur.bounds.size.width >= 280.0 && cur.bounds.size.height >= 28.0) {
            return cur;
        }
    }
    return rightButtons.superview;
}

static void wppSyncWithRightButtons(UIView *rightButtons);
static void wppEnsureHeaderAncestorsHooked(UIView *startView);

static UIView *wppFindRightButtonsInView(UIView *root) {
    if (!root) return nil;
    Class rightCls = NSClassFromString(@"YTRightNavigationButtons");
    if ((rightCls && [root isKindOfClass:rightCls]) ||
        [NSStringFromClass([root class]) containsString:@"RightNavigationButtons"]) {
        return root;
    }
    for (UIView *sub in root.subviews) {
        UIView *found = wppFindRightButtonsInView(sub);
        if (found) return found;
    }
    return nil;
}

static void wppSyncFromAnyHeaderAncestor(UIView *ancestor) {
    if (!ancestor || gInHeaderSync) return;
    UIView *rb = wppFindRightButtonsInView(ancestor);
    if (rb) {
        wppSyncWithRightButtons(rb);
    }
}

// Generic tracked swizzle handlers for dynamically hooked YT*/MDC* header container classes
static void wppGenericLayoutSubviews(UIView *self, SEL _cmd) {
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    wppSyncFromAnyHeaderAncestor(self);
}

static void wppGenericDidMoveToWindow(UIView *self, SEL _cmd) {
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{
        wppSyncFromAnyHeaderAncestor(self);
    });
}

static void wppGenericTraitCollectionDidChange(UIView *self, SEL _cmd, UITraitCollection *prev) {
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, prev);
    dispatch_async(dispatch_get_main_queue(), ^{
        wppSyncFromAnyHeaderAncestor(self);
    });
}

static void wppGenericSetFrame(UIView *self, SEL _cmd, CGRect frame) {
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) ((void (*)(id, SEL, CGRect))orig)(self, _cmd, frame);
    wppSyncFromAnyHeaderAncestor(self);
}

static void wppGenericSetBounds(UIView *self, SEL _cmd, CGRect bounds) {
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) ((void (*)(id, SEL, CGRect))orig)(self, _cmd, bounds);
    wppSyncFromAnyHeaderAncestor(self);
}

static void wppGenericSetCenter(UIView *self, SEL _cmd, CGPoint center) {
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) ((void (*)(id, SEL, CGPoint))orig)(self, _cmd, center);
    wppSyncFromAnyHeaderAncestor(self);
}

static void wppGenericSetTransform(UIView *self, SEL _cmd, CGAffineTransform transform) {
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) ((void (*)(id, SEL, CGAffineTransform))orig)(self, _cmd, transform);
    wppSyncFromAnyHeaderAncestor(self);
}

static void wppGenericSetAlpha(UIView *self, SEL _cmd, CGFloat alpha) {
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) ((void (*)(id, SEL, CGFloat))orig)(self, _cmd, alpha);
    wppSyncFromAnyHeaderAncestor(self);
}

static void wppGenericSetHidden(UIView *self, SEL _cmd, BOOL hidden) {
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, hidden);
    wppSyncFromAnyHeaderAncestor(self);
}

static UIView *wppGenericHitTest(UIView *self, SEL _cmd, CGPoint point, UIEvent *event) {
    if (self.userInteractionEnabled && !self.hidden && self.alpha > 0.05) {
        UIView *wppBtn = [self viewWithTag:kWppHeaderTag];
        if (wppBtn && !wppBtn.hidden && wppBtn.alpha > 0.05 && wppBtn.userInteractionEnabled) {
            CGPoint btnPt = [wppBtn convertPoint:point fromView:self];
            CGRect hitRect = CGRectInset(wppBtn.bounds, -6.0, -6.0);
            if (CGRectContainsPoint(hitRect, btnPt)) {
                return wppBtn;
            }
        }
    }
    IMP orig = wppLookupOrigImp([self class], _cmd);
    if (orig) {
        return ((UIView *(*)(id, SEL, CGPoint, id))orig)(self, _cmd, point, event);
    }
    return nil;
}

static BOOL wppShouldHookHeaderClass(Class cls) {
    if (!cls) return NO;
    NSString *name = NSStringFromClass(cls);
    if (!name) return NO;
    // Never hook generic UIKit containers or alerts/scrollviews
    if ([name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"] ||
        [name containsString:@"Alert"] || [name containsString:@"Scroll"] ||
        [name containsString:@"Collection"] || [name containsString:@"Table"]) {
        return NO;
    }
    return ([name hasPrefix:@"YT"] || [name hasPrefix:@"MDC"] || [name hasPrefix:@"GOO"] || [name hasPrefix:@"ELM"]) &&
           ([name containsString:@"Header"] ||
            [name containsString:@"NavigationBar"] ||
            [name containsString:@"RightNavigationButtons"] ||
            [name containsString:@"TopBar"] ||
            [name containsString:@"Flexible"]);
}

static void wppHookHeaderClassIfNeeded(Class cls) {
    if (!wppShouldHookHeaderClass(cls)) return;
    if (!gSwizzledHeaderClasses) {
        gSwizzledHeaderClasses = [NSMutableSet set];
    }
    NSString *name = NSStringFromClass(cls);
    if ([gSwizzledHeaderClasses containsObject:name]) return;
    [gSwizzledHeaderClasses addObject:name];

    wppSwizzleMethodTracked(cls, @selector(layoutSubviews), (IMP)wppGenericLayoutSubviews);
    wppSwizzleMethodTracked(cls, @selector(didMoveToWindow), (IMP)wppGenericDidMoveToWindow);
    wppSwizzleMethodTracked(cls, @selector(traitCollectionDidChange:), (IMP)wppGenericTraitCollectionDidChange);
    wppSwizzleMethodTracked(cls, @selector(setFrame:), (IMP)wppGenericSetFrame);
    wppSwizzleMethodTracked(cls, @selector(setBounds:), (IMP)wppGenericSetBounds);
    wppSwizzleMethodTracked(cls, @selector(setCenter:), (IMP)wppGenericSetCenter);
    wppSwizzleMethodTracked(cls, @selector(setTransform:), (IMP)wppGenericSetTransform);
    wppSwizzleMethodTracked(cls, @selector(setAlpha:), (IMP)wppGenericSetAlpha);
    wppSwizzleMethodTracked(cls, @selector(setHidden:), (IMP)wppGenericSetHidden);
    wppSwizzleMethodTracked(cls, @selector(hitTest:withEvent:), (IMP)wppGenericHitTest);
}

static void wppEnsureHeaderAncestorsHooked(UIView *startView) {
    UIView *cur = startView;
    for (int depth = 0; depth < 7 && cur; depth++, cur = cur.superview) {
        wppHookHeaderClassIfNeeded([cur class]);
    }
}

static void wppSyncWithRightButtons(UIView *rightButtons) {
    if (gInHeaderSync) return;
    if (!rightButtons || !rightButtons.window) return;

    gInHeaderSync = YES;
    wppEnsureHeaderAncestorsHooked(rightButtons);

    UIView *hostBar = wppFindHostBarForRightButtons(rightButtons);
    if (!hostBar || hostBar.bounds.size.width < 280.0) {
        gInHeaderSync = NO;
        return;
    }

    CGRect rightRect = [rightButtons convertRect:rightButtons.bounds toView:hostBar];
    UIView *logoView = wppFindYouTubeLogoInView(hostBar, hostBar, rightButtons, rightRect);

    // Find lowest full-width ancestor of logoView (>= 260pt wide) so wppBtn is 100% INSIDE
    // mountParent.bounds (critical for UIKit touch hit-testing!) while still moving 1:1 with the header.
    UIView *mountParent = hostBar;
    if (logoView && logoView.superview) {
        UIView *curMount = logoView.superview;
        for (int depth = 0; depth < 4 && curMount; depth++, curMount = curMount.superview) {
            if (curMount.bounds.size.width >= 260.0 && curMount.bounds.size.height >= 28.0) {
                mountParent = curMount;
                break;
            }
        }
    }
    UIButton *wppBtn = (UIButton *)[mountParent viewWithTag:kWppHeaderTag];
    if (!wppBtn && mountParent != hostBar) {
        wppBtn = (UIButton *)[hostBar viewWithTag:kWppHeaderTag];
    }

    // If the YouTube logo is not present/visible (e.g., Search page, Watch page, Sub-page with Back arrow),
    // hide WPP Movie immediately so it ONLY appears alongside the YouTube logo.
    if (!logoView || wppViewHasTextInput(hostBar)) {
        if (wppBtn) {
            wppBtn.hidden = YES;
        }
        gInHeaderSync = NO;
        return;
    }

    // Ensure wppBtn is mounted inside full-width mountParent with user interaction enabled
    mountParent.userInteractionEnabled = YES;
    if (!wppBtn) {
        wppBtn = wppCreateTopHeaderButton();
        [mountParent addSubview:wppBtn];
    } else if (wppBtn.superview != mountParent) {
        [wppBtn removeFromSuperview];
        [mountParent addSubview:wppBtn];
    }
    wppBtn.userInteractionEnabled = YES;

    // Register wppBtn with YouTube's native MDCFlexibleHeaderView (`hideViewWhenShifted:`) so YouTube's
    // own scroll-shifter natively fades/hides/shows wppBtn 1:1 with the YouTube logo at 120fps!
    UIView *flexHeader = nil;
    SEL hideWhenShiftedSel = @selector(hideViewWhenShifted:);
    UIView *scan = mountParent;
    for (int depth = 0; depth < 7 && scan; depth++, scan = scan.superview) {
        if ([scan respondsToSelector:hideWhenShiftedSel]) {
            flexHeader = scan;
            break;
        }
    }
    BOOL managedByFlexHeader = NO;
    if (flexHeader) {
        managedByFlexHeader = YES;
        id prevFlex = objc_getAssociatedObject(wppBtn, &kWppRegisteredFlexHeaderKey);
        if (prevFlex != flexHeader) {
            ((void (*)(id, SEL, id))objc_msgSend)(flexHeader, hideWhenShiftedSel, wppBtn);
            objc_setAssociatedObject(wppBtn, &kWppRegisteredFlexHeaderKey, flexHeader, OBJC_ASSOCIATION_ASSIGN);
        }
    }

    // Position [WPP Icon] Movie immediately to the right of the YouTube logo, vertically aligned 1:1
    CGRect logoInMount = [mountParent convertRect:logoView.bounds fromView:logoView];
    CGRect rightInMount = [mountParent convertRect:rightButtons.bounds fromView:rightButtons];

    CGFloat x = ceil(CGRectGetMaxX(logoInMount) + 10.0);
    CGFloat maxRight = floor(CGRectGetMinX(rightInMount) - 6.0);
    CGFloat availW = maxRight - x;
    if (availW < 62.0) {
        wppBtn.hidden = YES;
        gInHeaderSync = NO;
        return;
    }

    // Compact width for [20pt WPP icon + 4pt gap + "Movie" (~48pt) + 4pt padding = 78pt]
    CGFloat btnW = MIN(78.0, availW);
    CGFloat btnH = 34.0;
    CGFloat y = floor(CGRectGetMidY(logoInMount) - btnH * 0.5);

    CGRect targetFrame = CGRectMake(x, y, ceil(btnW), btnH);
    if (!CGRectEqualToRect(wppBtn.frame, targetFrame)) {
        wppBtn.frame = targetFrame;
    }

    if (managedByFlexHeader) {
        // Let MDCFlexibleHeaderView natively manage wppBtn.alpha during scroll!
        // Only hide if logoView itself or rightButtons is explicitly hidden.
        wppBtn.hidden = (logoView.hidden || rightButtons.hidden);
    } else {
        // Fallback if no MDCFlexibleHeaderView ancestor is present: manual alpha/scroll sync
        CGFloat effectiveAlpha = 1.0;
        BOOL anyHidden = NO;
        UIView *cur = logoView;
        for (int depth = 0; depth < 7 && cur; depth++, cur = cur.superview) {
            if (cur.hidden) { anyHidden = YES; break; }
            effectiveAlpha *= cur.alpha;
            if ([cur isKindOfClass:[UIWindow class]]) break;
        }
        if (!anyHidden) {
            CGFloat rbAlpha = rightButtons.alpha;
            if (rightButtons.hidden || rbAlpha < 0.05) {
                anyHidden = YES;
            } else if (rbAlpha < effectiveAlpha) {
                effectiveAlpha = rbAlpha;
            }
        }
        CGRect logoInWin = [logoView convertRect:logoView.bounds toView:logoView.window];
        CGFloat safeTop = logoView.window.safeAreaInsets.top;
        CGFloat scrollFade = 1.0;
        if (!CGRectIsEmpty(logoInWin) && logoInWin.origin.y < safeTop) {
            CGFloat visibleH = CGRectGetMaxY(logoInWin) - safeTop;
            scrollFade = visibleH / MAX(12.0, logoInWin.size.height);
            if (scrollFade < 0.0) scrollFade = 0.0;
            if (scrollFade > 1.0) scrollFade = 1.0;
        }
        if (anyHidden || CGRectIsEmpty(logoInWin) || logoInWin.origin.y > 160.0 || (effectiveAlpha * scrollFade) < 0.04) {
            wppBtn.alpha = 0.0;
            wppBtn.hidden = YES;
        } else {
            wppBtn.hidden = NO;
            wppBtn.alpha = effectiveAlpha * scrollFade;
        }
    }

    UILabel *lbl = (UILabel *)[wppBtn viewWithTag:kWppHeaderLabelTag];
    if (lbl) {
        lbl.textColor = wppFindBarForegroundColor(hostBar, rightButtons);
    }

    [mountParent bringSubviewToFront:wppBtn];
    gInHeaderSync = NO;
}

// Safely suppress only the iOS system notification permission dialog on first launch (never touches UIKit view hierarchy)
static void wppSwizzledRequestNotifAuth(id self, SEL _cmd, UNAuthorizationOptions options, void (^completionHandler)(BOOL granted, NSError * _Nullable error)) {
    if (completionHandler) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completionHandler(NO, nil);
        });
    }
}

static void wppScanViewForRightButtons(UIView *view, Class rightCls) {
    if (!view) return;
    if ((rightCls && [view isKindOfClass:rightCls]) ||
        [NSStringFromClass([view class]) containsString:@"RightNavigationButtons"]) {
        wppSyncWithRightButtons(view);
        return;
    }
    for (UIView *sub in view.subviews) {
        wppScanViewForRightButtons(sub, rightCls);
    }
}

static void wppScanActiveWindows(void) {
    Class rightCls = NSClassFromString(@"YTRightNavigationButtons");
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
            wppScanViewForRightButtons(win, rightCls);
        }
    }
}

// Unlock background auto-next (autonav) when screen is locked or app is backgrounded.
// YouTube gates shouldAutonavInBackground behind Premium entitlement; YTLite does not hook it.
static BOOL wppSwizzledShouldAutonavInBackground(id self, SEL _cmd) {
    SEL selEnabled = @selector(isAutonavEnabled);
    if ([self respondsToSelector:selEnabled]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(self, selEnabled);
    }
    SEL selOn = @selector(isAutonavOn);
    if ([self respondsToSelector:selOn]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(self, selOn);
    }
    return YES;
}

static void wppInstallBackgroundAutoNextHooks(void) {
    if (gAutoNextHooksInstalled) return;
    SEL targetSel = @selector(shouldAutonavInBackground);
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return;

    NSInteger patched = 0;
    for (unsigned int i = 0; i < classCount; i++) {
        Class cls = classes[i];
        const char *name = class_getName(cls);
        if (!name || name[0] != 'Y' || name[1] != 'T') continue;

        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        if (!methods) continue;
        for (unsigned int j = 0; j < methodCount; j++) {
            Method m = methods[j];
            if (method_getName(m) != targetSel) continue;
            if (method_getNumberOfArguments(m) != 2) continue;
            char retType[8] = {0};
            method_getReturnType(m, retType, sizeof(retType));
            if (retType[0] == 'B' || retType[0] == 'c') {
                method_setImplementation(m, (IMP)wppSwizzledShouldAutonavInBackground);
                patched++;
            }
        }
        free(methods);
    }
    free(classes);
    if (patched > 0) {
        gAutoNextHooksInstalled = YES;
    }
}

static void wppInstallHooksIfNeeded(void) {
    wppInstallBackgroundAutoNextHooks();
    if (gHooksInstalled) return;

    NSArray<NSString *> *knownHeaderClasses = @[
        @"YTRightNavigationButtons",
        @"YTNavigationBar",
        @"MDCNavigationBar",
        @"YTHeaderView",
        @"GOONavigationHeaderView",
        @"YTHeaderContentComboView",
        @"YTVariableHeightHeaderView",
        @"MDCFlexibleHeaderView"
    ];
    BOOL anyFound = NO;
    for (NSString *clsName in knownHeaderClasses) {
        Class c = NSClassFromString(clsName);
        if (c) {
            wppHookHeaderClassIfNeeded(c);
            anyFound = YES;
        }
    }
    if (anyFound) {
        gHooksInstalled = YES;
    }
}

static void wppSeedDefaultYTLiteSettingsIfNeeded(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *seedFlagKey = @"wpp_ytlite_default_preset_v1";
    if ([ud boolForKey:seedFlagKey]) return;

    NSDictionary<NSString *, id> *defaults = @{
        @"activeTabs": @[
            @"FEwhat_to_watch",
            @"UC-9-kyTW8ZkZNDHQJ6FgpwQ",
            @"FEshorts",
            @"FElibrary",
            @"FEytp_downloads"
        ],
        @"commentManager": @NO,
        @"downloadEncodePreset": @(0),
        @"downloadsTabPlaced": @YES,
        @"fixPlayback": @YES,
        @"fixPlaybackPrompted": @YES,
        @"hasShownWelcome": @YES,
        @"YTLite_hasShownWelcome": @YES,
        @"hideGuidelines": @YES,
        @"logoIndex": @(1),
        @"parallelConversions": @(5.0),
        @"parallelDownloads": @(6.0),
        @"playerNoDownload": @YES,
        @"playerNoHype": @YES,
        @"playerNoReport": @YES,
        @"playerNoSave": @YES,
        @"postManager": @NO,
        @"removeDontRecommendMenu": @YES,
        @"removeFeedbackMenu": @YES,
        @"removeNotInterestedMenu": @YES,
        @"removePlayLast": @YES,
        @"removePlayOnDifferent": @YES,
        @"removeRemixMenu": @NO,
        @"removeReportMenu": @YES,
        @"replaceDownloadMenu": @NO,
        @"saveProfilePhoto": @NO,
        @"startupAnimation": @(0),
        @"ytlButtonIndex": @(2),
        @"ytlLoopButton": @YES,
        @"ytlSleepTimerIndex": @(1)
    };

    for (NSString *k in defaults) {
        [ud setObject:defaults[k] forKey:k];
    }
    [ud setBool:YES forKey:seedFlagKey];
    [ud synchronize];

    // Also seed the com.dvntm.ytlite suite in case any component reads from suite defaults
    NSUserDefaults *suite = [[NSUserDefaults alloc] initWithSuiteName:@"com.dvntm.ytlite"];
    if (suite) {
        for (NSString *k in defaults) {
            [suite setObject:defaults[k] forKey:k];
        }
        [suite synchronize];
    }
}

__attribute__((constructor))
static void wppTweakInit(void) {
    // Seed default YTLite (YouTube Plus) settings from com.dvntm.ytlite.plist on first launch
    wppSeedDefaultYTLiteSettingsIfNeeded();

    // Suppress only iOS system notification permission prompt (never swizzle UIViewController / YTAlertView!)
    wppSafeSwizzle([UNUserNotificationCenter class],
                   @selector(requestAuthorizationWithOptions:completionHandler:),
                   (IMP)wppSwizzledRequestNotifAuth,
                   &gOrigRequestNotifAuth);

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        wppInstallHooksIfNeeded();
        wppScanActiveWindows();
    }];

    double delays[] = {0.2, 0.8, 1.8, 3.5};
    for (int i = 0; i < 4; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            wppInstallHooksIfNeeded();
            wppScanActiveWindows();
        });
    }
}
