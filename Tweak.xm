#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import "TSDemux.h"

static NSString *const kXTSHandler = @"xtsafari";
static NSString *const kXTSCacheVersion = @"v2";
static char kXTSInstalledKey;
static __weak WKWebView *gWebView;
static WKFrameInfo *gFrame;
static NSDictionary *gInfo;
static UIButton *gButton;
static BOOL gBusy;
static volatile BOOL gCancel;

#pragma mark - Page script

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
        .slice(-40);
    } catch (e) { return []; }
  }
  document.addEventListener('playing', function (e) {
    var v = e.target;
    if (!v || v.tagName !== 'VIDEO') return;
    window.__xtsVideo = v;
    post({
      src: v.currentSrc || v.src || '',
      page: location.href,
      duration: isFinite(v.duration) ? v.duration : 0,
      resources: resources(),
      ua: navigator.userAgent,
      cookie: document.cookie || ''
    });
  }, true);
  window.__xtsShowCues = function (cues) {
    var v = window.__xtsVideo || document.querySelector('video');
    if (!v) return 'no video';
    var old = window.__xtsTrack;
    if (old) {
      try {
        old.mode = 'hidden';
        while (old.cues && old.cues.length) old.removeCue(old.cues[0]);
      } catch (e) {}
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

#pragma mark - Basic helpers

static NSString *XTSTrim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
}

static NSString *XTSKey(void) {
    return XTSTrim([NSUserDefaults.standardUserDefaults stringForKey:@"XTSGroqKey"]);
}

static NSError *XTSErr(NSString *message) {
    return [NSError errorWithDomain:@"XTS" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

static UIWindow *XTSWindow(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows)
            if (w.isKeyWindow) return w;
    }
    return nil;
}

static UIViewController *XTSTopController(void) {
    UIViewController *vc = XTSWindow().rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static void XTSStatus(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIView performWithoutAnimation:^{
            [gButton setTitle:text forState:UIControlStateNormal];
            [gButton layoutIfNeeded];
        }];
    });
}

static void XTSAlert(NSString *title, NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"نسخ" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            UIPasteboard.generalPasteboard.string = message ?: @"";
        }]];
        [a addAction:[UIAlertAction actionWithTitle:@"إغلاق" style:UIAlertActionStyleCancel handler:nil]];
        [XTSTopController() presentViewController:a animated:YES completion:nil];
    });
}

static NSString *XTSAttr(NSString *line, NSString *key) {
    NSString *needle = [key stringByAppendingString:@"="];
    NSRange r = [line rangeOfString:needle];
    while (r.location != NSNotFound && r.location > 0) {
        unichar c = [line characterAtIndex:r.location - 1];
        if (c == ':' || c == ',') break;
        NSRange next = NSMakeRange(NSMaxRange(r), line.length - NSMaxRange(r));
        r = [line rangeOfString:needle options:0 range:next];
    }
    if (r.location == NSNotFound) return nil;
    NSString *rest = [line substringFromIndex:NSMaxRange(r)];
    if ([rest hasPrefix:@"\""]) {
        rest = [rest substringFromIndex:1];
        return [rest componentsSeparatedByString:@"\""].firstObject;
    }
    return [rest componentsSeparatedByString:@","].firstObject;
}

#pragma mark - Networking

static NSMutableURLRequest *XTSRequest(NSURL *url, NSDictionary *info) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
    r.timeoutInterval = 45;
    NSString *ua = info[@"ua"];
    if ([ua isKindOfClass:NSString.class] && ua.length) [r setValue:ua forHTTPHeaderField:@"User-Agent"];
    NSString *page = info[@"page"];
    if ([page isKindOfClass:NSString.class] && page.length) {
        [r setValue:page forHTTPHeaderField:@"Referer"];
        NSURL *pu = [NSURL URLWithString:page];
        if (pu.scheme && pu.host)
            [r setValue:[NSString stringWithFormat:@"%@://%@", pu.scheme, pu.host] forHTTPHeaderField:@"Origin"];
    }
    NSString *cookie = info[@"cookie"];
    if ([cookie isKindOfClass:NSString.class] && cookie.length) [r setValue:cookie forHTTPHeaderField:@"Cookie"];
    return r;
}

static NSData *XTSFetch(NSURLRequest *req, NSError **err) {
    __block NSData *out = nil;
    __block NSError *problem = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger code = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (e) problem = e;
        else if (code < 200 || code >= 300) problem = XTSErr([NSString stringWithFormat:@"HTTP %ld", (long)code]);
        else out = d;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (!out && err) *err = problem ?: XTSErr(@"فشل الاتصال");
    return out;
}

