#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>
#import <stdlib.h>

// ================= 配置 =================
static NSString *const KBase   = @"dk_base";
static NSString *const KKey    = @"dk_key";
static NSString *const KModel  = @"dk_model";
static NSString *const KPrompt = @"dk_prompt";

static NSString *cfg(NSString *k) {
    return [[NSUserDefaults standardUserDefaults] stringForKey:k] ?: @"";
}
static void setCfg(NSString *k, NSString *v) {
    [[NSUserDefaults standardUserDefaults] setObject:(v ?: @"") forKey:k];
}

// ================= 日志 =================
static NSString *dk_logPath(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"doka-tweak.log"];
}
static void dk_log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"%@\n", s];
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:dk_logPath()];
    if (!h) {
        [line writeToFile:dk_logPath() atomically:NO encoding:NSUTF8StringEncoding error:nil];
    } else {
        [h seekToEndOfFile];
        [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    }
    NSLog(@"[doka-tweak] %@", s);
}

static BOOL isMine(NSURLRequest *r) {
    NSString *h = r.URL.host ?: @"";
    return [h containsString:@"dokacdn"] || [h containsString:@"yindoka"];
}

static NSData *jsonData(id o) {
    if (!o || ![NSJSONSerialization isValidJSONObject:o]) return nil;
    return [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
}
static void send(NSURLRequest *req, id obj, void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    NSData *d = jsonData(obj) ?: [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    NSHTTPURLResponse *r = [[NSHTTPURLResponse alloc] initWithURL:req.URL
                                                      statusCode:200
                                                     HTTPVersion:@"HTTP/1.1"
                                                    headerFields:@{@"Content-Type": @"application/json"}];
    cb(d, r, nil);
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

    NSData *sepData = [[NSString stringWithFormat:@"--%@", boundary] dataUsingEncoding:NSUTF8StringEncoding];
    NSRange sepRange = [body rangeOfData:sepData options:0 range:NSMakeRange(0, body.length)];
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
        NSRange nextSep = [body rangeOfData:sepData options:0
                                      range:NSMakeRange(dataStart, body.length - dataStart)];
        NSUInteger dataEnd = (nextSep.location == NSNotFound) ? body.length : nextSep.location;
        NSData *valData = [body subdataWithRange:NSMakeRange(dataStart, dataEnd - dataStart)];
        // 去掉尾部 \r\n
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
        pos = nextSep.location + sepData.length;
    }
    if (img.length) fields[@"__image"] = img;
    return fields;
}

// ================= 契约常量（反推自二进制 CodingKeys） =================
static NSArray *kShotSizes(void) {
    return @[@"closeUp", @"nineTenths", @"sevenTenths", @"halfBody", @"fullBody"];
}
static NSArray *kPlacements(void) { return @[@"left", @"center", @"right"]; }
static NSArray *kPoses(void)      { return @[@"standing", @"seated", @"squatting", @"unknown"]; }
static NSArray *kAnchors(void)    { return @[@"eyes", @"chest", @"waist", @"knee", @"none"]; }

static double distanceForShot(NSString *s) {
    if ([s isEqualToString:@"closeUp"])     return 1.0;
    if ([s isEqualToString:@"nineTenths"])  return 1.6;
    if ([s isEqualToString:@"sevenTenths"]) return 1.8;
    if ([s isEqualToString:@"halfBody"])    return 2.2;
    if ([s isEqualToString:@"fullBody"])    return 3.2;
    return 2.2;
}

static NSString *pickEnum(id v, NSArray *allowed, NSString *def) {
    if ([v isKindOfClass:[NSString class]]) {
        for (NSString *a in allowed) if ([a caseInsensitiveCompare:v] == NSOrderedSame) return a;
    }
    return def;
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

// 把模型返回的任意计划规整成客户端能吃下的结构
static NSDictionary *normalizePlan(id p, NSInteger idx, NSString *requestID, NSString *distance,
                                   NSString *zoom) {
    NSMutableDictionary *o = [NSMutableDictionary dictionary];
    if (![p isKindOfClass:[NSDictionary class]]) p = @{};

    NSString *planID = [p[@"planID"] isKindOfClass:[NSString class]] ? p[@"planID"]
                      : [NSString stringWithFormat:@"p%ld", (long)idx + 1];
    NSString *shot = pickEnum(p[@"shotSize"] ?: p[@"shot_size"], kShotSizes(), @"halfBody");
    NSString *place = pickEnum(p[@"placement"], kPlacements(), @"center");
    NSString *pose = pickEnum(p[@"pose"], kPoses(), @"standing");
    NSString *anchor = pickEnum(p[@"cameraHeightAnchor"] ?: p[@"camera_height_anchor"], kAnchors(), @"eyes");

    double tz = [p[@"targetZoom"] doubleValue];
    if (tz <= 0) tz = [p[@"target_zoom"] doubleValue];
    if (tz <= 0) tz = 2.0;
    tz = MAX(0.5, MIN(10.0, tz));

    NSString *reason = [p[@"reason"] isKindOfClass:[NSString class]] ? p[@"reason"]
                     : ([p[@"composeReason"] isKindOfClass:[NSString class]] ? p[@"composeReason"] : @"");
    if (!reason.length) reason = @"主体位置与留白更均衡";

    NSString *zoomAction = pickEnum(p[@"zoom_action"], @[@"in", @"out", @"none"], nil);
    if (!zoomAction) {
        double cur = [zoom doubleValue]; if (cur <= 0) cur = 1.0;
        zoomAction = (tz > cur * 1.05) ? @"in" : ((tz < cur * 0.95) ? @"out" : @"none");
    }

    double dist = [p[@"target_distance_m"] doubleValue];
    if (dist <= 0) dist = distanceForShot(shot);

    o[@"planID"] = planID;
    o[@"displayRank"] = @(idx + 1);
    o[@"recommendationRank"] = @(idx + 1);
    o[@"cropRect"] = normRect(p[@"cropRect"] ?: p[@"crop_rect"]);
    o[@"subjectRect"] = normRect(p[@"subjectRect"] ?: p[@"subject_rect"] ?: p[@"cropRect"]);
    o[@"shotSize"] = shot;
    o[@"placement"] = place;
    o[@"pose"] = pose;
    o[@"cameraHeightAnchor"] = anchor;
    o[@"shotClassificationStatus"] = @"classified";
    o[@"targetZoom"] = @(tz);
    o[@"target_distance_m"] = @(dist);
    o[@"zoom_action"] = zoomAction;
    o[@"reason"] = reason;
    o[@"composeReason"] = reason;
    if ([p[@"filterID"] isKindOfClass:[NSString class]]) o[@"filterID"] = p[@"filterID"];
    if ([p[@"filterName"] isKindOfClass:[NSString class]]) o[@"filterName"] = p[@"filterName"];
    return o;
}

// ================= 默认提示词（按 Bob 契约反推编写） =================
static NSString *const kDefaultPrompt =
@"你是 Doka 相机「Bob」构图导演的推理内核。用户会给你一张实时取景照片和拍摄参数，"
"你要输出可直接执行的构图方案。\n"
"\n"
"【输出规则】\n"
"1. 只输出一个 JSON 对象，不要 Markdown 代码块，不要任何解释文字。\n"
"2. 所有坐标归一化到 0-1，原点在左上角。\n"
"3. cropRect 是建议的取景框，必须满足 x>=0, y>=0, x+width<=1, y+height<=1。\n"
"4. subjectRect 是主体包围框，规则同上。\n"
"5. 数值字段必须是数字，不加引号、不加单位。\n"
"\n"
"【枚举取值（只能用这些）】\n"
"- shotSize: closeUp(头肩特写≈1.0m) / nineTenths(九分身≈1.6m) / sevenTenths(七分身≈1.8m) "
"/ halfBody(半身≈2.2m) / fullBody(全身≈3.2m)\n"
"- placement: left / center / right  (主体在画面横向的位置)\n"
"- pose: standing / seated / squatting / unknown\n"
"- cameraHeightAnchor: eyes / chest / waist / knee / none  (建议机位高度)\n"
"- zoom_action: in / out / none  (相对当前倍率该推近、拉远还是不动)\n"
"- decision: ok / no_person / need_subject_selection\n"
"\n"
"【判断依据】\n"
"- 先看主体的身高比、脸高比、留白和姿态，判断当前是几分身，再给出目标 shotSize。\n"
"- 三分法优先：把主体眼睛放在画面上三分之一线附近；横向按 placement 决定偏移。\n"
"- 主体必须完整：cropRect 要包住主体，头顶和脚底各留至少 2% 余量，不要切头切脚。\n"
"- 背景杂乱时改用更近的 shotSize（半身/特写）把杂物裁掉。\n"
"- targetZoom 必须和 shotSize 匹配（以主摄 1x 为基准）："
"closeUp≈2.5-3x、nineTenths≈2x、sevenTenths≈1.7x、halfBody≈1.3x、fullBody≈1x，"
"可结合当前倍率微调。\n"
"- 画面没有人、主体太小（身高不足画面 15%）或严重虚化无法判断：decision=no_person，plans 为空数组。\n"
"- 多人且无法确定主体：decision=need_subject_selection，plans 为空数组。\n"
"- 其余情况 decision=ok，plans 给 1-3 个方案，按推荐度从高到低排列，displayRank 从 1 递增。\n"
"\n"
"【reason 字段】\n"
"中文，不超过 40 字，说清楚为什么这样构图，例如「主体偏左，右移取景并推近到半身」。\n"
"\n"
"【输出结构示例】\n"
"{\"protocolVersion\":\"bob-2\",\"requestID\":\"原样回传 user 里的 request_id\","
"\"algorithmVersion\":\"2.2.36\",\"policyVersion\":\"bob-core-p0-v17\","
"\"evaluationSource\":\"cloud\",\"compositionMode\":\"bob\",\"decision\":\"ok\","
"\"plans\":[{\"planID\":\"p1\",\"displayRank\":1,\"recommendationRank\":1,"
"\"cropRect\":{\"x\":0.08,\"y\":0.04,\"width\":0.84,\"height\":0.92},"
"\"subjectRect\":{\"x\":0.32,\"y\":0.18,\"width\":0.36,\"height\":0.62},"
"\"shotSize\":\"halfBody\",\"placement\":\"center\",\"pose\":\"standing\","
"\"cameraHeightAnchor\":\"eyes\",\"shotClassificationStatus\":\"classified\","
"\"targetZoom\":1.3,\"zoom_action\":\"in\","
"\"reason\":\"主体偏左，右移取景并推近到半身，留白更均衡\"}]}";


// ================= 构图处理 =================
static void handleCompose(NSURLRequest *req, void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    NSData *body = req.HTTPBody;
    if (!body && req.HTTPBodyStream) {
        NSInputStream *s = req.HTTPBodyStream;
        [s open];
        NSMutableData *buf = [NSMutableData data];
        uint8_t tmp[8192]; NSInteger n;
        while ((n = [s read:tmp maxLength:sizeof(tmp)]) > 0) [buf appendBytes:tmp length:n];
        [s close];
        body = buf;
    }
    NSDictionary *f = parseMultipart(body, req.allHTTPHeaderFields[@"Content-Type"]);
    NSData *img = f[@"__image"];
    NSString *base = cfg(KBase), *key = cfg(KKey), *model = cfg(KModel);
    NSString *requestID = f[@"request_id"] ?: @"00000000-0000-0000-0000-000000000000";

    dk_log(@"compose req: fields=%@ image=%luB base=%@ model=%@",
           [[f allKeys] componentsJoinedByString:@","],
           (unsigned long)img.length, base.length ? @"set" : @"EMPTY", model.length ? model : @"EMPTY");

    if (!base.length || !model.length || !img.length) {
        send(req, @{@"protocolVersion": @"bob-2", @"requestID": requestID,
                    @"algorithmVersion": @"2.2.36", @"policyVersion": @"bob-core-p0-v17",
                    @"evaluationSource": @"cloud", @"compositionMode": @"bob",
                    @"decision": @"no_person", @"plans": @[]}, cb);
        return;
    }

    NSString *times = f[@"compose_times"] ?: @"3";
    NSString *shot  = f[@"shot_type"] ?: @"auto";
    NSString *dist  = f[@"measured_subject_distance_m"] ?: @"";
    NSString *zoom  = f[@"current_zoom_ratio"] ?: @"1";
    NSString *focal = f[@"scan_focal_length"] ?: @"";

    NSString *sys = cfg(KPrompt);
    if (!sys.length) sys = kDefaultPrompt;

    NSString *user = [NSString stringWithFormat:
        @"请按契约分析这张实时取景照片，输出 1-%@ 个可执行构图方案。\n"
        @"参数：shot_type=%@, 当前倍率=%@x, 主体距离=%@m, 35mm等效焦距=%@mm, request_id=%@",
        times, shot, zoom, dist.length ? dist : @"未知", focal.length ? focal : @"未知", requestID];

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
        NSDictionary *empty = @{@"protocolVersion": @"bob-2", @"requestID": requestID,
                                @"algorithmVersion": @"2.2.36", @"policyVersion": @"bob-core-p0-v17",
                                @"evaluationSource": @"cloud", @"compositionMode": @"bob",
                                @"decision": @"no_person", @"plans": @[]};
        if (!d || e) {
            dk_log(@"compose upstream error: %@", e.localizedDescription);
            send(req, empty, cb);
            return;
        }
        NSString *txt = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
        // 先看是不是 chat/completions 包了一层
        id outer = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        NSString *content = nil;
        if ([outer isKindOfClass:[NSDictionary class]] && outer[@"choices"]) {
            content = outer[@"choices"][0][@"message"][@"content"];
        }
        NSString *json = content.length ? content : txt;
        // 剥 ```json 围栏
        NSRange fb = [json rangeOfString:@"```"];
        if (fb.location != NSNotFound) {
            NSMutableString *s = [NSMutableString string];
            for (NSString *part in [json componentsSeparatedByString:@"```"]) {
                if ([part hasPrefix:@"json"]) continue;
                [s appendString:part];
            }
            json = s;
        }
        NSRange a = [json rangeOfString:@"{"];
        NSRange b = [json rangeOfString:@"}" options:NSBackwardsSearch];
        if (a.location == NSNotFound || b.location <= a.location) {
            dk_log(@"compose: model returned no JSON: %@", [txt substringToIndex:MIN(300, txt.length)]);
            send(req, empty, cb);
            return;
        }
        NSData *jd = [[json substringWithRange:NSMakeRange(a.location, b.location - a.location + 1)]
                      dataUsingEncoding:NSUTF8StringEncoding];
        id obj = [NSJSONSerialization JSONObjectWithData:jd options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) { send(req, empty, cb); return; }

        NSDictionary *o = obj;
        // 有些模型会把整体再包一层
        if (!o[@"plans"] && [o[@"result"] isKindOfClass:[NSDictionary class]]) o = o[@"result"];

        NSString *decision = pickEnum(o[@"decision"], @[@"ok", @"no_person", @"need_subject_selection"], nil);
        NSArray *plans = [o[@"plans"] isKindOfClass:[NSArray class]] ? o[@"plans"] : nil;
        if (!decision) decision = plans.count ? @"ok" : @"no_person";
        if (![decision isEqualToString:@"ok"]) plans = @[];

        NSMutableArray *outPlans = [NSMutableArray array];
        NSInteger i = 0;
        for (id p in plans) {
            if (i >= 3) break;
            [outPlans addObject:normalizePlan(p, i, requestID, dist, zoom)];
            i++;
        }
        if (!outPlans.count && [decision isEqualToString:@"ok"]) decision = @"no_person";

        dk_log(@"compose ok: decision=%@ plans=%lu", decision, (unsigned long)outPlans.count);
        send(req, @{@"protocolVersion": @"bob-2", @"requestID": requestID,
                    @"algorithmVersion": @"2.2.36", @"policyVersion": @"bob-core-p0-v17",
                    @"evaluationSource": @"cloud", @"compositionMode": @"bob",
                    @"decision": decision, @"plans": outPlans}, cb);
    };
    [[[NSURLSession sharedSession] dataTaskWithRequest:r completionHandler:done] resume];
}

// ================= 桩接口 =================
static id stubFor(NSString *path) {
    if ([path hasSuffix:@"/app/version_doka"])
        return @{@"version": @"2.2.36", @"build": @17, @"force_update": @NO, @"notice": @""};
    if ([path containsString:@"/security/v1/installations"])
        return @{@"installation_id": @"local", @"ticket": @"local-ticket", @"verified": @YES,
                 @"policy_versions": @[@"romy-p0-v17", @"bob-core-p0-v17"], @"expires_in": @86400};
    if ([path containsString:@"/security/v1/challenges"])
        return @{@"challenge": @"local", @"nonce": @"local", @"expires_in": @300};
    if ([path containsString:@"/security/v1/sessions"])
        return @{@"session_id": @"local", @"ticket": @"local-ticket",
                 @"user": @{@"id": @"local", @"vip": @YES, @"retouch_balance": @9999}};
    if ([path containsString:@"/security/v1/entitlements/restore"] || [path containsString:@"/apple/vip-detail"])
        return @{@"vip": @YES, @"entitlements": @[@{@"product_id": @"vip_yearly", @"active": @YES}]};
    if ([path containsString:@"/retouch/"])
        return @{@"balance": @9999, @"status": @"ok"};
    if ([path containsString:@"/security/v1/identity/refresh"])
        return @{@"ticket": @"local-ticket", @"expires_in": @86400};
    if ([path containsString:@"/user_agreement"])
        return @{@"show": @NO};
    return @{@"code": @0, @"message": @"ok"};
}

// ================= 拦截（NSURLProtocol） =================
@interface DokaProtocol : NSURLProtocol @end

@implementation DokaProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)r { return isMine(r); }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r { return r; }
- (void)stopLoading { }

