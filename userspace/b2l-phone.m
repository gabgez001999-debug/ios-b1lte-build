// SPDX-License-Identifier: BSD-2-Clause
// Phone bridge, stage 3: the original Phone app and the original call screen, over Wi-Fi, through the TelPhone server.
//
// One library, six processes (inserted by b2l_exec_graphics_diag.h):
//   MobilePhone   - the green button, Recents and Contacts end in b2l_forward(): the number goes to SpringBoard.
//   SpringBoard   - holds the connection to the server, so the phone rings on every screen; plays and records; shows signal
//                   bars and the carrier's name while the server is reached, and none otherwise.
//   callservicesd - iOS's call service. A call source named com.apple.coretelephony is added to it, the name real cellular
//                   calls have: iOS then draws its own call screen (InCallService), rings and keeps the call list.
//   InCallService - iOS's call screen; only: no endless wait for imagent (absent_init).
//   imagent       - iOS's message service. It loads its SMS service alone (iMessage and FaceTime would sign in to Apple for
//                   ever) and takes the messages of 444 as received SMS: they are in Messages, with iOS's notification.
//   MobileSMS     - Messages. It talks to imagent, or, when that does not run, is kept from waiting for it.
// SpringBoard and callservicesd talk by Darwin notifications (tell/hear).
// Audio: 16 kHz mono mu-law, 40 ms a frame, over the WebSocket. The microphone is read from /dev/hakios-mic.
// This is not a telephone network: emergency numbers cannot be reached, and the phone says so.
// Kill switch: boot-arg b2l_phone_inject=0. Log: /private/var/mobile/Library/Logs/b2l-phone.log
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <notify.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

#define SERVER @"https://fake-carrier.stuttgart-vr1.workers.dev"
#define SERVICE @"444"
#define MAILBOX @"3311"       /* the server answers it like a person and plays the voicemails */
#define DIAL_FILE @"/private/var/mobile/Library/b2l-phone-dial.txt"
#define STATE_FILE @"/private/var/mobile/Library/Preferences/dev.b2l.phone.plist"
#define GUARD_FILE "/private/var/mobile/Library/b2l-phone-starting-%s"
#define SMS_DIR @"/private/var/mobile/Library/b2l-phone-sms"     /* one file for each SMS, until imagent has stored it */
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

