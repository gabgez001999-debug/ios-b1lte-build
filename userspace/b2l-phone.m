// SPDX-License-Identifier: BSD-2-Clause
// Phone bridge, stage 2: the original Phone app calls over Wi-Fi through the Fake Carrier server.
//
// One library, two processes (inserted by b2l_exec_graphics_diag.h):
//   MobilePhone  - the green button, Recents and Contacts end in b2l_forward(): the number goes to SpringBoard.
//   SpringBoard  - holds the connection to the server, so the phone rings on every screen; draws the call screen; plays and
//                  records; shows signal bars and the carrier's name while the server is reached, and none otherwise.
// Audio: 16 kHz mono mu-law, 40 ms a frame, over the WebSocket. The microphone is read from /dev/hakios-mic (B2LMic.h).
// This is not a telephone network: emergency numbers cannot be reached, and the phone says so.
// Kill switch: boot-arg b2l_phone_inject=0. Log: /private/var/mobile/Library/Logs/b2l-phone.log
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <notify.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define SERVER @"https://fake-carrier.stuttgart-vr1.workers.dev"
#define SERVICE @"444"
#define DIAL_FILE @"/private/var/mobile/Library/b2l-phone-dial.txt"
#define STATE_FILE @"/private/var/mobile/Library/Preferences/dev.b2l.phone.plist"
#define GUARD_FILE "/private/var/mobile/Library/b2l-phone-starting"
#define DIAL_NOTE "dev.b2l.phone.dial"

static void plog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void plog(NSString *format, ...)
{
    static FILE *file;
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    va_list ap;
    va_start(ap, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    time_t now = time(NULL);
    struct tm tm;
    char stamp[24];
    localtime_r(&now, &tm);
    strftime(stamp, sizeof(stamp), "%d.%m %H:%M:%S", &tm);
    pthread_mutex_lock(&lock);
    if (!file) file = fopen("/private/var/mobile/Library/Logs/b2l-phone.log", "a");
    if (file) { fprintf(file, "[%s %s] %s\n", stamp, getprogname(), message.UTF8String); fflush(file); }
    pthread_mutex_unlock(&lock);
}

static NSString *digits_of(NSString *text)
{
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c >= '0' && c <= '9') [out appendFormat:@"%c", (char)c];
    }
    return out;
}

static NSString *pretty(NSString *n)
{
    return n.length == 8 ? [NSString stringWithFormat:@"%@ %@", [n substringToIndex:4], [n substringFromIndex:4]] : n ?: @"";
}

/* Replaces a method and hands back the old one; a missing class or method is only logged. */
static IMP hook(const char *cls, const char *sel, IMP replacement)
{
    Class c = objc_getClass(cls);
    Method m = c ? class_getInstanceMethod(c, sel_registerName(sel)) : NULL;
    if (!m) { plog(@"hook missing: -[%s %s]", cls, sel); return NULL; }
    IMP old = method_getImplementation(m);
    if (old == replacement) return NULL;
    if (!class_addMethod(c, method_getName(m), replacement, method_getTypeEncoding(m))) method_setImplementation(m, replacement);
    plog(@"hook set: -[%s %s] %s", cls, sel, method_getTypeEncoding(m) ?: "?");
    return old;
}

#pragma mark - MobilePhone

static void b2l_forward(NSString *raw, const char *from)
{
    static CFAbsoluteTime last;
    NSString *number = digits_of(raw);
    if (!number.length) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last < 1.5) return;   /* one tap passes several hooks */
    last = now;
    NSError *error = nil;
    BOOL ok = [number writeToFile:DIAL_FILE atomically:YES encoding:NSUTF8StringEncoding error:&error];
    uint32_t e = notify_post(DIAL_NOTE);
    plog(@"dial (%lu digits) from %s: file=%d notify=%u %@", (unsigned long)number.length, from, ok, e, error.localizedDescription ?: @"");
}

static NSString *entered_digits(id dialer)
{
    @try {
        id text = [dialer valueForKeyPath:@"dialerView.lcdView.text"];
        return [text isKindOfClass:[NSString class]] ? digits_of(text) : @"";
    } @catch (NSException *e) {
        plog(@"dialer text: %@", e.reason);
        return @"";
    }
}

static IMP o_pressed, o_pressed_provider, o_perform, o_enabled;
static void h_pressed(id self, SEL _cmd, id sender)
{
    NSString *n = entered_digits(self);
    if (n.length) b2l_forward(n, "green button");
    else if (o_pressed) ((void (*)(id, SEL, id))o_pressed)(self, _cmd, sender);   /* empty: iOS brings the last number back */
}
static void h_pressed_provider(id self, SEL _cmd, id provider)
{
    NSString *n = entered_digits(self);
    if (n.length) b2l_forward(n, "green button (provider)");
    else if (o_pressed_provider) ((void (*)(id, SEL, id))o_pressed_provider)(self, _cmd, provider);
}
static void h_perform(id self, SEL _cmd, id provider, BOOL video, id identity, NSInteger tty)
{
    NSString *n = entered_digits(self);
    if (n.length) b2l_forward(n, "performCallAction");
    else if (o_perform) ((void (*)(id, SEL, id, BOOL, id, NSInteger))o_perform)(self, _cmd, provider, video, identity, tty);
}
static void h_enabled(id self, SEL _cmd, uintptr_t a, uintptr_t b)
{
    if (o_enabled) ((void (*)(id, SEL, uintptr_t, uintptr_t))o_enabled)(self, _cmd, a, b);
    @try {
        id button = [self valueForKeyPath:@"dialerView.callButton"];
        if ([button isKindOfClass:[UIControl class]]) [(UIControl *)button setEnabled:YES];   /* iOS greys it out without a SIM */
    } @catch (NSException *e) { (void)e; }
}

