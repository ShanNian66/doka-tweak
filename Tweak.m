#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <string.h>
#import <stdlib.h>

// ============================================================
//  doka-tweak v3 —— 全防御式
//  设计原则：
//   1. 绝不 class_addMethod 到 Swift 类（只读方法表，会崩）
//   2. 每个 hook 都包 @try/@catch，失败即静默跳过，App 照常跑
//   3. 崩溃循环保护：连续启动失败自动进安全模式，不加载任何 hook
//   4. 所有桩返回按二进制里反推出的真实字段补全
// ============================================================

static NSString *const KBase   = @"dk_base";
static NSString *const KKey    = @"dk_key";
static NSString *const KModel  = @"dk_model";
static NSString *const KPrompt = @"dk_prompt";
static NSString *const KSafe   = @"dk_safe_mode";   // YES = 本次不加载 hook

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
    @try {
        va_list ap; va_start(ap, fmt);
        NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSString *line = [s stringByAppendingString:@"\n"];
        NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:dk_logPath()]) {
            [d writeToFile:dk_logPath() atomically:NO];
        } else {
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:dk_logPath()];
            [h seekToEndOfFile];
            [h writeData:d];
            [h closeFile];
        }
    } @catch (__unused NSException *e) { }
}

// ================= 崩溃循环保护 =================
static NSString *dk_markerPath(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"doka-tweak.pending"];
}
static NSString *dk_okPath(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"doka-tweak.ok"];
}

// 返回 YES 表示本次要进安全模式
static BOOL dk_checkSafeMode(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL pending = [fm fileExistsAtPath:dk_markerPath()];
    BOOL ok      = [fm fileExistsAtPath:dk_okPath()];
    if (pending && !ok) {
        // 上次启动了但没跑过 8 秒 → 判定上次崩了
        return YES;
    }
    [[NSData data] writeToFile:dk_markerPath() atomically:NO];
    return NO;
}

static BOOL gSafeMode = NO;
static BOOL gHooked   = NO;

// ================= 常量 =================
static BOOL isMine(NSURLRequest *r) {
    NSString *h = r.URL.host ?: @"";
    return [h containsString:@"dokacdn"] || [h containsString:@"yindoka"];
}