static NSArray<NSData *> *XTSFetchBatch(NSArray<NSURL *> *urls, NSDictionary *info, NSError **err) {
    NSMutableArray *results = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSUInteger i = 0; i < urls.count; i++) [results addObject:NSNull.null];
    __block NSError *failure = nil;
    NSLock *lock = [NSLock new];
    dispatch_group_t group = dispatch_group_create();
    dispatch_semaphore_t gate = dispatch_semaphore_create(4);
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    for (NSUInteger i = 0; i < urls.count; i++) {
        dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
        if (failure || gCancel) { dispatch_semaphore_signal(gate); break; }
        NSUInteger idx = i;
        dispatch_group_async(group, queue, ^{
            NSError *e = nil;
            NSData *d = nil;
            for (int attempt = 0; attempt < 3 && !d && !gCancel; attempt++)
                d = XTSFetch(XTSRequest(urls[idx], info), &e);
            [lock lock];
            if (d) results[idx] = d;
            else if (!failure) failure = e ?: XTSErr(@"فشل تحميل جزء من الفيديو");
            [lock unlock];
            dispatch_semaphore_signal(gate);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    if (gCancel) { if (err) *err = XTSErr(@"تم الإلغاء"); return nil; }
    if (failure) { if (err) *err = failure; return nil; }
    return results;
}

#pragma mark - Audio acquisition

static NSArray<NSURL *> *XTSCandidates(NSDictionary *info) {
    NSMutableArray<NSURL *> *out = [NSMutableArray array];
    void (^add)(id) = ^(id value) {
        if (![value isKindOfClass:NSString.class] || ![value length]) return;
        NSURL *u = [NSURL URLWithString:value];
        if (!u || ![u.scheme hasPrefix:@"http"]) return;
        for (NSURL *x in out) if ([x isEqual:u]) return;
        [out addObject:u];
    };
    add(info[@"src"]);
    NSArray *res = [info[@"resources"] isKindOfClass:NSArray.class] ? info[@"resources"] : @[];
    for (NSString *s in res.reverseObjectEnumerator)
        if ([s containsString:@".m3u8"]) add(s);
    for (NSString *s in res.reverseObjectEnumerator) {
        NSString *l = s.lowercaseString;
        BOOL media = [l containsString:@".mp4"] || [l containsString:@".m4a"] || [l containsString:@".mp3"] || [l containsString:@".webm"];
        BOOL preview = [l containsString:@"preview"] || [l containsString:@"pre_videos"] || [l containsString:@"thumb"];
        if (media && !preview) add(s);
    }
    return out;
}

static NSString *XTSDownloadHLS(NSURL *url, NSDictionary *info, NSString *dir, NSError **err) {
    NSData *d = XTSFetch(XTSRequest(url, info), err);
    if (!d) return nil;
    NSString *text = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (![text containsString:@"#EXTM3U"]) { if (err) *err = XTSErr(@"قائمة HLS غير صالحة"); return nil; }
    NSURL *mediaURL = url;

    if ([text containsString:@"#EXT-X-STREAM-INF"]) {
        NSString *audioURI = nil, *bestURI = nil;
        double bestBW = 1e18, pending = -1;
        for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *l = XTSTrim(raw);
            if ([l hasPrefix:@"#EXT-X-MEDIA:"]) {
                if (![[XTSAttr(l, @"TYPE") uppercaseString] isEqualToString:@"AUDIO"]) continue;
                NSString *u = XTSAttr(l, @"URI");
                if (!u.length) continue;
                if (!audioURI || [[XTSAttr(l, @"DEFAULT") uppercaseString] isEqualToString:@"YES"]) audioURI = u;
            } else if ([l hasPrefix:@"#EXT-X-STREAM-INF:"]) {
                pending = [XTSAttr(l, @"BANDWIDTH") doubleValue];
                if (pending <= 0) pending = 1e12;
            } else if (l.length && ![l hasPrefix:@"#"] && pending >= 0) {
                if (pending < bestBW) { bestBW = pending; bestURI = l; }
                pending = -1;
            }
        }
        NSString *pick = audioURI ?: bestURI;
        if (!pick.length) { if (err) *err = XTSErr(@"لم أجد مساراً في قائمة HLS"); return nil; }
        mediaURL = [NSURL URLWithString:pick relativeToURL:url].absoluteURL;
        d = XTSFetch(XTSRequest(mediaURL, info), err);
        if (!d) return nil;
        text = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    }

    NSMutableArray<NSURL *> *segments = [NSMutableArray array];
    NSURL *mapURL = nil;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *l = XTSTrim(raw);
        if (!l.length) continue;
        if ([l hasPrefix:@"#EXT-X-KEY:"] && ![[XTSAttr(l, @"METHOD") uppercaseString] isEqualToString:@"NONE"]) {
            if (err) *err = XTSErr(@"الفيديو مشفر (DRM/AES) وغير مدعوم");
            return nil;
        }
        if ([l hasPrefix:@"#EXT-X-BYTERANGE"]) {
            if (err) *err = XTSErr(@"صيغة BYTERANGE غير مدعومة");
            return nil;
        }
        if ([l hasPrefix:@"#EXT-X-MAP:"]) {
            NSString *u = XTSAttr(l, @"URI");
            if (u.length) mapURL = [NSURL URLWithString:u relativeToURL:mediaURL].absoluteURL;
        } else if (![l hasPrefix:@"#"]) {
            NSURL *u = [NSURL URLWithString:l relativeToURL:mediaURL].absoluteURL;
            if (u) [segments addObject:u];
        }
    }
    if (!segments.count) { if (err) *err = XTSErr(@"قائمة HLS فارغة"); return nil; }

    const NSUInteger kBatch = 12;
    if (mapURL) {
        NSString *path = [dir stringByAppendingPathComponent:@"hls-audio.mp4"];
        FILE *out = fopen(path.fileSystemRepresentation, "wb");
        if (!out) { if (err) *err = XTSErr(@"تعذر إنشاء ملف مؤقت"); return nil; }
        NSData *map = XTSFetch(XTSRequest(mapURL, info), err);
        if (!map) { fclose(out); return nil; }
        fwrite(map.bytes, 1, map.length, out);
        unsigned long long total = map.length;
        for (NSUInteger i = 0; i < segments.count; i += kBatch) {
            NSArray *slice = [segments subarrayWithRange:NSMakeRange(i, MIN(kBatch, segments.count - i))];
            NSArray<NSData *> *datas = XTSFetchBatch(slice, info, err);
            if (!datas) { fclose(out); return nil; }
            for (NSData *seg in datas) { fwrite(seg.bytes, 1, seg.length, out); total += seg.length; }
            if (total > 300ULL * 1024 * 1024) { fclose(out); if (err) *err = XTSErr(@"الملف كبير جداً"); return nil; }
            XTSStatus([NSString stringWithFormat:@"تحميل %lu%%", (unsigned long)((i + slice.count) * 100 / segments.count)]);
        }
        fclose(out);
        return path;
    }

    NSString *esPath = [dir stringByAppendingPathComponent:@"hls-audio.es"];
    FILE *out = fopen(esPath.fileSystemRepresentation, "wb");
    if (!out) { if (err) *err = XTSErr(@"تعذر إنشاء ملف مؤقت"); return nil; }
    XTSTS ts;
    XTSTSInit(&ts, out);
    for (NSUInteger i = 0; i < segments.count; i += kBatch) {
        NSArray *slice = [segments subarrayWithRange:NSMakeRange(i, MIN(kBatch, segments.count - i))];
        NSArray<NSData *> *datas = XTSFetchBatch(slice, info, err);
        if (!datas) { fclose(out); return nil; }
        for (NSData *seg in datas) XTSTSFeed(&ts, (const uint8_t *)seg.bytes, seg.length);
        XTSStatus([NSString stringWithFormat:@"تحميل %lu%%", (unsigned long)((i + slice.count) * 100 / segments.count)]);
    }
    fclose(out);
    if (ts.audioPid < 0 || ts.bytesOut == 0) {
        if (err) *err = XTSErr(@"لا يوجد مسار صوتي داخل مقاطع الفيديو (أو صيغة غير مدعومة)");
        return nil;
    }
    NSString *ext = (ts.audioType == 0x0F) ? @"aac" : @"mp3";
    NSString *finalPath = [dir stringByAppendingPathComponent:[@"hls-audio." stringByAppendingString:ext]];
    [NSFileManager.defaultManager moveItemAtPath:esPath toPath:finalPath error:nil];
    return finalPath;
}

