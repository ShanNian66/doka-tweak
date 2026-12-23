#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// ================= 配置 =================
@class DokaProxy;

static NSString *const KBase  = @"dk_base";
static NSString *const KKey   = @"dk_key";
static NSString *const KModel = @"dk_model";
static NSString *const KPrompt= @"dk_prompt";

static NSString *cfg(NSString *k) {
    return [[NSUserDefaults standardUserDefaults] stringForKey:k] ?: @"";
}
static void setCfg(NSString *k, NSString *v) {
    [[NSUserDefaults standardUserDefaults] setObject:(v ?: @"") forKey:k];
}
static BOOL isMine(NSURLRequest *r) {
    NSString *h = r.URL.host ?: @"";
    return [h containsString:@"dokacdn"] || [h containsString:@"yindoka"];
}

static NSData *jsonData(id o) {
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
    NSRange br = [ctype rangeOfString:@"boundary="];
    if (br.location == NSNotFound || !body) return nil;
    NSString *boundary = [ctype substringFromIndex:br.location + br.length];
    boundary = [boundary stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\" "]];
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    NSMutableData *img = [NSMutableData data];

    NSString *sep = [NSString stringWithFormat:@"--%@", boundary];
    NSString *raw = [[NSString alloc] initWithData:body encoding:NSISOLatin1StringEncoding];
    if (!raw) return nil;
    NSArray *parts = [raw componentsSeparatedByString:sep];
    for (NSString *p in parts) {
        NSRange hEnd = [p rangeOfString:@"\r\n\r\n"];
        if (hEnd.location == NSNotFound) continue;
        NSString *head = [p substringToIndex:hEnd.location];
        NSRange nameR = [head rangeOfString:@"name=\""];
        if (nameR.location == NSNotFound) continue;
        NSString *rest = [head substringFromIndex:nameR.location + 6];
        NSRange q = [rest rangeOfString:@"\""];
        if (q.location == NSNotFound) continue;
        NSString *name = [rest substringToIndex:q.location];

        NSUInteger start = hEnd.location + 4;
        if (start >= p.length) continue;
        NSString *val = [p substringFromIndex:start];
        if ([val hasSuffix:@"\r\n"]) val = [val substringToIndex:val.length - 2];
        if ([head containsString:@"filename="]) {
            NSData *d = [val dataUsingEncoding:NSISOLatin1StringEncoding];
            if (d) [img appendData:d];
        } else {
            fields[name] = val;
        }
    }
    if (img.length) fields[@"__image"] = img;
    return fields;
}

