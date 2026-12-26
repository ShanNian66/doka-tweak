#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <signal.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <math.h>
#import <mach-o/dyld.h>
#import <stdlib.h>

// ============================================================
//  doka-tweak v4 —— 防崩 + 可诊断
//  与 v3 的区别：
//   1. 拦截增强默认关闭：首启行为 = 已验证能跑的 v1（registerClass + 入口）
//   2. 删除 dk_ensureProtocol / object_setIvar —— 不再碰任何私有 ivar
//   3. 入口按钮改为轮询查找「我的」页，零方法交换（v3 靠 hook viewDidAppear）
//   4. 拦截 hook 分步安装，每步写日志；崩溃信号(siginfo)写盘
//   5. 崩溃后二次启动自动恢复（并自动关掉拦截开关），App 永远进得去
// ============================================================

@class DokaSettingsVC;

static void dk_log(NSString *fmt, ...);
static void dk_alertMissing(NSString *missing);
static void dk_alertText(NSString *title, NSString *msg);
static UIViewController *dk_topVC(void);

// 用来把 DCAppAttestService.isSupported 换回 NO，逼客户端走 legacy 凭证通道
@interface DokaFakeAttest : NSObject
+ (BOOL)isSupported;
@end
@implementation DokaFakeAttest
+ (BOOL)isSupported { return NO; }
@end

// 屏蔽 StoreKit，避免重签包触发系统 Apple ID 登录弹窗
@interface DokaFakeStoreKit : NSObject
+ (BOOL)canMakePayments;
- (void)addPayment:(id)p;
- (void)restoreCompletedTransactions;
@end
@implementation DokaFakeStoreKit
+ (BOOL)canMakePayments { dk_log(@"StoreKit.canMakePayments -> NO"); return NO; }
- (void)addPayment:(id)p { dk_log(@"StoreKit.addPayment 已拦截"); }
- (void)restoreCompletedTransactions { dk_log(@"StoreKit.restore 已拦截"); }
@end

// ---- Attest 观测：记录客户端是否仍在尝试走 Attest ----
@interface DCAppAttestService : NSObject
+ (BOOL)isSupported;
- (void)generateKeyWithCompletionHandler:(void (^)(NSString *, NSError *))h;
- (void)attestKey:(NSString *)keyId clientDataHash:(NSData *)hash
completionHandler:(void (^)(NSData *, NSError *))h;
- (void)generateAssertion:(NSData *)hash
        completionHandler:(void (^)(NSData *, NSError *))h;
@end

@interface DCAppAttestService (DokaHook)
@end

@implementation DCAppAttestService (DokaHook)
- (void)dk_generateKeyWithCompletionHandler:(void (^)(NSString *, NSError *))h {
    dk_log(@"!!! Attest.generateKey 被调用（客户端仍在尝试 Attest）");
    [self dk_generateKeyWithCompletionHandler:h];
}
- (void)dk_attestKey:(NSString *)keyId clientDataHash:(NSData *)hash
   completionHandler:(void (^)(NSData *, NSError *))h {
    dk_log(@"!!! Attest.attestKey 被调用 key=%@", keyId);
    [self dk_attestKey:keyId clientDataHash:hash completionHandler:h];
}
- (void)dk_generateAssertion:(NSData *)hash
           completionHandler:(void (^)(NSData *, NSError *))h {
    dk_log(@"!!! Attest.generateAssertion 被调用（说明走了 Attest 路径）");
    [self dk_generateAssertion:hash completionHandler:h];
}
@end

static NSString *const KBase    = @"dk_base";
static NSString *const KKey     = @"dk_key";
static NSString *const KModel   = @"dk_model";
static NSString *const KPrompt = @"dk_prompt";
static NSString *const KNetHook = @"dk_net_hook";   // 拦截增强开关，默认 NO

// ===== 出厂默认配置（自用）=====
static NSString *const kDefBase  = @"https://token.sensenova.cn/v1";
static NSString *const kDefKey   = @"";   // 密钥不进仓库，打包时由 doka.conf 注入
static NSString *const kDefModel = @"sensenova-6.9-flash";

// 打包时注入到 App 包内的 doka.conf（每行 key=value），不入源码
static NSMutableDictionary *gConf = nil;
static void dk_loadBundleConf(void) {
    @try {
        NSString *p = [[NSBundle mainBundle] pathForResource:@"doka" ofType:@"conf"];
        if (!p.length) { dk_log(@"未找到 doka.conf，使用内置默认"); return; }
        NSString *txt = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (!txt.length) return;
        gConf = [NSMutableDictionary dictionary];
        for (NSString *line in [txt componentsSeparatedByString:@"\n"]) {
            NSRange eq = [line rangeOfString:@"="];
            if (eq.location == NSNotFound) continue;
            NSString *k = [[line substringToIndex:eq.location]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *v = [[line substringFromIndex:eq.location + 1]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (k.length) gConf[k] = v;
        }
        dk_log(@"已加载 doka.conf（%lu 项）", (unsigned long)gConf.count);
    } @catch (__unused NSException *e) { }
}

static NSString *dk_defaultFor(NSString *k) {
    if (gConf) {
        NSString *alias = nil;
        if ([k isEqualToString:KBase])  alias = @"base";
        else if ([k isEqualToString:KKey])   alias = @"key";
        else if ([k isEqualToString:KModel]) alias = @"model";
        if (alias && [gConf[alias] isKindOfClass:[NSString class]] && [gConf[alias] length])
            return gConf[alias];
    }
    if ([k isEqualToString:KBase])  return kDefBase;
    if ([k isEqualToString:KKey])   return kDefKey;
    if ([k isEqualToString:KModel]) return kDefModel;
    return @"";
}

// 存了就用存的；清空则回落到出厂默认
static NSString *cfg(NSString *k) {
    NSString *v = [[NSUserDefaults standardUserDefaults] stringForKey:k];
    if (v.length) return v;
    return dk_defaultFor(k);
}
static void setCfg(NSString *k, NSString *v) {
    [[NSUserDefaults standardUserDefaults] setObject:(v ?: @"") forKey:k];
}
static NSString *cfgOr(NSString *k, NSString *def) {
    NSString *v = [[NSUserDefaults standardUserDefaults] stringForKey:k];
    return v.length ? v : def;
}
static NSString *const KForceLocal = @"dk_force_local";
static NSString *const KVariant    = @"dk_variant";
static NSInteger variant(void) {
    return [[NSUserDefaults standardUserDefaults] integerForKey:KVariant];
}

// 把构图引擎切到本地（AIComposeEngineMode = cloud | local）
static void dk_applyEngineMode(void) {
    BOOL force = [[NSUserDefaults standardUserDefaults] boolForKey:KForceLocal];
    if (!force) {
        dk_log(@"引擎模式：保持原版（cloud）");
        return;
    }
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:@"local" forKey:@"ai_compose_engine_mode"];
    [u setObject:@"local" forKey:@"ai_compose_engine_mode_v1"];
    [u setBool:YES forKey:@"ai_compose_local_testing_unlocked_v1"];
    [u synchronize];
    dk_log(@"引擎模式：已写入 local（ai_compose_engine_mode / _v1 / local_testing_unlocked）");
}
static BOOL netHookEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:KNetHook];
}

// ================= 崩溃捕获 =================
static int gLogFd = -1;
static volatile int gStep = 0;   // 0=boot 1=注册protocol 2=getter hook 3=factory hook 4=web hook 10=init完 20=主循环活着 30=启动成功

static NSString *dk_logPath(void) {
    @try {
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (docs.length) return [docs stringByAppendingPathComponent:@"doka-tweak.log"];
    } @catch (__unused NSException *e) { }
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"doka-tweak.log"];
}
static NSString *dk_markerPath(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"doka-tweak.pending"];
}

// async-signal-safe 整数转字符串
static size_t dk_utoa(char *buf, unsigned long v) {
    char t[32]; size_t n = 0;
    if (v == 0) { buf[0] = '0'; return 1; }
    while (v > 0) { t[n++] = (char)('0' + (v % 10)); v /= 10; }
    size_t w = 0;
    while (n > 0) buf[w++] = t[--n];
    return w;
}

static void dk_write_raw(const char *s, size_t n) {
    if (gLogFd >= 0 && n > 0) {
        ssize_t r = write(gLogFd, s, n);
        (void)r;
    }
}

static void dk_crash_handler(int sig, siginfo_t *si, void *uc) {
    (void)uc;
    char buf[112]; size_t n = 0;
    const char *a = "\n[CRASH] sig=";
    memcpy(buf, a, 13); n += 13;
    n += dk_utoa(buf + n, (unsigned long)sig);
    const char *b = " step=";
    memcpy(buf + n, b, 6); n += 6;
    n += dk_utoa(buf + n, (unsigned long)gStep);
    const char *c = " addr=0x";
    memcpy(buf + n, c, 8); n += 8;
    unsigned long v = (unsigned long)(si ? si->si_addr : 0);
    char hx[17]; hx[16] = 0;
    for (int i = 15; i >= 0; i--) { hx[i] = "0123456789abcdef"[v & 0xf]; v >>= 4; }
    memcpy(buf + n, hx, 16); n += 16;
    buf[n++] = '\n';
    dk_write_raw(buf, n);
    // 恢复默认处理，让系统照常生成崩溃报告(.ips)
    signal(sig, SIG_DFL);
    raise(sig);
}

static void dk_installCrashHandlers(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = dk_crash_handler;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGABRT, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGFPE, &sa, NULL);
    sigaction(SIGTRAP, &sa, NULL);
}