static NSString *XTSDownloadFile(NSURL *url, NSDictionary *info, NSString *dir, NSError **err) {
    __block NSString *result = nil;
    __block NSError *problem = nil;
    NSString *ext = url.pathExtension.lowercaseString;
    if (!ext.length) ext = @"mp4";
    NSString *dest = [dir stringByAppendingPathComponent:[@"download." stringByAppendingString:ext]];
    NSMutableURLRequest *req = XTSRequest(url, info);
    req.timeoutInterval = 60;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession downloadTaskWithRequest:req completionHandler:^(NSURL *location, NSURLResponse *r, NSError *e) {
        NSInteger code = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (e) problem = e;
        else if (code < 200 || code >= 300) problem = XTSErr([NSString stringWithFormat:@"HTTP %ld", (long)code]);
        else {
            NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:location.path error:nil];
            if ([attrs fileSize] > 800ULL * 1024 * 1024) problem = XTSErr(@"الملف أكبر من 800MB");
            else if ([NSFileManager.defaultManager moveItemAtURL:location toURL:[NSURL fileURLWithPath:dest] error:nil]) result = dest;
            else problem = XTSErr(@"تعذر حفظ الملف المؤقت");
        }
        dispatch_semaphore_signal(sem);
    }] resume];
    XTSStatus(@"تحميل");
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (!result && err) *err = problem ?: XTSErr(@"فشل التحميل");
    return result;
}

static NSString *XTSAcquireAudio(NSDictionary *info, NSString *dir, NSError **err) {
    NSError *last = nil;
    for (NSURL *u in XTSCandidates(info)) {
        if (gCancel) { if (err) *err = XTSErr(@"تم الإلغاء"); return nil; }
        NSString *l = u.absoluteString.lowercaseString;
        NSError *e = nil;
        NSString *path = nil;
        if ([l containsString:@".m3u8"]) path = XTSDownloadHLS(u, info, dir, &e);
        else if ([l containsString:@".mp4"] || [l containsString:@".m4a"] || [l containsString:@".mp3"] || [l containsString:@".webm"])
            path = XTSDownloadFile(u, info, dir, &e);
        else continue;
        if (path) return path;
        last = e ?: last;
    }
    if (err) *err = last ?: XTSErr(@"لم أجد مصدراً مدعوماً للفيديو (ربما يعمل عبر blob/MSE أو DASH)");
    return nil;
}

#pragma mark - Audio chunks