static NSString *request_number(id request)
{
    @try {
        id value = [request valueForKeyPath:@"handle.value"];
        return [value isKindOfClass:[NSString class]] ? value : @"";
    } @catch (NSException *e) { return @""; }
}
static void h_dial_v1(id self, SEL _cmd, id request) { (void)self; b2l_forward(request_number(request), sel_getName(_cmd)); }
static id h_dial_o1(id self, SEL _cmd, id request) { (void)self; b2l_forward(request_number(request), sel_getName(_cmd)); return nil; }
static id h_dial_o2(id self, SEL _cmd, id request, id completion) { (void)self; (void)completion; b2l_forward(request_number(request), sel_getName(_cmd)); return nil; }

static void phone_hooks(void)
{
    static BOOL dialer, center;
    if (!dialer && objc_getClass("DialerController")) {
        dialer = YES;
        o_pressed = hook("DialerController", "_callButtonPressed:", (IMP)h_pressed);
        o_pressed_provider = hook("DialerController", "_callButtonPressedActionWithCallProvider:", (IMP)h_pressed_provider);
        o_perform = hook("DialerController", "performCallActionForCallProvider:video:senderIdentity:ttyType:", (IMP)h_perform);
        o_enabled = hook("DialerController", "_updateCallButtonEnabledState:updateNameNow:", (IMP)h_enabled);
    }
    if (!center && objc_getClass("TUCallCenter")) {
        center = YES;   /* Recents, Favourites, Contacts, tel: links */
        hook("PHRecentsController", "performDialRequest:", (IMP)h_dial_v1);
        hook("TUCallCenter", "launchAppForDialRequest:completion:", (IMP)h_dial_o2);
        hook("TUCallCenter", "dialWithRequest:", (IMP)h_dial_o1);
        hook("TUCallCenter", "dialWithRequest:completion:", (IMP)h_dial_o2);
        hook("TUCallCenter", "dialWithRequest:completionWithError:", (IMP)h_dial_o2);
    }
}

static void phone_init(void)
{
    plog(@"loaded in MobilePhone");
    phone_hooks();
    dispatch_async(dispatch_get_main_queue(), ^{ phone_hooks(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ phone_hooks(); });
}

#pragma mark - Audio

#define RATE 16000
#define FRAME 640
#define RING 16384          /* 1 s */

static uint8_t ulaw_encode(int s)
{
    int sign = s < 0 ? 0x80 : 0, e = 7;
    if (s < 0) s = -s;
    if (s > 32635) s = 32635;
    s += 132;
    for (int mask = 0x4000; !(s & mask) && e > 0; mask >>= 1) e--;
    return (uint8_t)~(sign | (e << 4) | ((s >> (e + 3)) & 15));
}
static int16_t ulaw_decode(uint8_t b)
{
    int u = (uint8_t)~b, v = ((((u & 15) << 3) + 132) << ((u >> 4) & 7)) - 132;
    return (int16_t)(u & 0x80 ? -v : v);
}

typedef enum { TONE_NONE, TONE_RINGBACK, TONE_INCOMING } tone_t;

static struct {
    os_unfair_lock lock;
    int16_t ring[RING];
    uint32_t head, tail;                /* free running; head - tail = samples waiting */
    bool running;                       /* enough is waiting to play */
    AudioQueueRef queue;
    _Atomic int tone, far;              /* far: how loud the loudspeaker is, for the echo */
    uint64_t tone_at;
    _Atomic bool mic_on, muted;
    _Atomic uint32_t mic_round, played, received;
} au = { .lock = OS_UNFAIR_LOCK_INIT };

static void audio_put(const uint8_t *data, size_t n, bool whole)
{
    os_unfair_lock_lock(&au.lock);
    for (size_t i = 0; i < n; i++) {
        if (au.head - au.tail >= RING) { if (whole) break; au.tail++; }
        au.ring[au.head++ % RING] = ulaw_decode(data[i]);
    }
    if (!whole && au.head - au.tail > RATE * 32 / 100) au.tail = au.head - RATE * 12 / 100;   /* do not let delay build up */
    os_unfair_lock_unlock(&au.lock);
}

static int16_t tone_sample(int tone, uint64_t t)
{
    double s = (double)t / RATE;
    if (tone == TONE_RINGBACK) return fmod(s, 5.0) < 1.0 ? (int16_t)(5000 * sin(2 * M_PI * 425 * s)) : 0;
    double p = fmod(s, 3.0);
    if (p > 1.2) return 0;
    static const double notes[] = { 659.3, 784.0, 987.8, 784.0 };
    double q = fmod(p, 0.15);
    return (int16_t)(9000 * exp(-q * 9) * sin(2 * M_PI * notes[(int)(p / 0.15) % 4] * s));
}

static void audio_fill(void *ctx, AudioQueueRef queue, AudioQueueBufferRef buffer)
{
    (void)ctx;
    int16_t *out = buffer->mAudioData;
    const uint32_t n = RATE / 50;
    int tone = atomic_load(&au.tone), peak = 0;
    os_unfair_lock_lock(&au.lock);
    if (!au.running && au.head - au.tail >= RATE * 12 / 100) au.running = true;
    for (uint32_t i = 0; i < n; i++) {
        int16_t s = 0;
        if (tone) s = tone_sample(tone, au.tone_at++);
        else if (au.running && au.head != au.tail) s = au.ring[au.tail++ % RING];
        else au.running = false;
        out[i] = s;
        if (abs(s) > peak) peak = abs(s);
    }
    os_unfair_lock_unlock(&au.lock);
    int far = atomic_load(&au.far);
    atomic_store(&au.far, peak > far ? peak : far - far / 8);
    atomic_fetch_add(&au.played, 1);
    buffer->mAudioDataByteSize = n * 2;
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

static void audio_start(void)
{
    if (au.queue) return;
    NSError *error = nil;
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:&error];
    [[AVAudioSession sharedInstance] setActive:YES error:&error];
    AudioStreamBasicDescription f = {
        .mSampleRate = RATE, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        .mBytesPerPacket = 2, .mFramesPerPacket = 1, .mBytesPerFrame = 2, .mChannelsPerFrame = 1, .mBitsPerChannel = 16,
    };
    AudioQueueRef q = NULL;
    OSStatus e = AudioQueueNewOutput(&f, audio_fill, NULL, NULL, NULL, 0, &q);
    if (e) { plog(@"audio: no output queue (%d), session %@", (int)e, error); return; }
    os_unfair_lock_lock(&au.lock);
    au.head = au.tail = 0; au.running = false; au.tone_at = 0;
    os_unfair_lock_unlock(&au.lock);
    atomic_store(&au.played, 0); atomic_store(&au.received, 0); atomic_store(&au.far, 0);
    for (int i = 0; i < 4; i++) {
        AudioQueueBufferRef b;
        if (!AudioQueueAllocateBuffer(q, RATE / 50 * 2, &b)) audio_fill(NULL, q, b);
    }
    e = AudioQueueStart(q, NULL);
    plog(@"audio: started (%d) session %@", (int)e, error ?: @"ok");
    au.queue = q;
}

static void audio_stop(void)
{
    atomic_store(&au.mic_on, false);
    atomic_fetch_add(&au.mic_round, 1);
    atomic_store(&au.tone, TONE_NONE);
    if (!au.queue) return;
    AudioQueueRef q = au.queue;
    au.queue = NULL;
    plog(@"audio: stopped, %u buffers played, %u frames received", atomic_load(&au.played), atomic_load(&au.received));
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ AudioQueueStop(q, true); AudioQueueDispose(q, true); });
}