static void dk_uncaught(NSException *e) {
    NSString *s = [NSString stringWithFormat:@"\n[EXCEPTION] %@ %@\n%@",
                   e.name, e.reason ?: @"", [e.callStackSymbols componentsJoinedByString:@"\n"]];
    dk_write_raw([s UTF8String], [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
}

// ================= 日志（正常路径） =================
static void dk_log(NSString *fmt, ...) {
    @try {
        va_list ap; va_start(ap, fmt);
        NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSString *ts = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                      dateStyle:NSDateFormatterNoStyle
                                                      timeStyle:NSDateFormatterMediumStyle];
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", ts, s];
        dk_write_raw([line UTF8String], [line lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
    } @catch (__unused NSException *e) { }
}

// ================= 常量 =================
static BOOL isMine(NSURLRequest *r) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    // 防递归：透传请求带标记，直接放行
    if ([NSURLProtocol propertyForKey:@"dk_passthrough" inRequest:r]) return NO;
    // 配额代理模式：只拦 /ai_camera/v2，转发真服务器后改响应头
    if ([u boolForKey:@"dk_quota_proxy"]) {
        NSString *p = r.URL.path ?: @"";
        return [p containsString:@"/ai_camera/v2"] || [p containsString:@"/apple/vip-detail"];
    }
    // 拦截增强未开启时完全不拦（原版包必须打到真服务器）
    if (![u boolForKey:@"dk_net_hook"]) return NO;
    NSString *h = r.URL.host ?: @"";
    return [h containsString:@"dokacdn"] || [h containsString:@"yindoka"];
}
static NSData *jsonData(id o) {
    if (!o || ![NSJSONSerialization isValidJSONObject:o]) return nil;
    return [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
}
static NSHTTPURLResponse *resp200(NSURLRequest *req, NSString *ctype) {
    NSMutableDictionary *h = [NSMutableDictionary dictionary];
    h[@"Content-Type"] = ctype ?: @"application/json; charset=utf-8";
    // 客户端可能从响应头读免费构图配额；缺失可能被判为次数耗尽
    NSString *path = req.URL.path ?: @"";
    if ([path containsString:@"/ai_camera/"]) {
        h[@"X-Doka-Free-Compose-Remaining"] = @"9999";
        h[@"X-Doka-Free-Compose-Ledger"] = @"local";
        h[@"X-Doka-Free-Compose-Reset-At"] = @"0";
        h[@"X-Doka-AI-Security-Mode"] = @"compatibility_nonblocking";
    }
    return [[NSHTTPURLResponse alloc] initWithURL:req.URL statusCode:200
                                      HTTPVersion:@"HTTP/1.1"
                                     headerFields:h];
}
// 426 + secure_client_required：客户端兼容性门禁 0x1009cc9fc 的唯一通过条件
static void send426(NSURLRequest *req, void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    NSDictionary *body = @{@"code": @"secure_client_required",
                           @"error": @"secure_client_required",
                           @"message": @"AI 服务暂不可用"};
    NSData *d = jsonData(body) ?: [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableDictionary *h = [NSMutableDictionary dictionary];
    h[@"Content-Type"] = @"application/json";
    h[@"X-Doka-AI-Security-Mode"] = @"compatibility";
    h[@"X-Doka-Free-Compose-Remaining"] = @"9999";
    h[@"X-Doka-Free-Compose-Ledger"] = @"local";
    h[@"X-Doka-Free-Compose-Reset-At"] = @"0";
    dk_log(@"[V2] ← 426 body=%@", [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]);
    NSHTTPURLResponse *r = [[NSHTTPURLResponse alloc] initWithURL:req.URL
                                                      statusCode:426
                                                     HTTPVersion:@"HTTP/1.1"
                                                    headerFields:h];
    cb(d, r, nil);
}

// 空 JSON 实验：200 + {} ，用于让客户端解码错误暴露期望类型
static void sendEmpty(NSURLRequest *req, void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    NSData *d = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableDictionary *h = [NSMutableDictionary dictionary];
    h[@"Content-Type"] = @"application/json";
    h[@"X-Doka-AI-Security-Mode"] = @"compatibility";
    dk_log(@"[V2] ← 200 body={}");
    NSHTTPURLResponse *r = [[NSHTTPURLResponse alloc] initWithURL:req.URL
                                                      statusCode:200
                                                     HTTPVersion:@"HTTP/1.1"
                                                    headerFields:h];
    cb(d, r, nil);
}

static void send(NSURLRequest *req, id obj, void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    NSData *d = jsonData(obj) ?: [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    cb(d, resp200(req, @"application/json"), nil);
}

// ================= 多部分解析 =================
static NSDictionary *parseMultipart(NSData *body, NSString *ctype) {
    if (!body || !ctype.length) return nil;
    NSRange br = [ctype rangeOfString:@"boundary="];
    if (br.location == NSNotFound) return nil;
    NSString *boundary = [ctype substringFromIndex:br.location + br.length];
    boundary = [boundary stringByTrimmingCharactersInSet:
                [NSCharacterSet characterSetWithCharactersInString:@"\" "]];
    if (!boundary.length) return nil;

    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    NSMutableData *img = [NSMutableData data];
    NSData *sep = [[NSString stringWithFormat:@"--%@", boundary] dataUsingEncoding:NSUTF8StringEncoding];
    NSRange sepRange = [body rangeOfData:sep options:0 range:NSMakeRange(0, body.length)];
    if (sepRange.location == NSNotFound) return nil;

    NSUInteger pos = sepRange.location;
    while (pos < body.length) {
        NSRange headEnd = [body rangeOfData:[@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding]
                                    options:0 range:NSMakeRange(pos, body.length - pos)];
        if (headEnd.location == NSNotFound) break;
        NSData *headData = [body subdataWithRange:NSMakeRange(pos, headEnd.location - pos)];
        NSString *head = [[NSString alloc] initWithData:headData encoding:NSUTF8StringEncoding]
                       ?: [[NSString alloc] initWithData:headData encoding:NSISOLatin1StringEncoding];
        NSUInteger dataStart = headEnd.location + 4;
        NSRange nextSep = [body rangeOfData:sep options:0
                                      range:NSMakeRange(dataStart, body.length - dataStart)];
        NSUInteger dataEnd = (nextSep.location == NSNotFound) ? body.length : nextSep.location;
        NSData *valData = [body subdataWithRange:NSMakeRange(dataStart, dataEnd - dataStart)];
        if (valData.length >= 2) {
            const uint8_t *b = valData.bytes;
            if (b[valData.length-2] == '\r' && b[valData.length-1] == '\n')
                valData = [valData subdataWithRange:NSMakeRange(0, valData.length - 2)];
        }
        NSRange nameR = [head rangeOfString:@"name=\""];
        if (nameR.location != NSNotFound) {
            NSString *rest = [head substringFromIndex:nameR.location + 6];
            NSRange q = [rest rangeOfString:@"\""];
            NSString *name = (q.location != NSNotFound) ? [rest substringToIndex:q.location] : nil;
            if (name.length) {
                if ([head containsString:@"filename="]) {
                    [img appendData:valData];
                } else {
                    NSString *v = [[NSString alloc] initWithData:valData encoding:NSUTF8StringEncoding]
                               ?: [[NSString alloc] initWithData:valData encoding:NSISOLatin1StringEncoding];
                    if (v) fields[name] = v;
                }
            }
        }
        if (nextSep.location == NSNotFound) break;
        pos = nextSep.location + sep.length;
    }
    if (img.length) fields[@"__image"] = img;
    return fields;
}

// ================= 契约枚举 =================
static NSArray *kShotSizes(void) { return @[@"closeUp", @"nineTenths", @"sevenTenths", @"halfBody", @"fullBody"]; }
static NSArray *kPlacements(void){ return @[@"center", @"subjectLeft", @"subjectRight"]; }
static NSArray *kPoses(void)     { return @[@"standing", @"seated"]; }   // BobPose 只有两个 case
static NSArray *kAnchors(void)   { return @[@"anchorRadial", @"anchorOpticalAxis", @"torsoRadialApproximation", @"anthropometricApproximation", @"unknown"]; }

static double distanceForShot(NSString *s) {
    if ([s isEqualToString:@"closeUp"])     return 1.0;
    if ([s isEqualToString:@"nineTenths"])  return 1.6;
    if ([s isEqualToString:@"sevenTenths"]) return 1.8;
    if ([s isEqualToString:@"halfBody"])    return 2.2;
    if ([s isEqualToString:@"fullBody"])    return 3.2;
    return 2.2;
}
static NSString *pickEnum(id v, NSArray *allowed, NSString *def) {
    if ([v isKindOfClass:[NSString class]])
        for (NSString *a in allowed)
            if ([a caseInsensitiveCompare:v] == NSOrderedSame) return a;
    return def;
}
// 归一化坐标下，取景框与画面同比例 ⇔ width == height
static NSDictionary *squareRect(NSDictionary *r, NSDictionary *subject) {
    double x = [r[@"x"] doubleValue], y = [r[@"y"] doubleValue];
    double w = [r[@"width"] doubleValue], h = [r[@"height"] doubleValue];
    if (w <= 0 || h <= 0) return r;
    double sz = sqrt(w * h);
    sz = MAX(0.05, MIN(1.0, sz));
    double cx = x + w / 2, cy = y + h / 2;
    x = cx - sz / 2; y = cy - sz / 2;
    x = MAX(0.0, MIN(1.0 - sz, x));
    y = MAX(0.0, MIN(1.0 - sz, y));
    return @{@"x": @(x), @"y": @(y), @"width": @(sz), @"height": @(sz)};
}

static NSDictionary *normRect(id r) {
    double x = 0.1, y = 0.05, w = 0.8, h = 0.9;
    if ([r isKindOfClass:[NSDictionary class]]) {
        x = [r[@"x"] doubleValue]; y = [r[@"y"] doubleValue];
        w = [r[@"width"] doubleValue]; h = [r[@"height"] doubleValue];
    }
    x = MAX(0.0, MIN(1.0, x)); y = MAX(0.0, MIN(1.0, y));
    w = MAX(0.05, MIN(1.0 - x, w)); h = MAX(0.05, MIN(1.0 - y, h));
    return @{@"x": @(x), @"y": @(y), @"width": @(w), @"height": @(h)};
}
// 按实测 schema 构造 RomyServerGuidePlan：9 必填 + 2 可选
static NSDictionary *normalizePlan(id p, NSInteger idx, NSString *dist, NSString *zoom) {
    NSMutableDictionary *o = [NSMutableDictionary dictionary];
    if (![p isKindOfClass:[NSDictionary class]]) p = @{};

    NSString *planID = [p[@"planID"] isKindOfClass:[NSString class]] ? p[@"planID"]
                      : [NSString stringWithFormat:@"p%ld", (long)idx];
    // BobPlacement: center / subjectLeft / subjectRight
    NSString *rawPlace = [p[@"placement"] isKindOfClass:[NSString class]] ? p[@"placement"] : @"center";
    NSString *place = @"center";
    if ([rawPlace caseInsensitiveCompare:@"left"] == NSOrderedSame ||
        [rawPlace caseInsensitiveCompare:@"subjectLeft"] == NSOrderedSame)        place = @"subjectLeft";
    else if ([rawPlace caseInsensitiveCompare:@"right"] == NSOrderedSame ||
             [rawPlace caseInsensitiveCompare:@"subjectRight"] == NSOrderedSame)  place = @"subjectRight";
    // BobPose: 只有 standing / seated
    NSString *rawPose = [p[@"pose"] isKindOfClass:[NSString class]] ? p[@"pose"] : @"standing";
    NSString *pose = ([rawPose caseInsensitiveCompare:@"seated"] == NSOrderedSame) ? @"seated" : @"standing";

    NSString *shot   = pickEnum(p[@"shotSize"] ?: p[@"shot_size"], kShotSizes(), @"halfBody");
    NSString *anchor = pickEnum(p[@"cameraHeightAnchor"] ?: p[@"camera_height_anchor"], kAnchors(), @"anchorRadial");

    double tz = [p[@"targetZoom"] doubleValue];
    if (tz <= 0) tz = [p[@"target_zoom"] doubleValue];
    if (tz <= 0) tz = 2.0;
    tz = MAX(0.5, MIN(10.0, tz));

    NSDictionary *crop = normRect(p[@"cropRect"] ?: p[@"crop_rect"]);

    o[@"planID"] = planID;
    o[@"displayRank"] = @(idx);
    o[@"cropRect"] = crop;
    o[@"targetZoom"] = @(tz);
    o[@"pose"] = pose;
    o[@"shotSize"] = shot;                                  // 裸 String
    o[@"shotClassificationStatus"] = @"classified";         // classified | indeterminate
    o[@"placement"] = place;
    o[@"cameraHeightAnchor"] = anchor;                      // 裸 String
    NSString *reason = [p[@"reason"] isKindOfClass:[NSString class]] ? p[@"reason"]
                     : ([p[@"composeReason"] isKindOfClass:[NSString class]] ? p[@"composeReason"] : nil);
    if (reason.length) o[@"reason"] = reason;
    o[@"poseCues"] = @[];
    return o;
}

// ================= 默认提示词 =================
static NSString *const kDefaultPrompt =
@"你是 Doka 相机「Bob」构图导演的推理内核。用户会给你一张实时取景照片和拍摄参数，"
"你要输出可直接执行的构图方案。\n"
"\n"
"【输出规则】\n"
"1. 只输出一个 JSON 对象，不要 Markdown 代码块，不要任何解释文字。\n"
"2. 所有坐标归一化到 0-1，原点在左上角。\n"
"3. cropRect 是建议取景框（x/y/width/height 均为 0-1 的浮点），必须满足 x>=0, y>=0, x+width<=1, y+height<=1。\n"

"5. 数值字段必须是数字，不加引号、不加单位。\n"
"\n"
"【枚举取值（只能用这些）】\n"
"- shotSize: closeUp(头肩≈1.0m) / nineTenths(九分身≈1.6m) / sevenTenths(七分身≈1.8m) "
"/ halfBody(半身≈2.2m) / fullBody(全身≈3.2m)\n"
"- placement: center / subjectLeft / subjectRight\n"
"- pose: standing / seated（只有这两个）\n"
"- cameraHeightAnchor: anchorRadial / anchorOpticalAxis / torsoRadialApproximation / anthropometricApproximation\n"

"- decision: ok / no_person / need_subject_selection\n"
"\n"
"【判断依据】\n"
"- 看主体的身高比、脸高比、留白、姿态，判断当前几分身，再给目标 shotSize。\n"
"- 三分法：主体眼睛放在画面上三分之一线附近，横向按 placement 偏移。\n"
"- 主体必须完整：cropRect 包住主体，头顶脚底各留至少 2% 余量。\n"
"- 背景杂乱时用更近的 shotSize 裁掉杂物。\n"
"- targetZoom 与 shotSize 匹配（主摄 1x 基准）：closeUp≈2.5-3x、nineTenths≈2x、"
"sevenTenths≈1.7x、halfBody≈1.3x、fullBody≈1x。\n"
"- 只要画面里能看到人（上半身、背影、侧脸、被遮挡、只露一部分都算），"
"就必须 decision=ok，并给出至少 1 个方案。\n"
"- 主体偏小或略模糊时也要给方案，在 reason 里提示「建议靠近」或「放大倍率」即可。\n"
"- 只有画面里完全没有人物时才 decision=no_person，plans=[]。\n"
"- 多人且无法判断主体：decision=need_subject_selection，plans=[]。\n"
"- decision=ok 时 plans 给 1-3 个，displayRank 从 1 递增。\n"
"\n"
"【reason】中文，不超过 40 字。\n"
"\n"
"【输出结构】\n"
"{\"decision\":\"ok\",\"plans\":[{\"planID\":\"p1\",\"displayRank\":1,"
"\"cropRect\":{\"x\":0.08,\"y\":0.04,\"width\":0.84,\"height\":0.92},"
""
"\"shotSize\":\"halfBody\",\"placement\":\"center\",\"pose\":\"standing\","
"\"cameraHeightAnchor\":\"anchorRadial\",\"targetZoom\":1.3,"
"\"reason\":\"主体偏左，右移取景并推近到半身\"}]}";

// 旧版提示词含保守的「身高不足画面 15%」判定，迁移到新版
static void dk_migratePrompt(void) {
    @try {
        NSString *cur = [[NSUserDefaults standardUserDefaults] stringForKey:KPrompt];
        if (!cur.length) return;
        if ([cur containsString:@"身高不足画面 15%"]) {
            setCfg(KPrompt, kDefaultPrompt);
            dk_log(@"提示词已迁移到新版（放宽无人判定）");
        }
    } @catch (__unused NSException *e) { }
}

// ================= 参考图 =================
static NSData *gRefImage = nil;
static NSInteger gShotW = 0, gShotH = 0;

// 客户端要求 64 位十六进制摘要
static NSString *dk_digest(void) {
    return [@"" stringByPaddingToLength:64 withString:@"0123456789abcdef" startingAtIndex:0];
}
static NSString *const kRefPath = @"/__doka_ref.jpg";
static void setRefImage(NSData *d) {
    @synchronized ([NSData class]) { gRefImage = d; }
}
static NSData *getRefImage(void) {
    @synchronized ([NSData class]) { return gRefImage; }
}

// ================= 构图处理 =================
static void handleCompose(NSURLRequest *req, void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    NSDictionary *f = parseMultipart(req.HTTPBody, req.allHTTPHeaderFields[@"Content-Type"]);
    if (!f && req.HTTPBodyStream) {
        NSInputStream *s = req.HTTPBodyStream;
        [s open];
        NSMutableData *buf = [NSMutableData data];
        uint8_t tmp[8192]; NSInteger n;
        while ((n = [s read:tmp maxLength:sizeof(tmp)]) > 0) [buf appendBytes:tmp length:n];
        [s close];
        f = parseMultipart(buf, req.allHTTPHeaderFields[@"Content-Type"]);
    }
    // v2 端点可能用 JSON + base64，而不是 multipart
    if (!f || !f[@"__image"]) {
        NSData *body = req.HTTPBody;
        id j = body.length ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        if ([j isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *m = [j mutableCopy];
            id b64 = m[@"sourceImageBase64"] ?: m[@"image_base64"] ?: m[@"image"]
                     ?: m[@"source_image_base64"] ?: m[@"photo"];
            if ([b64 isKindOfClass:[NSString class]] && [b64 length]) {
                NSString *t = b64;
                NSRange r = [t rangeOfString:@"base64,"];
                if (r.location != NSNotFound) t = [t substringFromIndex:r.location + r.length];
                NSData *d = [[NSData alloc] initWithBase64EncodedString:t
                                    options:NSDataBase64DecodingIgnoreUnknownCharacters];
                if (d.length) m[@"__image"] = d;
            }
            dk_log(@"compose: JSON 体 keys=%@ img=%luB",
                   [[m allKeys] componentsJoinedByString:@","],
                   (unsigned long)[m[@"__image"] length]);
            f = m;
        }
    }

    NSData *img = f[@"__image"];

    // 打印客户端发来的全部字段（图片除外），用来反推契约
    if (f) {
        NSMutableArray *kv = [NSMutableArray array];
        for (NSString *k in f) {
            if ([k isEqualToString:@"__image"]) continue;
            id v = f[k];
            NSString *sv = [v isKindOfClass:[NSString class]] ? v : [v description];
            if (sv.length > 120) sv = [sv substringToIndex:120];
            [kv addObject:[NSString stringWithFormat:@"%@=%@", k, sv]];
        }
        dk_log(@"compose: 请求字段 >>> %@", [kv componentsJoinedByString:@" | "]);
    }

    NSString *base = cfg(KBase), *key = cfg(KKey), *model = cfg(KModel);
    NSString *requestID = f[@"request_id"] ?: f[@"requestID"] ?: [[NSUUID UUID] UUIDString];
    NSString *reqProto = f[@"protocol_version"] ?: f[@"protocolVersion"];

    dk_log(@"compose: img=%luB base=%@ model=%@",
           (unsigned long)img.length, base.length ? @"set" : @"EMPTY",
           model.length ? model : @"EMPTY");

    // RomyServerPlanPayload：16 个 CodingKeys，protocolVersion 是 Int（不是字符串！）
    __block NSMutableDictionary *envelope = [@{
        @"protocolVersion": @2,
        @"requestID": requestID,
        @"algorithmVersion": @"2.2.36",
        @"policyVersion": @"bob-core-p0-v17",
        @"sourceDigest": dk_digest(),
        @"cameraStateDigest": dk_digest(),
        @"installationID": @"local",
        @"iat": @((long long)[[NSDate date] timeIntervalSince1970]),
        @"exp": @((long long)[[NSDate date] timeIntervalSince1970] + 300),
        @"evaluationSource": @"geometryEvaluation",
        @"compositionMode": @"cloud",
        @"observedPosture": @"standing",
        @"decision": @"no_person",
        @"plans": @[],
        @"filterRecommendations": @[],
        @"filterInputCandidateID": @""
    } mutableCopy];

    if (!base.length || !model.length || !img.length) {
        NSMutableArray *miss = [NSMutableArray array];
        if (!base.length)  [miss addObject:@"接口地址"];
        if (!model.length) [miss addObject:@"模型名"];
        if (!img.length)   [miss addObject:@"图片"];
        NSString *m = [miss componentsJoinedByString:@"、"];
        dk_log(@"compose: 配置不全（缺 %@）→ no_person", m);
        dk_alertMissing(m);
        send(req, envelope, cb);
        return;
    }
    setRefImage(img);
    // 存一份原图，方便在「文件」App 里核对客户端到底发了什么
    @try {
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (docs.length) {
            NSString *sp = [docs stringByAppendingPathComponent:@"doka_last_shot.jpg"];
            [img writeToFile:sp atomically:YES];
        }
        const uint8_t *h = img.bytes;
        UIImage *ui = [UIImage imageWithData:img];
        if (ui.CGImage) {
            gShotW = (NSInteger)CGImageGetWidth(ui.CGImage);
            gShotH = (NSInteger)CGImageGetHeight(ui.CGImage);
        }
        dk_log(@"compose: 图 %luB 头=%02x%02x%02x 解码=%@ 尺寸=%.0fx%.0f",
               (unsigned long)img.length,
               img.length > 2 ? h[0] : 0, img.length > 2 ? h[1] : 0, img.length > 2 ? h[2] : 0,
               ui ? @"成功" : @"失败", ui.size.width, ui.size.height);
    } @catch (NSException *ex) { dk_log(@"存图异常 %@", ex.reason); }

    envelope[@"referenceURL"] = [@"https://www.dokacdn.com" stringByAppendingString:kRefPath];
    envelope[@"mirroredReferenceURL"] = [@"https://www.dokacdn.com" stringByAppendingString:kRefPath];

    NSString *times = f[@"compose_times"] ?: @"3";
    NSString *shot  = f[@"shot_type"] ?: @"auto";
    NSString *dist  = f[@"measured_subject_distance_m"] ?: @"";
    NSString *zoom  = f[@"current_zoom_ratio"] ?: @"1";
    NSString *focal = f[@"scan_focal_length"] ?: @"";

    NSString *sys = cfg(KPrompt);
    if (!sys.length) sys = kDefaultPrompt;

    NSString *user = [NSString stringWithFormat:
        @"请按契约分析这张实时取景照片，输出 1-%@ 个可执行构图方案。\n"
        @"参数：shot_type=%@, 当前倍率=%@x, 主体距离=%@m, 35mm等效焦距=%@mm",
        times, shot, zoom, dist.length ? dist : @"未知", focal.length ? focal : @"未知"];

    NSDictionary *payload = @{@"model": model,
        @"messages": @[@{@"role": @"system", @"content": sys},
                       @{@"role": @"user", @"content": @[
                           @{@"type": @"text", @"text": user},
                           @{@"type": @"image_url", @"image_url": @{@"url":
                               [NSString stringWithFormat:@"data:image/jpeg;base64,%@",
                                [img base64EncodedStringWithOptions:0]]}}]}],
        @"temperature": @0.3};

    NSString *url = [base stringByAppendingString:@"/chat/completions"];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    r.HTTPMethod = @"POST";
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [r setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    r.timeoutInterval = 90;
    r.HTTPBody = jsonData(payload);

    void (^done)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *resp, NSError *e) {
        @try {
            if (!d || e) {
                dk_log(@"compose: ✗ 网络失败 %@", e.localizedDescription);
                dk_alertText(@"AI 接口连不上",
                             [NSString stringWithFormat:@"%@\n\n请检查网络和接口地址。",
                              e.localizedDescription ?: @"未知错误"]);
                send(req, envelope, cb); return;
            }
            NSString *txt = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
            NSInteger st = [resp isKindOfClass:[NSHTTPURLResponse class]]
                         ? ((NSHTTPURLResponse *)resp).statusCode : -1;
            dk_log(@"compose: 上游 HTTP %ld 长度%lu >>> %@", (long)st,
                   (unsigned long)d.length,
                   txt.length > 400 ? [txt substringToIndex:400] : txt);
            id outer = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            NSString *content = nil;
            if ([outer isKindOfClass:[NSDictionary class]] && outer[@"choices"])
                content = outer[@"choices"][0][@"message"][@"content"];

            // 上游异常：直接报出具体原因，不做任何复用
            if (![content isKindOfClass:[NSString class]] || !content.length) {
                NSString *detail = @"";
                if ([outer isKindOfClass:[NSDictionary class]] && outer[@"error"]) {
                    id er = outer[@"error"];
                    if ([er isKindOfClass:[NSDictionary class]])
                        detail = [NSString stringWithFormat:@"%@ (code %@)",
                                  er[@"message"] ?: @"", er[@"code"] ?: @""];
                    else
                        detail = [er description];
                } else {
                    detail = txt.length ? (txt.length > 240 ? [txt substringToIndex:240] : txt)
                                        : @"响应为空";
                }
                dk_log(@"compose: ✗ 上游异常 HTTP %ld → %@", (long)st, detail);
                dk_alertText(@"AI 接口报错",
                             [NSString stringWithFormat:@"HTTP %ld\n%@\n\n请检查设置页里的接口地址和密钥。",
                              (long)st, detail]);
                send(req, envelope, cb);
                return;
            }
            NSString *json = content.length ? content : txt;
            if ([json containsString:@"```"]) {
                NSMutableString *s = [NSMutableString string];
                for (NSString *part in [json componentsSeparatedByString:@"```"]) {
                    if ([part hasPrefix:@"json"]) continue;
                    [s appendString:part];
                }
                json = s;
            }
            dk_log(@"compose: 模型原始返回(%lu字) >>> %@",
                   (unsigned long)content.length,
                   content.length > 500 ? [content substringToIndex:500] : content);

            NSRange a = [json rangeOfString:@"{"];
            NSRange b = [json rangeOfString:@"}" options:NSBackwardsSearch];
            if (a.location == NSNotFound || b.location <= a.location) {
                dk_log(@"compose: ✗ 模型没吐 JSON，回退 no_person");
                send(req, envelope, cb); return;
            }
            NSData *jd = [[json substringWithRange:NSMakeRange(a.location, b.location - a.location + 1)]
                          dataUsingEncoding:NSUTF8StringEncoding];
            NSError *jerr = nil;
            id obj = [NSJSONSerialization JSONObjectWithData:jd options:0 error:&jerr];
            if (![obj isKindOfClass:[NSDictionary class]]) {
                dk_log(@"compose: ✗ JSON 解析失败 %@", jerr.localizedDescription);
                send(req, envelope, cb); return;
            }
            NSDictionary *o = obj;
            if (!o[@"plans"] && [o[@"result"] isKindOfClass:[NSDictionary class]]) o = o[@"result"];

            NSString *decision = pickEnum(o[@"decision"], @[@"ok", @"no_person", @"need_subject_selection"], nil);
            NSArray *plans = [o[@"plans"] isKindOfClass:[NSArray class]] ? o[@"plans"] : nil;
            if (!decision) decision = plans.count ? @"ok" : @"no_person";
            if (![decision isEqualToString:@"ok"]) plans = @[];

            NSMutableArray *out = [NSMutableArray array];
            NSInteger i = 0;
            for (id p in plans) { if (i >= 3) break; [out addObject:normalizePlan(p, i, dist, zoom)]; i++; }
            if (!out.count && [decision isEqualToString:@"ok"]) decision = @"no_person";

            envelope[@"decision"] = decision;
            envelope[@"plans"] = out;

            // 只更新 CodingKeys 里真实存在的字段（其余字段客户端会忽略）
            long long nowSec = (long long)[[NSDate date] timeIntervalSince1970];
            envelope[@"iat"] = @(nowSec);
            envelope[@"exp"] = @(nowSec + 300);
            NSString *posture = @"standing";
            if (out.count) {
                NSString *pp = ((NSDictionary *)out[0])[@"pose"];
                if ([pp isKindOfClass:[NSString class]] && pp.length) posture = pp;
            }
            envelope[@"observedPosture"] = posture;

            // 若 Documents/doka_resp.json 存在，用它的字段覆盖（便于在设备上试契约）
            @try {
                NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
                NSString *op = [docs stringByAppendingPathComponent:@"doka_resp.json"];
                if ([[NSFileManager defaultManager] fileExistsAtPath:op]) {
                    NSData *od = [NSData dataWithContentsOfFile:op];
                    id ov = od ? [NSJSONSerialization JSONObjectWithData:od options:0 error:nil] : nil;
                    if ([ov isKindOfClass:[NSDictionary class]]) {
                        NSMutableDictionary *merged = [envelope mutableCopy];
                        for (NSString *k in ov) {
                            id v = ov[k];
                            if ([k isEqualToString:@"plans"] && [v isKindOfClass:[NSArray class]]) {
                                NSMutableArray *np = [NSMutableArray array];
                                NSInteger j = 0;
                                for (id one in v) { [np addObject:normalizePlan(one, j, dist, zoom)]; j++; }
                                merged[@"plans"] = np;
                            } else {
                                merged[k] = v;
                            }
                        }
                        envelope = merged;
                        dk_log(@"compose: 已用 doka_resp.json 覆盖响应（%lu 键）", (unsigned long)[(NSDictionary *)ov count]);
                    }
                }
            } @catch (NSException *ex) { dk_log(@"resp override 异常 %@", ex.reason); }

            NSInteger vv = variant();
            if (vv == 1)      envelope = [@{@"data": envelope} mutableCopy];
            else if (vv == 2) envelope = [@{@"payload": envelope} mutableCopy];
            else if (vv == 3) envelope = [@{@"code": @0, @"message": @"ok", @"data": envelope} mutableCopy];
            if (vv) dk_log(@"compose: 使用响应变体 %ld", (long)vv);

            NSData *dbg = jsonData(envelope);
            NSString *dstr = [[NSString alloc] initWithData:dbg encoding:NSUTF8StringEncoding];
            if (dstr.length > 900) dstr = [dstr substringToIndex:900];
            dk_log(@"compose: 响应体 >>> %@", dstr);
            dk_log(@"compose: ✓ decision=%@ plans=%lu（模型自报 decision=%@，plans=%lu）",
                   decision, (unsigned long)out.count,
                   o[@"decision"] ?: @"无", (unsigned long)plans.count);
            send(req, envelope, cb);
        } @catch (NSException *ex) {
            dk_log(@"compose: 异常 %@", ex.reason);
            send(req, envelope, cb);
        }
    };
    [[[NSURLSession sharedSession] dataTaskWithRequest:r completionHandler:done] resume];
}

// ================= 桩 =================
static NSDictionary *entitlementFields(void) {
    return @{@"has_plus": @YES, @"has_plus_lifetime": @NO, @"has_plus_yearly": @YES,
             @"has_pro": @YES, @"has_filter_membership": @YES, @"has_romy_lite": @YES,
             @"has_full_ai": @YES, @"entitlement_revision": @1,
             @"capabilities": @[], @"lane": @"plus",
             @"policy_id": @"bob-core-p0-v17", @"is_paid": @YES,
             @"entitlement_status": @"active", @"entitlement_source": @"local",
             @"entitlement_deadline_ms": @(4102444800000LL)};
}
static NSDictionary *vipDetail(void) {
    NSMutableDictionary *m = [entitlementFields() mutableCopy];
    [m addEntriesFromDictionary:@{
        @"packages": @[], @"benefits": @[], @"purchase_note": @"",
        @"user_agreement": @"", @"privacy_policy": @"", @"restore_purchase": @NO,
        @"remaining_count": @9999, @"remaining_compose_count": @9999,
        @"ai_compose_remaining_count": @9999,
        @"remaining_filter_count": @9999, @"ai_filter_remaining_count": @9999,
        @"usage_snapshot_valid": @YES, @"compose_snapshot_settled": @YES,
        @"membership_status_known": @YES,
        @"daily_compose_limit": @9999, @"daily_filter_limit": @9999,
        @"vip_type": @"yearly", @"vip_expired_date": @"2099-12-31T00:00:00Z"}];
    return m;
}
static id stubFor(NSString *path) {
    // /app/config_doka：FWDokaAppConfig（11 字段，宽容解码，但类型要对）
    if ([path containsString:@"config_doka"]) {
        NSDictionary *cfgb = @{
            @"show_redeem_code_entry": @YES,
            @"show_gift_card_entry": @NO,
            @"show_aliyun_on_first_ai_compose": @YES,
            @"show_complete_copywriting": @YES,
            @"ai_photographer_enabled": @YES,              // ← 摄影师入口的总开关
            @"free_ai_compose_daily_cnt": @9999,
            @"plus_ai_compose_daily_cnt": @9999,
            @"free_ai_filter_daily_cnt": @9999,
            @"plus_ai_filter_daily_cnt": @9999,
            @"ai_security_mode": @"compatibility",
            @"commercial_welcome":  @{@"enabled": @NO, @"cohort_id": @"local",
                                      @"treatment_percent": @0},
            @"commercial_purchase": @{@"enabled": @NO, @"cohort_id": @"local",
                                      @"treatment_percent": @0},
            @"retouch_showcase":    @{@"enabled": @NO, @"force_control": @NO,
                                      @"cohort_id": @"local", @"treatment_percent": @0,
                                      @"min_app_version": @"0.0.0", @"starts_at_ms": @0},
            @"retouch_styles": @{}
        };
        NSInteger cv = [[NSUserDefaults standardUserDefaults] integerForKey:@"dk_cfgvariant"];
        if ([[NSUserDefaults standardUserDefaults] boolForKey:@"dk_autocfg"]) {
            static NSInteger seq = 0;
            cv = (seq++) % 4;
            dk_log(@"cfg: 自动变体 %ld", (long)cv);
        }
        if (cv == 1) return @{@"data": cfgb};
        if (cv == 2) return @{@"code": @0, @"data": cfgb};
        if (cv == 3) return @{@"config": cfgb};
        return cfgb;
    }
    if ([path hasSuffix:@"/app/version_doka"])
        return @{@"version": @"2.2.36", @"build": @17, @"force_update": @NO, @"notice": @""};
    if ([path containsString:@"/apple/vip-detail"])
        return vipDetail();

    // ---- 安全层：超集字段，Codable 会忽略多余键 ----
    if ([path containsString:@"/security/v1/challenges"]) {
        return @{@"challenge_id": @"local-challenge",
                 @"challenge_nonce": @"local-nonce",
                 @"nonce": @"local-nonce",
                 @"challenge": @"local-challenge",
                 @"installation_id": @"local",
                 @"key_id": @"local-key",
                 @"ticket_id": @"local-ticket",
                 @"policy_id": @"bob-core-p0-v17",
                 @"proof_level": @"legacy",
                 @"proof_type": @"legacy",
                 @"issued_at_ms": @([[NSDate date] timeIntervalSince1970] * 1000),
                 @"expires_at_ms": @(([[NSDate date] timeIntervalSince1970] + 300) * 1000),
                 @"server_time_ms": @([[NSDate date] timeIntervalSince1970] * 1000),
                 @"expires_in": @300};
    }
    if ([path containsString:@"/security/v1/installations/credentials"] ||
        [path containsString:@"/security/v1/installations/attest"]) {
        return @{@"installation_id": @"local", @"key_id": @"local-key",
                 @"ticket_id": @"local-ticket", @"ticket": @"local-ticket",
                 @"verified": @YES, @"attestation": @"",
                 @"proof_level": @"legacy", @"proof_type": @"legacy",
                 @"policy_id": @"bob-core-p0-v17",
                 @"policy_versions": @[@"romy-p0-v17", @"bob-core-p0-v17"],
                 @"issued_at_ms": @([[NSDate date] timeIntervalSince1970] * 1000),
                 @"expires_at_ms": @(([[NSDate date] timeIntervalSince1970] + 86400) * 1000),
                 @"expires_in": @86400};
    }
    if ([path containsString:@"/security/v1/installations"]) {
        return @{@"installation_id": @"local", @"key_id": @"local-key",
                 @"ticket_id": @"local-ticket", @"ticket": @"local-ticket",
                 @"verified": @YES, @"legacy_device_uuid": @"local-legacy-uuid",
                 @"is_legacy": @YES, @"proof_level": @"legacy",
                 @"policy_id": @"bob-core-p0-v17",
                 @"policy_versions": @[@"romy-p0-v17", @"bob-core-p0-v17"],
                 @"issued_at_ms": @([[NSDate date] timeIntervalSince1970] * 1000),
                 @"expires_at_ms": @(([[NSDate date] timeIntervalSince1970] + 86400) * 1000),
                 @"expires_in": @86400};
    }
    if ([path containsString:@"/security/v1/sessions"]) {
        NSMutableDictionary *m = [entitlementFields() mutableCopy];
        [m addEntriesFromDictionary:@{
            @"session_id": @"local-session", @"ticket": @"local-ticket",
            @"ticket_id": @"local-ticket", @"installation_id": @"local",
            @"proof_level": @"legacy", @"policy_id": @"bob-core-p0-v17",
            @"expires_at_ms": @(([[NSDate date] timeIntervalSince1970] + 86400) * 1000),
            @"server_time_ms": @([[NSDate date] timeIntervalSince1970] * 1000),
            @"expires_in": @86400,
            @"user": @{@"id": @"local", @"nickname": @"本地用户", @"vip": @YES,
                       @"retouch_balance": @9999, @"avatar": @""}}];
        return m;
    }
    if ([path containsString:@"/security/v1/entitlements/restore"]) {
        NSMutableDictionary *m = [entitlementFields() mutableCopy];
        m[@"vip"] = @YES;
        m[@"entitlements"] = @[@{@"product_id": @"vip_yearly", @"active": @YES,
                                 @"expires_at": @"2099-12-31T00:00:00Z"}];
        return m;
    }
    if ([path containsString:@"/retouch/"])
        return @{@"balance": @9999, @"status": @"ok", @"available_credits": @9999};
    if ([path containsString:@"/security/v1/identity/refresh"])
        return @{@"ticket": @"local-ticket", @"ticket_id": @"local-ticket",
                 @"proof_level": @"legacy",
                 @"expires_at_ms": @(([[NSDate date] timeIntervalSince1970] + 86400) * 1000),
                 @"expires_in": @86400};
    if ([path containsString:@"/user_agreement"])
        return @{@"show": @NO, @"url": @""};
    if ([path containsString:@"/security/v1/invitations/config"])
        return @{@"enabled": @NO, @"reward": @0};
    if ([path containsString:@"/security/v1/purchase"])
        return @{@"status": @"ok", @"vip": @YES, @"purchase_status": @"succeeded"};
    if ([path containsString:@"/apple/check-subscription-status"])
        return @{@"vip": @YES, @"active": @YES, @"product_id": @"vip_yearly"};
    if ([path containsString:@"/apple/validate-receipt"])
        return @{@"status": @"ok", @"vip": @YES, @"valid": @YES};
    return @{@"code": @0, @"message": @"ok", @"status": @"ok"};
}

static NSData *dk_readBody(NSURLRequest *req) {
    if (req.HTTPBody) return req.HTTPBody;
    NSInputStream *st = req.HTTPBodyStream;
    if (!st) return nil;
    @try {
        [st open];
        NSMutableData *buf = [NSMutableData data];
        uint8_t tmp[8192]; NSInteger n;
        while ((n = [st read:tmp maxLength:sizeof(tmp)]) > 0) [buf appendBytes:tmp length:n];
        [st close];
        return buf;
    } @catch (__unused NSException *e) { return nil; }
}

// ================= 拦截器 =================
@interface DokaProtocol : NSURLProtocol
+ (void)prependToConfig:(NSURLSessionConfiguration *)c;
@end

@implementation DokaProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)r { return isMine(r); }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r { return r; }
- (void)stopLoading { }

// 把拦截器塞进配置对象（公开属性，不碰任何私有 ivar）
+ (void)prependToConfig:(NSURLSessionConfiguration *)c {
    if (!c) return;
    @try {
        NSArray *a = c.protocolClasses;
        if ([a containsObject:self]) return;
        NSMutableArray *m = a ? [a mutableCopy] : [NSMutableArray array];
        if (!m) return;
        [m insertObject:self atIndex:0];
        c.protocolClasses = m;
    } @catch (__unused NSException *e) { }
}

- (void)startLoading {
    @try {
        NSURLRequest *req = self.request;
        NSString *path = req.URL.path ?: @"";
        dk_log(@"hit %@ %@", req.HTTPMethod, path);

        __weak typeof(self) weakSelf = self;
        void (^cb)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *resp, NSError *e) {
            @try {
                id<NSURLProtocolClient> c = weakSelf.client;
                if (!c) return;
                if (e) { [c URLProtocol:weakSelf didFailWithError:e]; return; }
                [c URLProtocol:weakSelf didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
                if (d.length) [c URLProtocol:weakSelf didLoadData:d];
                [c URLProtocolDidFinishLoading:weakSelf];
            } @catch (__unused NSException *ex) { }
        };

        // 配额代理：转发到真服务器，拿到响应后改配额
        BOOL isV2 = [path containsString:@"/ai_camera/v2"];
        BOOL isVipDetail = [path containsString:@"/apple/vip-detail"];
        // 实验：服务端 429 时，我们直接把状态改成 200 并返回自己的方案
        if (isV2 && [[NSUserDefaults standardUserDefaults] boolForKey:@"dk_v2_fake200"]) {
            dk_log(@"[V2] 本地伪造 200（跳过服务器）");
            handleCompose(req, cb);
            return;
        }
        if ([[NSUserDefaults standardUserDefaults] boolForKey:@"dk_quota_proxy"]
            && (isV2 || isVipDetail)) {
            dk_log(@"[PROXY] 透传 %@ %@", req.HTTPMethod, req.URL.absoluteString);
            NSMutableURLRequest *fwd = [req mutableCopy];
            NSData *body = dk_readBody(req);
            if (body.length) [fwd setHTTPBody:body];
            fwd.HTTPBodyStream = nil;
            fwd.timeoutInterval = 120;
            [NSURLProtocol setProperty:@YES forKey:@"dk_passthrough" inRequest:fwd];
            NSURLSessionDataTask *task =
                [[NSURLSession sharedSession] dataTaskWithRequest:fwd
                    completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
                @try {
                    if (e || !resp) {
                        dk_log(@"[PROXY] 转发失败 %@", e.localizedDescription);
                        cb(nil, resp, e ?: [NSError errorWithDomain:@"dk" code:-1 userInfo:nil]);
                        return;
                    }
                    NSHTTPURLResponse *hr = (NSHTTPURLResponse *)resp;
                    dk_log(@"[PROXY] 服务器 %ld 长度 %lu 头: %@",
                           (long)hr.statusCode, (unsigned long)d.length, hr.allHeaderFields);
                    if (hr.statusCode == 429 && d.length) {
                        dk_log(@"[PROXY] 429 响应体 >>> %@",
                               [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]);
                    }
                    NSMutableDictionary *h = [hr.allHeaderFields mutableCopy];
                    NSString *cap = [[NSUserDefaults standardUserDefaults] stringForKey:@"dk_quota_cap_str"];
                    if (!cap.length) cap = @"3";
                    // 把剩余次数改成 cap
                    h[@"X-Doka-Free-Compose-Remaining"] = cap;
                    if (!h[@"X-Doka-Free-Compose-Ledger"]) h[@"X-Doka-Free-Compose-Ledger"] = @"local";
                    if (!h[@"X-Doka-Free-Compose-Reset-At"]) {
                        h[@"X-Doka-Free-Compose-Reset-At"] =
                            [NSString stringWithFormat:@"%.0f", [[NSDate date] timeIntervalSince1970] + 86400];
                    }
                    NSData *outData = d;
                    if (isVipDetail && d.length) {
                        @try {
                            id jo = [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:nil];
                            if ([jo isKindOfClass:[NSMutableDictionary class]]) {
                                NSMutableDictionary *m = jo;
                                NSMutableDictionary *target = m;
                                if ([m[@"data"] isKindOfClass:[NSMutableDictionary class]]) target = m[@"data"];
                                NSArray *bumpKeys = @[@"remaining_compose_count", @"ai_compose_remaining_count",
                                                      @"remaining_count", @"remaining_filter_count",
                                                      @"ai_filter_remaining_count", @"daily_compose_limit",
                                                      @"daily_filter_limit"];
                                for (NSString *k in bumpKeys) {
                                    if (target[k]) target[k] = @9999;
                                    else if (m[k]) m[k] = @9999;
                                }
                                for (NSString *k in @[@"usage_snapshot_valid", @"compose_snapshot_settled",
                                                      @"membership_status_known"]) {
                                    if (target[k]) target[k] = @YES; else if (m[k]) m[k] = @YES;
                                }
                                NSData *nd = [NSJSONSerialization dataWithJSONObject:m options:0 error:nil];
                                if (nd) { outData = nd; h[@"Content-Length"] = [NSString stringWithFormat:@"%lu", (unsigned long)nd.length]; }
                                dk_log(@"[PROXY] vip-detail 已改写配额字段");
                            }
                        } @catch (NSException *ex) { dk_log(@"[PROXY] vip-detail 改写异常 %@", ex.reason); }
                    }
                    NSHTTPURLResponse *mod = [[NSHTTPURLResponse alloc] initWithURL:hr.URL
                        statusCode:hr.statusCode HTTPVersion:@"HTTP/1.1" headerFields:h];
                    dk_log(@"[PROXY] 已改写 remaining=%@", cap);
                    cb(outData, mod, nil);
                } @catch (NSException *ex) { dk_log(@"[PROXY] 异常 %@", ex.reason); }
            }];
            [task resume];
            return;
        }

        if ([path containsString:@"failure-reports"] || [path containsString:@"paywall-events"]) {
            NSData *b = dk_readBody(req);
            NSString *t = [[NSString alloc] initWithData:b encoding:NSUTF8StringEncoding] ?: @"";
            if (t.length > 1200) t = [t substringToIndex:1200];
            dk_log(@"!!! 上报 %@ (%luB) >>> %@", path, (unsigned long)b.length, t);
            send(req, @{@"status": @"ok", @"code": @0}, cb);
            return;
        }

        if ([path isEqualToString:kRefPath]) {
            NSData *img = getRefImage();
            if (!img.length) img = [@"none" dataUsingEncoding:NSUTF8StringEncoding];
            cb(img, resp200(req, @"image/jpeg"), nil);
            return;
        }
        if ([path containsString:@"/ai_camera/"]) {
            if ([path containsString:@"/bob/v1/rank"]) {
                send(req, @{@"ranking": @[], @"best": @""}, cb);
                return;
            }
            if ([path containsString:@"/ai_photo/v2/tasks"]) {
                send(req, @{@"task_id": [[NSUUID UUID] UUIDString], @"status": @"succeeded",
                            @"progress": @1.0, @"images": @[], @"image_url": @"",
                            @"result_url": @"", @"balance": @9999}, cb);
                return;
            }
            if ([path containsString:@"/persona/"]) {
                send(req, @{@"code": @0, @"status": @"ok"}, cb);
                return;
            }
            // /ai_camera/v2：模式 0=426 secure_client_required（门禁唯一通过条件）
            //               模式 1=200 空 JSON {}（用于暴露客户端期望的响应类型）
            if ([path hasSuffix:@"/v2"] || [path containsString:@"/ai_camera/v2"]) {
                NSData *rb = dk_readBody(req);
                dk_log(@"[V2] 请求体 %luB", (unsigned long)rb.length);
                // 解析 multipart 文本字段（图片部分是二进制，跳过）
                @try {
                    NSDictionary *ff = parseMultipart(rb, req.allHTTPHeaderFields[@"Content-Type"]);
                    if (ff) {
                        NSMutableArray *kv = [NSMutableArray array];
                        for (NSString *k in ff) {
                            if ([k isEqualToString:@"__image"]) continue;
                            id v = ff[k];
                            NSString *sv = [v isKindOfClass:[NSString class]] ? v : [v description];
                            if (sv.length > 90) sv = [sv substringToIndex:90];
                            [kv addObject:[NSString stringWithFormat:@"%@=%@", k, sv]];
                        }
                        dk_log(@"[V2] 字段(%lu) >>> %@",
                               (unsigned long)ff.count, [kv componentsJoinedByString:@" | "]);
                    } else {
                        dk_log(@"[V2] multipart 解析失败");
                    }
                } @catch (NSException *e) { dk_log(@"[V2] 解析异常 %@", e.reason); }
                NSInteger vm = [[NSUserDefaults standardUserDefaults] integerForKey:@"dk_v2mode"];
                dk_log(@"[V2] 响应模式 = %ld", (long)vm);
                if (vm == 1) sendEmpty(req, cb);
                else         send426(req, cb);
                return;
            }

            // 其余 ai_camera/* 一律当构图处理，并把原始请求打出来
            dk_log(@"=== COMPOSE REQ url=%@", req.URL.absoluteString);
            dk_log(@"    headers=%@", req.allHTTPHeaderFields);
            dk_log(@"    bodyLen=%lu ct=%@", (unsigned long)req.HTTPBody.length,
                   req.allHTTPHeaderFields[@"Content-Type"]);
            dispatch_async(dispatch_get_global_queue(0, 0), ^{ handleCompose(req, cb); });
            return;
        }
        send(req, stubFor(path), cb);
    } @catch (NSException *ex) {
        dk_log(@"protocol 异常 %@", ex.reason);
    }
}
@end

// ================= 拦截增强 hook（开关控制，分步安装） =================
static void dk_swz(Class cls, SEL orig, SEL repl, BOOL clsMethod) {
    @try {
        Class target = clsMethod ? object_getClass(cls) : cls;
        const char *cn = class_getName(target);
        if (cn && cn[0] == '_' && cn[1] == 'T' && cn[2] == 't') {
            dk_log(@"swz 跳过 Swift 类 %s", cn);
            return;
        }
        Method m1 = clsMethod ? class_getClassMethod(cls, orig) : class_getInstanceMethod(cls, orig);
        Method m2 = clsMethod ? class_getClassMethod(cls, repl) : class_getInstanceMethod(cls, repl);
        if (!m1 || !m2 || m1 == m2) { dk_log(@"swz 缺方法 %s", sel_getName(orig)); return; }
        unsigned int cnt = 0;
        Method *list = class_copyMethodList(target, &cnt);
        BOOL direct = NO;
        for (unsigned int i = 0; i < cnt; i++) {
            if (method_getName(list[i]) == orig) { direct = YES; break; }
        }
        free(list);
        if (!direct) { dk_log(@"swz 跳过(继承) %s", sel_getName(orig)); return; }
        method_exchangeImplementations(class_getInstanceMethod(target, orig),
                                       class_getInstanceMethod(target, repl));
        dk_log(@"swz 安装 %s", sel_getName(orig));
    } @catch (NSException *ex) {
        dk_log(@"swz 异常 %s: %@", sel_getName(orig), ex.reason);
    }
}

// 全量请求日志：抓 App 在构图之后到底还请求了什么
@interface NSURLSession (DokaLog) @end
@implementation NSURLSession (DokaLog)
- (NSURLSessionDataTask *)dk_dataTaskWithRequest:(NSURLRequest *)req
                               completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))h {
    @try {
        NSString *u = req.URL.absoluteString ?: @"";
        if (u.length > 220) u = [u substringToIndex:220];
        dk_log(@"[NET] %@ %@", req.HTTPMethod, u);
    } @catch (__unused NSException *e) { }
    return [self dk_dataTaskWithRequest:req completionHandler:h];
}
@end

@interface NSURLSessionConfiguration (DokaFix) @end
@implementation NSURLSessionConfiguration (DokaFix)
+ (NSURLSessionConfiguration *)dk_defaultSessionConfiguration {
    gStep = 22;
    @try {
        NSURLSessionConfiguration *c = [self dk_defaultSessionConfiguration];
        [DokaProtocol prependToConfig:c];
        return c;
    } @finally { gStep = 10; }
}
+ (NSURLSessionConfiguration *)dk_ephemeralSessionConfiguration {
    gStep = 22;
    @try {
        NSURLSessionConfiguration *c = [self dk_ephemeralSessionConfiguration];
        [DokaProtocol prependToConfig:c];
        return c;
    } @finally { gStep = 10; }
}
- (NSArray *)dk_protocolClasses {
    gStep = 21;
    @try {
        NSArray *a = [self dk_protocolClasses];
        Class pc = [DokaProtocol class];
        if (![a isKindOfClass:[NSArray class]]) return a;
        for (id c in a) if (c == pc) return a;
        NSMutableArray *m = [a mutableCopy];
        if (!m) return a;
        [m insertObject:pc atIndex:0];
        return m;
    } @finally { gStep = 10; }
}
@end

@interface WKWebView (DokaFix) @end
@implementation WKWebView (DokaFix)
- (WKNavigation *)dk_loadRequest:(NSURLRequest *)req {
    gStep = 23;
    @try {
        NSString *path = req.URL.path ?: @"";
        if (isMine(req) && [path containsString:@"/web/"]) {
            dk_log(@"web 本地渲染 %@", path);
            BOOL privacy = [path containsString:@"privacy_policy"];
            NSString *title = privacy ? @"隐私政策" : @"用户协议";
            NSString *html = [NSString stringWithFormat:
                @"<html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
                "<style>body{font-family:-apple-system;padding:20px;line-height:1.7;color:#222}"
                "h1{font-size:20px}small{color:#888}</style></head><body>"
                "<h1>%@</h1><p>本应用为个人自用离线版本，不向任何第三方服务器上传数据。</p>"
                "<p>相机、相册与滤镜处理全部在本机完成。AI 构图由你自行配置的模型接口提供，"
                "请求只发送到你填写的地址。</p>"
                "<p>本机不收集设备标识、位置信息或使用行为。</p>"
                "<small>Doka 2.2.36 · 离线版</small></body></html>", title];
            [self loadHTMLString:html baseURL:req.URL];
            return nil;
        }
    } @catch (__unused NSException *ex) { }
    WKNavigation *n = [self dk_loadRequest:req];
    gStep = 10;
    return n;
}
@end

static void dk_installNetHooks(void) {
    // step 2: getter（只读路径，最安全）
    gStep = 2;
    dk_log(@"安装 step2: protocolClasses getter");
    dk_swz([NSURLSessionConfiguration class], @selector(protocolClasses),
           @selector(dk_protocolClasses), NO);

    // step 3: 配置工厂（创建时把拦截器塞进去）
    gStep = 3;
    dk_log(@"安装 step3: config 工厂方法");
    dk_swz([NSURLSessionConfiguration class], @selector(defaultSessionConfiguration),
           @selector(dk_defaultSessionConfiguration), YES);
    dk_swz([NSURLSessionConfiguration class], @selector(ephemeralSessionConfiguration),
           @selector(dk_ephemeralSessionConfiguration), YES);

    // step 5: 关闭 App Attest（重签包拿不到 devicecheck 权限，必然失败）
    gStep = 5;
    dk_log(@"安装 step5: DCAppAttestService.isSupported -> NO");
    @try {
        Class dc = objc_getClass("DCAppAttestService");
        Class fake = objc_getClass("DokaFakeAttest");
        if (dc && fake) {
            Method src = class_getClassMethod(fake, @selector(isSupported));
            Method dst = class_getClassMethod(dc, @selector(isSupported));
            if (src && dst) {
                method_exchangeImplementations(src, dst);
                dk_log(@"swz 安装 DCAppAttestService.isSupported");
                // 实例方法：只观测，不改行为
                const char *ms[] = {"generateKeyWithCompletionHandler:",
                                    "attestKey:clientDataHash:completionHandler:",
                                    "generateAssertion:completionHandler:"};
                const char *rs[] = {"dk_generateKeyWithCompletionHandler:",
                                    "dk_attestKey:clientDataHash:completionHandler:",
                                    "dk_generateAssertion:completionHandler:"};
                for (int i = 0; i < 3; i++) {
                    SEL a = sel_registerName(ms[i]);
                    SEL b = sel_registerName(rs[i]);
                    Method m1 = class_getInstanceMethod(dc, a);
                    Method m2 = class_getInstanceMethod(dc, b);
                    if (m1 && m2) {
                        method_exchangeImplementations(m1, m2);
                        dk_log(@"swz 观测 %s", ms[i]);
                    } else {
                        dk_log(@"未找到 %s", ms[i]);
                    }
                }
            } else {
                dk_log(@"DCAppAttestService.isSupported 未找到");
            }
        } else {
            dk_log(@"DCAppAttestService 类不存在");
        }
    } @catch (NSException *ex) { dk_log(@"attest swz 异常 %@", ex.reason); }

    // step 6: 静音 StoreKit
    gStep = 6;
    @try {
        Class sk = objc_getClass("SKPaymentQueue");
        Class fs = objc_getClass("DokaFakeStoreKit");
        if (sk && fs) {
            Method a = class_getClassMethod(sk, @selector(canMakePayments));
            Method b = class_getClassMethod(fs, @selector(canMakePayments));
            if (a && b) { method_exchangeImplementations(a, b); dk_log(@"swz 静音 canMakePayments"); }
            Method c = class_getInstanceMethod(sk, @selector(addPayment:));
            Method d = class_getInstanceMethod(fs, @selector(addPayment:));
            if (c && d) { method_exchangeImplementations(c, d); dk_log(@"swz 静音 addPayment"); }
            Method e = class_getInstanceMethod(sk, @selector(restoreCompletedTransactions));
            Method g = class_getInstanceMethod(fs, @selector(restoreCompletedTransactions));
            if (e && g) { method_exchangeImplementations(e, g); dk_log(@"swz 静音 restore"); }
        } else {
            dk_log(@"SKPaymentQueue 未找到");
        }
    } @catch (NSException *ex) { dk_log(@"storekit 异常 %@", ex.reason); }

    // step 7: 全量请求日志
    gStep = 7;
    @try {
        Method m1 = class_getInstanceMethod([NSURLSession class], @selector(dataTaskWithRequest:completionHandler:));
        Method m2 = class_getInstanceMethod([NSURLSession class], @selector(dk_dataTaskWithRequest:completionHandler:));
        if (m1 && m2) { method_exchangeImplementations(m1, m2); dk_log(@"swz 安装 全量请求日志"); }
        else dk_log(@"全量请求日志 hook 未找到");
    } @catch (NSException *ex) { dk_log(@"net log 异常 %@", ex.reason); }

    // step 4: WKWebView（协议页本地渲染）
    gStep = 4;
    dk_log(@"安装 step4: WKWebView loadRequest");
    dk_swz([WKWebView class], @selector(loadRequest:), @selector(dk_loadRequest:), NO);

    gStep = 10;
    dk_log(@"拦截增强安装完成");
}

// ================= 「我的」页入口（轮询，零 swizzle） =================
@interface DokaProxy : NSObject
+ (instancetype)shared;
- (void)openSettings;
- (void)onThreeFingerTap:(UIGestureRecognizer *)g;
- (void)onPanPill:(UIPanGestureRecognizer *)g;
@end

static char kEntryKey;
static UIButton *gPill = nil;
static BOOL gGestureInstalled = NO;
static NSString *const KPillHidden = @"dk_pill_hidden";

static BOOL pillHidden(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:KPillHidden];
}

static UIWindow *dk_keyWindow(void) {
    UIWindow *fallback = nil;
    @try {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)s).windows) {
                if (!fallback) fallback = w;
                if (w.isKeyWindow) return w;
            }
        }
    } @catch (__unused NSException *e) { }
    return fallback;
}

