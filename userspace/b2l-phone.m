// SPDX-License-Identifier: BSD-2-Clause
// Phone bridge, stage 1 (diagnostic): injected into MobilePhone.app by the kernel
// (b2l_exec_graphics_diag.h; AMFI dyld policy call 90 for that pid only, b2l_amfi_constraint.h).
//
// The Phone app does not know the Fake Carrier server. Before any hook can send the dialed number to the
// server, this library only watches and writes down what the Phone app does:
//   - launch: bundle id, iOS version, uid, the log file it picked;
//   - every control action (UIApplication sendAction:to:from:forEvent:);
//   - every touch that ends (UIWindow sendEvent:), with the hit view's accessibility label / identifier / text;
//   - the window and view tree whenever it changes (class, accessibility label, identifier, text);
//   - whether the process itself reaches the Fake Carrier server (GET /api/health).
// Nothing is dialed, changed, or sent to the server. Kill switch: boot-arg b2l_phone_inject=0.
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static FILE *b2l_plog_file;
static pthread_mutex_t b2l_plog_lock = PTHREAD_MUTEX_INITIALIZER;
static NSString *b2l_last_signature;

static void b2l_plog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

static void b2l_plog(NSString *format, ...)
{
    va_list ap;
    va_start(ap, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char stamp[24];
    strftime(stamp, sizeof(stamp), "%H:%M:%S", &tmv);
    pthread_mutex_lock(&b2l_plog_lock);
    FILE *f = b2l_plog_file;
    if (f) {
        fprintf(f, "[%s] %s\n", stamp, message.UTF8String);
        fflush(f);
    }
    pthread_mutex_unlock(&b2l_plog_lock);
    NSLog(@"[b2l-phone] %@", message);
}

static void b2l_plog_open(void)
{
    NSString *logs = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray<NSString *> *candidates = @[
        @"/private/var/mobile/Library/Logs/b2l-phone.log",
        [logs stringByAppendingPathComponent:@"b2l-phone.log"],
        @"/tmp/b2l-phone.log",
    ];
    for (NSString *path in candidates) {
        FILE *f = fopen(path.fileSystemRepresentation, "a");
        if (f) {
            b2l_plog_file = f;
            b2l_plog(@"LOG opened at %@", path);
            return;
        }
    }
}

static NSString *b2l_control_info(id object)
{
    if (!object) return @"-";
    NSMutableString *s = [NSMutableString stringWithString:NSStringFromClass([object class])];
    if ([object respondsToSelector:@selector(accessibilityLabel)]) {
        NSString *label = [object accessibilityLabel];
        if (label.length) [s appendFormat:@" label=\"%@\"", label];
    }
    if ([object respondsToSelector:@selector(accessibilityIdentifier)]) {
        NSString *ident = [object accessibilityIdentifier];
        if (ident.length) [s appendFormat:@" id=\"%@\"", ident];
    }
    if ([object respondsToSelector:@selector(accessibilityValue)]) {
        id value = [object accessibilityValue];
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) [s appendFormat:@" value=\"%@\"", value];
    }
    if ([object isKindOfClass:[UILabel class]]) {
        NSString *text = [(UILabel *)object text];
        if (text.length) [s appendFormat:@" text=\"%@\"", text];
    } else if ([object isKindOfClass:[UITextField class]]) {
        NSString *text = [(UITextField *)object text];
        if (text.length) [s appendFormat:@" text=\"%@\"", text];
    } else if ([object isKindOfClass:[UIButton class]]) {
        NSString *title = [(UIButton *)object currentTitle];
        if (title.length) [s appendFormat:@" title=\"%@\"", title];
    }
    return s;
}

static void b2l_scan_windows(NSString *why, BOOL force)
{
    NSMutableString *sig = [NSMutableString string];
    NSMutableString *out = [NSMutableString string];
    int budget = 160;
    NSUInteger window_count = 0;
    NSArray<UIScene *> *scenes = [UIApplication sharedApplication].connectedScenes.allObjects;
    for (UIScene *scene in scenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *window_scene = (UIWindowScene *)scene;
        for (UIWindow *window in window_scene.windows) {
            window_count++;
            [out appendFormat:@"WINDOW %@ %@ hidden=%d alpha=%.2f\n", NSStringFromClass([window class]), b2l_control_info(window), window.hidden, window.alpha];
            [sig appendFormat:@"W%@|", NSStringFromClass([window class])];
            if (budget <= 0) continue;
            /* iterative DFS with a fixed stack: the view tree can be deep and wide */
            UIView *stack[192];
            int depth[192];
            int top = 0;
            stack[top] = window;
            depth[top] = 0;
            top++;
            while (top > 0 && budget > 0) {
                top--;
                UIView *v = stack[top];
                int d = depth[top];
                budget--;
                [out appendFormat:@"%*s%@ %@ frame=%@\n", (d + 1) * 2, "", NSStringFromClass([v class]), b2l_control_info(v), NSStringFromCGRect(v.frame)];
                [sig appendFormat:@"%@|%@|", NSStringFromClass([v class]), b2l_control_info(v)];
                if (d >= 9) continue;
                NSArray<UIView *> *subs = v.subviews;
                for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--) {
                    if (top >= 192) break;
                    stack[top] = subs[(NSUInteger)i];
                    depth[top] = d + 1;
                    top++;
                }
            }
        }
    }
    if (window_count == 0) {
        [sig appendString:@"nowindow"];
        [out appendString:@"(no UIWindowScene window yet)\n"];
    }
    if (!force && b2l_last_signature && [b2l_last_signature isEqualToString:sig]) return;
    b2l_last_signature = [sig copy];
    b2l_plog(@"UI %@ windows=%lu\n%@", why, (unsigned long)window_count, out);
}