/* 48 kHz s16 from the kernel -> 7.2 kHz low-pass -> every third sample -> mu-law frames */
static void mic_start(void (^send)(NSData *))
{
    uint32_t round = atomic_fetch_add(&au.mic_round, 1) + 1;
    atomic_store(&au.mic_on, true);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        int fd = open("/dev/hakios-mic", O_RDONLY | O_NONBLOCK);
        if (fd < 0) { plog(@"mic: open failed (%s)", strerror(errno)); return; }
        enum { TAPS = 31 };
        float h[TAPS], sum = 0, line[TAPS] = { 0 };
        for (int i = 0; i < TAPS; i++) {
            double x = i - (TAPS - 1) / 2.0, w = 0.54 - 0.46 * cos(2 * M_PI * i / (TAPS - 1));
            h[i] = (float)((x == 0 ? 0.3 : sin(M_PI * 0.3 * x) / (M_PI * x)) * w);
            sum += h[i];
        }
        int at = 0, third = 0, fill = 0, peak = 0;
        uint8_t frame[FRAME];
        uint64_t total = 0;
        float gain = 1;
        while (atomic_load(&au.mic_on) && atomic_load(&au.mic_round) == round) {
            int16_t in[960];
            ssize_t got = read(fd, in, sizeof(in));
            if (got <= 0) { usleep(8000); continue; }
            /* No echo canceller: while the other side is loud on the loudspeaker, the microphone is turned down. */
            float want = atomic_load(&au.muted) ? 0 : atomic_load(&au.far) > 1800 ? 0.08f : 1;
            for (ssize_t i = 0; i < got / 2; i++) {
                line[at] = in[i];
                at = (at + 1) % TAPS;
                total++;
                if (++third < 3) continue;
                third = 0;
                float s = 0;
                for (int k = 0; k < TAPS; k++) s += h[k] * line[(at + k) % TAPS];
                gain += (want - gain) * (want < gain ? 0.02f : 0.002f);
                if (want == 0 && gain < 0.01f) gain = 0;
                int v = (int)(s / sum * gain);
                if (abs(v) > peak) peak = abs(v);
                frame[fill++] = ulaw_encode(v);
                if (fill == FRAME) { fill = 0; send([NSData dataWithBytes:frame length:FRAME]); }
            }
        }
        close(fd);
        plog(@"mic: closed after %.1f s of sound, peak %d", total / 48000.0, peak);
    });
}

#pragma mark - Signal bars and carrier name

static _Atomic bool net_up;
static __weak id net_provider;
static IMP o_info, o_sim, o_info_sb;
static unsigned long long reg_home = 2;