- (void)startLoading {
    NSURLRequest *req = self.request;
    NSString *path = req.URL.path ?: @"";
    dk_log(@"hit %@ %@", req.HTTPMethod, path);
    __weak typeof(self) weakSelf = self;
    void (^cb)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *resp, NSError *e) {
        id<NSURLProtocolClient> c = weakSelf.client;
        if (!c) return;
        if (e) { [c URLProtocol:weakSelf didFailWithError:e]; return; }
        [c URLProtocol:weakSelf didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        if (d.length) [c URLProtocol:weakSelf didLoadData:d];
        [c URLProtocolDidFinishLoading:weakSelf];
    };
    if ([path containsString:@"/ai_camera/ai_photo/v1"]) {
        dispatch_async(dispatch_get_global_queue(0, 0), ^{ handleCompose(req, cb); });
    } else if ([path containsString:@"/ai_camera/bob/v1/rank"]) {
        send(req, @{@"ranking": @[], @"best": @""}, cb);
    } else {
        send(req, stubFor(path), cb);
    }
}
@end

// ================= 关键修复：让 App 自己的 URLSession 也走拦截 =================
// NSURLProtocol registerClass 只覆盖 NSURLConnection/sharedSession；
// Alamofire 自建 session 需要往 NSURLSessionConfiguration.protocolClasses 里塞。
static BOOL gPatching = NO;