static NSData *jsonData(id o) {
    if (!o || ![NSJSONSerialization isValidJSONObject:o]) return nil;
    return [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
}

static NSHTTPURLResponse *resp200(NSURLRequest *req, NSString *ctype) {
    return [[NSHTTPURLResponse alloc] initWithURL:req.URL statusCode:200
                                      HTTPVersion:@"HTTP/1.1"
                                     headerFields:@{@"Content-Type": ctype ?: @"application/json"}];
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
static NSArray *kPlacements(void){ return @[@"left", @"center", @"right"]; }
static NSArray *kPoses(void)     { return @[@"standing", @"seated", @"squatting", @"unknown"]; }
static NSArray *kAnchors(void)   { return @[@"eyes", @"chest", @"waist", @"knee", @"none"]; }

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

static NSDictionary *normalizePlan(id p, NSInteger idx, NSString *dist, NSString *zoom) {
    NSMutableDictionary *o = [NSMutableDictionary dictionary];
    if (![p isKindOfClass:[NSDictionary class]]) p = @{};

    NSString *planID = [p[@"planID"] isKindOfClass:[NSString class]] ? p[@"planID"]
                      : [NSString stringWithFormat:@"p%ld", (long)idx + 1];
    NSString *shot   = pickEnum(p[@"shotSize"] ?: p[@"shot_size"], kShotSizes(), @"halfBody");
    NSString *place  = pickEnum(p[@"placement"], kPlacements(), @"center");
    NSString *pose   = pickEnum(p[@"pose"], kPoses(), @"standing");
    NSString *anchor = pickEnum(p[@"cameraHeightAnchor"] ?: p[@"camera_height_anchor"], kAnchors(), @"eyes");

    double tz = [p[@"targetZoom"] doubleValue];
    if (tz <= 0) tz = [p[@"target_zoom"] doubleValue];
    if (tz <= 0) tz = 2.0;
    tz = MAX(0.5, MIN(10.0, tz));

    NSString *reason = [p[@"reason"] isKindOfClass:[NSString class]] ? p[@"reason"]
                     : ([p[@"composeReason"] isKindOfClass:[NSString class]] ? p[@"composeReason"] : @"");
    if (!reason.length) reason = @"主体位置与留白更均衡";

    NSString *za = pickEnum(p[@"zoom_action"], @[@"in", @"out", @"none"], nil);
    if (!za) {
        double cur = [zoom doubleValue]; if (cur <= 0) cur = 1.0;
        za = (tz > cur * 1.05) ? @"in" : ((tz < cur * 0.95) ? @"out" : @"none");
    }
    double d = [p[@"target_distance_m"] doubleValue];
    if (d <= 0) d = distanceForShot(shot);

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
    o[@"target_distance_m"] = @(d);
    o[@"zoom_action"] = za;
    o[@"reason"] = reason;
    o[@"composeReason"] = reason;
    if ([p[@"filterID"] isKindOfClass:[NSString class]])   o[@"filterID"] = p[@"filterID"];
    if ([p[@"filterName"] isKindOfClass:[NSString class]]) o[@"filterName"] = p[@"filterName"];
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
"3. cropRect 是建议取景框，必须满足 x>=0, y>=0, x+width<=1, y+height<=1。\n"
"4. subjectRect 是主体包围框，规则同上。\n"
"5. 数值字段必须是数字，不加引号、不加单位。\n"
"\n"
"【枚举取值（只能用这些）】\n"
"- shotSize: closeUp(头肩≈1.0m) / nineTenths(九分身≈1.6m) / sevenTenths(七分身≈1.8m) "
"/ halfBody(半身≈2.2m) / fullBody(全身≈3.2m)\n"
"- placement: left / center / right\n"
"- pose: standing / seated / squatting / unknown\n"
"- cameraHeightAnchor: eyes / chest / waist / knee / none\n"
"- zoom_action: in / out / none\n"
"- decision: ok / no_person / need_subject_selection\n"
"\n"
"【判断依据】\n"
"- 看主体的身高比、脸高比、留白、姿态，判断当前几分身，再给目标 shotSize。\n"
"- 三分法：主体眼睛放在画面上三分之一线附近，横向按 placement 偏移。\n"
"- 主体必须完整：cropRect 包住主体，头顶脚底各留至少 2% 余量。\n"
"- 背景杂乱时用更近的 shotSize 裁掉杂物。\n"
"- targetZoom 与 shotSize 匹配（主摄 1x 基准）：closeUp≈2.5-3x、nineTenths≈2x、"
"sevenTenths≈1.7x、halfBody≈1.3x、fullBody≈1x。\n"
"- 没有人 / 主体太小（身高不足画面 15%）/ 严重虚化：decision=no_person，plans=[]。\n"
"- 多人无法确定主体：decision=need_subject_selection，plans=[]。\n"
"- 其余 decision=ok，plans 给 1-3 个，displayRank 从 1 递增。\n"
"\n"
"【reason】中文，不超过 40 字。\n"
"\n"
"【输出结构】\n"
"{\"decision\":\"ok\",\"plans\":[{\"planID\":\"p1\",\"displayRank\":1,"
"\"cropRect\":{\"x\":0.08,\"y\":0.04,\"width\":0.84,\"height\":0.92},"
"\"subjectRect\":{\"x\":0.32,\"y\":0.18,\"width\":0.36,\"height\":0.62},"
"\"shotSize\":\"halfBody\",\"placement\":\"center\",\"pose\":\"standing\","
"\"cameraHeightAnchor\":\"eyes\",\"targetZoom\":1.3,\"zoom_action\":\"in\","
"\"reason\":\"主体偏左，右移取景并推近到半身\"}]}";

// ================= 参考图（回填给客户端，让本地引擎有对照） =================
static NSData *gRefImage = nil;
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
    if (!f) {
        // 可能是流式 body
        NSInputStream *s = req.HTTPBodyStream;
        if (s) {
            [s open];
            NSMutableData *buf = [NSMutableData data];
            uint8_t tmp[8192]; NSInteger n;
            while ((n = [s read:tmp maxLength:sizeof(tmp)]) > 0) [buf appendBytes:tmp length:n];
            [s close];
            f = parseMultipart(buf, req.allHTTPHeaderFields[@"Content-Type"]);
        }
    }
    NSData *img = f[@"__image"];
    NSString *base = cfg(KBase), *key = cfg(KKey), *model = cfg(KModel);
    NSString *requestID = f[@"request_id"] ?: [[NSUUID UUID] UUIDString];

    dk_log(@"compose: fields=%@ img=%lu base=%@ model=%@",
           [[f allKeys] componentsJoinedByString:@","],
           (unsigned long)img.length, base.length ? @"set" : @"EMPTY",
           model.length ? model : @"EMPTY");

    NSMutableDictionary *envelope = [@{
        @"protocolVersion": @"bob-2",
        @"requestID": requestID,
        @"algorithmVersion": @"2.2.36",
        @"policyVersion": @"bob-core-p0-v17",
        @"evaluationSource": @"cloud",
        @"compositionMode": @"bob",
        @"decision": @"no_person",
        @"plans": @[],
        @"filterRecommendations": @[]
    } mutableCopy];

    if (!base.length || !model.length || !img.length) {
        dk_log(@"compose: 配置不全或缺图，返回 no_person");
        send(req, envelope, cb);
        return;
    }
    setRefImage(img);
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
                dk_log(@"compose: 上游失败 %@", e.localizedDescription);
                send(req, envelope, cb); return;
            }
            NSString *txt = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
            id outer = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            NSString *content = nil;
            if ([outer isKindOfClass:[NSDictionary class]] && outer[@"choices"])
                content = outer[@"choices"][0][@"message"][@"content"];
            NSString *json = content.length ? content : txt;
            if ([json containsString:@"```"]) {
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
                dk_log(@"compose: 模型没吐 JSON");
                send(req, envelope, cb); return;
            }
            NSData *jd = [[json substringWithRange:NSMakeRange(a.location, b.location - a.location + 1)]
                          dataUsingEncoding:NSUTF8StringEncoding];
            id obj = [NSJSONSerialization JSONObjectWithData:jd options:0 error:nil];
            if (![obj isKindOfClass:[NSDictionary class]]) { send(req, envelope, cb); return; }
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
            dk_log(@"compose: ok decision=%@ plans=%lu", decision, (unsigned long)out.count);
            send(req, envelope, cb);
        } @catch (NSException *ex) {
            dk_log(@"compose: 异常 %@", ex.reason);
            send(req, envelope, cb);
        }
    };
    [[[NSURLSession sharedSession] dataTaskWithRequest:r completionHandler:done] resume];
}