/* The names of the status values are private; the object describes itself, so ask it which value is "registered at home". */
static void learn_status_values(void)
{
    Class c = objc_getClass("STMutableTelephonySubscriptionInfo");
    if (!c) { plog(@"net: no STMutableTelephonySubscriptionInfo"); return; }
    for (unsigned long long v = 0; v < 6; v++) {
        @try {
            id info = [[c alloc] init];
            [info setValue:@(v) forKey:@"registrationStatus"];
            NSString *d = [[info description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            plog(@"net: registrationStatus %llu: %@", v, d);
            NSString *l = d.lowercaseString;
            if ([l containsString:@"home"]) reg_home = v;
        } @catch (NSException *e) { plog(@"net: value %llu: %@", v, e.reason); }
    }
    plog(@"net: using registrationStatus %llu", reg_home);
}

static id fake_info(id real)
{
    if (!atomic_load(&net_up)) return real;
    Class c = objc_getClass("STMutableTelephonySubscriptionInfo");
    id info = real ? [real mutableCopy] : [[c alloc] init];
    NSDictionary *values = @{
        @"SIMStatus": @"kCTSIMSupportSIMStatusReady", @"operatorName": @"Fake Carrier",
        @"registrationStatus": @(reg_home), @"cellularRegistrationStatus": @(reg_home),
        @"signalStrengthBars": @4, @"maxSignalStrengthBars": @4, @"hiddenSIM": @NO,
    };
    for (NSString *key in values) {
        @try { [info setValue:values[key] forKey:key]; }
        @catch (NSException *e) { static int said; if (said++ < 8) plog(@"net: %@: %@", key, e.reason); }
    }
    return info;
}
static id h_info(id self, SEL _cmd, NSInteger slot)
{
    id real = ((id (*)(id, SEL, NSInteger))o_info)(self, _cmd, slot);
    net_provider = self;
    return slot == 1 ? fake_info(real) : real;
}
static BOOL h_sim(id self, SEL _cmd, NSInteger slot)
{
    if (slot == 1 && atomic_load(&net_up)) return YES;
    return ((BOOL (*)(id, SEL, NSInteger))o_sim)(self, _cmd, slot);
}
static id h_info_sb(id self, SEL _cmd)
{
    id real = ((id (*)(id, SEL))o_info_sb)(self, _cmd);
    if (atomic_load(&net_up) && [[real valueForKey:@"signalStrengthBars"] intValue] == 4) return real;
    return fake_info(real);
}

static void net_refresh(void)
{
    @try {
        id manager = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("SBTelephonyManager"), sel_registerName("sharedTelephonyManager"));
        SEL changed = sel_registerName("subscriptionInfoDidChangeForStateProvider:slot:");
        id provider = net_provider;
        if (provider && [manager respondsToSelector:changed]) ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(manager, changed, provider, 1);
        Class agg = objc_getClass("SBStatusBarStateAggregator");
        SEL shared = sel_registerName("sharedInstance");
        if ([agg respondsToSelector:shared]) {
            id a = ((id (*)(id, SEL))objc_msgSend)(agg, shared);
            for (NSString *name in @[@"_updateServiceItem", @"_updateSignalStrengthItem", @"_updateDataNetworkItem"]) {
                SEL s = NSSelectorFromString(name);
                if ([a respondsToSelector:s]) ((void (*)(id, SEL))objc_msgSend)(a, s);
            }
        }
        plog(@"net: shown %s (manager %d provider %d)", atomic_load(&net_up) ? "UP" : "none", manager != nil, provider != nil);
    } @catch (NSException *e) { plog(@"net: refresh %@", e.reason); }
}
static void net_set(BOOL up)
{
    if (atomic_exchange(&net_up, up) != up) net_refresh();
}

#pragma mark - SpringBoard: connection, calls, screen

typedef enum { CALL_NONE, CALL_OUT, CALL_IN, CALL_TALK, CALL_SERVICE, CALL_OVER } call_t;

@interface B2LCarrier : NSObject <NSURLSessionWebSocketDelegate>
@end

@implementation B2LCarrier {
    NSURLSession *_session;
    NSURLSessionWebSocketTask *_ws;
    NSString *_pendingSMS, *_number /* 8 digits */, *_token /* this device's key for it */, *_lastSMS, *_callId, *_peer, *_typed;
    NSDictionary *_early;
    BOOL _open, _active, _connecting;
    int _retry;
    call_t _call;
    CFAbsoluteTime _since;
    NSUInteger _announcement, _serial;                 /* a call's timers check that they still belong to it */
    UIWindow *_window, *_bannerWindow;
    UILabel *_title, *_status, *_note, *_entry;
    UIView *_keys;
    UIButton *_red, *_green, *_mute, *_pad;
    NSTimer *_clock;
}

- (void)start
{
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:STATE_FILE];
    _number = saved[@"number"];
    _token = saved[@"token"];
    if (!_token) _number = nil;
    _lastSMS = saved[@"sms"];
    NSURLSessionConfiguration *c = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    c.timeoutIntervalForRequest = 15;
    _session = [NSURLSession sessionWithConfiguration:c delegate:self delegateQueue:[NSOperationQueue mainQueue]];
    int token;
    __weak B2LCarrier *weak = self;
    uint32_t e = notify_register_dispatch(DIAL_NOTE, &token, dispatch_get_main_queue(), ^(int t) {
        (void)t;
        NSString *n = digits_of([NSString stringWithContentsOfFile:DIAL_FILE encoding:NSUTF8StringEncoding error:nil] ?: @"");
        [[NSFileManager defaultManager] removeItemAtPath:DIAL_FILE error:nil];
        if (n.length) [weak dial:n];
    });
    plog(@"carrier: start, number %@, notify %u", _number ? @"known" : @"new", e);
    [NSTimer scheduledTimerWithTimeInterval:15 repeats:YES block:^(NSTimer *t) { (void)t; [weak keepAlive]; }];
    [self connect];
}

- (void)save
{
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (_number) d[@"number"] = _number;
    if (_token) d[@"token"] = _token;
    if (_lastSMS) d[@"sms"] = _lastSMS;
    [d writeToFile:STATE_FILE atomically:YES];
}

/* POST; the answer arrives on the main queue: status 0 = not reached */
- (void)post:(NSString *)path body:(NSDictionary *)body then:(void (^)(NSInteger status, NSDictionary *json))then
{
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[SERVER stringByAppendingString:path]]];
    r.HTTPMethod = @"POST";
    [r setValue:@"application/json" forHTTPHeaderField:@"content-type"];
    if (_token) [r setValue:_token forHTTPHeaderField:@"x-token"];
    r.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[_session dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (status != 200) plog(@"carrier: %@ -> %ld %@ %@", path, (long)status, error.localizedDescription ?: @"", [json isKindOfClass:[NSDictionary class]] ? json[@"error"] : @"");
        dispatch_async(dispatch_get_main_queue(), ^{ if (then) then(status, [json isKindOfClass:[NSDictionary class]] ? json : @{}); });
    }] resume];
}