static UIViewController *dk_topVC(void) {
    UIViewController *vc = nil;
    @try {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)s).windows)
                if (w.isKeyWindow) { vc = w.rootViewController; break; }
        }
        while (vc.presentedViewController) vc = vc.presentedViewController;
    } @catch (__unused NSException *e) { }
    return vc;
}

// 配置不全时明确告诉用户缺什么（而不是静默返回 no_person）
static void dk_alertText(NSString *title, NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            UIViewController *vc = dk_topVC();
            if (!vc || [vc isKindOfClass:[UIAlertController class]]) return;
            UIAlertController *a = [UIAlertController alertControllerWithTitle:title
                message:msg preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"好"
                                                  style:UIAlertActionStyleCancel handler:nil]];
            [vc presentViewController:a animated:YES completion:nil];
        } @catch (__unused NSException *e) { }
    });
}

static void dk_alertMissing(NSString *missing) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            UIViewController *vc = dk_topVC();
            if (!vc) return;
            if ([vc isKindOfClass:[UIAlertController class]]) return;
            UIAlertController *a = [UIAlertController
                alertControllerWithTitle:@"AI 模型还没配好"
                message:[NSString stringWithFormat:@"缺少：%@\n\n点「去设置」填写后重新拍一次。", missing]
                preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"去设置"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *x) {
                [[DokaProxy shared] openSettings];
            }]];
            [a addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
            [vc presentViewController:a animated:YES completion:nil];
        } @catch (__unused NSException *e) { }
    });
}