static NSArray<NSDictionary *> *XTSMakeChunks(NSString *audioPath, double infoDuration, NSString *dir, NSError **err) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:audioPath] options:nil];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [asset loadValuesAsynchronouslyForKeys:@[@"duration", @"tracks"] completionHandler:^{ dispatch_semaphore_signal(sem); }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    if ([asset tracksWithMediaType:AVMediaTypeAudio].count == 0) {
        if (err) *err = XTSErr(@"الفيديو لا يحتوي على صوت يمكن قراءته");
        return nil;
    }
    double dur = CMTimeGetSeconds(asset.duration);
    if (!isfinite(dur) || dur < 0.5) dur = infoDuration;
    if (!isfinite(dur) || dur < 0.5) { if (err) *err = XTSErr(@"تعذر معرفة مدة الفيديو"); return nil; }

    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:audioPath error:nil];
    unsigned long long size = [attrs fileSize];
    NSString *ext = audioPath.pathExtension.lowercaseString;
    BOOL audioOnly = [asset tracksWithMediaType:AVMediaTypeVideo].count == 0;
    BOOL directExt = [ext isEqualToString:@"m4a"] || [ext isEqualToString:@"mp3"] || [ext isEqualToString:@"mp4"];
    if (audioOnly && directExt && size <= 24ULL * 1024 * 1024 && dur <= 650) {
        return @[@{@"path": audioPath, @"from": @0, @"to": @1e9, @"offset": @0}];
    }

    const double kChunk = 600.0, kPad = 1.5;
    NSUInteger count = (NSUInteger)ceil(dur / kChunk);
    NSMutableArray *chunks = [NSMutableArray array];
    for (NSUInteger i = 0; i < count; i++) {
        if (gCancel) { if (err) *err = XTSErr(@"تم الإلغاء"); return nil; }
        XTSStatus([NSString stringWithFormat:@"تجهيز %lu/%lu", (unsigned long)(i + 1), (unsigned long)count]);
        double nomFrom = i * kChunk;
        double nomTo = MIN(dur, (i + 1) * kChunk);
        double expFrom = i == 0 ? 0 : nomFrom - kPad;
        double expTo = MIN(dur, nomTo + kPad);
        NSString *out = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"chunk%lu.m4a", (unsigned long)i]];
        [NSFileManager.defaultManager removeItemAtPath:out error:nil];
        AVAssetExportSession *ex = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPresetAppleM4A];
        NSString *problem = nil;
        if (!ex) {
            problem = @"تعذر إنشاء جلسة تصدير الصوت";
        } else {
            ex.outputURL = [NSURL fileURLWithPath:out];
            ex.outputFileType = AVFileTypeAppleM4A;
            ex.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(expFrom, 600), CMTimeMakeWithSeconds(expTo - expFrom, 600));
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            [ex exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
            if (ex.status != AVAssetExportSessionStatusCompleted)
                problem = ex.error.localizedDescription ?: @"فشل تصدير الصوت";
        }
        if (problem) {
            if (count == 1 && size <= 24ULL * 1024 * 1024 && ([ext isEqualToString:@"aac"] || [ext isEqualToString:@"mp3"] || [ext isEqualToString:@"mp4"])) {
                return @[@{@"path": audioPath, @"from": @0, @"to": @1e9, @"offset": @0}];
            }
            if (err) *err = XTSErr([@"تصدير الصوت: " stringByAppendingString:problem]);
            return nil;
        }
        NSDictionary *oa = [NSFileManager.defaultManager attributesOfItemAtPath:out error:nil];
        if ([oa fileSize] > 24ULL * 1024 * 1024) {
            if (err) *err = XTSErr(@"مقطع الصوت أكبر من حد 25MB");
            return nil;
        }
        [chunks addObject:@{@"path": out, @"from": @(nomFrom), @"to": @(i + 1 == count ? 1e9 : nomTo), @"offset": @(expFrom)}];
    }
    return chunks;
}

#pragma mark - Groq

static NSMutableURLRequest *XTSGroqRequest(NSString *path, NSString *type, NSTimeInterval timeout) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[@"https://api.groq.com/openai/v1/" stringByAppendingString:path]]];
    r.HTTPMethod = @"POST";
    r.timeoutInterval = timeout;
    [r setValue:[@"Bearer " stringByAppendingString:XTSKey()] forHTTPHeaderField:@"Authorization"];
    [r setValue:type forHTTPHeaderField:@"Content-Type"];
    return r;
}

static NSData *XTSGroqSend(NSURLRequest *req, NSString **errOut) {
    for (int attempt = 0; attempt < 4; attempt++) {
        if (gCancel) { if (errOut) *errOut = @"تم الإلغاء"; return nil; }
        __block NSData *data = nil;
        __block NSInteger code = 0;
        __block NSString *netError = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            data = d;
            if ([r isKindOfClass:NSHTTPURLResponse.class]) code = ((NSHTTPURLResponse *)r).statusCode;
            if (e) netError = e.localizedDescription;
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        if (code == 200 && data) return data;
        NSString *body = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (errOut) {
            if (body.length) *errOut = [NSString stringWithFormat:@"HTTP %ld: %@", (long)code, [body substringToIndex:MIN((NSUInteger)400, body.length)]];
            else *errOut = netError ?: [NSString stringWithFormat:@"HTTP %ld", (long)code];
        }
        BOOL retry = (code == 429 || code >= 500 || code == 0);
        if (!retry) return nil;
        [NSThread sleepForTimeInterval:3.0 * (attempt + 1)];
    }
    return nil;
}

static NSDictionary *XTSTranscribe(NSString *path, NSString **errOut) {
    NSData *media = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!media.length) { if (errOut) *errOut = @"تعذر قراءة ملف الصوت"; return nil; }
    NSString *ext = path.pathExtension.lowercaseString;
    NSString *filename = [ext isEqualToString:@"aac"] ? @"audio.m4a" : [@"audio." stringByAppendingString:(ext.length ? ext : @"m4a")];
    NSString *ctype = [ext isEqualToString:@"mp3"] ? @"audio/mpeg" : @"audio/mp4";
    NSString *b = NSUUID.UUID.UUIDString;
    NSMutableData *body = [NSMutableData data];
    void (^field)(NSString *, NSString *) = ^(NSString *k, NSString *v) {
        NSString *s = [NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"%@\"\r\n\r\n%@\r\n", b, k, v];
        [body appendData:[s dataUsingEncoding:NSUTF8StringEncoding]];
    };
    field(@"model", @"whisper-large-v3");
    field(@"response_format", @"verbose_json");
    field(@"temperature", @"0");
    field(@"timestamp_granularities[]", @"word");
    field(@"timestamp_granularities[]", @"segment");
    NSString *head = [NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"file\"; filename=\"%@\"\r\nContent-Type: %@\r\n\r\n", b, filename, ctype];
    [body appendData:[head dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:media];
    [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", b] dataUsingEncoding:NSUTF8StringEncoding]];
    NSMutableURLRequest *req = XTSGroqRequest(@"audio/transcriptions", [@"multipart/form-data; boundary=" stringByAppendingString:b], 240);
    req.HTTPBody = body;
    NSData *d = XTSGroqSend(req, errOut);
    if (!d) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class] || ![json[@"segments"] isKindOfClass:NSArray.class]) {
        if (errOut) *errOut = @"رد غير متوقع من خدمة التفريغ الصوتي";
        return nil;
    }
    return json;
}