- (void)connect
{
    if (_connecting || _open) return;
    _connecting = YES;
    NSString *path = _number ? @"/api/login" : @"/api/register";
    [self post:path body:_number ? @{ @"number": _number } : @{} then:^(NSInteger status, NSDictionary *json) {
        NSDictionary *user = json[@"user"];
        if (status == 200 && user) {
            self->_number = user[@"number"];
            if ([json[@"token"] isKindOfClass:[NSString class]]) self->_token = json[@"token"];
            self->_active = [user[@"active"] boolValue];
            for (NSDictionary *m in json[@"messages"])
                if ([m[@"from"] isEqual:SERVICE] && [m[@"kind"] isEqual:@"sms"] && [m[@"text"] containsString:@"15 digit"]) {
                    BOOL fresh = ![m[@"read"] boolValue] && ![m[@"text"] isEqual:self->_lastSMS];
                    self->_lastSMS = m[@"text"];
                    if (fresh && !self->_active) [self banner:m[@"text"]];
                }
            [self save];
            NSString *url = [NSString stringWithFormat:@"%@/ws?number=%@&client=ios", [SERVER stringByReplacingOccurrencesOfString:@"https" withString:@"wss"], self->_number];
            self->_ws = [self->_session webSocketTaskWithURL:[NSURL URLWithString:url] protocols:@[@"fake-carrier", self->_token ?: @""]];
            [self->_ws resume];
            [self receive:self->_ws];
        } else if ((status == 404 || status == 401) && self->_number) {
            self->_number = self->_token = nil;        /* the server does not know the number any more: take a new one */
            self->_connecting = NO;
            [self connect];
        } else [self lost];
    }];
}

- (void)lost
{
    _open = _connecting = NO;
    [_ws cancel];
    _ws = nil;
    net_set(NO);
    if (_call != CALL_NONE && _call != CALL_OVER) [self over:@"Verbindung verloren" sound:nil];
    int wait = MIN(30, 3 << MIN(_retry++, 3));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, wait * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self connect]; });
}

- (void)URLSession:(NSURLSession *)session webSocketTask:(NSURLSessionWebSocketTask *)task didOpenWithProtocol:(NSString *)protocol
{
    (void)session; (void)protocol;
    if (task != _ws) return;
    _open = YES; _connecting = NO; _retry = 0;
    plog(@"carrier: connected, account %s", _active ? "active" : "disconnected");
    net_set(_active);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    (void)session;
    if (task != _ws) return;
    plog(@"carrier: connection closed: %@", error.localizedDescription ?: @"-");
    [self lost];
}
- (void)URLSession:(NSURLSession *)session webSocketTask:(NSURLSessionWebSocketTask *)task didCloseWithCode:(NSURLSessionWebSocketCloseCode)code reason:(NSData *)reason
{
    (void)session; (void)reason;
    if (task != _ws) return;
    plog(@"carrier: closed by the server (%ld)", (long)code);
    [self lost];
}

- (void)keepAlive
{
    NSURLSessionWebSocketTask *ws = _ws;
    if (!_open || !ws) return;
    __block BOOL answered = NO;
    [ws sendPingWithPongReceiveHandler:^(NSError *e) { if (!e) dispatch_async(dispatch_get_main_queue(), ^{ answered = YES; }); }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (answered || ws != self->_ws) return;
        plog(@"carrier: no answer to a ping (Wi-Fi gone?)");
        [self lost];
    });
}

- (void)receive:(NSURLSessionWebSocketTask *)ws
{
    __weak B2LCarrier *weak = self;
    [ws receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *m, NSError *error) {
        if (error || !m) return;        /* didCompleteWithError follows */
        dispatch_async(dispatch_get_main_queue(), ^{
            B2LCarrier *me = weak;
            if (!me || ws != me->_ws) return;
            if (m.type == NSURLSessionWebSocketMessageTypeData) {
                if (me->_call == CALL_TALK) { atomic_fetch_add(&au.received, 1); audio_put(m.data.bytes, m.data.length, false); }
            } else {
                id json = [NSJSONSerialization JSONObjectWithData:[m.string dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
                if ([json isKindOfClass:[NSDictionary class]]) [me message:json];
            }
            [me receive:ws];
        });
    }];
}

- (void)message:(NSDictionary *)m
{
    NSString *type = m[@"type"];
    if ([type isEqual:@"account"]) {
        _active = [m[@"user"][@"active"] boolValue];
        net_set(_open && _active);
    } else if ([type isEqual:@"message"]) {
        NSDictionary *msg = m[@"message"];
        if (![msg[@"kind"] isEqual:@"sms"]) return;     /* the "notification" repeats the SMS */
        if ([msg[@"text"] containsString:@"15 digit"]) { _lastSMS = msg[@"text"]; [self save]; }
        [self banner:msg[@"text"]];
    } else if ([type isEqual:@"call:incoming"]) {
        [self incoming:m[@"call"]];
    } else if ([type isEqual:@"call:update"]) {
        [self update:m[@"call"]];
    }
}

- (void)after:(double)seconds call:(void (^)(void))block
{
    NSUInteger serial = _serial;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (serial == self->_serial) block(); });
}