/* A number as one 64-bit value; the leading 1 keeps zeros at the start. */
static uint64_t pack(NSString *digits) { return digits.length < 19 ? strtoull([@"1" stringByAppendingString:digits].UTF8String, NULL, 10) : 0; }
static NSString *unpack(uint64_t v)
{
    NSString *t = [NSString stringWithFormat:@"%llu", v];
    return v ? [t substringFromIndex:1] : @"";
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

/* One Darwin notification for each kind of message, with a 64-bit value (a number, or 0/1) as its state. */
static void tell(const char *what, uint64_t value)
{
    static NSMutableDictionary<NSString *, NSNumber *> *tokens;
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    NSString *name = [NSString stringWithFormat:@"dev.b2l.phone.%s", what];
    pthread_mutex_lock(&lock);
    if (!tokens) tokens = [NSMutableDictionary dictionary];
    int token = -1;
    if (tokens[name]) token = tokens[name].intValue;
    else if (!notify_register_check(name.UTF8String, &token)) tokens[name] = @(token);
    pthread_mutex_unlock(&lock);
    uint32_t e = notify_set_state(token, value) | notify_post(name.UTF8String);
    if (e) plog(@"tell %s: error %u", what, e);
}
static void hear(const char *what, dispatch_queue_t queue, void (^then)(uint64_t value))
{
    int token;
    NSString *name = [NSString stringWithFormat:@"dev.b2l.phone.%s", what];
    uint32_t e = notify_register_dispatch(name.UTF8String, &token, queue, ^(int t) {
        uint64_t value = 0;
        notify_get_state(t, &value);
        then(value);
    });
    if (e) plog(@"hear %s: error %u", what, e);
}

#pragma mark - imagent and ringing, in the apps

/* imagent once was not started at all, and still may not be (boot-arg b2l_imagent=0, guard_ok). launchd still knows the
 * service, so a message to it is never answered, and InCallService, MobilePhone and MobileSMS stand still on their main thread: no call screen. A name that
 * launchd does not know ends such a connection at once, with an error these apps are made to handle.
 * void *: an init method consumes self and returns it owned, which ARC would get wrong here. */
static void *(*o_mach)(void *, SEL, void *, NSUInteger);
static void *h_mach(void *self, SEL _cmd, void *name, NSUInteger options)
{
    static NSString *const absent = @"dev.b2l.absent";
    if (name && [(__bridge NSString *)name hasPrefix:@"com.apple.imagent"]) {
        static _Atomic int tries;
        int n = atomic_fetch_add(&tries, 1);
        if (n < 3 || n % 100 == 0) plog(@"imagent: connection %d refused", n + 1);
        if (n > 20 && !pthread_main_np()) usleep(300000);     /* should something try again without a pause */
        name = (__bridge void *)absent;
    }
    return o_mach(self, _cmd, name, options);
}

/* Tells SpringBoard whether iOS rings by itself (SpringBoard rings if it does not). */
static BOOL (*o_play)(id, SEL, id, id);
static BOOL h_play(id self, SEL _cmd, void (^done)(NSInteger, NSError *), id queue)
{
    NSInteger type = ((NSInteger (*)(id, SEL))objc_msgSend)(self, sel_registerName("type"));
    if (type != 1 /* incoming call */) return o_play(self, _cmd, done, queue);
    BOOL ok = o_play(self, _cmd, ^(NSInteger how, NSError *error) {
        plog(@"ring: iOS's ringtone ended (%ld) %@", (long)how, error ?: @"");
        if (error) tell("rings", 0);
        if (done) done(how, error);
    }, queue);
    plog(@"ring: iOS plays its ringtone: %d", ok);
    tell("rings", ok);
    return ok;
}

static void absent_init(void)
{
    if (!o_mach) o_mach = (void *(*)(void *, SEL, void *, NSUInteger))hook("NSXPCConnection", "initWithMachServiceName:options:", (IMP)h_mach);
}
static void ring_init(void)
{
    if (!o_play && objc_getClass("TLAlert")) o_play = (BOOL (*)(id, SEL, id, id))hook("TLAlert", "playWithCompletionHandler:targetQueue:", (IMP)h_play);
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
    absent_init();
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

typedef enum { TONE_NONE, TONE_RINGBACK } tone_t;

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
    (void)tone;
    return fmod(s, 5.0) < 1.0 ? (int16_t)(5000 * sin(2 * M_PI * 425 * s)) : 0;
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
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&error];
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

/* Once a second during a call: iOS's call service activates an audio session of its own, which can stop this queue. */
static void audio_watch(void)
{
    static uint32_t before;
    uint32_t now = atomic_load(&au.played);
    if (au.queue && now == before) {
        NSError *error = nil;
        BOOL ok = [[AVAudioSession sharedInstance] setActive:YES error:&error];
        OSStatus e = AudioQueueStart(au.queue, NULL);
        static int said;
        if (said++ < 20) plog(@"audio: was stopped, start again: session %d %@, queue %d", ok, error.localizedDescription ?: @"", (int)e);
    }
    before = now;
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

/* SpringBoard's own STTelephonyStateProvider answers for slot 1 while the server is reached. The status bar shows bars and a name
 * only if that provider also says the radio works, and only after its data was published again (net_refresh). */
static _Atomic bool net_up;
static IMP o_info, o_sim, o_radio, o_cellular;
#define REGISTERED 2        /* STTelephonyStatusDomainDataProvider: 0 none, 1 searching, 2 registered */

static id h_info(id self, SEL _cmd, NSInteger slot)
{
    id real = ((id (*)(id, SEL, NSInteger))o_info)(self, _cmd, slot);
    if (slot != 1 || !atomic_load(&net_up)) return real;
    id info = real ? [real mutableCopy] : [[objc_getClass("STMutableTelephonySubscriptionInfo") alloc] init];
    NSDictionary *values = @{
        @"SIMStatus": @"kCTSIMSupportSIMStatusReady", @"operatorName": @"TelPhone", @"identifier": @"dev.b2l.phone",
        @"registrationStatus": @REGISTERED, @"cellularRegistrationStatus": @REGISTERED,
        @"signalStrengthBars": @4, @"maxSignalStrengthBars": @4, @"hiddenSIM": @NO, @"bootstrap": @NO,
    };
    for (NSString *key in values) {
        @try { [info setValue:values[key] forKey:key]; }
        @catch (NSException *e) { static int said; if (said++ < 8) plog(@"net: %@: %@", key, e.reason); }
    }
    return info;
}
static BOOL h_sim(id self, SEL _cmd, NSInteger slot)
{
    return (slot == 1 && atomic_load(&net_up)) || ((BOOL (*)(id, SEL, NSInteger))o_sim)(self, _cmd, slot);
}
static BOOL h_radio(id self, SEL _cmd) { return atomic_load(&net_up) || ((BOOL (*)(id, SEL))o_radio)(self, _cmd); }
static BOOL h_cellular(id self, SEL _cmd) { return atomic_load(&net_up) || ((BOOL (*)(id, SEL))o_cellular)(self, _cmd); }

static id get(id object, const char *name)
{
    SEL s = sel_registerName(name);
    return [object respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(object, s) : nil;
}

static void net_refresh(void)
{
    @try {
        id manager = get(objc_getClass("SBTelephonyManager"), "sharedTelephonyManager");
        id provider = get(manager, "telephonyStateProvider");
        id bar = get(UIApplication.sharedApplication, "statusBarStateAggregator");
        id data = get(bar, "telephonyDataProvider");
        SEL changed = sel_registerName("subscriptionInfoDidChangeForStateProvider:slot:");
        for (id observer in @[data ?: NSNull.null, manager ?: NSNull.null])
            if ([observer respondsToSelector:changed]) ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(observer, changed, provider, 1);
        plog(@"net: %s (manager %d provider %d bar %d data %d)", atomic_load(&net_up) ? "UP" : "none", manager != nil, provider != nil, bar != nil, data != nil);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            @try { plog(@"net: iOS now has %@", [[[get(bar, "telephonyDomain") valueForKeyPath:@"data"] description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "]); }
            @catch (NSException *e) { plog(@"net: %@", e.reason); }
        });
    } @catch (NSException *e) { plog(@"net: refresh %@", e.reason); }
}
static void net_set(BOOL up)
{
    if (atomic_exchange(&net_up, up) != up) net_refresh();
}

/* The first request to iOS's call service starts it, should it not run. */
static void wake_call_service(void)
{
    if (!get(get(objc_getClass("TUCallCenter"), "sharedInstance"), "currentCalls")) plog(@"call: TUCallCenter gave no list");
}

#pragma mark - SpringBoard: connection and calls

typedef enum { CALL_NONE, CALL_OUT, CALL_IN, CALL_TALK, CALL_SERVICE, CALL_OVER } call_t;
typedef enum { END_REMOTE = 2, END_UNANSWERED = 3, END_FAILED = 1 } end_t;      /* CXCallEndedReason */

@interface B2LCarrier : NSObject <NSURLSessionWebSocketDelegate>
@end

@implementation B2LCarrier {
    NSURLSession *_session;
    NSURLSessionWebSocketTask *_ws;
    uint64_t _smsName;          /* the SMS imagent has not answered for yet */
    NSString *_smsText;
    NSString *_pendingSMS, *_pendingVoicemail, *_bannerDials /* a tap on the banner calls it */, *_number /* 8 digits */, *_token /* this device's key for it */, *_lastSMS, *_callId, *_peer, *_typed;
    NSDictionary *_early;
    BOOL _open, _active, _connecting;
    int _retry;
    call_t _call;
    NSUInteger _announcement, _serial;  /* a call's timers check that they still belong to it */
    BOOL _shown;                        /* the call service has this call on the screen */
    BOOL _iosRings;                     /* iOS plays its own ringtone for it */
    AVAudioPlayer *_ringer;             /* ours, should iOS not ring */
    UIWindow *_bannerWindow;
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
        if (n.length) [weak dial:n shown:NO];
    });
    dispatch_queue_t main = dispatch_get_main_queue();
    hear("start", main, ^(uint64_t v) { [weak dial:unpack(v) shown:YES]; });
    hear("shown", main, ^(uint64_t v) { [weak callShown:v != 0]; });
    hear("smsshown", main, ^(uint64_t v) { [weak stored:v shown:YES]; });
    hear("smsdone", main, ^(uint64_t v) { [weak stored:v shown:NO]; });
    hear("rings", main, ^(uint64_t v) { [weak iosRings:v != 0]; });
    hear("answer", main, ^(uint64_t v) { (void)v; [weak answered]; });
    hear("hangup", main, ^(uint64_t v) { (void)v; [weak hungUp]; });
    hear("mute", main, ^(uint64_t v) { atomic_store(&au.muted, v != 0); plog(@"call: mute %llu", v); });
    for (int i = 0; i < 12; i++) {
        NSString *k = [@"0123456789*#" substringWithRange:NSMakeRange((NSUInteger)i, 1)];
        hear([NSString stringWithFormat:@"key.%d", i].UTF8String, main, ^(uint64_t v) {      /* v counts the presses: quick ones may arrive as one */
            static uint64_t seen[12];
            uint64_t n = v > seen[i] && v - seen[i] < 5 ? v - seen[i] : 1;
            seen[i] = v;
            while (n--) [weak key:k];
        });
    }
    plog(@"carrier: start, number %@, notify %u", _number ? @"known" : @"new", e);
    [NSTimer scheduledTimerWithTimeInterval:15 repeats:YES block:^(NSTimer *t) { (void)t; [weak keepAlive]; }];
    wake_call_service();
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
    if (_call != CALL_NONE && _call != CALL_OVER) [self over:END_FAILED text:@"Verbindung zum Server verloren" sound:nil];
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
    static int round;
    if (round++ % 20 == 0) {        /* every 5 minutes */
        char text[512] = "";
        size_t size = sizeof(text) - 1;
        if (!sysctlbyname("net.b2l_wifi", text, &size, NULL, 0)) plog(@"wifi: %s", text);
    }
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
        if ([msg[@"voicemail"] isKindOfClass:[NSDictionary class]]) {
            NSString *n = [msg[@"voicemail"][@"from"] description], *text = [NSString stringWithFormat:@"Neue Nachricht von %@. Tippen zum Anhören (3311).", n];
            if (_call == CALL_NONE) { [self banner:text from:@"Voicemail"]; _bannerDials = MAILBOX; }
            else _pendingVoicemail = text;
            return;
        }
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

- (void)dial:(NSString *)n shown:(BOOL)shown
{
    plog(@"call: dial, %lu digits%s", (unsigned long)n.length, shown ? " (iOS shows it already)" : "");
    if (_call != CALL_NONE && _call != CALL_OVER) return;
    NSString *no = [@[@"110", @"112", @"911", @"999", @"000"] containsObject:n] ? @"Kein Notruf möglich! Bitte ein anderes Telefon benutzen."
        : !_open ? @"Kein Netz – bitte WLAN einschalten." : nil;
    if (no) { if (shown) tell("ended", END_FAILED); [self banner:no from:@"TelPhone"]; return; }
    _serial++;
    _peer = n; _callId = nil; _typed = @""; _early = nil;
    _call = CALL_OUT;
    _shown = shown;
    if (!shown) [self show:"out"];
    [self clock];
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
            NSString *text = [e isEqual:@"caller_disconnected"] ? (self->_lastSMS ?: @"Getrennt – bitte 444 anrufen.")
                : [e isEqual:@"callee_disconnected"] ? @"Der Teilnehmer ist nicht erreichbar."
                : [e isEqual:@"self_call"] ? @"Das ist deine eigene Nummer."
                : status ? @"Diese Nummer ist nicht vergeben." : @"Der Server ist nicht erreichbar.";
            [self over:END_FAILED text:text sound:status ? @"/ivr/failed.ulaw" : nil];
            return;
        }
        self->_callId = call[@"id"];
        if ([json[@"service"] boolValue]) {
            self->_call = CALL_SERVICE;
            [self talkStarted];
            [self play:json[@"audio"]];
            if ([json[@"hangup"] boolValue]) [self after:4 call:^{ [self over:END_REMOTE text:nil sound:nil]; }];
            else if (self->_lastSMS) [self banner:self->_lastSMS from:@"Nachricht von 444"];    /* the code, to read while typing */
            return;
        }
        tell("ringing", 0);
        [self after:35 call:^{ if (self->_call == CALL_OUT) { [self endOnServer]; [self over:END_UNANSWERED text:nil sound:nil]; } }];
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
    _shown = _iosRings = NO;
    [self show:"in"];
    [self after:35 call:^{ if (self->_call == CALL_IN) { [self answer:NO]; [self over:END_UNANSWERED text:nil sound:nil]; } }];
}

/* Hands the call to iOS's call service. */
- (void)show:(const char *)what
{
    uint64_t n = pack(_peer);
    wake_call_service();
    tell(what, n);
    for (int s = 3; s < 15; s += 4)
        [self after:s call:^{ if (!self->_shown) { plog(@"call: the call service has not answered, once more"); tell(what, n); } }];
    [self after:16 call:^{
        if (self->_shown) return;
        plog(@"call: iOS did not show the call");
        if (self->_call == CALL_IN) [self answer:NO]; else [self endOnServer];
        [self over:END_FAILED text:@"Der Anrufdienst von iOS antwortet nicht." sound:nil];
    }];
}
- (void)callShown:(BOOL)ok
{
    plog(@"call: iOS %s", ok ? "shows it" : "refused it");
    if (ok) {
        if (!_shown && _call == CALL_IN) [self after:2.5 call:^{ if (!self->_iosRings) [self ring]; }];
        _shown = YES;
        return;
    }
    if (_call == CALL_NONE || _call == CALL_OVER) return;
    if (_call == CALL_IN) [self answer:NO]; else [self endOnServer];
    [self over:END_FAILED text:nil sound:nil];
}

- (void)iosRings:(BOOL)yes
{
    _iosRings = yes;
    if (yes) [self ringStop]; else [self ring];
}
/* The ringtone chosen in Settings, or iOS's usual one, until the call is answered or over. */
- (void)ring
{
    if (_call != CALL_IN || _ringer) return;
    NSString *file = nil;
    @try {
        id tones = get(objc_getClass("TLToneManager"), "sharedToneManager");
        SEL which = sel_registerName("currentToneIdentifierForAlertType:"), where = sel_registerName("filePathForToneIdentifier:");
        if ([tones respondsToSelector:which] && [tones respondsToSelector:where]) {
            id tone = ((id (*)(id, SEL, NSInteger))objc_msgSend)(tones, which, 1);
            if (tone) file = ((id (*)(id, SEL, id))objc_msgSend)(tones, where, tone);
        }
    } @catch (NSException *e) { plog(@"ring: %@", e.reason); }
    NSError *error = nil;
    for (NSString *f in @[file ?: @"", @"/Library/Ringtones/Reflection-EncoreInfinitum.m4r", @"/Library/Ringtones/Reflection.m4r"]) {
        if (!f.length) continue;
        _ringer = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:f] fileTypeHint:@"com.apple.m4a-audio" error:&error];
        if (_ringer) break;
    }
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:NULL];
    [[AVAudioSession sharedInstance] setActive:YES error:NULL];
    _ringer.numberOfLoops = -1;
    plog(@"ring: iOS does not ring, own ringtone: %d %@", [_ringer play], error.localizedDescription ?: @"");
}
- (void)ringStop { [_ringer stop]; _ringer = nil; }