static void dk_ensureProtocol(NSURLSessionConfiguration *cfg) {
    if (!cfg || gPatching) return;
    Class pc = objc_getClass("DokaProtocol");
    if (!pc) return;

    Ivar iv = class_getInstanceVariable([NSURLSessionConfiguration class], "_protocolClasses");
    if (iv) {
        id cur = object_getIvar(cfg, iv);
        NSMutableArray *ps = [cur isKindOfClass:[NSArray class]] ? [cur mutableCopy] : [NSMutableArray array];
        for (id c in ps) if ((Class)c == pc) return;
        [ps insertObject:pc atIndex:0];
        object_setIvar(cfg, iv, ps);
        return;
    }
    NSArray *cur = nil;
    @try { cur = [cfg protocolClasses]; } @catch (__unused NSException *e) { return; }
    NSMutableArray *ps = cur ? [cur mutableCopy] : [NSMutableArray array];
    for (id c in ps) if ((Class)c == pc) return;
    [ps insertObject:pc atIndex:0];
    gPatching = YES;
    [cfg setProtocolClasses:ps];
    gPatching = NO;
}

@interface NSURLSessionConfiguration (DokaFix) @end
@implementation NSURLSessionConfiguration (DokaFix)
+ (NSURLSessionConfiguration *)dk_defaultSessionConfiguration {
    NSURLSessionConfiguration *c = [self dk_defaultSessionConfiguration];
    dk_ensureProtocol(c); return c;
}
+ (NSURLSessionConfiguration *)dk_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *c = [self dk_ephemeralSessionConfiguration];
    dk_ensureProtocol(c); return c;
}
+ (NSURLSessionConfiguration *)dk_backgroundSessionConfigurationWithIdentifier:(NSString *)i {
    NSURLSessionConfiguration *c = [self dk_backgroundSessionConfigurationWithIdentifier:i];
    dk_ensureProtocol(c); return c;
}
- (instancetype)dk_init {
    id c = [self dk_init];
    dk_ensureProtocol(c); return c;
}
- (void)dk_setProtocolClasses:(NSArray *)a {
    [self dk_setProtocolClasses:a];
    dk_ensureProtocol(self);
}
- (NSArray *)dk_protocolClasses {
    NSArray *a = [self dk_protocolClasses];
    Class pc = objc_getClass("DokaProtocol");
    if (pc && a && ![a containsObject:pc]) {
        NSMutableArray *m = [a mutableCopy];
        [m insertObject:pc atIndex:0];
        return m;
    }
    return a;
}
@end