- (void)dial:(NSString *)n
{
    plog(@"call: dial, %lu digits", (unsigned long)n.length);
    if (_call != CALL_NONE && _call != CALL_OVER) return;
    _serial++;
    _peer = n; _callId = nil; _typed = @""; _early = nil;
    _call = CALL_OUT;
    [self showCall:pretty(n) status:@"Anrufen …"];
    if ([@[@"110", @"112", @"911", @"999", @"000"] containsObject:n]) {
        [self over:@"Kein Notruf möglich! Bitte ein anderes Telefon benutzen." sound:nil];
        return;
    }
    if (!_open) { [self over:@"Kein Netz – WLAN einschalten" sound:nil]; return; }
    audio_start();
    if (![n isEqual:SERVICE]) atomic_store(&au.tone, TONE_RINGBACK);
    NSUInteger serial = _serial;
    [self post:@"/api/call/start" body:@{ @"from": _number, @"to": n } then:^(NSInteger status, NSDictionary *json) {
        NSDictionary *call = json[@"call"];
        if (serial != self->_serial || self->_call != CALL_OUT) {
            if (call[@"id"] && !json[@"service"]) [self post:@"/api/call/end" body:@{ @"number": self->_number, @"callId": call[@"id"] } then:nil];
            return;
        }
        if (status != 200 || !call) {
            NSString *e = json[@"error"];
            NSString *text = [e isEqual:@"caller_disconnected"] ? @"Getrennt – bitte 444 anrufen"
                : [e isEqual:@"callee_disconnected"] ? @"Teilnehmer nicht erreichbar"
                : [e isEqual:@"self_call"] ? @"Das ist deine eigene Nummer"
                : status ? @"Nummer nicht vergeben" : @"Server nicht erreichbar";
            [self over:text sound:status ? @"/ivr/failed.ulaw" : nil];
            return;
        }
        self->_callId = call[@"id"];
        if ([json[@"service"] boolValue]) {
            self->_call = CALL_SERVICE;
            [self talkStarted];
            self->_note.text = [NSString stringWithFormat:@"%@\n\n%@", json[@"speech"] ?: @"", self->_active || !self->_lastSMS ? @"" : [@"SMS von 444: " stringByAppendingString:self->_lastSMS]];
            [self play:json[@"audio"]];
            if ([json[@"hangup"] boolValue]) [self after:4 call:^{ [self over:@"Anruf beendet" sound:nil]; }];
            else [self keypad:YES];
            return;
        }
        self->_status.text = @"Klingelt …";
        [self after:35 call:^{ if (self->_call == CALL_OUT) { [self endOnServer]; [self over:@"Keine Antwort" sound:nil]; } }];
        if (self->_early) [self update:self->_early];
    }];
}

- (void)incoming:(NSDictionary *)call
{
    if (![call isKindOfClass:[NSDictionary class]] || !call[@"id"]) return;
    if (_call != CALL_NONE && _call != CALL_OVER) {
        [self post:@"/api/call/answer" body:@{ @"number": _number, @"callId": call[@"id"], @"accept": @NO } then:nil];
        return;
    }
    plog(@"call: incoming");
    _serial++;
    _callId = call[@"id"]; _peer = call[@"from"]; _typed = @""; _early = nil;
    _call = CALL_IN;
    @try {
        id light = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("SBBacklightController"), sel_registerName("sharedInstance"));
        SEL on = sel_registerName("turnOnScreenFullyWithBacklightSource:");
        if ([light respondsToSelector:on]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(light, on, 0);
    } @catch (NSException *e) { plog(@"screen: %@", e.reason); }
    [self showCall:pretty(_peer) status:@"Eingehender Anruf"];
    audio_start();
    atomic_store(&au.tone, TONE_INCOMING);
    [self after:35 call:^{ if (self->_call == CALL_IN) { [self answer:NO]; [self over:@"Verpasster Anruf" sound:nil]; } }];
}

- (void)update:(NSDictionary *)call
{
    if (![call isKindOfClass:[NSDictionary class]]) return;
    if (_call == CALL_OUT && !_callId) { _early = call; return; }       /* answered before our own request came back */
    if (![call[@"id"] isEqual:_callId]) return;
    NSString *s = call[@"status"];
    plog(@"call: %@", s);
    if ([s isEqual:@"connected"] && (_call == CALL_OUT || _call == CALL_IN)) {
        _call = CALL_TALK;
        [self talkStarted];
        NSURLSessionWebSocketTask *ws = _ws;
        static _Atomic int waiting;
        atomic_store(&waiting, 0);
        mic_start(^(NSData *frame) {
            if (atomic_load(&waiting) > 8) return;      /* slow Wi-Fi: drop rather than delay */
            atomic_fetch_add(&waiting, 1);
            [ws sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithData:frame] completionHandler:^(NSError *e) { (void)e; atomic_fetch_sub(&waiting, 1); }];
        });
    } else if ([s isEqual:@"declined"]) [self over:@"Abgelehnt" sound:nil];
    else if ([s isEqual:@"ended"]) [self over:_call == CALL_IN ? @"Verpasster Anruf" : @"Anruf beendet" sound:nil];
}

- (void)talkStarted
{
    atomic_store(&au.tone, TONE_NONE);
    atomic_store(&au.muted, false);
    _since = CFAbsoluteTimeGetCurrent();
    _clock = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        (void)t;
        int s = (int)(CFAbsoluteTimeGetCurrent() - self->_since);
        self->_status.text = [NSString stringWithFormat:@"%02d:%02d", s / 60, s % 60];
    }];
    _status.text = @"00:00";
    [self buttons];
}

- (void)play:(NSString *)path
{
    if (![path isKindOfClass:[NSString class]]) return;
    NSUInteger serial = _serial, turn = ++_announcement;        /* a newer announcement replaces an older one */
    [[_session dataTaskWithURL:[NSURL URLWithString:[SERVER stringByAppendingString:path]] completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        if (e || ((NSHTTPURLResponse *)r).statusCode != 200) { plog(@"announcement %@: %@", path, e.localizedDescription ?: @"not found"); return; }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (NSUInteger at = 0; at < data.length && serial == self->_serial && turn == self->_announcement; at += FRAME) {
                audio_put((const uint8_t *)data.bytes + at, MIN((NSUInteger)FRAME, data.length - at), true);
                usleep(at < FRAME * 6 ? 5000 : 40000);
            }
        });
    }] resume];
}