// ================= 桩（按真实字段补全） =================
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
    if ([path hasSuffix:@"/app/version_doka"])
        return @{@"version": @"2.2.36", @"build": @17, @"force_update": @NO, @"notice": @""};

    if ([path containsString:@"/apple/vip-detail"])
        return vipDetail();

    if ([path containsString:@"/security/v1/sessions"]) {
        NSMutableDictionary *m = [entitlementFields() mutableCopy];
        [m addEntriesFromDictionary:@{
            @"session_id": @"local-session", @"ticket": @"local-ticket",
            @"installation_id": @"local", @"expires_in": @86400,
            @"user": @{@"id": @"local", @"nickname": @"本地用户", @"vip": @YES,
                       @"retouch_balance": @9999, @"avatar": @""}}];
        return m;
    }
    if ([path containsString:@"/security/v1/installations"])
        return @{@"installation_id": @"local", @"ticket": @"local-ticket", @"verified": @YES,
                 @"policy_versions": @[@"romy-p0-v17", @"bob-core-p0-v17"], @"expires_in": @86400};
    if ([path containsString:@"/security/v1/challenges"])
        return @{@"challenge": @"local", @"nonce": @"local", @"expires_in": @300};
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
        return @{@"ticket": @"local-ticket", @"expires_in": @86400};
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

// ================= 拦截器 =================
@interface DokaProtocol : NSURLProtocol @end

@implementation DokaProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)r {
    if ([NSURLProtocol propertyForKey:@"dk_handled" inRequest:r]) return NO;
    return isMine(r);
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r { return r; }
- (void)stopLoading { }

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

        if ([path isEqualToString:kRefPath]) {
            NSData *img = getRefImage();
            if (!img.length) img = [@"none" dataUsingEncoding:NSUTF8StringEncoding];
            cb(img, resp200(req, @"image/jpeg"), nil);
            return;
        }
        if ([path containsString:@"/ai_camera/ai_photo/v1"]) {
            dispatch_async(dispatch_get_global_queue(0, 0), ^{ handleCompose(req, cb); });
            return;
        }
        if ([path containsString:@"/ai_camera/bob/v1/rank"]) {
            send(req, @{@"ranking": @[], @"best": @""}, cb);
            return;
        }
        if ([path containsString:@"/ai_camera/ai_photo/v2/tasks"]) {
            send(req, @{@"task_id": [[NSUUID UUID] UUIDString], @"status": @"succeeded",
                        @"progress": @1.0, @"images": @[], @"image_url": @"",
                        @"result_url": @"", @"balance": @9999}, cb);
            return;
        }
        send(req, stubFor(path), cb);
    } @catch (NSException *ex) {
        dk_log(@"protocol 异常 %@", ex.reason);
    }
}
@end

// ================= 会话配置注入（安全 swizzle，不碰 Swift 类） =================
static BOOL gPatching = NO;