static NSArray<NSMutableDictionary *> *XTSCleanSegments(NSDictionary *json, double offset, double nomFrom, double nomTo) {
    NSArray *segments = json[@"segments"];
    NSArray *allWords = [json[@"words"] isKindOfClass:NSArray.class] ? json[@"words"] : @[];
    NSMutableArray *out = [NSMutableArray array];
    NSCharacterSet *junk = [NSCharacterSet characterSetWithCharactersInString:@" .,!?؟،-–—…\"'"];
    for (NSDictionary *seg in segments) {
        if (![seg isKindOfClass:NSDictionary.class]) continue;
        double rawS = [seg[@"start"] doubleValue];
        double rawE = [seg[@"end"] doubleValue];
        double s = rawS + offset;
        double e = rawE + offset;
        NSString *text = XTSTrim(seg[@"text"]);
        if (!text.length || e <= s) continue;
        if ([[text stringByTrimmingCharactersInSet:junk] length] == 0) continue;
        double mid = (s + e) / 2.0;
        if (mid < nomFrom || mid >= nomTo) continue;
        double nsp = [seg[@"no_speech_prob"] doubleValue];
        double lp = [seg[@"avg_logprob"] doubleValue];
        double cr = [seg[@"compression_ratio"] doubleValue];
        if (nsp > 0.6 && lp < -0.7) continue;
        if (cr > 2.4) continue;

        NSMutableArray *words = [NSMutableArray array];
        for (NSDictionary *w in allWords) {
            if (![w isKindOfClass:NSDictionary.class]) continue;
            double ws = [w[@"start"] doubleValue], we = [w[@"end"] doubleValue];
            double wm = (ws + we) / 2.0;
            if (wm < rawS - 0.05 || wm > rawE + 0.05) continue;
            NSString *wt = XTSTrim(w[@"word"]);
            if (!wt.length) continue;
            double maxDur = 1.2 + 0.08 * (double)wt.length;
            if (we - ws > maxDur) we = ws + maxDur;
            [words addObject:@{@"w": wt, @"s": @(ws + offset), @"e": @(we + offset)}];
        }
        if (words.count) {
            s = [words.firstObject[@"s"] doubleValue];
            e = [words.lastObject[@"e"] doubleValue];
        }
        [out addObject:[@{@"s": @(s), @"e": @(e), @"src": text, @"words": words} mutableCopy]];
    }
    return out;
}

// Splits one Whisper segment into subtitle-sized cues using word timestamps:
// a cue starts with its first spoken word and ends with its last one, so it
// disappears during silence. Falls back to the whole segment if alignment fails.
static NSArray<NSMutableDictionary *> *XTSSplitSegment(NSDictionary *seg) {
    NSString *text = seg[@"src"];
    NSArray *words = seg[@"words"];
    NSMutableDictionary *whole = [@{@"s": seg[@"s"], @"e": seg[@"e"], @"src": text} mutableCopy];
    NSUInteger n = words.count;
    if (n < 2) return @[whole];

    NSUInteger *off0 = (NSUInteger *)calloc(n, sizeof(NSUInteger));
    NSUInteger *off1 = (NSUInteger *)calloc(n, sizeof(NSUInteger));
    NSUInteger pos = 0;
    BOOL aligned = YES;
    for (NSUInteger i = 0; i < n; i++) {
        NSString *w = words[i][@"w"];
        NSRange r = [text rangeOfString:w options:NSCaseInsensitiveSearch range:NSMakeRange(pos, text.length - pos)];
        if (r.location == NSNotFound) { aligned = NO; break; }
        off0[i] = r.location;
        off1[i] = NSMaxRange(r);
        pos = NSMaxRange(r);
    }
    if (!aligned) { free(off0); free(off1); return @[whole]; }

    NSMutableArray *cues = [NSMutableArray array];
    NSCharacterSet *soft = [NSCharacterSet characterSetWithCharactersInString:@",;:.!?؟،"];
    NSUInteger startIdx = 0;
    for (NSUInteger i = 0; i < n; i++) {
        double ws = [words[startIdx][@"s"] doubleValue];
        double we = [words[i][@"e"] doubleValue];
        double dur = we - ws;
        NSUInteger chars = off1[i] - off0[startIdx];
        NSUInteger remaining = n - 1 - i;
        BOOL close = NO;
        if (i == n - 1) {
            close = YES;
        } else {
            double gap = [words[i + 1][@"s"] doubleValue] - [words[i][@"e"] doubleValue];
            BOOL punct = [soft characterIsMember:[text characterAtIndex:off1[i] - 1]];
            if (!punct && off1[i] < text.length) punct = [soft characterIsMember:[text characterAtIndex:off1[i]]];
            if (gap >= 0.7) close = YES;
            else if ((chars >= 80 || dur >= 6.0) && remaining > 2) close = YES;
            else if ((dur >= 3.5 || chars >= 50) && punct && remaining > 1) close = YES;
        }
        if (!close) continue;
        NSUInteger endOff = (i + 1 < n) ? off0[i + 1] : text.length;
        NSString *piece = XTSTrim([text substringWithRange:NSMakeRange(off0[startIdx], endOff - off0[startIdx])]);
        if (piece.length) [cues addObject:[@{@"s": @(ws), @"e": @(we), @"src": piece} mutableCopy]];
        startIdx = i + 1;
    }
    free(off0);
    free(off1);
    return cues.count ? cues : @[whole];
}