- (void)answer:(BOOL)accept
{
    if (!_callId) return;
    NSUInteger serial = _serial;
    [self post:@"/api/call/answer" body:@{ @"number": _number, @"callId": _callId, @"accept": @(accept) } then:^(NSInteger status, NSDictionary *json) {
        if (!accept || serial != self->_serial) return;
        if (status == 200) [self update:json[@"call"]];
        else [self over:@"Anruf fehlgeschlagen" sound:nil];
    }];
}

- (void)endOnServer
{
    if (_callId) [self post:@"/api/call/end" body:@{ @"number": _number, @"callId": _callId } then:nil];
}

- (void)over:(NSString *)text sound:(NSString *)path
{
    if (_call == CALL_NONE || _call == CALL_OVER) return;
    _call = CALL_OVER;
    _serial++;
    [_clock invalidate]; _clock = nil;
    atomic_store(&au.tone, TONE_NONE);
    atomic_store(&au.mic_on, false);
    _status.text = text;
    [self keypad:NO];
    [self buttons];
    if (path) [self play:path]; else audio_stop();
    [self after:path ? 4.5 : 2.5 call:^{ [self close]; }];
}

- (void)close
{
    _serial++;
    audio_stop();
    _call = CALL_NONE;
    _window.hidden = YES;
    _window = nil;
    NSString *sms = _pendingSMS;
    _pendingSMS = nil;
    if (sms) [self banner:sms];
}

#pragma mark buttons

- (void)red
{
    if (_call == CALL_OVER) { [self close]; return; }
    if (_call == CALL_IN) { [self answer:NO]; [self over:@"Abgelehnt" sound:nil]; return; }
    if (_call != CALL_SERVICE) [self endOnServer];
    [self over:@"Anruf beendet" sound:nil];
}
- (void)green { if (_call == CALL_IN) { _status.text = @"Verbinden …"; atomic_store(&au.tone, TONE_NONE); [self answer:YES]; } }
- (void)muteTapped
{
    bool on = !atomic_load(&au.muted);
    atomic_store(&au.muted, on);
    _mute.backgroundColor = on ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.18];
    [_mute setTitleColor:on ? UIColor.blackColor : UIColor.whiteColor forState:UIControlStateNormal];
}
- (void)padTapped { [self keypad:_keys.hidden]; }
- (void)keypad:(BOOL)show { _keys.hidden = _entry.hidden = !show; }

- (void)key:(UIButton *)button
{
    NSString *k = [button titleForState:UIControlStateNormal];
    if (![k isEqual:@"#"]) {
        if (![k isEqual:@"*"] && _typed.length < 15) _typed = [_typed stringByAppendingString:k];
        else if ([k isEqual:@"*"]) _typed = @"";
        _entry.text = _typed;
        return;
    }
    if (_call != CALL_SERVICE) return;
    NSString *entered = _typed;
    NSUInteger serial = _serial;
    [self post:@"/api/ivr/submit" body:@{ @"number": _number, @"digits": entered } then:^(NSInteger status, NSDictionary *json) {
        if (serial != self->_serial) return;
        self->_typed = @""; self->_entry.text = @"";
        self->_note.text = status == 200 ? json[@"speech"] : @"Server nicht erreichbar";
        if (![json[@"ok"] boolValue] && self->_lastSMS) self->_note.text = [NSString stringWithFormat:@"%@\n\nSMS von 444: %@", self->_note.text, self->_lastSMS];
        [self play:json[@"audio"]];
        if ([json[@"hangup"] boolValue]) [self after:3.5 call:^{ [self over:@"Anruf beendet" sound:nil]; }];
    }];
}

- (void)buttons
{
    _green.hidden = _call != CALL_IN;
    _mute.hidden = _call != CALL_TALK;
    _pad.hidden = _call != CALL_SERVICE;
    CGFloat w = _window.bounds.size.width, y = _window.bounds.size.height - 120;
    _red.center = CGPointMake(_call == CALL_IN ? w * 0.27 : w / 2, y);
    _green.center = CGPointMake(w * 0.73, y);
    _mute.center = CGPointMake(w * 0.82, y);
    _pad.center = CGPointMake(w * 0.18, y);
}

#pragma mark screen

- (UIWindow *)windowAt:(CGFloat)level
{
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:[UIWindowScene class]] && ((UIWindowScene *)s).screen == UIScreen.mainScreen) {
            scene = (UIWindowScene *)s;
            if (s.activationState == UISceneActivationStateForegroundActive) break;
        }
    UIWindow *w = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    w.frame = UIScreen.mainScreen.bounds;
    w.windowLevel = level;
    SEL secure = sel_registerName("_setSecure:");       /* also over the lock screen */
    if ([w respondsToSelector:secure]) ((void (*)(id, SEL, BOOL))objc_msgSend)(w, secure, YES);
    w.rootViewController = [UIViewController new];
    return w;
}

- (UILabel *)label:(CGRect)frame size:(CGFloat)size in:(UIView *)view
{
    UILabel *l = [[UILabel alloc] initWithFrame:frame];
    l.font = [UIFont systemFontOfSize:size];
    l.textColor = UIColor.whiteColor;
    l.textAlignment = NSTextAlignmentCenter;
    l.adjustsFontSizeToFitWidth = YES;
    l.minimumScaleFactor = 0.5;
    [view addSubview:l];
    return l;
}

- (UIButton *)button:(NSString *)title size:(CGFloat)d color:(UIColor *)color action:(SEL)action in:(UIView *)view
{
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(0, 0, d, d);
    b.layer.cornerRadius = d / 2;
    b.backgroundColor = color;
    b.titleLabel.font = [UIFont systemFontOfSize:title.length > 1 ? 13 : 30];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    [b setTitle:title forState:UIControlStateNormal];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [view addSubview:b];
    return b;
}