- (void)update:(NSDictionary *)call
{
    if (![call isKindOfClass:[NSDictionary class]]) return;
    if (_call == CALL_OUT && !_callId) { _early = call; return; }       /* answered before our own request came back */
    if (![call[@"id"] isEqual:_callId]) return;
    NSString *s = call[@"status"];
    plog(@"call: %@", s);
    if ([s isEqual:@"connected"] && (_call == CALL_OUT || _call == CALL_IN)) {
        _call = CALL_TALK;
        [self ringStop];
        audio_start();
        [self talkStarted];
        NSURLSessionWebSocketTask *ws = _ws;
        static _Atomic int waiting;
        atomic_store(&waiting, 0);
        mic_start(^(NSData *frame) {
            if (atomic_load(&waiting) > 8) return;      /* slow Wi-Fi: drop rather than delay */
            atomic_fetch_add(&waiting, 1);
            [ws sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithData:frame] completionHandler:^(NSError *e) { (void)e; atomic_fetch_sub(&waiting, 1); }];
        });
    } else if ([s isEqual:@"declined"]) [self over:END_REMOTE text:nil sound:nil];
    else if ([s isEqual:@"ended"]) [self over:_call == CALL_IN ? END_UNANSWERED : END_REMOTE text:nil sound:nil];
}