// ================= 构图处理 =================
static void handleCompose(NSURLRequest *req, void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    NSData *body = req.HTTPBody;
    if (!body && req.HTTPBodyStream) {
        NSInputStream *s = req.HTTPBodyStream;
        [s open];
        NSMutableData *buf = [NSMutableData data];
        uint8_t tmp[4096]; NSInteger n;
        while ((n = [s read:tmp maxLength:sizeof(tmp)]) > 0) [buf appendBytes:tmp length:n];
        [s close];
        body = buf;
    }
    NSDictionary *f = parseMultipart(body, req.allHTTPHeaderFields[@"Content-Type"]);
    NSData *img = f[@"__image"];
    NSString *base = cfg(KBase), *key = cfg(KKey), *model = cfg(KModel);

    if (!base.length || !model.length || !img.length) {
        send(req, @{@"decision": @"no_person", @"plans": @[]}, cb);
        return;
    }

    NSString *times = f[@"compose_times"] ?: @"3";
    NSString *shot  = f[@"shot_type"] ?: @"auto";
    NSString *dist  = f[@"measured_subject_distance_m"] ?: @"";
    NSString *zoom  = f[@"current_zoom_ratio"] ?: @"1";

    NSString *sys = cfg(KPrompt);
    if (!sys.length) sys = @"你是人像构图导演。根据照片给出 1-3 个构图方案，只输出 JSON。";
    NSString *user = [NSString stringWithFormat:
        @"shot_type=%@ compose_times=%@ 当前距离=%@m 当前倍率=%@\n"
        @"输出：{\"decision\":\"ok\",\"plans\":[{\"planID\":\"p1\",\"shotSize\":\"halfBody|fullBody|closeUp|nineTenths|sevenTenths\","
        @"\"placement\":\"left|center|right\",\"cropRect\":{\"x\":0,\"y\":0,\"width\":1,\"height\":1},"
        @"\"targetZoom\":1.5,\"target_distance_m\":1.6,\"zoom_action\":\"in|out|none\",\"composeReason\":\"中文一句话\",\"confidence\":0.8}]}",
        shot, times, dist, zoom];

    NSDictionary *payload = @{@"model": model,
        @"messages": @[@{@"role": @"system", @"content": sys},
                       @{@"role": @"user", @"content": @[
                           @{@"type": @"text", @"text": user},
                           @{@"type": @"image_url", @"image_url": @{@"url":
                               [NSString stringWithFormat:@"data:image/jpeg;base64,%@",
                                [img base64EncodedStringWithOptions:0]]}}]}],
        @"temperature": @0.4};

    NSString *url = [base stringByAppendingString:@"/chat/completions"];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    r.HTTPMethod = @"POST";
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [r setValue:[NSString stringWithFormat:@"Bearer %@", key] forHTTPHeaderField:@"Authorization"];
    r.timeoutInterval = 60;
    r.HTTPBody = jsonData(payload);

    void (^done)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *resp, NSError *e) {
        if (!d || e) {
            send(req, @{@"decision": @"no_person", @"plans": @[]}, cb);
            return;
        }
        NSString *txt = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
        NSRange a = [txt rangeOfString:@"{"];
        NSRange b = [txt rangeOfString:@"}" options:NSBackwardsSearch];
        if (a.location != NSNotFound && b.location > a.location) {
            NSData *j = [[txt substringWithRange:NSMakeRange(a.location, b.location - a.location + 1)]
                dataUsingEncoding:NSUTF8StringEncoding];
            id obj = [NSJSONSerialization JSONObjectWithData:j options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *out = obj;
                if (!out[@"plans"] && out[@"choices"]) {
                    NSString *c = out[@"choices"][0][@"message"][@"content"];
                    NSData *cd = [c dataUsingEncoding:NSUTF8StringEncoding];
                    id o2 = cd ? [NSJSONSerialization JSONObjectWithData:cd options:0 error:nil] : nil;
                    if ([o2 isKindOfClass:[NSDictionary class]]) out = o2;
                }
                send(req, out, cb);
                return;
            }
        }
        send(req, @{@"decision": @"no_person", @"plans": @[]}, cb);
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

// ================= 拦截（NSURLProtocol，覆盖 Alamofire/AFNetworking） =================
@interface DokaProtocol : NSURLProtocol @end

@implementation DokaProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)r { return isMine(r); }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r { return r; }
- (void)stopLoading { }

- (void)startLoading {
    NSURLRequest *req = self.request;
    NSString *path = req.URL.path ?: @"";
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
                    message:@"检查接口地址 / Key，或手动填写模型名" preferredStyle:UIAlertControllerStyleAlert];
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
    self.prompt.font = [UIFont systemFontOfSize:13];
    self.prompt.layer.borderColor = [UIColor separatorColor].CGColor;
    self.prompt.layer.borderWidth = 1;
    self.prompt.layer.cornerRadius = 8;
    self.prompt.text = cfg(KPrompt);
    self.prompt.translatesAutoresizingMaskIntoConstraints = NO;
    [self.prompt.heightAnchor constraintEqualToConstant:110].active = YES;

    self.status = [self label:@"未测试"];

    UIScrollView *sv = [[UIScrollView alloc] init];
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:sv];
    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self label:@"接口地址（OpenAI 兼容，含 /v1）"], self.base,
        [self label:@"API Key"], self.key,
        [self label:@"模型（点右侧「选」拉取列表）"], self.model,
        [self label:@"系统提示词"], self.prompt,
        [self button:@"测试连接" action:@selector(test)],
        [self button:@"保存" action:@selector(save)],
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

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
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

static void installEntry(void) {
    UIWindow *win = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) { if (w.isKeyWindow) { win = w; break; } }
    }
    if (!win) return;
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(win.bounds.size.width - 56, 120, 44, 44);
    b.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];
    b.layer.cornerRadius = 22;
    [b setTitle:@"⚙︎" forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [b addTarget:[DokaProxy shared] action:@selector(openSettings) forControlEvents:UIControlEventTouchUpInside];
    [win addSubview:b];
}

@implementation DokaProxy
+ (instancetype)shared { static DokaProxy *p; static dispatch_once_t o; dispatch_once(&o, ^{ p = [DokaProxy new]; }); return p; }
- (void)openSettings {
    UIViewController *vc = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (w.isKeyWindow) { vc = w.rootViewController; break; }
        }
    }
    while (vc.presentedViewController) vc = vc.presentedViewController;
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:[DokaSettingsVC new]];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [vc presentViewController:nav animated:YES completion:nil];
}
@end

__attribute__((constructor))
static void doka_init(void) {
    NSLog(@"[doka-tweak] loaded");
    [NSURLProtocol registerClass:[DokaProtocol class]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ installEntry(); });
}