// 安全 swizzle：目标方法若继承自父类，绝不能直接交换（会改到父类，波及全进程）
static void dk_swz(Class cls, SEL orig, SEL repl, BOOL clsMethod) {
    Class target = clsMethod ? object_getClass(cls) : cls;
    Method m1 = clsMethod ? class_getClassMethod(cls, orig) : class_getInstanceMethod(cls, orig);
    Method m2 = clsMethod ? class_getClassMethod(cls, repl) : class_getInstanceMethod(cls, repl);
    if (!m1 || !m2 || m1 == m2) return;
    IMP i1 = method_getImplementation(m1), i2 = method_getImplementation(m2);
    const char *t1 = method_getTypeEncoding(m1), *t2 = method_getTypeEncoding(m2);
    if (class_addMethod(target, orig, i2, t2)) {
        // 原本没实现（继承来的）：新加的选择器装我们的实现，repl 选择器改回父类实现
        class_replaceMethod(target, repl, i1, t1);
        dk_log(@"swz(add) %s", sel_getName(orig));
    } else {
        method_exchangeImplementations(class_getInstanceMethod(target, orig),
                                       class_getInstanceMethod(target, repl));
        dk_log(@"swz(xchg) %s", sel_getName(orig));
    }
}

static void dk_installSessionHooks(void) {
    Class c = [NSURLSessionConfiguration class];
    dk_swz(c, @selector(defaultSessionConfiguration), @selector(dk_defaultSessionConfiguration), YES);
    dk_swz(c, @selector(ephemeralSessionConfiguration), @selector(dk_ephemeralSessionConfiguration), YES);
    dk_swz(c, @selector(backgroundSessionConfigurationWithIdentifier:),
           @selector(dk_backgroundSessionConfigurationWithIdentifier:), YES);
    dk_swz(c, @selector(init), @selector(dk_init), NO);
    dk_swz(c, @selector(setProtocolClasses:), @selector(dk_setProtocolClasses:), NO);
    dk_swz(c, @selector(protocolClasses), @selector(dk_protocolClasses), NO);
    dk_log(@"session hooks installed");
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
    NSString *u = [base stringByAppendingString:@"/models"];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u]];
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
@interface DokaSettingsVC : UIViewController <UITextFieldDelegate>
@property (nonatomic, strong) UITextField *base, *key, *model;
@property (nonatomic, strong) UITextView *prompt;
@property (nonatomic, strong) UILabel *status;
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

    self.prompt = [[UITextView alloc] init];
    self.prompt.font = [UIFont systemFontOfSize:12];
    self.prompt.layer.borderColor = [UIColor separatorColor].CGColor;
    self.prompt.layer.borderWidth = 1;
    self.prompt.layer.cornerRadius = 8;
    self.prompt.text = cfg(KPrompt).length ? cfg(KPrompt) : kDefaultPrompt;
    self.prompt.translatesAutoresizingMaskIntoConstraints = NO;
    [self.prompt.heightAnchor constraintEqualToConstant:180].active = YES;

    self.status = [self label:@"未测试"];

    UIButton *resetPrompt = [self button:@"恢复默认提示词" action:@selector(resetPrompt)];
    UIButton *viewLog = [self button:@"查看拦截日志" action:@selector(showLog)];

    UIScrollView *sv = [[UIScrollView alloc] init];
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:sv];
    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self label:@"接口地址（OpenAI 兼容，含 /v1）"], self.base,
        [self label:@"API Key"], self.key,
        [self label:@"模型（点右侧「选」拉取列表）"], self.model,
        [self label:@"系统提示词（按 Bob 契约输出 JSON）"], self.prompt,
        resetPrompt,
        [self button:@"测试连接" action:@selector(test)],
        [self button:@"保存" action:@selector(save)],
        viewLog,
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