static void dk_installPill(void) {
    UIWindow *w = dk_keyWindow();
    if (!w) return;

    if (!gGestureInstalled) {
        UITapGestureRecognizer *g = [[UITapGestureRecognizer alloc]
            initWithTarget:[DokaProxy shared] action:@selector(onThreeFingerTap:)];
        g.numberOfTapsRequired = 3;
        g.numberOfTouchesRequired = 3;
        g.cancelsTouchesInView = NO;
        [w addGestureRecognizer:g];
        gGestureInstalled = YES;
        dk_log(@"三指三击手势已安装");
    }

    if (!gPill) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:@"AI" forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        b.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.layer.cornerRadius = 20;
        b.frame = CGRectMake(w.bounds.size.width - 58, 64, 42, 42);
        b.alpha = 0.8;
        [b addTarget:[DokaProxy shared] action:@selector(openSettings)
            forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:[DokaProxy shared] action:@selector(onPanPill:)];
        [b addGestureRecognizer:pan];
        gPill = b;
    }
    gPill.hidden = pillHidden();
    if (gPill.superview != w) {
        [w addSubview:gPill];
        dk_log(@"悬浮入口已挂载到窗口");
    }
    [w bringSubviewToFront:gPill];
}

static void dk_pollUI(int ticks) {
    @try {
        if (gStep < 20) gStep = 20;
        dk_installPill();
    } @catch (__unused NSException *e) { }
    if (ticks < 2400) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ dk_pollUI(ticks + 1); });
    }
}