- (void)showCall:(NSString *)title status:(NSString *)status
{
    [_clock invalidate]; _clock = nil;
    _bannerWindow.hidden = YES; _bannerWindow = nil;
    _window.hidden = YES;
    _window = [self windowAt:2100];
    UIView *v = _window.rootViewController.view;
    v.frame = _window.bounds;
    v.backgroundColor = [UIColor colorWithRed:0.09 green:0.11 blue:0.16 alpha:1];
    CGFloat w = v.bounds.size.width, h = v.bounds.size.height;
    _status = [self label:CGRectMake(20, h * 0.10, w - 40, 26) size:19 in:v];
    _status.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    _status.text = status;
    _title = [self label:CGRectMake(16, h * 0.10 + 30, w - 32, 46) size:34 in:v];
    _title.text = title;
    _note = [self label:CGRectMake(24, h * 0.10 + 82, w - 48, 120) size:15 in:v];
    _note.numberOfLines = 0;
    _entry = [self label:CGRectMake(20, h * 0.10 + 206, w - 40, 34) size:26 in:v];
    CGFloat d = 66, gapX = 26, gapY = 12, top = h * 0.10 + 248;
    _keys = [[UIView alloc] initWithFrame:CGRectMake((w - 3 * d - 2 * gapX) / 2, top, 3 * d + 2 * gapX, 4 * d + 3 * gapY)];
    [v addSubview:_keys];
    NSArray *names = @[@"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9", @"*", @"0", @"#"];
    UIColor *grey = [UIColor colorWithWhite:1 alpha:0.18];
    for (NSUInteger i = 0; i < 12; i++) {
        UIButton *b = [self button:names[i] size:d color:grey action:@selector(key:) in:_keys];
        b.frame = CGRectMake((CGFloat)(i % 3) * (d + gapX), (CGFloat)(i / 3) * (d + gapY), d, d);
    }
    _red = [self button:@"Auflegen" size:76 color:UIColor.systemRedColor action:@selector(red) in:v];
    _green = [self button:@"Annehmen" size:76 color:UIColor.systemGreenColor action:@selector(green) in:v];
    _mute = [self button:@"Stumm" size:62 color:grey action:@selector(muteTapped) in:v];
    _pad = [self button:@"Tasten" size:62 color:grey action:@selector(padTapped) in:v];
    [self keypad:NO];
    [self buttons];
    _window.hidden = NO;
}

/* An SMS: a banner from 444. A tap calls 444, where the text stays readable while the number is typed. */
- (void)banner:(NSString *)text
{
    if (![text isKindOfClass:[NSString class]]) return;
    plog(@"sms from 444");
    if (_call != CALL_NONE) { _pendingSMS = text; return; }     /* shown after the call */
    UIWindow *w = [self windowAt:2050];
    CGFloat width = UIScreen.mainScreen.bounds.size.width;
    w.frame = CGRectMake(10, 50, width - 20, 118);
    UIView *v = w.rootViewController.view;
    v.frame = w.bounds;
    v.backgroundColor = [UIColor colorWithWhite:0.16 alpha:0.97];
    v.layer.cornerRadius = 22;
    UILabel *from = [self label:CGRectMake(18, 10, width - 56, 20) size:15 in:v];
    from.font = [UIFont boldSystemFontOfSize:15];
    from.textAlignment = NSTextAlignmentLeft;
    from.text = @"Nachricht von 444";
    UILabel *body = [self label:CGRectMake(18, 32, width - 56, 78) size:15 in:v];
    body.textAlignment = NSTextAlignmentLeft;
    body.numberOfLines = 0;
    body.text = text;
    [v addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(bannerTapped)]];
    _bannerWindow.hidden = YES;
    _bannerWindow = w;
    w.hidden = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (_active ? 6 : 60) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        w.hidden = YES;
        if (self->_bannerWindow == w) self->_bannerWindow = nil;
    });
}
- (void)bannerTapped
{
    _bannerWindow.hidden = YES; _bannerWindow = nil;
    if (!_active) [self dial:SERVICE];
}
@end

/* Three starts of SpringBoard in a row that did not last a minute: this library stays out, so it can never keep the phone
 * from reaching the home screen. */
static BOOL guard_ok(void)
{
    int n = 0;
    FILE *f = fopen(GUARD_FILE, "r");
    if (f) { if (fscanf(f, "%d", &n) != 1) n = 0; fclose(f); }
    if (n >= 3) { plog(@"guard: %d short starts, staying out; delete " GUARD_FILE " to try again", n); return NO; }
    f = fopen(GUARD_FILE, "w");
    if (f) { fprintf(f, "%d", n + 1); fclose(f); }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ unlink(GUARD_FILE); });
    return YES;
}

static void springboard_init(void)
{
    plog(@"loaded in SpringBoard");
    if (!guard_ok()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        o_info = hook("STTelephonyStateProvider", "subscriptionInfoForSlot:", (IMP)h_info);
        o_sim = hook("STTelephonyStateProvider", "isSIMPresentForSlot:", (IMP)h_sim);
        o_info_sb = hook("SBTelephonyManager", "_primarySubscriptionInfo", (IMP)h_info_sb);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        static B2LCarrier *carrier;
        learn_status_values();
        carrier = [B2LCarrier new];
        [carrier start];
    });
}

__attribute__((constructor)) static void b2l_phone_init(void)
{
    const char *me = getprogname();
    if (me && !strcmp(me, "MobilePhone")) phone_init();
    else if (me && !strcmp(me, "SpringBoard")) springboard_init();
}
