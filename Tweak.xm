#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

static NSString *const kXTSHandler = @"xtsafari";
static char kXTSInstalledKey;
static __weak WKWebView *gWebView;
static WKFrameInfo *gFrame;
static NSDictionary *gInfo;
static UIButton *gButton;

static NSString *XTSScript(void) {
    return [NSString stringWithUTF8String:R"JS(
(function () {
  if (window.__xtsInstalled) return;
  window.__xtsInstalled = true;
  function post(o) {
    try { window.webkit.messageHandlers.xtsafari.postMessage(o); } catch (e) {}
  }
  function resources() {
    try {
      return performance.getEntriesByType('resource')
        .map(function (r) { return r.name; })
        .filter(function (n) { return /\.(m3u8|mpd|mp4|webm|m4a|aac|mp3)(\?|#|$)/i.test(n); })
        .slice(-30);
    } catch (e) { return []; }
  }
  document.addEventListener('playing', function (e) {
    var v = e.target;
    if (!v || v.tagName !== 'VIDEO') return;
    window.__xtsVideo = v;
    post({
      src: v.currentSrc || v.src || '',
      page: location.href,
      duration: v.duration || 0,
      resources: resources()
    });
  }, true);
  window.__xtsShowCues = function (cues) {
    var v = window.__xtsVideo || document.querySelector('video');
    if (!v) return 'no video';
    var old = window.__xtsTrack;
    if (old) {
      old.mode = 'hidden';
      try { while (old.cues && old.cues.length) old.removeCue(old.cues[0]); } catch (e) {}
      old.mode = 'disabled';
    }
    var t = v.addTextTrack('subtitles', 'العربية', 'ar');
    cues.forEach(function (c) { t.addCue(new VTTCue(c.s, c.e, c.t)); });
    t.mode = 'showing';
    window.__xtsTrack = t;
    return 'ok ' + cues.length;
  };
  window.__xtsTest = function () {
    var v = window.__xtsVideo || document.querySelector('video');
    if (!v) return 'no video';
    var n = v.currentTime;
    return window.__xtsShowCues([
      { s: n, e: n + 4, t: 'اختبار الترجمة: السطر الأول' },
      { s: n + 4, e: n + 8, t: 'اختبار الترجمة: السطر الثاني' }
    ]);
  };
})();
)JS"];
}

static UIWindow *XTSWindow(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows)
            if (w.isKeyWindow) return w;
    }
    return nil;
}

static void XTSEval(NSString *js, void (^done)(id result, NSError *error)) {
    if (!gWebView || !gFrame) return;
    [gWebView evaluateJavaScript:js
                         inFrame:gFrame
                  inContentWorld:WKContentWorld.defaultClientWorld
               completionHandler:^(id result, NSError *error) {
        if (done) done(result, error);
    }];
}

@interface XTSController : NSObject <WKScriptMessageHandler>
+ (instancetype)shared;
- (void)tap;
- (void)hold:(UILongPressGestureRecognizer *)g;
- (void)tick;
- (void)start;
@end

@implementation XTSController
+ (instancetype)shared {
    static XTSController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [XTSController new]; });
    return c;
}
- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.body isKindOfClass:NSDictionary.class]) return;
    gWebView = message.webView;
    gFrame = message.frameInfo;
    gInfo = message.body;
    [self tick];
}
- (void)tap {
    if (!gInfo) return;
    [gButton setTitle:@"..." forState:UIControlStateNormal];
    XTSEval(@"window.__xtsTest && window.__xtsTest()", ^(id result, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [gButton setTitle:(error ? @"خطأ" : @"ترجم") forState:UIControlStateNormal];
        });
    });
}
- (void)hold:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan || !gInfo) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:gInfo options:NSJSONWritingPrettyPrinted error:nil];
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}";
    UIViewController *vc = XTSWindow().rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"معلومات الفيديو" message:text preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"نسخ" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        UIPasteboard.generalPasteboard.string = text;
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"إغلاق" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}
- (void)tick {
    UIWindow *w = XTSWindow();
    if (!w || !gButton) return;
    if (gButton.superview != w) [w addSubview:gButton];
    [w bringSubviewToFront:gButton];
    gButton.hidden = !(gInfo && gWebView && gWebView.window);
}
- (void)start {
    if (gButton) return;
    gButton = [UIButton buttonWithType:UIButtonTypeSystem];
    gButton.frame = CGRectMake(12, 120, 64, 36);
    gButton.backgroundColor = [UIColor colorWithWhite:0 alpha:0.7];
    gButton.tintColor = UIColor.whiteColor;
    gButton.layer.cornerRadius = 18;
    gButton.hidden = YES;
    [gButton setTitle:@"ترجم" forState:UIControlStateNormal];
    [gButton addTarget:self action:@selector(tap) forControlEvents:UIControlEventTouchUpInside];
    [gButton addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(hold:)]];
    [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
}
@end

static void XTSInstall(WKWebViewConfiguration *config) {
    WKUserContentController *ucc = config.userContentController;
    if (!ucc || objc_getAssociatedObject(ucc, &kXTSInstalledKey)) return;
    objc_setAssociatedObject(ucc, &kXTSInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @try {
        WKContentWorld *world = WKContentWorld.defaultClientWorld;
        [ucc addScriptMessageHandler:XTSController.shared contentWorld:world name:kXTSHandler];
        WKUserScript *script = [[WKUserScript alloc] initWithSource:XTSScript()
                                                      injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                   forMainFrameOnly:NO
                                                     inContentWorld:world];
        [ucc addUserScript:script];
    } @catch (NSException *e) {
        NSLog(@"[SafariTranslate] install failed: %@", e);
    }
}

%hook WKWebView
- (instancetype)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    XTSInstall(configuration);
    return %orig;
}
%end

%ctor {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        [[XTSController shared] start];
    }];
}
