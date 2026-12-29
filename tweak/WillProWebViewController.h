#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface WillProWebViewController : UIViewController <WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler>

@property (nonatomic, strong, readonly) WKWebView *webView;
@property (nonatomic, copy) NSString *targetURL;

+ (instancetype)sharedInstance;
- (void)presentFromTopController;
- (void)dismissToYouTube;

@end

NS_ASSUME_NONNULL_END
