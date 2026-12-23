#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

__attribute__((constructor))
static void doka_tweak_init(void) {
    NSLog(@"[doka-tweak] loaded v0.1");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIWindow *win = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)s).windows) {
                    if (w.isKeyWindow) { win = w; break; }
                }
            }
        }
        UIViewController *vc = win.rootViewController;
        while (vc.presentedViewController) { vc = vc.presentedViewController; }
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Doka Tweak"
                                                                  message:@"dylib 注入成功，本地评估保留"
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:a animated:YES completion:nil];
    });
}