- (void)save {
    setCfg(KBase, [self.base.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]);
    setCfg(KKey, self.key.text);
    setCfg(KModel, self.model.text);
    setCfg(KPrompt, self.prompt.text);
    self.status.text = @"已保存";
    self.status.textColor = [UIColor systemGreenColor];
}

- (void)resetPrompt {
    self.prompt.text = kDefaultPrompt;
    setCfg(KPrompt, kDefaultPrompt);
    self.status.text = @"已恢复默认提示词";
    self.status.textColor = [UIColor systemGreenColor];
}

- (void)showLog {
    NSString *s = [NSString stringWithContentsOfFile:dk_logPath() encoding:NSUTF8StringEncoding error:nil];
    if (!s.length) s = @"（还没有日志）";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"拦截日志"
        message:[s substringFromIndex:MAX(0, (NSInteger)s.length - 1500)]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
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

// ================= 入口：挂到「我的」页 =================
@interface DokaProxy : NSObject
+ (instancetype)shared;
- (void)openSettings;
@end

static BOOL gMineHooked = NO;
static char kMineEntryKey;

static Class dk_mineClass(void) {
    Class c = NSClassFromString(@"_TtC6Follow18MineViewController");
    if (c) return c;
    c = NSClassFromString(@"MineViewController");
    if (c) return c;
    unsigned int n = 0;
    Class *list = objc_copyClassList(&n);
    Class found = Nil;
    for (unsigned int i = 0; i < n; i++) {
        const char *nm = class_getName(list[i]);
        if (nm && strstr(nm, "MineViewController")) { found = list[i]; break; }
    }
    free(list);
    return found;
}

static UIButton *dk_makeEntryButton(void) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:@"AI 模型设置" forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    b.backgroundColor = [UIColor tertiarySystemFillColor];
    b.layer.cornerRadius = 14;
    b.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 12);
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b addTarget:[DokaProxy shared] action:@selector(openSettings) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