// ================= 模型列表抽屉 =================
@interface DokaModelSheet : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) NSArray<NSString *> *models;
@property (nonatomic, copy) void (^onPick)(NSString *);
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UIActivityIndicatorView *spin;
@end

@implementation DokaModelSheet
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    UILabel *title = [[UILabel alloc] init];
    title.text = @"选择模型";
    title.font = [UIFont boldSystemFontOfSize:17];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:title];

    UIButton *refresh = [UIButton buttonWithType:UIButtonTypeSystem];
    [refresh setTitle:@"刷新" forState:UIControlStateNormal];
    refresh.translatesAutoresizingMaskIntoConstraints = NO;
    [refresh addTarget:self action:@selector(reload) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:refresh];

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];

    self.spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spin.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.spin];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],
        [title.topAnchor constraintEqualToAnchor:g.topAnchor constant:16],
        [refresh.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],
        [refresh.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [self.table.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12],
        [self.table.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:g.bottomAnchor],
        [self.spin.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.spin.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
    ]];
    if (!self.models.count) [self reload];
}

- (void)reload {
    [self.spin startAnimating];
    NSString *base = cfg(KBase), *key = cfg(KKey);
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[base stringByAppendingString:@"/models"]]];
    [r setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    r.timeoutInterval = 20;
    void (^done)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *resp, NSError *e) {
        NSMutableArray *ids = [NSMutableArray array];
        if (d) {
            id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            id list = obj[@"data"] ?: obj[@"models"] ?: obj;
            if ([list isKindOfClass:[NSArray class]]) {
                for (id m in list) {
                    NSString *s = [m isKindOfClass:[NSString class]] ? m : (m[@"id"] ?: m[@"name"]);
                    if ([s isKindOfClass:[NSString class]] && s.length) [ids addObject:s];
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.spin stopAnimating];
            self.models = ids;
            [self.table reloadData];
            if (!ids.count) {
                UIAlertController *a = [UIAlertController alertControllerWithTitle:@"获取失败"
                    message:(e ? e.localizedDescription : @"检查接口地址 / Key，或手动填写模型名")
                    preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:a animated:YES completion:nil];
            }
        });
    };
    [[[NSURLSession sharedSession] dataTaskWithRequest:r completionHandler:done] resume];
}

- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return self.models.count; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"m"];
    c.textLabel.text = self.models[ip.row];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    if (self.onPick) self.onPick(self.models[ip.row]);
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

// ================= 设置页 =================

// ================= 本地构图引擎激活（task-4 逆向成果） =================
// 云端路线要过 RomyServerPlanVerifier 的摘要绑定校验；本地路线完全不走网络。
// 开关被编译期钉死在 cloud（4 处 strb wzr 全写 0），只能运行时改内存。

#define DK_VM_SCAN_FN            0x10081c7c8ULL
#define DK_VM_OFF_MODE           0x1015b68b8ULL
#define DK_VM_OFF_PENDING_INTENT 0x1015b6868ULL
#define DK_VM_OFF_PHOTO_MODE     0x1015b61b8ULL
#define DK_VM_OFF_PENDING_SCAN   0x1015b6818ULL
#define DK_VM_OFF_TABBAR_CAMCTRL 0x1015a0a88ULL
#define DK_ZZCAMERA_IVARSIZE     10040

static void *dk_scan_fn = NULL;
static __weak id dk_zzcamera_ref = nil;   // ARC 弱引用：控制器释放后自动置 nil

static inline intptr_t dk_slide(void) {
    return (intptr_t)_dyld_get_image_vmaddr_slide(0);
}

static int32_t dk_field_offset(uint64_t vmad, uint32_t sizeHint) {
    int32_t off = *(const volatile int32_t *)(dk_slide() + (intptr_t)vmad);
    if (off <= 0 || off >= (int32_t)sizeHint) {
        dk_log(@"[LOCAL] offset global 0x%llx = %d (invalid)", vmad, off);
        return -1;
    }
    return off;
}
static inline uint8_t dk_rd8(void *b, int32_t o) { return ((const uint8_t *)b)[o]; }
static inline void    dk_wr8(void *b, int32_t o, uint8_t v) { ((uint8_t *)b)[o] = v; }

static BOOL dk_is_zzcamera(void *p) {
    if (!p) return NO;
    if (((uintptr_t)p & 0x7) != 0) return NO;
    if ((uintptr_t)p < 0x100000000ULL) return NO;
    Class cls = object_getClass((__bridge id)p);
    if (!cls) return NO;
    const char *n = class_getName(cls);
    return (n && strcmp(n, "_TtC6Follow18ZZCameraController") == 0);
}

// 捕获实例：swizzle -[ZZCameraController viewDidLoad]
static void (*dk_orig_vdl)(id, SEL) = NULL;
static void dk_repl_vdl(id self, SEL _cmd) {
    if (!dk_zzcamera_ref) {
        dk_zzcamera_ref = self;
        dk_log(@"[LOCAL] 捕获 ZZCameraController %p", (__bridge void *)self);
    }
    if (dk_orig_vdl) dk_orig_vdl(self, _cmd);
}

static BOOL dk_install_camera_capture(void) {
    @try {
        Class cls = NSClassFromString(@"_TtC6Follow18ZZCameraController");
        if (!cls) { dk_log(@"[LOCAL] ZZCameraController 类不存在"); return NO; }
        Method m = class_getInstanceMethod(cls, @selector(viewDidLoad));
        if (!m) { dk_log(@"[LOCAL] viewDidLoad 不存在"); return NO; }
        // 安全：只在本类自己实现了 viewDidLoad 时才 patch，避免污染 UIViewController
        unsigned int cnt = 0;
        Method *list = class_copyMethodList(cls, &cnt);
        BOOL own = NO;
        for (unsigned int i = 0; i < cnt; i++)
            if (method_getName(list[i]) == @selector(viewDidLoad)) { own = YES; break; }
        free(list);
        if (!own) { dk_log(@"[LOCAL] viewDidLoad 是继承的，跳过 swizzle"); return NO; }
        dk_orig_vdl = (void (*)(id, SEL))method_getImplementation(m);
        method_setImplementation(m, (IMP)dk_repl_vdl);
        dk_log(@"[LOCAL] viewDidLoad swizzle ok, orig=%p", dk_orig_vdl);
        return YES;
    } @catch (NSException *e) { dk_log(@"[LOCAL] capture 异常 %@", e.reason); return NO; }
}

static void *dk_camera_controller(void) {
    __block void *found = NULL;
    if ([NSThread isMainThread]) {
        id w = dk_zzcamera_ref;                    // 读弱引用，已释放则为 nil
        if (w && dk_is_zzcamera((__bridge void *)w)) return (__bridge void *)w;
    } else {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_main_queue(), ^{
            dispatch_semaphore_signal(sem);
        });
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    }
    // 兜底：从 tab bar 的 cameraController ivar 找
    @try {
        UIWindow *kw = nil;
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) if (w.isKeyWindow) { kw = w; break; }
            if (kw) break;
        }
        if (!kw) return NULL;
        int32_t camOff = dk_field_offset(DK_VM_OFF_TABBAR_CAMCTRL, 0x1000);
        NSMutableArray *q = [NSMutableArray array];
        if (kw.rootViewController) [q addObject:kw.rootViewController];
        while (q.count) {
            UIViewController *vc = q.firstObject; [q removeObjectAtIndex:0];
            if (dk_is_zzcamera((__bridge void *)vc)) return (__bridge void *)vc;
            if (camOff > 0) {
                void *c = *(void **)((char *)(__bridge void *)vc + camOff);
                if (dk_is_zzcamera(c)) return c;
            }
            for (UIViewController *ch in vc.childViewControllers) [q addObject:ch];
            if (vc.presentedViewController) [q addObject:vc.presentedViewController];
        }
    } @catch (NSException *e) { dk_log(@"[LOCAL] BFS 异常 %@", e.reason); }
    return found;
}

// self 在 x20（Swift swiftself），参数在 w0
static void dk_call_scan(void *self, int32_t arg) {
    register void *x20v __asm__("x20") = self;
    register int32_t x0v __asm__("x0") = arg;
    register void *x8v __asm__("x8") = dk_scan_fn;
    __asm__ volatile("blr x8"
        : "+r"(x0v)
        : "r"(x20v), "r"(x8v)
        : "x1","x2","x3","x4","x5","x6","x7","x9","x10","x11","x12","x13","x14",
          "x15","x16","x17","x18","x19","x21","x22","x23","x24","x25","x26","x27",
          "x28","x29","x30","memory","cc");
}

static BOOL dk_install_scan_fn(void) {
    void *fn = (void *)(dk_slide() + (intptr_t)DK_VM_SCAN_FN);
    uint32_t first = *(const volatile uint32_t *)fn;
    if (first == 0) { dk_log(@"[LOCAL] scan fn @%p 疑似空", fn); return NO; }
    dk_scan_fn = fn;
    dk_log(@"[LOCAL] scan fn @%p (0x%08x)", fn, first);
    return YES;
}

// 依据 local-runtime 结论：
//  - 不强写 isAiPhotoMode（150 处读取，会让 UI 错乱）
//  - 不自己调 startAIComposeScan（self 在 x20，风险高）
//  - 只持续把 activeAIComposeEngineMode 置 1，用户点「AI 优化」按钮时自然走 local 分支
static BOOL dk_tryLocalEngine(void) {
    @try {
        void *ctrl = dk_camera_controller();
        if (!ctrl) return NO;
        size_t isz = class_getInstanceSize(object_getClass((__bridge id)ctrl));

        int32_t oMode = dk_field_offset(DK_VM_OFF_MODE, (uint32_t)isz);
        int32_t oInt  = dk_field_offset(DK_VM_OFF_PENDING_INTENT, (uint32_t)isz);
        if (oMode < 0 || oInt < 0) return NO;

        uint8_t before = dk_rd8(ctrl, oMode);
        if (before != 1) {
            dk_wr8(ctrl, oMode, 1);
            dk_log(@"[LOCAL] mode %u -> 1（用户点「AI 优化」即走本地分支）", before);
        }
        if (dk_rd8(ctrl, oInt) != 1) dk_wr8(ctrl, oInt, 1);
        return YES;
    } @catch (NSException *e) {
        dk_log(@"[LOCAL] 异常 %@", e.reason);
        return NO;
    }
}

static void dk_localTick(int n) {
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"dk_local_engine"]) return;
    dispatch_async(dispatch_get_main_queue(), ^{ dk_tryLocalEngine(); });
    // handleExposurePan: 会把 mode 清回 0，所以每 0.5 秒维持一次
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ dk_localTick(n + 1); });
}


// ================= 配额自动重置（真机实验用） =================
// 三个键：VipManager.freeAIComposeCount / freeAIComposeBalances.v3 / freeAIComposeExhaustedRecords.v2
static NSString *const kQCount = @"VipManager.freeAIComposeCount";
static NSString *const kQBal   = @"VipManager.freeAIComposeBalances.v3";
static NSString *const kQExh   = @"VipManager.freeAIComposeExhaustedRecords.v2";

static void dk_dumpQuota(const char *tag) {
    @try {
        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        id c = [u objectForKey:kQCount];
        id b = [u objectForKey:kQBal];
        id e = [u objectForKey:kQExh];
        dk_log(@"[Q] %s count=%@(%@) bal=%@(%@) exh=%@(%@)", tag,
               c ?: @"nil", c ? NSStringFromClass([c class]) : @"-",
               b ? @"…" : @"nil", b ? NSStringFromClass([b class]) : @"-",
               e ? @"…" : @"nil", e ? NSStringFromClass([e class]) : @"-");
        if (b) {
            NSString *bs = [b isKindOfClass:[NSString class]] ? b
                         : ([[NSString alloc] initWithData:b encoding:NSUTF8StringEncoding] ?: [b description]);
            if (bs.length > 500) bs = [bs substringToIndex:500];
            dk_log(@"[Q] %s bal内容 >>> %@", tag, bs);
        }
        if (e) {
            NSString *es = [e isKindOfClass:[NSString class]] ? e
                         : ([[NSString alloc] initWithData:e encoding:NSUTF8StringEncoding] ?: [e description]);
            if (es.length > 300) es = [es substringToIndex:300];
            dk_log(@"[Q] %s exh内容 >>> %@", tag, es);
        }
    } @catch (NSException *ex) { dk_log(@"[Q] dump 异常 %@", ex.reason); }
}