static void dk_ensureProtocol(NSURLSessionConfiguration *cfgObj) {
    if (!cfgObj || gPatching) return;
    Class pc = objc_getClass("DokaProtocol");
    if (!pc) return;
    @try {
        Ivar iv = class_getInstanceVariable([NSURLSessionConfiguration class], "_protocolClasses");
        if (iv) {
            id cur = object_getIvar(cfgObj, iv);
            NSMutableArray *ps = [cur isKindOfClass:[NSArray class]] ? [cur mutableCopy] : [NSMutableArray array];
            for (id c in ps) if ((Class)c == pc) return;
            [ps insertObject:pc atIndex:0];
            object_setIvar(cfgObj, iv, ps);
            return;
        }
        NSArray *cur = [cfgObj protocolClasses];
        NSMutableArray *ps = cur ? [cur mutableCopy] : [NSMutableArray array];
        for (id c in ps) if ((Class)c == pc) return;
        [ps insertObject:pc atIndex:0];
        gPatching = YES;
        [cfgObj setProtocolClasses:ps];
        gPatching = NO;
    } @catch (NSException *ex) {
        gPatching = NO;
        dk_log(@"ensureProtocol 异常 %@", ex.reason);
    }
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
- (void)dk_setProtocolClasses:(NSArray *)a {
    [self dk_setProtocolClasses:a];
    dk_ensureProtocol(self);
}
- (NSArray *)dk_protocolClasses {
    NSArray *a = [self dk_protocolClasses];
    Class pc = objc_getClass("DokaProtocol");
    if (!pc || ![a isKindOfClass:[NSArray class]]) return a;
    for (id c in a) if (c == pc) return a;
    NSMutableArray *m = [a mutableCopy];
    if (!m) return a;
    [m insertObject:pc atIndex:0];
    return m;
}
@end

// 只交换本类已实现的方法，绝不 class_addMethod 到可能只读的类
static void dk_swz(Class cls, SEL orig, SEL repl, BOOL clsMethod) {
    @try {
        Class target = clsMethod ? object_getClass(cls) : cls;
        Method m1 = clsMethod ? class_getClassMethod(cls, orig) : class_getInstanceMethod(cls, orig);
        Method m2 = clsMethod ? class_getClassMethod(cls, repl) : class_getInstanceMethod(cls, repl);
        if (!m1 || !m2 || m1 == m2) return;
        // 必须是该类自己实现的方法，否则交换会改到父类（波及全进程）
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
        dk_log(@"swz %s", sel_getName(orig));
    } @catch (NSException *ex) {
        dk_log(@"swz 失败 %s: %@", sel_getName(orig), ex.reason);
    }
}

static void dk_installSessionHooks(void) {
    Class c = [NSURLSessionConfiguration class];
    dk_swz(c, @selector(defaultSessionConfiguration), @selector(dk_defaultSessionConfiguration), YES);
    dk_swz(c, @selector(ephemeralSessionConfiguration), @selector(dk_ephemeralSessionConfiguration), YES);
    dk_swz(c, @selector(backgroundSessionConfigurationWithIdentifier:),
           @selector(dk_backgroundSessionConfigurationWithIdentifier:), YES);
    dk_swz(c, @selector(setProtocolClasses:), @selector(dk_setProtocolClasses:), NO);
    dk_swz(c, @selector(protocolClasses), @selector(dk_protocolClasses), NO);
}

// ================= WKWebView：协议页本地渲染 =================
// WKWebView 不走 NSURLProtocol，只能换掉 loadRequest
static NSString *dk_localHTML(NSString *path) {
    BOOL privacy = [path containsString:@"privacy_policy"];
    NSString *title = privacy ? @"隐私政策" : @"用户协议";
    return [NSString stringWithFormat:
        @"<html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
        "<style>body{font-family:-apple-system;padding:20px;line-height:1.7;color:#222}"
        "h1{font-size:20px}small{color:#888}</style></head><body>"
        "<h1>%@</h1><p>本应用为个人自用离线版本，不向任何第三方服务器上传数据。</p>"
        "<p>相机、相册与滤镜处理全部在本机完成。AI 构图功能由你自行配置的模型接口提供，"
        "请求只发送到你填写的地址。</p>"
        "<p>本机不收集设备标识、位置信息或使用行为。</p>"
        "<small>Doka %@ · 离线版</small></body></html>", title, @"2.2.36"];
}

@interface WKWebView (DokaFix) @end
@implementation WKWebView (DokaFix)
- (WKNavigation *)dk_loadRequest:(NSURLRequest *)req {
    @try {
        NSString *path = req.URL.path ?: @"";
        if (isMine(req) && [path containsString:@"/web/"]) {
            dk_log(@"web 本地渲染 %@", path);
            [self loadHTMLString:dk_localHTML(path) baseURL:req.URL];
            return nil;
        }
    } @catch (__unused NSException *ex) { }
    return [self dk_loadRequest:req];
}
@end

static void dk_installWebHooks(void) {
    dk_swz([WKWebView class], @selector(loadRequest:), @selector(dk_loadRequest:), NO);
}

// ================= 设置页 =================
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

    self.status = [self label:(gSafeMode ? @"⚠️ 安全模式：上次启动可能崩溃，拦截已关闭"
                                        : @"未测试")];

    UIScrollView *sv = [[UIScrollView alloc] init];
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:sv];
    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self label:@"接口地址（OpenAI 兼容，含 /v1）"], self.base,
        [self label:@"API Key"], self.key,
        [self label:@"模型（点右侧「选」拉取列表）"], self.model,
        [self label:@"系统提示词（按 Bob 契约输出 JSON）"], self.prompt,
        [self button:@"恢复默认提示词" action:@selector(resetPrompt)],
        [self button:@"测试连接" action:@selector(test)],
        [self button:@"保存" action:@selector(save)],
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
    if (s.length > 1800) s = [s substringFromIndex:s.length - 1800];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"拦截日志"
        message:s preferredStyle:UIAlertControllerStyleAlert];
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