static NSArray *XTSTranslateBatch(NSArray *items, NSArray *context, NSString *model) {
    NSDictionary *input = @{@"context": context ?: @[], @"lines": items};
    NSData *inputData = [NSJSONSerialization dataWithJSONObject:input options:0 error:nil];
    NSString *inputText = [[NSString alloc] initWithData:inputData encoding:NSUTF8StringEncoding];
    NSString *system =
        @"You are a professional subtitle translator working for a TV network. Translate the dialogue lines into natural, fluent Modern Standard Arabic. "
        @"The source language may be any language. Translate every word and every idea that is spoken: do not omit, summarize, soften or add anything, "
        @"and keep the speaker's tone, register, emotion and the real meaning of slang and idioms. "
        @"Keep names as names (transliterate them). Do not add notes or explanations. "
        @"Consecutive lines may be parts of one sentence: translate each line so that, read one after another, they form a natural Arabic sentence, "
        @"but always return exactly one output line for each input line, in the same order, never merging, dropping or splitting lines. "
        @"The 'context' array holds previous lines with their Arabic translations: use it only to keep terms and names consistent, and do not translate it again. "
        @"Reply with JSON only, in this exact shape: {\"lines\":[{\"i\":0,\"t\":\"...\"}]} with one entry for every input line, using the same i values.";
    NSDictionary *payload = @{
        @"model": model,
        @"temperature": @0.1,
        @"response_format": @{@"type": @"json_object"},
        @"messages": @[
            @{@"role": @"system", @"content": system},
            @{@"role": @"user", @"content": inputText}]};
    NSMutableURLRequest *req = XTSGroqRequest(@"chat/completions", @"application/json", 120);
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    NSString *e = nil;
    NSData *d = XTSGroqSend(req, &e);
    if (!d) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    NSArray *choices = [json isKindOfClass:NSDictionary.class] ? json[@"choices"] : nil;
    id content = [choices.firstObject valueForKeyPath:@"message.content"];
    if (![content isKindOfClass:NSString.class]) return nil;
    NSDictionary *result = [NSJSONSerialization JSONObjectWithData:[content dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSArray *lines = [result isKindOfClass:NSDictionary.class] ? result[@"lines"] : nil;
    if (![lines isKindOfClass:NSArray.class]) return nil;
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    for (NSDictionary *l in lines) {
        if (![l isKindOfClass:NSDictionary.class]) continue;
        id t = l[@"t"];
        if ([t isKindOfClass:NSString.class] && XTSTrim(t).length) map[l[@"i"]] = XTSTrim(t);
    }
    NSMutableArray *ordered = [NSMutableArray array];
    for (NSDictionary *it in items) {
        NSString *t = map[it[@"i"]];
        if (!t) return nil;
        [ordered addObject:t];
    }
    return ordered;
}

static BOOL XTSTranslateSlice(NSArray<NSMutableDictionary *> *slice, NSArray *context) {
    NSMutableArray *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < slice.count; i++)
        [items addObject:@{@"i": @(i), @"t": slice[i][@"src"]}];
    for (NSString *model in @[@"openai/gpt-oss-120b", @"llama-3.3-70b-versatile"]) {
        if (gCancel) return NO;
        NSArray *out = XTSTranslateBatch(items, context, model);
        if (out.count == slice.count) {
            for (NSUInteger i = 0; i < slice.count; i++) slice[i][@"ar"] = out[i];
            return YES;
        }
    }
    if (slice.count == 1) {
        slice[0][@"ar"] = slice[0][@"src"];
        slice[0][@"failed"] = @YES;
        return NO;
    }
    NSUInteger half = slice.count / 2;
    BOOL a = XTSTranslateSlice([slice subarrayWithRange:NSMakeRange(0, half)], context);
    BOOL b = XTSTranslateSlice([slice subarrayWithRange:NSMakeRange(half, slice.count - half)], context);
    return a && b;
}

#pragma mark - Cue building

static NSString *XTSWrap(NSString *t) {
    if (t.length <= 42) return t;
    NSInteger mid = (NSInteger)t.length / 2, best = -1;
    for (NSInteger d = 0; d < mid; d++) {
        NSInteger a = mid - d, b = mid + d;
        if (a > 0 && [t characterAtIndex:(NSUInteger)a] == ' ') { best = a; break; }
        if (b < (NSInteger)t.length - 1 && [t characterAtIndex:(NSUInteger)b] == ' ') { best = b; break; }
    }
    if (best < 0) return t;
    return [NSString stringWithFormat:@"%@\n%@", [t substringToIndex:(NSUInteger)best], [t substringFromIndex:(NSUInteger)best + 1]];
}

static void XTSSplitAppend(NSMutableArray *out, double s, double e, NSString *text) {
    NSString *t = XTSTrim([[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "]);
    if (t.length <= 84 || (e - s) < 2.0) {
        [out addObject:[@{@"s": @(s), @"e": @(e), @"se": @(e), @"t": t} mutableCopy]];
        return;
    }
    NSInteger mid = (NSInteger)t.length / 2, best = -1;
    NSCharacterSet *punct = [NSCharacterSet characterSetWithCharactersInString:@".!?؟،,;:"];
    for (NSInteger d = 0; d < mid && best < 0; d++) {
        NSInteger cands[2] = {mid - d, mid + d};
        for (int k = 0; k < 2; k++) {
            NSInteger i = cands[k];
            if (i <= 1 || i >= (NSInteger)t.length - 1) continue;
            if ([t characterAtIndex:(NSUInteger)i] == ' ' && [punct characterIsMember:[t characterAtIndex:(NSUInteger)i - 1]]) { best = i; break; }
        }
    }
    for (NSInteger d = 0; d < mid && best < 0; d++) {
        NSInteger cands[2] = {mid - d, mid + d};
        for (int k = 0; k < 2; k++) {
            NSInteger i = cands[k];
            if (i <= 1 || i >= (NSInteger)t.length - 1) continue;
            if ([t characterAtIndex:(NSUInteger)i] == ' ') { best = i; break; }
        }
    }
    if (best < 0) {
        [out addObject:[@{@"s": @(s), @"e": @(e), @"se": @(e), @"t": t} mutableCopy]];
        return;
    }
    NSString *left = [t substringToIndex:(NSUInteger)best];
    NSString *right = [t substringFromIndex:(NSUInteger)best + 1];
    double ratio = (double)left.length / (double)t.length;
    double cut = s + (e - s) * ratio;
    XTSSplitAppend(out, s, cut, left);
    XTSSplitAppend(out, cut, e, right);
}

static NSArray *XTSBuildCues(NSArray<NSMutableDictionary *> *segments) {
    NSMutableArray<NSMutableDictionary *> *cues = [NSMutableArray array];
    for (NSDictionary *seg in segments)
        XTSSplitAppend(cues, [seg[@"s"] doubleValue], [seg[@"e"] doubleValue], seg[@"ar"] ?: seg[@"src"]);
    [cues sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"s"] compare:b[@"s"]];
    }];
    for (NSUInteger i = 0; i < cues.count; i++) {
        NSMutableDictionary *c = cues[i];
        double st = [c[@"s"] doubleValue];
        double speechEnd = [c[@"se"] doubleValue];
        NSString *t = c[@"t"];
        double e = speechEnd + 0.15;
        e = MAX(e, st + 0.83);
        double need = (double)t.length / 17.0;
        e = MAX(e, MIN(st + need, speechEnd + 1.0));
        e = MIN(e, st + 7.0);
        if (i + 1 < cues.count) e = MIN(e, [cues[i + 1][@"s"] doubleValue] - 0.08);
        if (e < st + 0.3) e = st + 0.3;
        c[@"e"] = @(e);
        c[@"t"] = XTSWrap(t);
    }
    return cues;
}

#pragma mark - Cache

static NSString *XTSCachePath(NSDictionary *info) {
    NSURL *u = XTSCandidates(info).firstObject;
    if (!u) return nil;
    NSString *keyText = [NSString stringWithFormat:@"%@|%@|%@", kXTSCacheVersion, u.host ?: @"", u.path ?: @""];
    NSData *data = [keyText dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < 12; i++) [hex appendFormat:@"%02x", digest[i]];
    NSString *base = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [base stringByAppendingPathComponent:@"XTSafari"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:[hex stringByAppendingString:@".json"]];
}

static void XTSClearCache(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    [NSFileManager.defaultManager removeItemAtPath:[base stringByAppendingPathComponent:@"XTSafari"] error:nil];
}

#pragma mark - Pipeline

static NSArray *XTSPipeline(NSDictionary *info, NSString **errOut, BOOL *partial) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray *result = nil;
    NSError *err = nil;
    NSString *msg = nil;

    do {
        XTSStatus(@"تحميل");
        NSString *audio = XTSAcquireAudio(info, dir, &err);
        if (!audio) { msg = err.localizedDescription; break; }
        if (gCancel) break;

        NSArray<NSDictionary *> *chunks = XTSMakeChunks(audio, [info[@"duration"] doubleValue], dir, &err);
        if (!chunks) { msg = err.localizedDescription; break; }

        NSMutableArray<NSMutableDictionary *> *segments = [NSMutableArray array];
        NSString *language = nil;
        BOOL failed = NO;
        for (NSUInteger i = 0; i < chunks.count; i++) {
            if (gCancel) break;
            XTSStatus([NSString stringWithFormat:@"استماع %lu/%lu", (unsigned long)(i + 1), (unsigned long)chunks.count]);
            NSDictionary *c = chunks[i];
            NSString *e = nil;
            NSDictionary *json = XTSTranscribe(c[@"path"], &e);
            if (!json) { msg = [@"التفريغ الصوتي: " stringByAppendingString:e ?: @"فشل"]; failed = YES; break; }
            if (!language && [json[@"language"] isKindOfClass:NSString.class]) language = json[@"language"];
            [segments addObjectsFromArray:XTSCleanSegments(json, [c[@"offset"] doubleValue], [c[@"from"] doubleValue], [c[@"to"] doubleValue])];
        }
        if (failed || gCancel) break;

        NSMutableArray *deduped = [NSMutableArray array];
        NSString *prev = nil, *prev2 = nil;
        for (NSMutableDictionary *s in segments) {
            NSString *t = [s[@"src"] lowercaseString];
            if (prev && prev2 && [t isEqualToString:prev] && [t isEqualToString:prev2]) continue;
            prev2 = prev;
            prev = t;
            [deduped addObject:s];
        }
        NSMutableArray<NSMutableDictionary *> *pieces = [NSMutableArray array];
        for (NSDictionary *seg in deduped) [pieces addObjectsFromArray:XTSSplitSegment(seg)];
        segments = pieces;
        if (!segments.count) { msg = @"لم أسمع كلاماً واضحاً في هذا الفيديو"; break; }

        BOOL alreadyArabic = [language.lowercaseString isEqualToString:@"arabic"] || [language.lowercaseString isEqualToString:@"ar"];
        if (!alreadyArabic) {
            NSMutableArray *context = [NSMutableArray array];
            const NSUInteger kBatch = 25;
            for (NSUInteger i = 0; i < segments.count && !gCancel; i += kBatch) {
                XTSStatus([NSString stringWithFormat:@"ترجمة %lu%%", (unsigned long)(i * 100 / segments.count)]);
                NSArray *slice = [segments subarrayWithRange:NSMakeRange(i, MIN(kBatch, segments.count - i))];
                if (!XTSTranslateSlice(slice, context)) *partial = YES;
                [context removeAllObjects];
                NSUInteger from = slice.count > 5 ? slice.count - 5 : 0;
                for (NSUInteger j = from; j < slice.count; j++)
                    [context addObject:@{@"src": slice[j][@"src"], @"ar": slice[j][@"ar"] ?: slice[j][@"src"]}];
            }
        }
        if (gCancel) break;
        result = XTSBuildCues(segments);
    } while (0);

    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
    if (errOut) *errOut = msg;
    return result;
}

