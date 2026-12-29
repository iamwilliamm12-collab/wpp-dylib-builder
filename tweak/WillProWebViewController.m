#import "WillProWebViewController.h"
#import <AVFoundation/AVFoundation.h>

static NSString * const kWillProDefaultURL = @"https://will-pro-player-web.pages.dev/";
static NSString * const kSafariIOS18UA = @"Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1";

@interface WillProWebViewController () <WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, assign) BOOL hasLoadedOnce;
@end

@implementation WillProWebViewController

+ (instancetype)sharedInstance {
    static WillProWebViewController *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[WillProWebViewController alloc] init];
        inst.targetURL = kWillProDefaultURL;
        inst.modalPresentationStyle = UIModalPresentationFullScreen;
        inst.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    });
    return inst;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return NO;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.031 green:0.035 blue:0.047 alpha:1.0];

    // Configure audio session so WPP media plays cleanly with speaker & AirPlay/PiP
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeMoviePlayback options:0 error:nil];
    [session setActive:YES error:nil];

    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    cfg.allowsInlineMediaPlayback = YES;
    cfg.allowsPictureInPictureMediaPlayback = YES;
    cfg.allowsAirPlayForMediaPlayback = YES;
    cfg.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    cfg.websiteDataStore = [WKWebsiteDataStore defaultDataStore];

    WKUserContentController *ucc = [[WKUserContentController alloc] init];
    [ucc addScriptMessageHandler:self name:@"wppHaptic"];
    [ucc addScriptMessageHandler:self name:@"wppReturnYouTube"];

    // IPA-only bridge:
    // 1. Native Taptic Engine haptics
    // 2. Welcome page: hide desc + legal links, show compact inline QR card right below tagline,
    //    tap outside QR to enter immediately (tapping inside QR stays on welcome page)
    // 3. Replace bottom dock "User" tab with "YouTube" icon -> returns directly to YouTube Home
    NSString *bridgeJS =
        @"(function(){"
        @"  if (window.__wppNativeBridge) return;"
        @"  window.__wppNativeBridge = true;"
        @"  window.__wppTriggerNativeHaptic = function(style){"
        @"    try { window.webkit.messageHandlers.wppHaptic.postMessage(style || 'light'); } catch(e) {}"
        @"  };"
        @"  function injectStyle(){"
        @"    if (document.getElementById('wppIpaWelcomeStyle') || !document.head) return;"
        @"    var st = document.createElement('style');"
        @"    st.id = 'wppIpaWelcomeStyle';"
        @"    st.textContent = '"
        @"      #welcomePage .welcome-desc, #welcomePage .welcome-legal-links { display: none !important; }"
        @"      #welcomePage #welcomeDefaultLogo { gap: 8px !important; padding: 0 18px !important; max-width: 100% !important; }"
        @"      #welcomePage #welcomeLogoGif { width: 84px !important; height: 84px !important; border-radius: 20px !important; }"
        @"      #welcomePage #welcomePleaseWait { font-size: 12px !important; opacity: 0.7 !important; margin: 2px 0 0 !important; }"
        @"      #welcomePage .welcome-app-name { font-size: 20px !important; line-height: 1.25 !important; margin: 2px 0 2px !important; }"
        @"      #welcomePage .welcome-tagline { font-size: 13.5px !important; margin: 0 !important; opacity: 0.85 !important; }"
        @"      #welcomePage #welcomeQrCard {"
        @"        position: relative !important; inset: auto !important; right: auto !important; bottom: auto !important; left: auto !important; top: auto !important; transform: none !important;"
        @"        margin: 12px auto 0 !important; width: min(306px, 86vw) !important; max-width: 306px !important;"
        @"        padding: 12px 14px !important; border-radius: 18px !important;"
        @"        display: flex !important; flex-direction: column !important; align-items: center !important; gap: 7px !important;"
        @"        background: rgba(20, 22, 28, 0.9) !important; border: 1px solid rgba(255, 255, 255, 0.14) !important;"
        @"        box-shadow: 0 12px 32px rgba(0, 0, 0, 0.45) !important; z-index: 5 !important; pointer-events: auto !important;"
        @"      }"
        @"      #welcomePage #welcomeQrCard .welcome-qr-img { width: 128px !important; height: 128px !important; border-radius: 12px !important; object-fit: contain !important; background: #fff !important; padding: 4px !important; }"
        @"      #welcomePage #welcomeQrCard .welcome-qr-text { font-size: 12px !important; line-height: 1.35 !important; text-align: center !important; align-items: center !important; display: flex !important; flex-direction: column !important; }"
        @"      #welcomePage #welcomeQrCard .welcome-qr-actions { display: flex !important; flex-direction: column !important; width: 100% !important; gap: 6px !important; margin-top: 2px !important; }"
        @"      #welcomePage #welcomeQrCard .qr-bank-row { display: flex !important; flex-wrap: wrap !important; justify-content: center !important; gap: 5px !important; }"
        @"      #welcomePage #welcomeQrCard .qr-bank-btn { font-size: 11px !important; padding: 6px 8px !important; }"
        @"    ';"
        @"    document.head.appendChild(st);"
        @"  }"
        @"  function dismissWelcomeNow(){"
        @"    var page = document.getElementById('welcomePage');"
        @"    if (!page || page.classList.contains('hidden') || page.classList.contains('welcome-exit')) return;"
        @"    document.body.classList.remove('welcome-lock');"
        @"    page.classList.add('welcome-exit');"
        @"    var v = document.getElementById('welcomeVideo');"
        @"    if (v) { try { v.pause(); } catch(e){} }"
        @"    var dw = document.getElementById('dockWrap');"
        @"    if (dw) dw.classList.remove('dock-hidden');"
        @"    if (typeof window.__wppStartDockTicker === 'function') { try { window.__wppStartDockTicker(); } catch(e){} }"
        @"    setTimeout(function(){ page.classList.add('hidden'); }, 320);"
        @"  }"
        @"  function patchWelcomeAndDock(){"
        @"    injectStyle();"
        @"    var pw = document.getElementById('welcomePleaseWait');"
        @"    if (pw && !pw.__wppPatched) {"
        @"      pw.__wppPatched = true;"
        @"      pw.textContent = 'Tap anywhere outside QR to enter';"
        @"    }"
        @"    var defLogo = document.getElementById('welcomeDefaultLogo');"
        @"    var qrCard = document.getElementById('welcomeQrCard');"
        @"    if (defLogo && qrCard && qrCard.parentElement !== defLogo) {"
        @"      qrCard.classList.add('expanded');"
        @"      defLogo.appendChild(qrCard);"
        @"    }"
        @"    if (qrCard && !qrCard.__wppQrPatched) {"
        @"      qrCard.__wppQrPatched = true;"
        @"      qrCard.addEventListener('click', function(ev){"
        @"        ev.stopPropagation();"
        @"        qrCard.classList.add('expanded');"
        @"      }, false);"
        @"    }"
        @"    var wp = document.getElementById('welcomePage');"
        @"    if (wp && !wp.__wppTapPatched) {"
        @"      wp.__wppTapPatched = true;"
        @"      wp.addEventListener('click', function(ev){"
        @"        if (ev.target && ev.target.closest && ev.target.closest('#welcomeQrCard, a, button')) return;"
        @"        window.__wppTriggerNativeHaptic('light');"
        @"        dismissWelcomeNow();"
        @"      }, true);"
        @"    }"
        @"    var ytSvg = '<svg viewBox=\"0 0 24 24\" width=\"24\" height=\"24\" aria-hidden=\"true\">'"
        @"      + '<path fill=\"#FF0000\" d=\"M23.498 6.186a3.016 3.016 0 0 0-2.122-2.136C19.505 3.545 12 3.545 12 3.545s-7.505 0-9.377.505A3.017 3.017 0 0 0 .502 6.186C0 8.07 0 12 0 12s0 3.93.502 5.814a3.016 3.016 0 0 0 2.122 2.136c1.871.505 9.376.505 9.376.505s7.505 0 9.377-.505a3.015 3.015 0 0 0 2.122-2.136C24 15.93 24 12 24 12s0-3.93-.502-5.814z\"/>'"
        @"      + '<path fill=\"#FFFFFF\" d=\"M9.545 15.568V8.432L15.818 12l-6.273 3.568z\"/>'"
        @"      + '</svg>';"
        @"    var userTabs = document.querySelectorAll('button.nav-tab[data-tab=\"user\"], button.dnav-btn[data-tab=\"user\"]');"
        @"    userTabs.forEach(function(btn){"
        @"      if (btn.__wppYtPatched) return;"
        @"      btn.__wppYtPatched = true;"
        @"      btn.setAttribute('aria-label', 'YouTube');"
        @"      btn.setAttribute('title', 'YouTube');"
        @"      if (btn.classList.contains('nav-tab')) { btn.innerHTML = ytSvg; }"
        @"      else { btn.textContent = 'YouTube'; }"
        @"      btn.addEventListener('click', function(ev){"
        @"        ev.preventDefault();"
        @"        ev.stopImmediatePropagation();"
        @"        window.__wppTriggerNativeHaptic('medium');"
        @"        try { window.webkit.messageHandlers.wppReturnYouTube.postMessage({}); } catch(e) {}"
        @"      }, true);"
        @"    });"
        @"    var userPanels = document.querySelectorAll('[data-tab-panel=\"user\"], #userSection, #userView, #profileView');"
        @"    userPanels.forEach(function(p){ p.innerHTML = ''; p.style.display = 'none'; });"
        @"  }"
        @"  if (document.readyState === 'loading') { document.addEventListener('DOMContentLoaded', patchWelcomeAndDock); }"
        @"  else { patchWelcomeAndDock(); }"
        @"  new MutationObserver(patchWelcomeAndDock).observe(document.documentElement, { childList: true, subtree: true });"
        @"})();";

    WKUserScript *script = [[WKUserScript alloc] initWithSource:bridgeJS
                                                  injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                               forMainFrameOnly:YES];
    [ucc addUserScript:script];
    cfg.userContentController = ucc;

    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:cfg];
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    self.webView.navigationDelegate = self;
    self.webView.UIDelegate = self;
    self.webView.customUserAgent = kSafariIOS18UA;
    self.webView.opaque = NO;
    self.webView.backgroundColor = self.view.backgroundColor;
    self.webView.allowsBackForwardNavigationGestures = YES;

    // CRITICAL: Prevents double safe-area insets & layout zoom glitches on iOS
    self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.webView.scrollView.bounces = NO;
    self.webView.scrollView.backgroundColor = self.view.backgroundColor;

    [self.view addSubview:self.webView];
    [NSLayoutConstraint activateConstraints:@[
        [self.webView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.webView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.webView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.color = [UIColor colorWithRed:0.784 green:0.961 blue:0.0 alpha:1.0];
    self.spinner.hidesWhenStopped = YES;
    [self.view addSubview:self.spinner];
    [NSLayoutConstraint activateConstraints:@[
        [self.spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor]
    ]];

    [self loadInitialPageIfNeeded];
}

- (void)loadInitialPageIfNeeded {
    if (self.hasLoadedOnce) return;
    self.hasLoadedOnce = YES;
    NSURL *url = [NSURL URLWithString:(self.targetURL.length > 0 ? self.targetURL : kWillProDefaultURL)];
    if (!url) return;
    [self.spinner startAnimating];
    NSURLRequest *req = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:30.0];
    [self.webView loadRequest:req];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [self.spinner stopAnimating];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self.spinner stopAnimating];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self.spinner stopAnimating];
}