static void dk_installMineEntry(UIViewController *vc) {
    if (!vc || objc_getAssociatedObject(vc, &kMineEntryKey)) return;
    objc_setAssociatedObject(vc, &kMineEntryKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UIButton *b = dk_makeEntryButton();
    [vc.view addSubview:b];
    [NSLayoutConstraint activateConstraints:@[
        [b.trailingAnchor constraintEqualToAnchor:vc.view.safeAreaLayoutGuide.trailingAnchor constant:-14],
        [b.topAnchor constraintEqualToAnchor:vc.view.safeAreaLayoutGuide.topAnchor constant:10],
    ]];
    [vc.view bringSubviewToFront:b];
    gMineHooked = YES;
    dk_log(@"mine entry installed on %@", NSStringFromClass([vc class]));
}

static void dk_mineViewDidLoad(id self, SEL _cmd) {
    SEL orig = NSSelectorFromString(@"dk_origViewDidLoad");
    IMP imp = class_getMethodImplementation(object_getClass(self), orig);
    if (imp) ((void (*)(id, SEL))imp)(self, orig);
    dk_installMineEntry(self);
}

static BOOL gMineSwizzled = NO;

static void dk_hookMine(void) {
    if (gMineSwizzled) return;
    Class c = dk_mineClass();
    if (!c) { dk_log(@"mine class not found"); return; }
    SEL sel = @selector(viewDidLoad);
    Method m = class_getInstanceMethod(c, sel);
    if (!m) { dk_log(@"mine viewDidLoad missing"); return; }
    IMP orig = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    class_addMethod(c, NSSelectorFromString(@"dk_origViewDidLoad"), orig, types);
    class_replaceMethod(c, sel, (IMP)dk_mineViewDidLoad, types);
    gMineSwizzled = YES;
    dk_log(@"mine hooked: %s", class_getName(c));
}

static void dk_retryMine(int tries);

static void dk_retryMine(int tries) {
    if (gMineHooked) return;
    dk_hookMine();
    if (gMineHooked) return;
    if (tries >= 15) { dk_log(@"mine hook gave up"); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ dk_retryMine(tries + 1); });
}

@implementation DokaProxy
+ (instancetype)shared {
    static DokaProxy *p; static dispatch_once_t o;
    dispatch_once(&o, ^{ p = [DokaProxy new]; }); return p;
}
- (void)openSettings {
    UIViewController *vc = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (w.isKeyWindow) { vc = w.rootViewController; break; }
        }
    }
    if (!vc) return;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:[DokaSettingsVC new]];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [vc presentViewController:nav animated:YES completion:nil];
}
@end

__attribute__((constructor))
static void doka_init(void) {
    dk_log(@"==== doka-tweak loaded ====");
    [NSURLProtocol registerClass:[DokaProtocol class]];
    dk_installSessionHooks();

    // 「我的」页类可能延迟注册，重试几次
    dk_retryMine(0);
}