static void XTSInject(NSArray *cues) {
    NSData *jd = [NSJSONSerialization dataWithJSONObject:cues options:0 error:nil];
    NSString *json = jd ? [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] : @"[]";
    NSString *js = [NSString stringWithFormat:@"window.__xtsShowCues(%@)", json];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gWebView || !gFrame) { XTSAlert(@"XTranslate", @"تعذر الوصول إلى الصفحة، أعد تشغيل الفيديو وحاول مرة أخرى"); return; }
        [gWebView evaluateJavaScript:js inFrame:gFrame inContentWorld:WKContentWorld.defaultClientWorld completionHandler:^(id result, NSError *error) {
            if (error) XTSAlert(@"XTranslate", [@"تعذر إضافة الترجمة: " stringByAppendingString:error.localizedDescription]);
        }];
    });
}

static void XTSRun(NSDictionary *info) {
    @autoreleasepool {
        NSString *cachePath = XTSCachePath(info);
        NSArray *cues = nil;
        NSString *msg = nil;
        BOOL partial = NO;
        NSData *cached = cachePath ? [NSData dataWithContentsOfFile:cachePath] : nil;
        if (cached) {
            id obj = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
            if ([obj isKindOfClass:NSArray.class] && [obj count]) cues = obj;
        }
        if (!cues) cues = XTSPipeline(info, &msg, &partial);
        BOOL cancelled = gCancel;
        if (cues.count && !cancelled) {
            if (!partial && cachePath && !cached) {
                NSData *jd = [NSJSONSerialization dataWithJSONObject:cues options:0 error:nil];
                [jd writeToFile:cachePath atomically:YES];
            }
            XTSInject(cues);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            gBusy = NO;
            gCancel = NO;
            [gButton setTitle:@"ترجم" forState:UIControlStateNormal];
            if (cancelled) return;
            if (!cues.count) XTSAlert(@"XTranslate", msg ?: @"لم أستطع إنشاء ترجمة لهذا الفيديو");
            else if (partial) XTSAlert(@"XTranslate", @"تعذرت ترجمة بعض الأسطر، وستظهر بلغتها الأصلية");
        });
    }
}