- (void)clock
{
    [_clock invalidate];
    _clock = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { (void)t; audio_watch(); }];
}

- (void)talkStarted
{
    atomic_store(&au.tone, TONE_NONE);
    atomic_store(&au.muted, false);
    [self clock];
    tell("connected", 0);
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
        else [self over:END_FAILED text:nil sound:nil];
    }];
}

- (void)endOnServer
{
    if (_callId) [self post:@"/api/call/end" body:@{ @"number": _number, @"callId": _callId } then:nil];
}

/* reason: what the call list and the call screen say. text: only for what they cannot say. */
- (void)over:(end_t)reason text:(NSString *)text sound:(NSString *)path
{
    if (_call == CALL_NONE || _call == CALL_OVER) return;
    _call = CALL_OVER;
    _serial++;
    [self ringStop];
    [_clock invalidate]; _clock = nil;
    atomic_store(&au.tone, TONE_NONE);
    atomic_store(&au.mic_on, false);
    if (path) { [self clock]; [self play:path]; } else audio_stop();
    if (text) [self banner:text from:@"TelPhone"];
    [self after:path ? 4.5 : 0 call:^{ tell("ended", reason); [self close]; }];
}

- (void)close
{
    _serial++;
    [_clock invalidate]; _clock = nil;
    [self ringStop];
    audio_stop();
    _call = CALL_NONE;
    NSString *sms = _pendingSMS;
    _pendingSMS = nil;
    NSString *voicemail = _pendingVoicemail;
    _pendingVoicemail = nil;
    if (sms) [self banner:sms];
    else if (voicemail) { [self banner:voicemail from:@"Voicemail"]; _bannerDials = MAILBOX; }
}

/* the buttons of iOS's call screen, by way of callservicesd */
- (void)answered { [self ringStop]; if (_call == CALL_IN) [self answer:YES]; }
- (void)hungUp
{
    plog(@"call: hung up on the phone");
    if (_call == CALL_NONE) return;
    if (_call == CALL_IN) [self answer:NO];
    else if (_call == CALL_OUT || _call == CALL_TALK) [self endOnServer];
    [self close];
}