- (WKWebView *)webView:(WKWebView *)webView createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
    forNavigationAction:(WKNavigationAction *)navigationAction windowFeatures:(WKWindowFeatures *)windowFeatures {
    if (!navigationAction.targetFrame.isMainFrame && navigationAction.request.URL) {
        [webView loadRequest:navigationAction.request];
    }
    return nil;
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.name isEqualToString:@"wppHaptic"]) {
        NSString *style = [message.body isKindOfClass:[NSString class]] ? message.body : @"light";
        UIImpactFeedbackStyle s = UIImpactFeedbackStyleLight;
        if ([style isEqualToString:@"medium"]) s = UIImpactFeedbackStyleMedium;
        else if ([style isEqualToString:@"heavy"]) s = UIImpactFeedbackStyleHeavy;
        UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:s];
        [gen impactOccurred];
    } else if ([message.name isEqualToString:@"wppReturnYouTube"]) {
        [self dismissToYouTube];
    }
}

- (void)dismissToYouTube {
    if (self.presentingViewController) {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)presentFromTopController {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.presentingViewController) return;
        UIWindow *keyWin = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (scene.activationState == UISceneActivationStateForegroundActive &&
                [scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w.isKeyWindow) { keyWin = w; break; }
                }
            }
            if (keyWin) break;
        }
        if (!keyWin) {
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    keyWin = ((UIWindowScene *)scene).windows.firstObject;
                    if (keyWin) break;
                }
            }
        }
        UIViewController *top = keyWin.rootViewController;
        while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
            top = top.presentedViewController;
        }
        if (top && top != self) {
            [top presentViewController:self animated:YES completion:nil];
        }
    });
}

@end