#pragma mark - Controller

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
    if (gBusy) {
        gCancel = YES;
        [gButton setTitle:@"إلغاء..." forState:UIControlStateNormal];
        return;
    }
    if (!gInfo) return;
    if (!XTSKey().length) {
        XTSAlert(@"XTranslate", @"اضغط على الزر مطولاً ثم اختر «مفتاح Groq» وضع المفتاح");
        return;
    }
    gBusy = YES;
    gCancel = NO;
    NSDictionary *info = [gInfo copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ XTSRun(info); });
}
- (void)askKey {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Groq API Key" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) { f.secureTextEntry = YES; }];
    __weak UIAlertController *weakAlert = a;
    [a addAction:[UIAlertAction actionWithTitle:@"حفظ" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        [NSUserDefaults.standardUserDefaults setObject:XTSTrim(weakAlert.textFields.firstObject.text) forKey:@"XTSGroqKey"];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]];
    [XTSTopController() presentViewController:a animated:YES completion:nil];
}
- (void)hold:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"SafariTranslate" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"مفتاح Groq" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { [self askKey]; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"معلومات الفيديو" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        NSMutableDictionary *shown = [gInfo mutableCopy] ?: [NSMutableDictionary dictionary];
        [shown removeObjectForKey:@"cookie"];
        [shown removeObjectForKey:@"ua"];
        NSData *data = [NSJSONSerialization dataWithJSONObject:shown options:NSJSONWritingPrettyPrinted error:nil];
        XTSAlert(@"معلومات الفيديو", data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}");
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"مسح الكاش" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { XTSClearCache(); }]];
    [a addAction:[UIAlertAction actionWithTitle:@"اختبار الترجمة" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        if (!gWebView || !gFrame) return;
        [gWebView evaluateJavaScript:@"window.__xtsTest && window.__xtsTest()" inFrame:gFrame inContentWorld:WKContentWorld.defaultClientWorld completionHandler:nil];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"إغلاق" style:UIAlertActionStyleCancel handler:nil]];
    [XTSTopController() presentViewController:a animated:YES completion:nil];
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
    gButton.frame = CGRectMake(12, 120, 110, 36);
    gButton.backgroundColor = [UIColor colorWithWhite:0 alpha:0.7];
    gButton.tintColor = UIColor.whiteColor;
    gButton.titleLabel.font = [UIFont boldSystemFontOfSize:13];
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