- (void)key:(NSString *)k
{
    if (_call != CALL_SERVICE) return;
    if (![k isEqual:@"#"]) {
        if ([k isEqual:@"*"]) _typed = @"";
        else if (_typed.length < 20) _typed = [_typed stringByAppendingString:k];
        return;
    }
    NSString *entered = _typed;
    _typed = @"";
    NSUInteger serial = _serial;
    [self post:@"/api/ivr/submit" body:@{ @"number": _number, @"digits": entered } then:^(NSInteger status, NSDictionary *json) {
        if (serial != self->_serial) return;
        plog(@"444: %lu digits, status %ld, ok %d", (unsigned long)entered.length, (long)status, [json[@"ok"] boolValue]);
        [self play:json[@"audio"]];
        if ([json[@"hangup"] boolValue]) { [self hideBanner]; [self after:3.5 call:^{ [self over:END_REMOTE text:nil sound:nil]; }]; }
    }];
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

/* An SMS: a banner from 444. A tap calls 444, where the text stays readable while the number is typed. */
- (void)banner:(NSString *)text
{
    if (![text isKindOfClass:[NSString class]]) return;
    plog(@"sms from 444");
    if (_call != CALL_NONE) { _pendingSMS = text; return; }     /* shown after the call */
    [self store:text];
}
/* A real SMS: imagent takes it and says how that went; our own banner only when iOS shows none. */
- (void)store:(NSString *)text
{
    uint64_t name = (uint64_t)(NSDate.date.timeIntervalSince1970 * 1000);
    [NSFileManager.defaultManager createDirectoryAtPath:SMS_DIR withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [SMS_DIR stringByAppendingFormat:@"/%llu.plist", name];
    BOOL ok = [@{ @"from": SERVICE, @"text": text, @"date": NSDate.date } writeToFile:path atomically:YES];
    _smsName = name;
    _smsText = text;
    if (ok) tell("sms", name);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (ok ? 12 : 0) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self stored:name shown:NO]; });
}
- (void)stored:(uint64_t)name shown:(BOOL)shown
{
    if (name != _smsName) return;
    NSString *text = _smsText;
    _smsName = 0;
    _smsText = nil;
    plog(@"sms: iOS shows it: %d", shown);
    if (shown) return;
    if (_call != CALL_NONE) { _pendingSMS = nil; return; }          /* during a call the text is on the screen already */
    [self banner:text from:@"Nachricht von 444"];
}
- (void)hideBanner { _bannerWindow.hidden = YES; _bannerWindow = nil; _bannerDials = nil; }

- (void)banner:(NSString *)text from:(NSString *)title
{
    _bannerDials = nil;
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
    from.text = title;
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
    NSString *n = _active ? _bannerDials : SERVICE;
    [self hideBanner];
    if (n && _call == CALL_NONE) [self dial:n shown:NO];
}
@end

#pragma mark - callservicesd

/* The call source of cellular calls, inside iOS's call service. iOS does the rest: call screen, ringing, lock screen, call list. */
#define CELLULAR @"com.apple.coretelephony"
static dispatch_queue_t csd_q;          /* everything below happens on it */
static id csd_data, csd_provider, csd_source;
static NSUUID *csd_uuid;                /* the call */
static BOOL csd_out, csd_accepted;
static id csd_answer;                   /* the answer action, open until the other side is connected */
static _Atomic int csd_launches;

static BOOL act(id action, const char *how)
{
    SEL s = sel_registerName(how);
    if (![action respondsToSelector:s]) return NO;
    ((void (*)(id, SEL))objc_msgSend)(action, s);
    return YES;
}
static void report(const char *selector, id second)
{
    SEL s = sel_registerName(selector);
    if (![csd_provider respondsToSelector:s]) { plog(@"csd: provider has no %s", selector); return; }
    ((void (*)(id, SEL, id, id))objc_msgSend)(csd_provider, s, csd_uuid, second);
}
static void csd_forget(void) { csd_uuid = nil; csd_answer = nil; csd_out = csd_accepted = NO; }

@interface B2LCellular : NSObject
@end
@implementation B2LCellular
- (void)providerDidBegin:(id)provider { (void)provider; plog(@"csd: provider began"); }
- (void)providerDidReset:(id)provider
{
    (void)provider;
    plog(@"csd: provider reset");
    if (csd_uuid) tell("hangup", 0);
    csd_forget();
}
- (void)provider:(id)provider performStartCallAction:(id)action
{
    (void)provider;
    NSString *n = digits_of(request_number(action));
    plog(@"csd: iOS starts a call, %lu digits", (unsigned long)n.length);
    if (csd_uuid || !n.length || !pack(n)) { act(action, "fail"); return; }
    csd_uuid = [action valueForKey:@"callUUID"];
    csd_out = csd_accepted = YES;
    act(action, "fulfill");
    tell("start", pack(n));
}
- (void)provider:(id)provider performAnswerCallAction:(id)action
{
    (void)provider;
    plog(@"csd: answered");
    if (!csd_uuid) { act(action, "fail"); return; }
    csd_answer = action;
    tell("answer", 0);
}
- (void)provider:(id)provider performEndCallAction:(id)action
{
    (void)provider;
    BOOL ours = csd_uuid && [[action valueForKey:@"callUUID"] isEqual:csd_uuid];
    plog(@"csd: hung up%s", ours ? "" : " (an older call)");
    if (ours) { tell("hangup", 0); csd_forget(); }
    act(action, "fulfill");
}
- (void)provider:(id)provider performSetMutedCallAction:(id)action
{
    (void)provider;
    tell("mute", [[action valueForKey:@"muted"] boolValue]);
    act(action, "fulfill");
}
- (void)provider:(id)provider performPlayDTMFCallAction:(id)action
{
    (void)provider;
    static uint64_t presses[12];
    NSString *digits = [action valueForKey:@"digits"];
    for (NSUInteger i = 0; i < digits.length; i++) {
        NSRange at = [@"0123456789*#" rangeOfString:[digits substringWithRange:NSMakeRange(i, 1)]];
        if (at.location == NSNotFound) continue;
        char name[8];
        snprintf(name, sizeof(name), "key.%d", (int)at.location);
        tell(name, ++presses[at.location]);
    }
    act(action, "fulfill");
}
- (void)provider:(id)provider performSetHeldCallAction:(id)action { (void)provider; act(action, "fail"); }
- (void)provider:(id)provider performSetGroupCallAction:(id)action { (void)provider; act(action, "fail"); }
- (void)provider:(id)provider timedOutPerformingAction:(id)action { (void)provider; plog(@"csd: too slow for %@", [action class]); }
@end