static BOOL gBumped = NO;
// 把 JSON 里所有 "count" 字段顶到 cap；gBumped 标记是否有改动
static id dk_bumpCounts(id obj, NSInteger cap) {
    if ([obj isKindOfClass:[NSMutableDictionary class]] || [obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *m = [obj mutableCopy];
        for (NSString *k in [m allKeys]) {
            id v = m[k];
            if ([k isEqualToString:@"count"] || [k isEqualToString:@"settledCount"]) {
                if ([v isKindOfClass:[NSNumber class]] && [v integerValue] < cap) { m[k] = @(cap); gBumped = YES; }
            } else {
                m[k] = dk_bumpCounts(v, cap);
            }
        }
        return m;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *a = [NSMutableArray array];
        for (id v in obj) [a addObject:dk_bumpCounts(v, cap)];
        return a;
    }
    return obj;
}

static void dk_resetQuota(void) {
    @try {
        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        NSInteger cap = [[u objectForKey:@"dk_quota_cap"] integerValue];
        if (cap <= 0) cap = 3;          // 默认：免费次数上限（真机实测用）

        BOOL changed = NO;

        // 1) 计数键：整数就直接顶到 cap
        id c = [u objectForKey:kQCount];
        if ([c isKindOfClass:[NSNumber class]] && [c integerValue] < cap) {
            dk_log(@"[Q] count %ld -> %ld", (long)[c integerValue], (long)cap);
            [u setObject:@(cap) forKey:kQCount];
            changed = YES;
        }

        // 2) 账本：JSON 字符串 / JSON Data / NSDictionary 三种都试
        id b = [u objectForKey:kQBal];
        if (b) {
            id parsed = nil; BOOL wasData = NO;
            if ([b isKindOfClass:[NSString class]]) {
                NSData *d = [b dataUsingEncoding:NSUTF8StringEncoding];
                parsed = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            } else if ([b isKindOfClass:[NSData class]]) {
                wasData = YES;
                parsed = [NSJSONSerialization JSONObjectWithData:b options:0 error:nil];
            } else if ([b isKindOfClass:[NSDictionary class]]) {
                parsed = b;
            }
            if ([parsed isKindOfClass:[NSDictionary class]]) {
                // 首次见到就打印真实结构（决定我们能不能改对）
                static BOOL dumped = NO;
                if (!dumped) {
                    dumped = YES;
                    NSString *js = [[NSString alloc] initWithData:
                                    [NSJSONSerialization dataWithJSONObject:parsed options:0 error:nil]
                                                         encoding:NSUTF8StringEncoding] ?: @"";
                    if (js.length > 900) js = [js substringToIndex:900];
                    dk_log(@"[Q] balances 真实结构 >>> %@", js);
                }
                gBumped = NO;
                id bumped = dk_bumpCounts(parsed, cap);
                if (gBumped) {
                    NSData *out = [NSJSONSerialization dataWithJSONObject:bumped options:0 error:nil];
                    if (out) {
                        if (wasData) [u setObject:out forKey:kQBal];
                        else          [u setObject:[[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] forKey:kQBal];
                        changed = YES;
                        dk_log(@"[Q] balances 已重置到 %ld", (long)cap);
                    }
                }
            } else {
                dk_log(@"[Q] balances 无法解析（%@），跳过", NSStringFromClass([b class]));
            }
        }

        // 3) 耗尽记录：直接删
        if ([u objectForKey:kQExh]) {
            [u removeObjectForKey:kQExh];
            changed = YES;
            dk_log(@"[Q] exhaustedRecords 已删除");
        }

        if (changed) { [u synchronize]; dk_log(@"[Q] 已写回"); }
    } @catch (NSException *ex) { dk_log(@"[Q] 重置异常 %@", ex.reason); }
}

static void dk_quotaTick(int n) {
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"dk_quota_reset"]) return;
    dk_resetQuota();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ dk_quotaTick(n + 1); });
}

// ================= 日志查看器（文字可选可复制） =================
@interface DokaLogVC : UIViewController
@property (nonatomic, strong) UITextView *tv;
@end

@implementation DokaLogVC

- (NSString *)logText {
    NSString *t = [NSString stringWithContentsOfFile:dk_logPath()
                                            encoding:NSUTF8StringEncoding error:nil];
    return t.length ? t : @"（还没有日志）";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"拦截日志";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    self.tv = [[UITextView alloc] init];
    self.tv.editable = NO;
    self.tv.selectable = YES;
    self.tv.alwaysBounceVertical = YES;
    self.tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.tv.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    self.tv.translatesAutoresizingMaskIntoConstraints = NO;
    self.tv.text = [self logText];
    [self.view addSubview:self.tv];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.tv.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [self.tv.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [self.tv.topAnchor constraintEqualToAnchor:g.topAnchor],
        [self.tv.bottomAnchor constraintEqualToAnchor:g.bottomAnchor],
    ]];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"复制全部" style:UIBarButtonItemStyleDone
               target:self action:@selector(copyAll)];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"分享" style:UIBarButtonItemStylePlain
               target:self action:@selector(share)];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    NSString *t = [self logText];
    if (![t isEqualToString:self.tv.text]) self.tv.text = t;
    // 自动滚到末尾
    if (self.tv.text.length > 0) {
        NSRange end = NSMakeRange(self.tv.text.length - 1, 1);
        [self.tv scrollRangeToVisible:end];
    }
}

- (void)copyAll {
    UIPasteboard.generalPasteboard.string = self.tv.text ?: @"";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"已复制"
        message:[NSString stringWithFormat:@"%lu 字符已复制到剪贴板",
                 (unsigned long)self.tv.text.length]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)share {
    NSString *path = dk_logPath();
    NSURL *url = [NSURL fileURLWithPath:path];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        UIPasteboard.generalPasteboard.string = self.tv.text ?: @"";
        return;
    }
    UIActivityViewController *av = [[UIActivityViewController alloc]
        initWithActivityItems:@[url] applicationActivities:nil];
    av.popoverPresentationController.barButtonItem = self.navigationItem.leftBarButtonItem;
    [self presentViewController:av animated:YES completion:nil];
}
@end

@interface DokaSettingsVC : UIViewController <UITextFieldDelegate>
@property (nonatomic, strong) UITextField *base, *key, *model, *secmode;
@property (nonatomic, strong) UISwitch *localSwitch;
@property (nonatomic, strong) UITextView *prompt;
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) UISwitch *netSwitch;
@property (nonatomic, strong) UILabel *netLabel;
@end

@implementation DokaSettingsVC

- (UITextField *)field:(NSString *)ph secure:(BOOL)secure {
    UITextField *f = [[UITextField alloc] init];
    f.placeholder = ph;
    f.borderStyle = UITextBorderStyleRoundedRect;
    f.secureTextEntry = secure;
    f.autocapitalizationType = UITextAutocapitalizationTypeNone;
    f.autocorrectionType = UITextAutocorrectionTypeNo;
    f.font = [UIFont systemFontOfSize:14];
    f.translatesAutoresizingMaskIntoConstraints = NO;
    f.delegate = self;
    return f;
}
- (UILabel *)label:(NSString *)t {
    UILabel *l = [[UILabel alloc] init];
    l.text = t;
    l.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    l.textColor = [UIColor secondaryLabelColor];
    l.numberOfLines = 0;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}
- (UIButton *)button:(NSString *)t action:(SEL)a {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:t forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    b.backgroundColor = [UIColor secondarySystemBackgroundColor];
    b.layer.cornerRadius = 10;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b addTarget:self action:a forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintEqualToConstant:44].active = YES;
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"AI 模型设置";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    self.base = [self field:@"https://api.example.com/v1" secure:NO];
    self.base.text = cfg(KBase);
    self.key = [self field:@"sk-..." secure:YES];
    self.key.text = cfg(KKey);
    self.model = [self field:@"模型名" secure:NO];
    self.model.text = cfg(KModel);
    UIButton *pick = [self button:@"选" action:@selector(pickModel)];
    [pick.widthAnchor constraintEqualToConstant:44].active = YES;
    self.model.rightView = pick;
    self.model.rightViewMode = UITextFieldViewModeAlways;

    self.localSwitch = [[UISwitch alloc] init];
    [self.localSwitch setOn:[[NSUserDefaults standardUserDefaults] boolForKey:KForceLocal] animated:NO];
    [self.localSwitch addTarget:self action:@selector(localSwitchChanged:)
                forControlEvents:UIControlEventValueChanged];

    self.secmode = [self field:@"off" secure:NO];
    self.secmode.text = cfgOr(@"dk_secmode", @"off");

    self.prompt = [[UITextView alloc] init];
    self.prompt.font = [UIFont systemFontOfSize:12];
    self.prompt.layer.borderColor = [UIColor separatorColor].CGColor;
    self.prompt.layer.borderWidth = 1;
    self.prompt.layer.cornerRadius = 8;
    self.prompt.text = cfg(KPrompt).length ? cfg(KPrompt) : kDefaultPrompt;
    self.prompt.translatesAutoresizingMaskIntoConstraints = NO;
    [self.prompt.heightAnchor constraintEqualToConstant:180].active = YES;

    // 拦截开关行
    self.netSwitch = [[UISwitch alloc] init];
    [self.netSwitch setOn:netHookEnabled() animated:NO];
    [self.netSwitch addTarget:self action:@selector(netSwitchChanged:)
               forControlEvents:UIControlEventValueChanged];
    self.netLabel = [self label:@"拦截增强（改完后彻底重启 App 生效）"];

    self.status = [self label:@"未测试"];

    UIScrollView *sv = [[UIScrollView alloc] init];
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:sv];

    UIView *netSpacer = [[UIView alloc] init];
    UIStackView *netRow = [[UIStackView alloc]
        initWithArrangedSubviews:@[self.netLabel, netSpacer, self.netSwitch]];
    netRow.axis = UILayoutConstraintAxisHorizontal;
    netRow.spacing = 8;
    netRow.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self label:@"接口地址（OpenAI 兼容，含 /v1；清空即用默认）"], self.base,
        [self label:@"API Key"], self.key,
        [self label:@"模型（点右侧「选」拉取列表）"], self.model,
        [self label:@"强制本地构图引擎（不用模型、不走安全层，改完需彻底重启）"],
        [self horizontalRow:@[self.localSwitch]],
        [self label:@"安全模式（ai_security_mode，默认 off）"], self.secmode,
        [self label:@"系统提示词（按 Bob 契约输出 JSON）"], self.prompt,
        [self button:@"恢复默认提示词" action:@selector(resetPrompt)],
        [self button:@"恢复出厂配置（地址 / Key / 模型）" action:@selector(resetConfig)],
        [self button:@"测试连接" action:@selector(test)],
        [self button:@"保存" action:@selector(save)],
        [self label:@"拦截增强：拦截 App 自己的构图请求并转发给你的模型。"
                   "关闭时 App 行为同原版（构图会报域名错误）。"], netRow,
        [self button:@"伪造 200（429 时返回本地方案）" action:@selector(toggleFake200)],
        [self button:@"配额代理（开/关，透传真服务器改头）" action:@selector(toggleQuotaProxy)],
        [self button:@"配额自动重置（开/关）" action:@selector(toggleQuotaReset)],
        [self button:@"打印当前配额" action:@selector(dumpQuotaNow)],
        [self button:@"v2 响应模式（426 / 空 {}）" action:@selector(cycleV2Mode)],
        [self button:@"强制本地构图引擎（开/关）" action:@selector(toggleLocalEngine)],
        [self button:@"切换响应变体" action:@selector(cycleVariant)],
        [self button:@"切换配置响应变体" action:@selector(cycleCfgVariant)],
        [self button:@"自动搜索配置变体（开/关）" action:@selector(toggleAutoCfg)],
        [self button:@"导出 App 内部状态" action:@selector(dumpState)],
        [self button:@"隐藏 / 显示 悬浮球" action:@selector(togglePill)],
        [self button:@"查看拦截日志" action:@selector(showLog)],
        self.status]];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 10;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [sv addSubview:st];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [sv.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [sv.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [sv.topAnchor constraintEqualToAnchor:g.topAnchor],
        [sv.bottomAnchor constraintEqualToAnchor:g.bottomAnchor],
        [st.leadingAnchor constraintEqualToAnchor:sv.leadingAnchor constant:16],
        [st.trailingAnchor constraintEqualToAnchor:sv.trailingAnchor constant:-16],
        [st.topAnchor constraintEqualToAnchor:sv.topAnchor constant:16],
        [st.bottomAnchor constraintEqualToAnchor:sv.bottomAnchor constant:-24],
        [st.widthAnchor constraintEqualToAnchor:sv.widthAnchor constant:-32],
    ]];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)netSwitchChanged:(UISwitch *)s {
    [[NSUserDefaults standardUserDefaults] setBool:s.on forKey:KNetHook];
    dk_log(@"拦截开关 → %@", s.on ? @"开" : @"关");
    self.status.text = s.on ? @"已开启，彻底关闭 App（上划划掉）再打开生效"
                            : @"已关闭，彻底重启 App 生效";
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)save {
    setCfg(KBase, [self.base.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]);
    setCfg(KKey, self.key.text);
    setCfg(KModel, self.model.text);
    setCfg(KPrompt, self.prompt.text);
    setCfg(@"dk_secmode", [self.secmode.text stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceCharacterSet]]);

    NSString *model = [cfg(KModel) stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceCharacterSet]];
    if (!model.length) {
        self.status.text = @"模型名为空，正在自动获取…";
        self.status.textColor = [UIColor systemOrangeColor];
        [self autoFillModel];
        return;
    }
    self.status.text = @"已保存";
    self.status.textColor = [UIColor systemGreenColor];
}

// 模型名为空时自动拉 /models 并选中第一个
- (void)autoFillModel {
    NSString *base = [cfg(KBase) stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceCharacterSet]];
    NSString *key = cfg(KKey);
    if (!base.length) {
        self.status.text = @"接口地址也为空，无法自动获取模型";
        self.status.textColor = [UIColor systemRedColor];
        return;
    }
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[base stringByAppendingString:@"/models"]]];
    [r setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    r.timeoutInterval = 20;
    void (^done)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *resp, NSError *e) {
        NSString *first = nil;
        if (d) {
            id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            id list = obj[@"data"] ?: obj[@"models"] ?: obj;
            if ([list isKindOfClass:[NSArray class]] && [list count]) {
                id m = [list firstObject];
                first = [m isKindOfClass:[NSString class]] ? m : (m[@"id"] ?: m[@"name"]);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([first isKindOfClass:[NSString class]] && first.length) {
                self.model.text = first;
                setCfg(KModel, first);
                dk_log(@"自动选中模型：%@", first);
                self.status.text = [NSString stringWithFormat:@"已自动选中模型：%@", first];
                self.status.textColor = [UIColor systemGreenColor];
            } else {
                self.status.text = e ? [NSString stringWithFormat:@"取模型失败：%@", e.localizedDescription]
                                     : @"没取到模型列表，请手填模型名";
                self.status.textColor = [UIColor systemRedColor];
            }
        });
    };
    [[[NSURLSession sharedSession] dataTaskWithRequest:r completionHandler:done] resume];
}