@interface UIApplication (B2LPhoneBridge)
- (BOOL)b2l_phone_sendAction:(SEL)action to:(id)target from:(id)sender forEvent:(UIEvent *)event;
@end

@implementation UIApplication (B2LPhoneBridge)
- (BOOL)b2l_phone_sendAction:(SEL)action to:(id)target from:(id)sender forEvent:(UIEvent *)event
{
    b2l_plog(@"SENDACTION sel=%@ target=%@ sender=%@", NSStringFromSelector(action),
             target ? NSStringFromClass([target class]) : @"-", b2l_control_info(sender));
    return [self b2l_phone_sendAction:action to:target from:sender forEvent:event];
}
@end

@interface UIWindow (B2LPhoneBridge)
- (void)b2l_phone_sendEvent:(UIEvent *)event;
@end

@implementation UIWindow (B2LPhoneBridge)
- (void)b2l_phone_sendEvent:(UIEvent *)event
{
    if (event.type == UIEventTypeTouches) {
        for (UITouch *touch in event.allTouches) {
            if (touch.phase != UITouchPhaseEnded && touch.phase != UITouchPhaseCancelled) continue;
            if (touch.view.window != self) continue;
            NSMutableString *chain = [NSMutableString string];
            UIView *v = touch.view;
            for (int i = 0; v && i < 8; i++, v = v.superview) {
                if (i) [chain appendString:@" <- "];
                [chain appendString:b2l_control_info(v)];
            }
            b2l_plog(@"TOUCH %@ phase=%ld view=%@", NSStringFromClass([self class]), (long)touch.phase, chain);
        }
    }
    [self b2l_phone_sendEvent:event];
}
@end

static void b2l_phone_swizzle(Class cls, SEL original, SEL replacement)
{
    Method from = class_getInstanceMethod(cls, original);
    Method to = class_getInstanceMethod(cls, replacement);
    if (from && to) method_exchangeImplementations(from, to);
    else b2l_plog(@"SWIZZLE failed %@ %@", NSStringFromClass(cls), NSStringFromSelector(original));
}

__attribute__((constructor)) static void b2l_phone_init(void)
{
    b2l_plog_open();
    NSBundle *bundle = [NSBundle mainBundle];
    b2l_plog(@"LOADED pid=%d uid=%u bundle=%@ iOS=%@", getpid(), (unsigned)getuid(), bundle.bundleIdentifier ?: @"?",
             [UIDevice currentDevice].systemVersion);
    b2l_phone_swizzle([UIApplication class], @selector(sendAction:to:from:forEvent:), @selector(b2l_phone_sendAction:to:from:forEvent:));
    b2l_phone_swizzle([UIWindow class], @selector(sendEvent:), @selector(b2l_phone_sendEvent:));

    dispatch_async(dispatch_get_main_queue(), ^{
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                            (void)note;
                            b2l_plog(@"NOTE app did become active");
                            b2l_scan_windows(@"active", YES);
                        }];
        [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                            (void)note;
                            b2l_plog(@"NOTE app will resign active");
                        }];
        b2l_scan_windows(@"launch", YES);
        [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
            (void)timer;
            b2l_scan_windows(@"scan", NO);
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            b2l_scan_windows(@"t+4s", YES);
        });
    });

    NSURL *url = [NSURL URLWithString:@"https://fake-carrier.stuttgart-vr1.workers.dev/api/health"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 12.0;
    [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        NSString *body = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        if (body.length > 160) body = [body substringToIndex:160];
        b2l_plog(@"NET health status=%ld error=%@ body=%@", (long)http.statusCode, error.localizedDescription ?: @"-", body ?: @"");
    }];
}