static id csd_update(uint64_t number)
{
    id handle = ((id (*)(id, SEL, NSInteger, id))objc_msgSend)([objc_getClass("CXHandle") alloc], sel_registerName("initWithType:value:"), 2 /* phone number */, unpack(number));
    id update = [[objc_getClass("CXCallUpdate") alloc] init];
    NSDictionary *values = @{ @"remoteHandle": handle, @"hasVideo": @NO, @"supportsDTMF": @YES, @"supportsHolding": @NO, @"supportsGrouping": @NO, @"supportsUngrouping": @NO };
    for (NSString *key in values) {
        @try { [update setValue:values[key] forKey:key]; } @catch (NSException *e) { plog(@"csd: %@: %@", key, e.reason); }
    }
    return update;
}

static IMP o_launch;
static void h_launch(id self, SEL _cmd, id call, id url)
{
    atomic_fetch_add(&csd_launches, 1);
    plog(@"csd: iOS opens its call screen");
    ((void (*)(id, SEL, id, id))o_launch)(self, _cmd, call, url);
}

/* iOS opens the call screen by itself for a call that rings or that it dialled; for one reported as already dialled it does not. */
static void csd_screen(void)
{
    NSUUID *uuid = csd_uuid;
    int before = atomic_load(&csd_launches);
    id data = csd_data;
    dispatch_queue_t queue = get(data, "queue");
    if (!queue) { plog(@"csd: no queue"); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (csd_out ? 50 : 1200) * NSEC_PER_MSEC), queue, ^{
        if (atomic_load(&csd_launches) != before) return;
        @try {
            SEL find = sel_registerName("_callWithUUID:"), open = sel_registerName("_launchInCallApplicationForCall:withURL:");
            id call = [data respondsToSelector:find] ? ((id (*)(id, SEL, id))objc_msgSend)(data, find, uuid) : nil;
            id controller = get(data, "callStateController"), url = get([NSURL class], "faceTimeShowInCallUIURL");
            plog(@"csd: opening the call screen: call %d controller %d url %d", call != nil, controller != nil, url != nil);
            if (call && url && [controller respondsToSelector:open]) ((void (*)(id, SEL, id, id))objc_msgSend)(controller, open, call, url);
        } @catch (NSException *e) { plog(@"csd: call screen: %@", e.reason); }
    });
}

static void csd_new(uint64_t number, BOOL out)
{
    if (csd_uuid) { if (csd_accepted) tell("shown", 1); return; }       /* asked twice, or dialled by iOS itself */
    if (!csd_provider || !number) { plog(@"csd: no provider yet"); return; }
    @try {
        NSUUID *uuid = csd_uuid = [NSUUID UUID];
        csd_out = out;
        plog(@"csd: %s call", out ? "outgoing" : "incoming");
        if (out) {
            report("reportNewOutgoingCallWithUUID:update:", csd_update(number));
            csd_accepted = YES;
            tell("shown", 1);
            csd_screen();
            return;
        }
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(csd_provider, sel_registerName("reportNewIncomingCallWithUUID:update:completion:"), uuid, csd_update(number), ^(NSError *error) {
            dispatch_async(csd_q, ^{
                if (error) plog(@"csd: iOS refused the call%s: %@", error.code == 3 ? " (Do Not Disturb is on)" : "", error);
                if (csd_uuid != uuid) return;
                if (error) { csd_forget(); tell("shown", 0); return; }
                csd_accepted = YES;
                tell("shown", 1);
                csd_screen();
            });
        });
    } @catch (NSException *e) { plog(@"csd: new call: %@", e.reason); csd_forget(); tell("shown", 0); }
}

static void csd_connected(void)
{
    if (!csd_uuid) return;
    if (csd_out) { report("reportOutgoingCallWithUUID:connectedAtDate:", [NSDate date]); return; }
    SEL s = sel_registerName("fulfillWithDateConnected:");
    if ([csd_answer respondsToSelector:s]) ((void (*)(id, SEL, id))objc_msgSend)(csd_answer, s, [NSDate date]);
    csd_answer = nil;
}

static void csd_ended(uint64_t reason)
{
    if (!csd_uuid) return;
    if (csd_answer) act(csd_answer, "fail");
    SEL s = sel_registerName("reportCallWithUUID:endedAtDate:reason:");
    if ([csd_provider respondsToSelector:s]) ((void (*)(id, SEL, id, id, NSInteger))objc_msgSend)(csd_provider, s, csd_uuid, [NSDate date], (NSInteger)reason);
    csd_forget();
}

static IMP o_find;
static id h_find(id self, SEL _cmd, id identifier)
{
    if (csd_source && [identifier isEqual:CELLULAR]) return csd_source;
    return ((id (*)(id, SEL, id))o_find)(self, _cmd, identifier);
}