- (void)resetConfig {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u removeObjectForKey:KBase];
    [u removeObjectForKey:KKey];
    [u removeObjectForKey:KModel];
    [u synchronize];
    self.base.text = dk_defaultFor(KBase);
    self.key.text = dk_defaultFor(KKey);
    self.model.text = dk_defaultFor(KModel);
    dk_log(@"已恢复出厂配置");
    self.status.text = [NSString stringWithFormat:@"已恢复默认：%@", kDefModel];
    self.status.textColor = [UIColor systemGreenColor];
}

- (void)resetPrompt {
    self.prompt.text = kDefaultPrompt;
    setCfg(KPrompt, kDefaultPrompt);
    self.status.text = @"已恢复默认提示词";
    self.status.textColor = [UIColor systemGreenColor];
}

- (UIStackView *)horizontalRow:(NSArray *)views {
    UIView *spacer = [[UIView alloc] init];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:
                        [@[spacer] arrayByAddingObjectsFromArray:views]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 8;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    return row;
}

- (void)localSwitchChanged:(UISwitch *)s {
    [[NSUserDefaults standardUserDefaults] setBool:s.on forKey:KForceLocal];
    dk_log(@"强制本地引擎 → %@", s.on ? @"开" : @"关");
    self.status.text = s.on ? @"已开启本地引擎，彻底划掉 App 再打开"
                            : @"已关闭，彻底划掉 App 再打开";
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)toggleAutoCfg {
    BOOL on = ![[NSUserDefaults standardUserDefaults] boolForKey:@"dk_autocfg"];
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"dk_autocfg"];
    dk_log(@"自动搜索配置变体 → %@", on ? @"开" : @"关");
    self.status.text = on ? @"自动搜索已开：保持相机在构图界面约 1 分钟"
                          : @"自动搜索已关";
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)cycleCfgVariant {
    NSInteger v = ([[NSUserDefaults standardUserDefaults] integerForKey:@"dk_cfgvariant"] + 1) % 4;
    [[NSUserDefaults standardUserDefaults] setInteger:v forKey:@"dk_cfgvariant"];
    NSArray *n = @[@"A 裸对象", @"B 包 data", @"C 包 code+data", @"D 包 config"];
    dk_log(@"配置响应变体 → %ld", (long)v);
    self.status.text = [NSString stringWithFormat:@"配置变体：%@", n[v]];
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)toggleFake200 {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    BOOL on = ![u boolForKey:@"dk_v2_fake200"];
    [u setBool:on forKey:@"dk_v2_fake200"];
    dk_log(@"伪造 200 → %@", on ? @"开" : @"关");
    self.status.text = on ? @"已开：429 会被改写成 200 并返回本地方案"
                          : @"已关";
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)toggleQuotaProxy {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    BOOL on = ![u boolForKey:@"dk_quota_proxy"];
    [u setBool:on forKey:@"dk_quota_proxy"];
    if (on && ![u objectForKey:@"dk_quota_cap_str"]) [u setObject:@"3" forKey:@"dk_quota_cap_str"];
    dk_log(@"配额代理 → %@", on ? @"开" : @"关");
    self.status.text = on ? @"配额代理已开：彻底划掉 App 再打开"
                          : @"配额代理已关";
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)toggleQuotaReset {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    BOOL on = ![u boolForKey:@"dk_quota_reset"];
    [u setBool:on forKey:@"dk_quota_reset"];
    dk_log(@"配额自动重置 → %@", on ? @"开" : @"关");
    if (on) { dk_dumpQuota("开启时"); dispatch_async(dispatch_get_main_queue(), ^{ dk_quotaTick(0); }); }
    self.status.text = on ? @"配额重置已开（每秒检查一次）" : @"配额重置已关";
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)dumpQuotaNow {
    dk_dumpQuota("手动");
    self.status.text = @"配额已打印到日志";
    self.status.textColor = [UIColor systemGreenColor];
}

- (void)cycleV2Mode {
    NSInteger v = ([[NSUserDefaults standardUserDefaults] integerForKey:@"dk_v2mode"] + 1) % 2;
    [[NSUserDefaults standardUserDefaults] setInteger:v forKey:@"dk_v2mode"];
    dk_log(@"v2 响应模式 → %ld", (long)v);
    self.status.text = v == 0 ? @"v2 模式：426 + secure_client_required"
                              : @"v2 模式：200 + 空 JSON {}";
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)toggleLocalEngine {
    BOOL on = ![[NSUserDefaults standardUserDefaults] boolForKey:@"dk_local_engine"];
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"dk_local_engine"];
    dk_log(@"强制本地引擎 → %@", on ? @"开" : @"关");
    self.status.text = on ? @"本地引擎已开：进入 AI 构图后等 1~2 秒看引导"
                          : @"本地引擎已关";
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)cycleVariant {
    NSInteger v = (variant() + 1) % 4;
    [[NSUserDefaults standardUserDefaults] setInteger:v forKey:KVariant];
    NSArray *names = @[@"A 标准（裸对象）", @"B 包 data", @"C 包 payload", @"D 包 code+data"];
    dk_log(@"响应变体 → %ld", (long)v);
    self.status.text = [NSString stringWithFormat:@"响应变体：%@", names[v]];
    self.status.textColor = [UIColor systemOrangeColor];
}

- (void)dumpState {
    @try {
        NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
        NSArray *keys = [[d allKeys] sortedArrayUsingSelector:@selector(compare:)];
        dk_log(@"==== UserDefaults 共 %lu 键 ====", (unsigned long)keys.count);
        NSArray *want = @[@"compose", @"bob", @"ai_", @"romy", @"guide", @"photographer",
                          @"config", @"doka", @"app", @"camera", @"security"];
        NSInteger hit = 0;
        for (NSString *k in keys) {
            BOOL match = NO;
            for (NSString *w in want) if ([k rangeOfString:w].location != NSNotFound) { match = YES; break; }
            if (!match) continue;
            id v = d[k];
            NSString *sv = [v isKindOfClass:[NSString class]] ? v : [v description];
            if (sv.length > 400) sv = [sv substringToIndex:400];
            dk_log(@"  [UD] %@ = %@", k, sv);
            hit++;
        }
        dk_log(@"==== 匹配 %ld 个键 ====", (long)hit);
        // 再打一份全量，便于找配置缓存
        dk_log(@"---- 全量键表 ----");
        for (NSString *k in keys) {
            id v = d[k];
            NSString *sv = [v isKindOfClass:[NSString class]] ? v : [v description];
            if (sv.length > 90) sv = [sv substringToIndex:90];
            dk_log(@"  [ALL] %@ = %@", k, sv);
        }
        dk_log(@"---- 全量结束 ----");
        self.status.text = [NSString stringWithFormat:@"已导出 %ld 个键到日志", (long)hit];
        self.status.textColor = [UIColor systemGreenColor];
    } @catch (NSException *ex) {
        dk_log(@"dumpState 异常 %@", ex.reason);
    }
}

- (void)togglePill {
    BOOL h = !pillHidden();
    [[NSUserDefaults standardUserDefaults] setBool:h forKey:KPillHidden];
    dk_installPill();
    self.status.text = h ? @"悬浮球已隐藏（三指三击仍可打开设置）" : @"悬浮球已显示";
    self.status.textColor = [UIColor systemGreenColor];
}

- (void)showLog {
    DokaLogVC *vc = [[DokaLogVC alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)pickModel {
    DokaModelSheet *s = [[DokaModelSheet alloc] init];
    s.onPick = ^(NSString *m) { self.model.text = m; };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:s];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)test {
    [self save];
    self.status.text = @"测试中…";
    self.status.textColor = [UIColor secondaryLabelColor];
    NSString *base = cfg(KBase), *key = cfg(KKey), *model = cfg(KModel);
    NSDictionary *payload = @{@"model": model,
        @"messages": @[@{@"role": @"user", @"content": @"回复 OK"}],
        @"max_tokens": @8};
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[base stringByAppendingString:@"/chat/completions"]]];
    r.HTTPMethod = @"POST";
    r.timeoutInterval = 30;
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [r setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    r.HTTPBody = jsonData(payload);
    NSDate *t0 = [NSDate date];
    void (^done)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *resp, NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSTimeInterval ms = [[NSDate date] timeIntervalSinceDate:t0] * 1000;
            if (e) {
                self.status.text = [NSString stringWithFormat:@"失败：%@", e.localizedDescription];
                self.status.textColor = [UIColor systemRedColor];
            } else {
                id o = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
                NSString *c = o[@"choices"][0][@"message"][@"content"] ?: @"(空)";
                self.status.text = [NSString stringWithFormat:@"成功 %.0fms：%@", ms, c];
                self.status.textColor = [UIColor systemGreenColor];
            }
        });
    };
    [[[NSURLSession sharedSession] dataTaskWithRequest:r completionHandler:done] resume];
}

- (BOOL)textFieldShouldReturn:(UITextField *)f { [f resignFirstResponder]; return YES; }
@end

@implementation DokaProxy
+ (instancetype)shared {
    static DokaProxy *p; static dispatch_once_t o;
    dispatch_once(&o, ^{ p = [DokaProxy new]; }); return p;
}

- (void)onThreeFingerTap:(UIGestureRecognizer *)g {
    dk_log(@"三指三击 → 打开设置");
    [self openSettings];
}

- (void)onPanPill:(UIPanGestureRecognizer *)g {
    @try {
        UIView *b = g.view;
        UIView *sup = b.superview;
        if (!sup) return;
        CGPoint t = [g translationInView:sup];
        CGPoint c = CGPointMake(b.center.x + t.x, b.center.y + t.y);
        CGFloat hw = b.bounds.size.width / 2, hh = b.bounds.size.height / 2;
        c.x = MAX(hw + 4, MIN(sup.bounds.size.width - hw - 4, c.x));
        c.y = MAX(hh + sup.safeAreaInsets.top, MIN(sup.bounds.size.height - hh - 40, c.y));
        b.center = c;
        [g setTranslation:CGPointZero inView:sup];
    } @catch (__unused NSException *e) { }
}
- (void)openSettings {
    @try {
        UIViewController *vc = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)s).windows)
                if (w.isKeyWindow) { vc = w.rootViewController; break; }
        }
        if (!vc) return;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:[DokaSettingsVC new]];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [vc presentViewController:nav animated:YES completion:nil];
    } @catch (NSException *ex) { dk_log(@"openSettings 异常 %@", ex.reason); }
}
@end

// ================= 启动 =================
static BOOL dk_checkSafeMode(void) {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([fm fileExistsAtPath:dk_markerPath()]) {
            // 上次启动 8 秒内死了 → 崩溃循环保护
            [fm removeItemAtPath:dk_markerPath() error:nil];
            [[NSUserDefaults standardUserDefaults] setBool:NO forKey:KNetHook];
            dk_log(@"!!! 安全模式：上次启动疑似崩溃，已自动关闭拦截增强 !!!");
            return YES;
        }
        [[NSData data] writeToFile:dk_markerPath() atomically:NO];
        return NO;
    } @catch (NSException *e) {
        return NO;
    }
}

__attribute__((constructor))
static void doka_init(void) {
    gStep = 0;
    @try {
        gLogFd = open([dk_logPath() UTF8String], O_WRONLY | O_CREAT | O_APPEND, 0644);
        dk_installCrashHandlers();
        NSSetUncaughtExceptionHandler(dk_uncaught);
        dk_loadBundleConf();
        dk_migratePrompt();
        const char *boot = "\n==== doka-tweak v4 boot ====\n";
        dk_write_raw(boot, strlen(boot));
    } @catch (__unused NSException *e) { }

    @try {
        BOOL safe = dk_checkSafeMode();

        gStep = 1;
        [NSURLProtocol registerClass:[DokaProtocol class]];
        dk_log(@"step1 ok: NSURLProtocol 已注册（sharedSession/NSURLConnection 通路）");

        dk_applyEngineMode();

        BOOL proxyOn = [[NSUserDefaults standardUserDefaults] boolForKey:@"dk_quota_proxy"];
        if (safe) {
            dk_log(@"安全模式：跳过拦截增强 hook");
        } else if (netHookEnabled() || proxyOn) {
            dk_log(@"安装会话 hook（netHook=%d proxy=%d）",
                   netHookEnabled() ? 1 : 0, proxyOn ? 1 : 0);
            dk_installNetHooks();
        } else {
            dk_log(@"拦截增强/配额代理均未开启。在设置页打开后重启生效");
        }

        gStep = 10;
        dk_log(@"初始化完成，等主线程");

        // 本地构图引擎：默认关闭，需在设置页手动开启（避免未验证代码影响启动）
        // 用版本号强制重置，防止旧版写下的 YES 残留
        @try {
            NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
            NSInteger lv = [u integerForKey:@"dk_local_engine_ver"];
            if (lv < 2) {
                [u setBool:NO forKey:@"dk_local_engine"];
                [u setInteger:2 forKey:@"dk_local_engine_ver"];
                [u synchronize];
                dk_log(@"本地引擎已强制重置为关闭（v2）");
            }
        } @catch (__unused NSException *e) { }
        if (!safe) {
            dk_install_camera_capture();
            if ([[NSUserDefaults standardUserDefaults] boolForKey:@"dk_local_engine"]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ dk_localTick(0); });
            } else {
                dk_log(@"[LOCAL] 本地引擎未开启（设置页可开启）");
            }
        } else {
            dk_log(@"[LOCAL] 安全模式：跳过本地引擎");
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ dk_pollUI(0); });
        @try {
            NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
            if ([u objectForKey:@"dk_quota_reset"] == nil) {
                [u setBool:YES forKey:@"dk_quota_reset"];   // 首次默认开启（真机实验）
                [u synchronize];
            }
        } @catch (__unused NSException *e) { }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if ([[NSUserDefaults standardUserDefaults] boolForKey:@"dk_quota_reset"]) {
                dk_dumpQuota("启动");
                dk_quotaTick(0);
            }
        });

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                gStep = 30;
                [[NSFileManager defaultManager] removeItemAtPath:dk_markerPath() error:nil];
                dk_log(@"启动满 8 秒：清除崩溃标记（启动成功）");
            } @catch (__unused NSException *e) { }
        });
    } @catch (NSException *ex) {
        dk_log(@"init 异常 %@", ex.reason);
    }
}