// ================= 入口 =================
@interface DokaProxy : NSObject
+ (instancetype)shared;
- (void)openSettings;
@end

@implementation DokaProxy
+ (instancetype)shared {
    static DokaProxy *p; static dispatch_once_t o;
    dispatch_once(&o, ^{ p = [DokaProxy new]; }); return p;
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

// 全局 hook UIViewController.viewDidAppear:（系统类，方法表可写，安全）
// 绝不对 Swift 类做 class_addMethod
static char kEntryKey;

@interface UIViewController (DokaEntry) @end
@implementation UIViewController (DokaEntry)

- (void)dk_viewDidAppear:(BOOL)animated {
    [self dk_viewDidAppear:animated];
    @try {
        NSString *cn = NSStringFromClass([self class]);
        if ([cn containsString:@"MineViewController"]) {
            if (objc_getAssociatedObject(self, &kEntryKey)) return;
            objc_setAssociatedObject(self, &kEntryKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [self dk_addEntryButton];
            dk_log(@"我的页入口已添加: %@", cn);
        }
    } @catch (NSException *ex) { dk_log(@"entry 异常 %@", ex.reason); }
}

- (void)dk_addEntryButton {
    UIView *v = self.view;
    if (!v) return;
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:@"AI 模型设置" forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    b.backgroundColor = [UIColor tertiarySystemFillColor];
    b.layer.cornerRadius = 15;
    b.contentEdgeInsets = UIEdgeInsetsMake(7, 14, 7, 14);
    [b sizeToFit];
    // 用 frame + autoresizing，不建约束，避免约束冲突崩溃
    CGFloat safeTop = v.safeAreaInsets.top;
    CGRect r = b.frame;
    r.origin.x = v.bounds.size.width - r.size.width - 14;
    r.origin.y = safeTop + 8;
    b.frame = r;
    b.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
    [b addTarget:[DokaProxy shared] action:@selector(openSettings)
        forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:b];
    [v bringSubviewToFront:b];
}
@end

static void dk_installEntryHook(void) {
    dk_swz([UIViewController class], @selector(viewDidAppear:), @selector(dk_viewDidAppear:), NO);
}

__attribute__((constructor))
static void doka_init(void) {
    @try {
        gSafeMode = dk_checkSafeMode();
        if (gSafeMode) {
            dk_log(@"==== 安全模式：跳过全部 hook（上次启动未完成，疑似崩溃）====");
            return;
        }
        dk_log(@"==== doka-tweak v3 loaded ====");
        [NSURLProtocol registerClass:[DokaProtocol class]];
        dk_installSessionHooks();
        dk_installWebHooks();
        dk_installEntryHook();
        gHooked = YES;

        // 跑过 8 秒就算启动成功，清掉 pending 标记
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                [[NSFileManager defaultManager] removeItemAtPath:dk_markerPath() error:nil];
                [[NSData data] writeToFile:dk_okPath() atomically:NO];
                dk_log(@"启动成功，已清除崩溃标记");
            } @catch (__unused NSException *e) { }
        });
    } @catch (NSException *ex) {
        dk_log(@"init 异常 %@", ex.reason);
    }
}