static void csd_register(void)
{
    @try {
        id manager = get(csd_data, "callSourceManager");
        SEL find = sel_registerName("callSourceWithIdentifier:");
        if (!manager || ![manager respondsToSelector:find]) { plog(@"csd: no call source manager"); return; }
        id old = ((id (*)(id, SEL, id))objc_msgSend)(manager, find, CELLULAR);
        plog(@"csd: cellular source before: %@", old);
        id source = ((id (*)(id, SEL, id, id, id))objc_msgSend)([objc_getClass("CXInProcessCallSource") alloc],
            sel_registerName("initWithIdentifier:bundleIdentifier:fallbackLocalizedName:"), CELLULAR, @"com.apple.mobilephone", @"TelPhone");
        id config = ((id (*)(id, SEL, id))objc_msgSend)([objc_getClass("CXProviderConfiguration") alloc], sel_registerName("initWithLocalizedName:"), @"TelPhone");
        NSDictionary *values = @{
            @"maximumCallGroups": @1, @"maximumCallsPerCallGroup": @1, @"supportsAudioOnly": @YES, @"supportsVideo": @NO,
            @"includesCallsInRecents": @YES, @"supportedHandleTypes": [NSSet setWithObjects:@1, @2, nil],
        };
        for (NSString *key in values) {
            @try { [config setValue:values[key] forKey:key]; } @catch (NSException *e) { plog(@"csd: %@: %@", key, e.reason); }
        }
        id provider = ((id (*)(id, SEL, id, id))objc_msgSend)([objc_getClass("CXInProcessProvider") alloc], sel_registerName("initWithConfiguration:callSource:"), config, source);
        if (!source || !provider) { plog(@"csd: source %d provider %d", source != nil, provider != nil); return; }
        static B2LCellular *delegate;
        delegate = [B2LCellular new];
        for (NSString *name in @[@"CXProviderDelegate", @"CXProviderDelegatePrivate"]) {
            Protocol *p = objc_getProtocol(name.UTF8String);
            if (p) class_addProtocol([B2LCellular class], p);
        }
        ((void (*)(id, SEL, id, id))objc_msgSend)(provider, sel_registerName("setDelegate:queue:"), delegate, csd_q);
        ((void (*)(id, SEL, id))objc_msgSend)(manager, sel_registerName("addCallSource:"), source);
        csd_source = source;
        o_find = hook("CXCallSourceManager", "callSourceWithIdentifier:", (IMP)h_find);
        act(provider, "registerCurrentConfiguration");      /* once more: the first went out before the source was added */
        dispatch_async(csd_q, ^{ csd_provider = provider; });
        void *(*hold)(const char *) = (void *(*)(const char *))dlsym(RTLD_DEFAULT, "os_transaction_create");
        static void *held;
        if (hold) held = hold("dev.b2l.phone");             /* launchd ends this service when it seems idle */
        plog(@"csd: cellular source added, kept running %d", held != NULL);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), get(csd_data, "queue"), ^{
            @try { plog(@"csd: iOS's providers: %@", [[get(csd_data, "callProviderManager") description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "]); }
            @catch (NSException *e) { (void)e; }
        });
    } @catch (NSException *e) { plog(@"csd: register: %@", e.reason); }
}

static IMP o_set_manager;
static void h_set_manager(id self, SEL _cmd, id manager)
{
    ((void (*)(id, SEL, id))o_set_manager)(self, _cmd, manager);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        csd_data = self;
        dispatch_queue_t queue = get(self, "queue");
        plog(@"csd: data source ready, queue %d", queue != nil);
        dispatch_async(queue ?: dispatch_get_main_queue(), ^{ csd_register(); });
    });
}

/* How trustworthy is the caller: iOS asks six filters, one after the other, that cannot answer here; each takes 3 s, and the
 * phone does not ring before. 4 = unknown, what iOS itself uses after an error. */
static int32_t h_trust(id self, SEL _cmd, id update, id provider) { (void)self; (void)_cmd; (void)update; (void)provider; return 4; }

static void csd_init(void)
{
    absent_init();
    ring_init();
    hook("CSDCommunicationTrustScoreDataProvider", "getTrustScoreFor:callProvider:", (IMP)h_trust);
    csd_q = dispatch_queue_create("dev.b2l.phone.calls", DISPATCH_QUEUE_SERIAL);
    o_set_manager = hook("CSDProviderCallDataSource", "setCallProviderManager:", (IMP)h_set_manager);
    o_launch = hook("CSDCallStateController", "_launchInCallApplicationForCall:withURL:", (IMP)h_launch);
    hear("in", csd_q, ^(uint64_t v) { csd_new(v, NO); });
    hear("out", csd_q, ^(uint64_t v) { csd_new(v, YES); });
    hear("ringing", csd_q, ^(uint64_t v) { (void)v; if (csd_uuid && csd_out) report("reportOutgoingCallWithUUID:startedConnectingAtDate:", [NSDate date]); });
    hear("connected", csd_q, ^(uint64_t v) { (void)v; csd_connected(); });
    hear("ended", csd_q, ^(uint64_t v) { csd_ended(v); });
}

/* Three starts of the process in a row that did not last a minute: this library stays out, so it can never keep the phone
 * from reaching the home screen. */
static BOOL guard_ok(void)
{
    int n = 0;
    static char path[128];
    snprintf(path, sizeof(path), GUARD_FILE, getprogname());
    FILE *f = fopen(path, "r");
    if (f) { if (fscanf(f, "%d", &n) != 1) n = 0; fclose(f); }
    if (n >= 3) { plog(@"guard: %d short starts, staying out; delete %s to try again", n, path); return NO; }
    f = fopen(path, "w");
    if (f) { fprintf(f, "%d", n + 1); fclose(f); }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ unlink(path); });
    return YES;
}

static void springboard_init(void)
{
    plog(@"loaded in SpringBoard");
    if (!guard_ok()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        o_info = hook("STTelephonyStateProvider", "subscriptionInfoForSlot:", (IMP)h_info);
        o_sim = hook("STTelephonyStateProvider", "isSIMPresentForSlot:", (IMP)h_sim);
        o_radio = hook("STTelephonyStateProvider", "isCellularRadioCapabilityActive", (IMP)h_radio);
        o_cellular = hook("STTelephonyStateProvider", "hasCellularTelephony", (IMP)h_cellular);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        static B2LCarrier *carrier;
        carrier = [B2LCarrier new];
        [carrier start];
    });
}

#pragma mark - imagent

@interface NSObject (B2LNotificationCenter)     /* UNUserNotificationCenter's; declared so that ARC knows it as an init */
- (instancetype)initWithBundleIdentifier:(NSString *)identifier;
@end

static BOOL sms_only(NSString *path) { return [path.lastPathComponent isEqual:@"SMS.imservice"]; }
static IMP o_service;
static void h_service(id self, SEL _cmd, NSBundle *bundle)
{
    BOOL ok = sms_only(bundle.bundlePath);
    plog(@"imagent: %@ %s", bundle.bundlePath.lastPathComponent, ok ? "loaded" : "left out");
    if (ok) ((void (*)(id, SEL, id))o_service)(self, _cmd, bundle);
}

static id shared(const char *cls)
{
    id c = objc_getClass(cls);
    SEL s = sel_registerName("sharedInstance");
    return [c respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(c, s) : nil;
}

/* The last message of the chat with this number: how to see that an SMS really was stored. */
static NSString *im_last(NSString *from)
{
    id chat = ((id (*)(id, SEL, id, unsigned char))objc_msgSend)(shared("IMDChatRegistry"), sel_registerName("existingSMSChatForID:withChatStyle:"), from, 45 /* one person */);
    SEL s = sel_registerName("lastMessage"), g = sel_registerName("guid");
    id message = [chat respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(chat, s) : nil;
    return [message respondsToSelector:g] ? ((id (*)(id, SEL))objc_msgSend)(message, g) : nil;
}

/* Is there a notification of Messages with this text? Asked after a moment, twice at most. */
static void im_shown(NSString *text, uint64_t name, int tries)
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        @try {
            Class c = objc_getClass("UNUserNotificationCenter");
            SEL i = sel_registerName("initWithBundleIdentifier:");
            id center = [c instancesRespondToSelector:i] ? [[c alloc] initWithBundleIdentifier:@"com.apple.MobileSMS"] : nil;
            if (!center) { tell("smsdone", name); return; }
            ((void (*)(id, SEL, id))objc_msgSend)(center, sel_registerName("getDeliveredNotificationsWithCompletionHandler:"), ^(NSArray *all) {
                BOOL shown = NO;
                for (id n in all) if ([[n valueForKeyPath:@"request.content.body"] isEqual:text]) shown = YES;
                dispatch_async(dispatch_get_main_queue(), ^{
                    (void)center;
                    plog(@"imagent: %lu notifications of Messages, this one: %d", (unsigned long)all.count, shown);
                    if (!shown && tries < 1) im_shown(text, name, tries + 1);
                    else tell(shown ? "smsshown" : "smsdone", name);
                });
            });
        } @catch (NSException *e) { plog(@"imagent: notifications: %@", e.reason); tell("smsdone", name); }
    });
}

/* Everything waiting in SMS_DIR becomes a received SMS, in order, on imagent's main queue as iOS does it. */
static void im_take(int tries)
{
    @try {
        NSArray *files = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:SMS_DIR error:nil] sortedArrayUsingSelector:@selector(compare:)];
        if (!files.count) return;
        id session = ((id (*)(id, SEL, id))objc_msgSend)(shared("IMDAccountController"), sel_registerName("anySessionForServiceName:"), @"SMS");
        id registry = shared("IMDChatRegistry");
        SEL receive = sel_registerName("simulateMessageReceive:serviceName:groupID:handles:sender:date:associatedMessageType:associatedMessageGuid:");
        if (!session || ![registry respondsToSelector:receive]) {
            plog(@"imagent: not ready (session %d, registry %d)", session != nil, registry != nil);
            if (tries < 30) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ im_take(tries + 1); });
            return;
        }
        for (NSString *file in files) {
            NSString *path = [SMS_DIR stringByAppendingPathComponent:file];
            NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];        /* first: one that ends the process must not come again */
            NSString *from = d[@"from"], *text = d[@"text"];
            if (![from isKindOfClass:[NSString class]] || ![text isKindOfClass:[NSString class]]) continue;
            NSString *before = im_last(from);
            ((void (*)(id, SEL, id, id, id, id, id, id, long long, id))objc_msgSend)(registry, receive, text, @"SMS", nil, @[from], from, d[@"date"] ?: [NSDate date], 0, nil);
            uint64_t name = strtoull(file.UTF8String, NULL, 10);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                NSString *after = im_last(from);
                plog(@"imagent: SMS from %@ stored: %d", from, after && ![after isEqual:before]);
            });
            im_shown(text, name, 0);
        }
    } @catch (NSException *e) { plog(@"imagent: SMS: %@", e.reason); }
}

static void imagent_init(void)
{
    o_service = hook("IMDServiceController", "registerSessionClassWithBundle:", (IMP)h_service);
    if (!o_service) _exit(0);          /* all services at once would sign in to Apple without end */
    hear("sms", dispatch_get_main_queue(), ^(uint64_t v) { (void)v; im_take(0); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        plog(@"imagent: runs");
        tell("imagent", 1);            /* the state lasts as long as this process */
        im_take(0);
    });
}

static BOOL imagent_runs(void)
{
    int token;
    uint64_t state = 0;
    if (notify_register_check("dev.b2l.phone.imagent", &token)) return NO;
    notify_get_state(token, &state);
    notify_cancel(token);
    return state == 1;
}

__attribute__((constructor)) static void b2l_phone_init(void)
{
    const char *me = getprogname();
    if (me && !strcmp(me, "MobilePhone")) phone_init();
    else if (me && !strcmp(me, "InCallService")) {
        plog(@"loaded in InCallService");
        absent_init();
        ring_init();
        dispatch_async(dispatch_get_main_queue(), ^{ ring_init(); });
    } else if (me && !strcmp(me, "MobileSMS")) { plog(@"loaded in MobileSMS, imagent %d", imagent_runs()); if (!imagent_runs()) absent_init(); }
    else if (me && !strcmp(me, "imagent")) { plog(@"loaded in imagent"); if (guard_ok()) imagent_init(); else _exit(0); }
    else if (me && !strcmp(me, "SpringBoard")) springboard_init();
    else if (me && !strcmp(me, "callservicesd")) { plog(@"loaded in callservicesd"); if (guard_ok()) csd_init(); }
}
