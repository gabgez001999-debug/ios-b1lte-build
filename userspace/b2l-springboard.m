// SPDX-License-Identifier: BSD-2-Clause
// b2l-springboard-v23.dylib (v7, B1L-0339: the forced picture again; each change takes a new name, the kernel never replaces a library already there), inserted into SpringBoard by the kernel
// (b2l_exec_graphics_diag.h; AMFI dyld policy call 90 for that pid only).
// PosterBoard has no working poster renderer on the CPU path, so the wallpaper
// windows stay black. Like libherosb in wardevsa/ios-a5xelte (herolte), this
// puts a plain placeholder behind them: a solid blue view at the bottom of
// every window whose class names a wallpaper. Window class names are logged
// once to /private/var/mobile/Library/Logs/b2l-springboard.log for the next
// iteration. Kill switch: boot-arg b2l_sb_inject=0 (the kernel then does not
// insert this library).
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <math.h>
#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <errno.h>
#include <unistd.h>
#include <string.h>

#define B2L_FORCE_WALLPAPER 0   /* B1L-0337: 1 puts the built-in picture back over the wallpaper windows */
static const NSInteger kB2LTag = 0x42324c42;
static unsigned rounds;
static FILE *b2l_logfile;

static void b2l_log(NSString *s)
{
    if (!b2l_logfile) b2l_logfile = fopen("/private/var/mobile/Library/Logs/b2l-springboard.log", "a");
    if (b2l_logfile) { fprintf(b2l_logfile, "%s\n", s.UTF8String); fflush(b2l_logfile); }
}

static BOOL wants_placeholder(UIWindow *w)
{
    NSString *n = NSStringFromClass([w class]);
    NSString *r = w.rootViewController ? NSStringFromClass([w.rootViewController class]) : @"";
    return [n rangeOfString:@"Wallpaper" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [r rangeOfString:@"Wallpaper" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

// v2 (B1L-0027): in a wallpaper window the view goes ON TOP of the poster's
// remote view (opaque black, which hid v1's view at index 0) and is brought
// back to the front every round; in SBHomeScreenWindow it goes behind
// everything, as libherosb does.
// v3 (B1L-0116): a real picture instead of the solid blue, so that blur, glass and transparency have something to
// show. Drawn once with CoreGraphics at the screen's size (no file to install): a diagonal gradient, soft colour
// blobs, waves and a grid of dots. Standard range (8 bits a channel): a wide-colour renderer would make an RGBA16Float
// image, a format the Mali driver of this port refuses at full screen.
// v4 (B1L-0125): the owner's photo, built into this library (section __DATA,__b2l_wall: a JPEG, sRGB, 8 bits a
// channel, already cropped to the panel's 1440x3040 by scripts/build-springboard-dylib.py). The generated picture
// below stays as the fallback when the section is missing or does not decode.
static UIImage *b2l_owner_wallpaper(void)
{
    Dl_info info;
    unsigned long size = 0;
    if (!dladdr((const void *)&b2l_owner_wallpaper, &info) || !info.dli_fbase) return nil;
    uint8_t *data = getsectiondata((const struct mach_header_64 *)info.dli_fbase, "__DATA", "__b2l_wall", &size);
    if (!data || size < 1024) return nil;
    UIImage *jpeg = [UIImage imageWithData:[NSData dataWithBytesNoCopy:data length:size freeWhenDone:NO]];
    UIImage *img = nil;
    if (jpeg) {
        /* B1L-0128: drawn once into an RGBA bitmap of the screen's size, standard range. Left as the JPEG, iOS hands
         * the render server a YCbCr (multi-plane) IOSurface decoded from it, which this port's Mali driver cannot
         * import: the wallpaper stayed black at B1L-0125. Aspect fill: the surplus is cut at the top and bottom. */
        CGSize screen = UIScreen.mainScreen.bounds.size;
        UIGraphicsImageRendererFormat *f = [UIGraphicsImageRendererFormat preferredFormat];
        f.opaque = YES;
        f.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:screen format:f];
        img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            (void)ctx;
            CGSize js = jpeg.size;
            CGFloat k = MAX(screen.width / js.width, screen.height / js.height);
            CGSize d = CGSizeMake(js.width * k, js.height * k);
            [jpeg drawInRect:CGRectMake((screen.width - d.width) / 2, (screen.height - d.height) / 2, d.width, d.height)];
        }];
    }
    b2l_log([NSString stringWithFormat:@"owner wallpaper: %lu bytes, %@", size,
        img ? [NSString stringWithFormat:@"%.0fx%.0f", img.size.width * img.scale, img.size.height * img.scale] : @"does not decode"]);
    return img;
}

static UIImage *b2l_wallpaper(CGSize size)
{
    static UIImage *img;
    if (img) return img;
    img = b2l_owner_wallpaper();
    if (img) return img;
    if (size.width < 1 || size.height < 1) size = UIScreen.mainScreen.bounds.size;
    UIGraphicsImageRendererFormat *f = [UIGraphicsImageRendererFormat preferredFormat];
    f.opaque = YES;
    f.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:size format:f];
    img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGFloat W = size.width, H = size.height;
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat comps[] = { 0.13, 0.05, 0.32, 1,   0.04, 0.30, 0.50, 1,   0.93, 0.42, 0.22, 1 };
        CGFloat locs[] = { 0, 0.55, 1 };
        CGGradientRef g = CGGradientCreateWithColorComponents(cs, comps, locs, 3);
        CGContextDrawLinearGradient(c, g, CGPointMake(0, 0), CGPointMake(W, H), 0);
        CGGradientRelease(g);
        const CGFloat blobs[][6] = {
            { 0.18, 0.12, 0.55, 1.00, 0.22, 0.55 }, { 0.88, 0.30, 0.45, 0.15, 0.90, 0.70 },
            { 0.25, 0.62, 0.55, 0.55, 0.30, 1.00 }, { 0.80, 0.86, 0.50, 1.00, 0.80, 0.20 },
            { 0.55, 0.42, 0.30, 0.20, 0.55, 1.00 },
        };
        for (unsigned i = 0; i < sizeof(blobs) / sizeof(blobs[0]); i++) {
            CGFloat bc[] = { blobs[i][3], blobs[i][4], blobs[i][5], 0.80, blobs[i][3], blobs[i][4], blobs[i][5], 0.0 };
            CGFloat bl[] = { 0, 1 };
            CGGradientRef rg = CGGradientCreateWithColorComponents(cs, bc, bl, 2);
            CGPoint p = CGPointMake(blobs[i][0] * W, blobs[i][1] * H);
            CGContextDrawRadialGradient(c, rg, p, 0, p, blobs[i][2] * W, 0);
            CGGradientRelease(rg);
        }
        CGContextSetLineWidth(c, 1.5);
        for (int k = 0; k < 14; k++) {
            CGFloat y0 = H * (0.05 + k * 0.07), amp = 18 + 6 * (k % 3), alpha = 0.10 + 0.03 * (k % 4);
            CGContextSetRGBStrokeColor(c, 1, 1, 1, alpha);
            CGContextMoveToPoint(c, 0, y0);
            for (CGFloat x = 0; x <= W; x += 4)
                CGContextAddLineToPoint(c, x, y0 + amp * sin(x / W * 6.2832 * 1.5 + k * 0.7));
            CGContextStrokePath(c);
        }
        for (CGFloat y = 24; y < H; y += 48)
            for (CGFloat x = 24 + ((int)(y / 48) % 2) * 24; x < W; x += 48) {
                CGContextSetRGBFillColor(c, 1, 1, 1, 0.10);
                CGContextFillEllipseInRect(c, CGRectMake(x - 2, y - 2, 4, 4));
            }
        CGColorSpaceRelease(cs);
    }];
    return img;
}

static void give_placeholder(UIWindow *w, BOOL on_top)
{
    UIView *v = [w viewWithTag:kB2LTag];
    if (v) {
        if (on_top && w.subviews.lastObject != v) [w bringSubviewToFront:v];
        return;
    }
    UIImageView *iv = [[UIImageView alloc] initWithFrame:w.bounds];
    iv.image = b2l_wallpaper(UIScreen.mainScreen.bounds.size);
    iv.contentMode = UIViewContentModeScaleAspectFill;
    iv.clipsToBounds = YES;
    v = iv;
    v.tag = kB2LTag;
    v.userInteractionEnabled = NO;
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    v.backgroundColor = [UIColor colorWithRed:0.07 green:0.30 blue:0.78 alpha:1.0];   /* under the picture, if it fails */
    if (on_top) [w addSubview:v]; else [w insertSubview:v atIndex:0];
    b2l_log([NSString stringWithFormat:@"placeholder %@ in %@ (%@) %.0fx%.0f level %.1f",
        on_top ? @"on top" : @"behind", NSStringFromClass([w class]), NSStringFromClass([w.rootViewController class]),
        w.bounds.size.width, w.bounds.size.height, (double)w.windowLevel]);
}

static NSArray *all_windows(void)
{
    SEL s = NSSelectorFromString(@"allWindowsIncludingInternalWindows:onlyVisibleWindows:");
    if ([UIWindow respondsToSelector:s]) {
        NSArray *(*f)(id, SEL, BOOL, BOOL) = (void *)objc_msgSend;
        return f([UIWindow class], s, YES, NO);
    }
    return @[];
}

static void look(void)
{
    rounds++;
    NSArray *ws = all_windows();
    if (rounds == 1 || rounds == 10 || rounds == 60) {
        NSMutableString *m = [NSMutableString stringWithFormat:@"round %u: %lu windows:", rounds, (unsigned long)ws.count];
        for (UIWindow *w in ws) [m appendFormat:@" %@/%@", NSStringFromClass([w class]), NSStringFromClass([w.rootViewController class])];
        b2l_log(m);
    }
    for (UIWindow *w in ws) {
        if (!B2L_FORCE_WALLPAPER) break;   /* B1L-0337: Apple's wallpaper system (PosterBoard) draws instead */
        if (wants_placeholder(w)) give_placeholder(w, YES);
        else if ([NSStringFromClass([w class]) isEqualToString:@"SBHomeScreenWindow"]) give_placeholder(w, NO);
    }
    double next = rounds < 120 ? 1.0 : 10.0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(next * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ look(); });
}

// Control Center (B1L-0027): every module's metadata requires "arm64e", which
// MobileGestalt does not answer here (CPUArchitecture "arm64"), so
// CCSModuleRepository finds none loadable and the default layout is emptied
// ("Remove invalid module ... for module not loadable"). The emulated CPU does
// run arm64e code, so the requirement is dropped from what the metadata says.
static NSSet *(*caps_was)(id, SEL);
static NSSet *caps_without_arm64e(id self, SEL cmd)
{
    NSSet *s = caps_was(self, cmd);
    if (![s containsObject:@"arm64e"]) return s;
    NSMutableSet *m = [s mutableCopy];
    [m removeObject:@"arm64e"];
    return m;
}
static void hook_module_caps(void)
{
    static BOOL done;
    if (done) return;
    Class c = objc_getClass("CCSModuleMetadata");
    Method meth = c ? class_getInstanceMethod(c, NSSelectorFromString(@"requiredDeviceCapabilities")) : NULL;
    if (!meth) return;
    caps_was = (NSSet *(*)(id, SEL))method_setImplementation(meth, (IMP)caps_without_arm64e);
    done = YES;
    b2l_log(@"CCSModuleMetadata requiredDeviceCapabilities: arm64e dropped");
}
static NSMutableSet *b2l_image_seen;
static unsigned b2l_image_lines;
static BOOL b2l_image_watched(NSString *name)
{
    static NSArray *keys;
    if (!keys) keys = @[@"airplane", @"bell", @"rotation", @"battery", @"lock", @"silent", @"mute", @"clock", @"calendar"];
    for (NSString *k in keys) if ([name rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}
static void b2l_image_note(const char *kind, NSString *name, id extra, UIImage *img)
{
    if (!name) return;
    BOOL watched = b2l_image_watched(name);
    if (!watched && [extra isKindOfClass:[NSString class]]) {
        NSString *bn = (NSString *)extra;
        watched = [bn rangeOfString:@"Module" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                  [bn rangeOfString:@"ControlCenter" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                  [bn rangeOfString:@"CCUI" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                  [bn rangeOfString:@"Power" options:NSCaseInsensitiveSearch].location != NSNotFound;
    }
    if (img && !watched) return;
    @synchronized ([UIImage class]) {
        if (!b2l_image_seen) b2l_image_seen = [NSMutableSet set];
        NSString *key = [NSString stringWithFormat:@"%s|%@|%d", kind, name, img ? 1 : 0];
        if ([b2l_image_seen containsObject:key] || b2l_image_lines >= 400) return;
        [b2l_image_seen addObject:key];
        b2l_image_lines++;
    }
    b2l_log([NSString stringWithFormat:@"image %s %@ %@ -> %@", kind, name, extra ? [extra description] : @"", img ? [NSString stringWithFormat:@"%.0fx%.0f scale %.0f", img.size.width, img.size.height, img.scale] : @"NIL"]);
}
/* B1L-0375: rasterize a small set of broken Control Center / Settings glyphs
 * with CoreGraphics in SpringBoard. This bypasses RenderBox's SDF path for
 * these named assets; the returned alpha mask remains template-tinted by UIKit. */
static UIImage *b2l_cpu_glyph(NSString *name)
{
    if (!name) return nil;
    NSString *key = name.lowercaseString;
    enum { GlyphNone, GlyphAirplane, GlyphMute, GlyphRotation, GlyphBattery } kind = GlyphNone;
    if ([key containsString:@"airplane"]) kind = GlyphAirplane;
    else if ([key containsString:@"silent"] || [key containsString:@"mute"] ||
             [key containsString:@"speaker.slash"] || [key containsString:@"bell.slash"])
        kind = GlyphMute;
    else if ([key containsString:@"rotation"] || [key containsString:@"orientation"] ||
             [key containsString:@"rotate"]) kind = GlyphRotation;
    else if ([key containsString:@"battery"]) kind = GlyphBattery;
    if (kind == GlyphNone) return nil;

    const CGFloat side = 64.0;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), NO, 3.0);
    CGContextRef c = UIGraphicsGetCurrentContext();
    if (!c) { UIGraphicsEndImageContext(); return nil; }
    CGContextSetRGBStrokeColor(c, 1, 1, 1, 1);
    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
    CGContextSetLineWidth(c, 4.0);
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineJoin(c, kCGLineJoinRound);

    if (kind == GlyphAirplane) {
        CGContextMoveToPoint(c, 31, 59);
        CGContextAddLineToPoint(c, 35, 36);
        CGContextAddLineToPoint(c, 57, 22);
        CGContextAddQuadCurveToPoint(c, 60, 19, 56, 18);
        CGContextAddLineToPoint(c, 34, 26);
        CGContextAddLineToPoint(c, 31, 6);
        CGContextAddLineToPoint(c, 27, 4);
        CGContextAddLineToPoint(c, 26, 27);
        CGContextAddLineToPoint(c, 8, 34);
        CGContextAddLineToPoint(c, 5, 40);
        CGContextAddLineToPoint(c, 26, 37);
        CGContextAddLineToPoint(c, 27, 59);
        CGContextClosePath(c);
        CGContextFillPath(c);
    } else if (kind == GlyphMute) {
        CGContextMoveToPoint(c, 8, 25); CGContextAddLineToPoint(c, 20, 25);
        CGContextAddLineToPoint(c, 34, 14); CGContextAddLineToPoint(c, 34, 50);
        CGContextAddLineToPoint(c, 20, 39); CGContextAddLineToPoint(c, 8, 39);
        CGContextClosePath(c); CGContextFillPath(c);
        CGContextMoveToPoint(c, 43, 25); CGContextAddLineToPoint(c, 55, 39);
        CGContextMoveToPoint(c, 55, 25); CGContextAddLineToPoint(c, 43, 39);
        CGContextStrokePath(c);
    } else if (kind == GlyphRotation) {
        CGContextAddArc(c, 31, 32, 22, 0.55, 5.45, 0);
        CGContextStrokePath(c);
        CGContextMoveToPoint(c, 48, 7); CGContextAddLineToPoint(c, 57, 8);
        CGContextAddLineToPoint(c, 56, 18); CGContextStrokePath(c);
        CGContextMoveToPoint(c, 48, 7); CGContextAddLineToPoint(c, 39, 14);
        CGContextStrokePath(c);
    } else if (kind == GlyphBattery) {
        CGRect body = CGRectMake(8, 17, 44, 30);
        CGPathRef outline = CGPathCreateWithRoundedRect(body, 5, 5, NULL);
        CGContextAddPath(c, outline); CGContextStrokePath(c); CGPathRelease(outline);
        CGContextFillRect(c, CGRectMake(54, 26, 4, 12));
        CGContextFillRect(c, CGRectMake(13, 22, 27, 20));
    }

    UIImage *raw = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [raw imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static UIImage *b2l_repair_named_glyph(NSString *name, UIImage *original)
{
    if (original && original.images.count == 0 && original.size.width > 0 && original.size.height > 0 &&
        original.size.width <= 160.0 && original.size.height <= 160.0) {
        CGFloat scale = original.scale > 0 ? original.scale : 3.0;
        UIGraphicsBeginImageContextWithOptions(original.size, NO, scale);
        [original drawInRect:(CGRect){ CGPointZero, original.size }];
        UIImage *raster = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        if (raster) {
            UIImageRenderingMode mode = original.isSymbolImage ? UIImageRenderingModeAlwaysTemplate : original.renderingMode;
            UIImage *out = [raster imageWithRenderingMode:mode];
            if (original.flipsForRightToLeftLayoutDirection)
                out = [out imageFlippedForRightToLeftLayoutDirection];
            return out;
        }
    }
    if (!original && name) {
        NSString *key = name.lowercaseString;
        if ([key containsString:@"airplane"] || [key containsString:@"mute"] || [key containsString:@"rotation"])
            return b2l_cpu_glyph(name);
    }
    return original;
}

static UIImage *(*sys1_was)(id, SEL, NSString *);
static UIImage *sys1_hook(id self, SEL cmd, NSString *name)
{
    UIImage *r = b2l_repair_named_glyph(name, sys1_was(self, cmd, name));
    b2l_image_note("systemImageNamed", name, nil, r);
    return r;
}
static UIImage *(*sys2_was)(id, SEL, NSString *, id);
static UIImage *sys2_hook(id self, SEL cmd, NSString *name, id config)
{
    UIImage *r = b2l_repair_named_glyph(name, sys2_was(self, cmd, name, config));
    b2l_image_note("systemImageNamed:config", name, nil, r);
    return r;
}
static UIImage *(*bun1_was)(id, SEL, NSString *, NSBundle *, id);
static UIImage *bun1_hook(id self, SEL cmd, NSString *name, NSBundle *bundle, id traits)
{
    UIImage *r = b2l_repair_named_glyph(name, bun1_was(self, cmd, name, bundle, traits));
    b2l_image_note("imageNamed:inBundle", name, bundle.bundlePath.lastPathComponent, r);
    return r;
}
static UIImage *(*bun2_was)(id, SEL, NSString *, NSBundle *, id);
static UIImage *bun2_hook(id self, SEL cmd, NSString *name, NSBundle *bundle, id config)
{
    UIImage *r = b2l_repair_named_glyph(name, bun2_was(self, cmd, name, bundle, config));
    b2l_image_note("imageNamed:inBundle:config", name, bundle.bundlePath.lastPathComponent, r);
    return r;
}
static id (*pkg_was)(id, SEL, NSURL *, NSString *, id, NSError **);
static id pkg_hook(id self, SEL cmd, NSURL *url, NSString *type, id options, NSError **err)
{
    id r = pkg_was(self, cmd, url, type, options, err);
    @synchronized ([UIImage class]) {
        static NSMutableSet *seen;
        if (!seen) seen = [NSMutableSet set];
        NSString *k = url.path ?: @"";
        if (![seen containsObject:k] && seen.count < 200) {
            [seen addObject:k];
            b2l_log([NSString stringWithFormat:@"capackage %@ -> %@", k, r ? @"ok" : @"NIL"]);
        }
    }
    return r;
}
static void (*pkgview_was)(id, SEL, id);
static const void *b2l_overlay_key = &b2l_overlay_key;
static const void *b2l_mask_key = &b2l_mask_key;
static unsigned b2l_stat_shapes, b2l_stat_fills, b2l_stat_strokes, b2l_stat_images, b2l_stat_skipped;
static NSMutableString *b2l_stat_notes;
static CGLineCap b2l_cap(NSString *n)
{
    if ([n isEqualToString:@"round"]) return kCGLineCapRound;
    if ([n isEqualToString:@"square"]) return kCGLineCapSquare;
    return kCGLineCapButt;
}
static CGLineJoin b2l_join(NSString *n)
{
    if ([n isEqualToString:@"round"]) return kCGLineJoinRound;
    if ([n isEqualToString:@"bevel"]) return kCGLineJoinBevel;
    return kCGLineJoinMiter;
}
static void b2l_cg_draw(CALayer *l, CGContextRef c, BOOL root)
{
    if (!l || l.hidden || l.opacity <= 0.001f) { b2l_stat_skipped++; return; }
    if ([l isKindOfClass:NSClassFromString(@"CAPortalLayer")] || [l isKindOfClass:NSClassFromString(@"CABackdropLayer")]) return;
    CGRect b = l.bounds;
    CGPoint anc = CGPointMake(b.origin.x + l.anchorPoint.x * b.size.width, b.origin.y + l.anchorPoint.y * b.size.height);
    CGContextSaveGState(c);
    if (!root) {
        CGContextTranslateCTM(c, l.position.x, l.position.y);
        CGContextConcatCTM(c, CATransform3DGetAffineTransform(l.transform));
        CGContextTranslateCTM(c, -anc.x, -anc.y);
    }
    BOOL group = l.opacity < 0.999f;
    if (group) { CGContextSetAlpha(c, l.opacity); CGContextBeginTransparencyLayer(c, NULL); }
    if (l.masksToBounds && b.size.width > 0 && b.size.height > 0) {
        CGPathRef cp = CGPathCreateWithRoundedRect(b, MIN(l.cornerRadius, MIN(b.size.width, b.size.height) / 2), MIN(l.cornerRadius, MIN(b.size.width, b.size.height) / 2), NULL);
        CGContextAddPath(c, cp); CGContextClip(c); CGPathRelease(cp);
    }
    if (l.backgroundColor && b.size.width > 0 && b.size.height > 0) {
        CGFloat r = MIN(l.cornerRadius, MIN(b.size.width, b.size.height) / 2);
        CGPathRef bp = CGPathCreateWithRoundedRect(b, r, r, NULL);
        CGContextSetFillColorWithColor(c, l.backgroundColor);
        CGContextAddPath(c, bp); CGContextFillPath(c); CGPathRelease(bp);
    }
    id contents = l.contents;
    if (contents && CFGetTypeID((__bridge CFTypeRef)contents) == CGImageGetTypeID() && b.size.width > 0 && b.size.height > 0) {
        UIImage *ui = [UIImage imageWithCGImage:(__bridge CGImageRef)contents scale:MAX(l.contentsScale, 1.0) orientation:UIImageOrientationUp];
        b2l_stat_images++;
        [ui drawInRect:b];
    }
    if ([l isKindOfClass:[CAShapeLayer class]]) {
        CAShapeLayer *sl = (CAShapeLayer *)l;
        b2l_stat_shapes++;
        if (b2l_stat_notes && b2l_stat_notes.length < 700) {
            CGRect pb = sl.path ? CGPathGetBoundingBox(sl.path) : CGRectZero;
            const CGFloat *fc = sl.fillColor ? CGColorGetComponents(sl.fillColor) : NULL;
            [b2l_stat_notes appendFormat:@" [shape path=%.0f,%.0f,%.0fx%.0f fill=%@ a=%.2f lw=%.1f stroke=%d op=%.2f]", pb.origin.x, pb.origin.y, pb.size.width, pb.size.height,
                sl.fillColor ? @"y" : @"n", fc ? fc[CGColorGetNumberOfComponents(sl.fillColor) - 1] : 0.0, sl.lineWidth, sl.strokeColor != NULL, l.opacity];
        }
        if (sl.path) {
            if (sl.fillColor) {
                b2l_stat_fills++;
                CGContextSetFillColorWithColor(c, sl.fillColor);
                CGContextAddPath(c, sl.path);
                if ([sl.fillRule isEqualToString:@"even-odd"]) CGContextEOFillPath(c); else CGContextFillPath(c);
            }
            if (sl.strokeColor && sl.lineWidth > 0) {
                b2l_stat_strokes++;
                CGContextSetStrokeColorWithColor(c, sl.strokeColor);
                CGContextSetLineWidth(c, sl.lineWidth);
                CGContextSetLineCap(c, b2l_cap(sl.lineCap));
                CGContextSetLineJoin(c, b2l_join(sl.lineJoin));
                CGContextSetMiterLimit(c, sl.miterLimit);
                if (sl.lineDashPattern.count) {
                    CGFloat dash[16]; NSUInteger n = MIN(sl.lineDashPattern.count, (NSUInteger)16);
                    for (NSUInteger i = 0; i < n; i++) dash[i] = [sl.lineDashPattern[i] doubleValue];
                    CGContextSetLineDash(c, sl.lineDashPhase, dash, n);
                }
                CGContextAddPath(c, sl.path);
                CGContextStrokePath(c);
            }
        }
    }
    if (l.borderWidth > 0 && l.borderColor) {
        CGFloat r = MIN(l.cornerRadius, MIN(b.size.width, b.size.height) / 2);
        CGPathRef bp = CGPathCreateWithRoundedRect(b, r, r, NULL);
        CGContextSetStrokeColorWithColor(c, l.borderColor);
        CGContextSetLineWidth(c, l.borderWidth);
        CGContextAddPath(c, bp); CGContextStrokePath(c); CGPathRelease(bp);
    }
    if (l.sublayers.count) {
        CGContextSaveGState(c);
        CGContextTranslateCTM(c, anc.x, anc.y);
        CGContextConcatCTM(c, CATransform3DGetAffineTransform(l.sublayerTransform));
        CGContextTranslateCTM(c, -anc.x, -anc.y);
        for (CALayer *sub in l.sublayers) b2l_cg_draw(sub, c, NO);
        CGContextRestoreGState(c);
    }
    if (group) CGContextEndTransparencyLayer(c);
    CGContextRestoreGState(c);
}
static const void *b2l_custom_key = &b2l_custom_key;
static void b2l_layer_dump(CALayer *l, int depth, NSMutableString *out, unsigned *budget)
{
    if (!l || depth > 5 || *budget == 0) return;
    (*budget)--;
    [out appendFormat:@"\n%*s%@ b=%.0fx%.0f p=%.0f,%.0f hid=%d op=%.2f flt=%lu cf=%d ct=%d mk=%d", depth * 2, "", NSStringFromClass([l class]),
        l.bounds.size.width, l.bounds.size.height, l.position.x, l.position.y, l.hidden, l.opacity,
        (unsigned long)l.filters.count, l.compositingFilter != nil, l.contents != nil, l.mask != nil];
    for (CALayer *c in l.sublayers) b2l_layer_dump(c, depth + 1, out, budget);
}
static void b2l_pkg_refresh(UIView *v)
{
    UIImageView *iv = objc_getAssociatedObject(v, b2l_overlay_key);
    CALayer *mask = objc_getAssociatedObject(v, b2l_mask_key);
    if (!iv || !mask) return;
    UIView *sup = v.superview;
    if (!sup || !v.window) { iv.hidden = YES; return; }
    if (iv.superview != sup || [sup.subviews indexOfObject:iv] < [sup.subviews indexOfObject:v])
        [sup insertSubview:iv aboveSubview:v];
    const CGFloat m = 24.0;
    iv.frame = CGRectInset(v.frame, -m, -m);
    iv.hidden = v.hidden;
    iv.alpha = 1.0;
    CGSize sz = v.bounds.size;
    if (sz.width < 1 || sz.height < 1) return;
    v.layer.mask = nil;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(sz.width + 2 * m, sz.height + 2 * m), NO, 3.0);
    CGContextRef c = UIGraphicsGetCurrentContext();
    if (c) {
        CGContextTranslateCTM(c, m, m);
        CALayer *pl = v.layer.presentationLayer ?: v.layer;
        if (objc_getAssociatedObject(v, b2l_custom_key)) {
            b2l_stat_shapes = b2l_stat_fills = b2l_stat_strokes = b2l_stat_images = b2l_stat_skipped = 0;
            b2l_stat_notes = [NSMutableString string];
            b2l_cg_draw(pl, c, YES);
        }
        else [pl renderInContext:c];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    v.layer.mask = mask;
    if (img) iv.image = img;
    if (objc_getAssociatedObject(v, b2l_custom_key) && img.CGImage) {
        NSNumber *cnt = objc_getAssociatedObject(v, @selector(setNeedsDisplay));
        if (cnt.intValue < 3) {
            objc_setAssociatedObject(v, @selector(setNeedsDisplay), @(cnt.intValue + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            size_t w = CGImageGetWidth(img.CGImage), h = CGImageGetHeight(img.CGImage);
            unsigned char *buf = calloc(w * h, 4);
            unsigned long nz = 0;
            if (buf) {
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                CGContextRef bc = CGBitmapContextCreate(buf, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
                if (bc) {
                    CGContextDrawImage(bc, CGRectMake(0, 0, w, h), img.CGImage);
                    for (size_t i = 0; i < w * h; i++) if (buf[i * 4 + 3]) nz++;
                    CGContextRelease(bc);
                }
                CGColorSpaceRelease(cs);
                free(buf);
            }
            b2l_log([NSString stringWithFormat:@"pkg stats view=%.0fx%.0f img=%zux%zu nonzero=%lu shapes=%u fills=%u strokes=%u images=%u skipped=%u iv=%.0f,%.0f,%.0fx%.0f hid=%d win=%d notes=%@",
                sz.width, sz.height, w, h, nz, b2l_stat_shapes, b2l_stat_fills, b2l_stat_strokes, b2l_stat_images, b2l_stat_skipped,
                iv.frame.origin.x, iv.frame.origin.y, iv.frame.size.width, iv.frame.size.height, iv.hidden, iv.window != nil, b2l_stat_notes ?: @""]);
        }
    }
    if (!objc_getAssociatedObject(v, @selector(description))) {
        objc_setAssociatedObject(v, @selector(description), @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        static unsigned dumps;
        if (dumps < 24) {
            dumps++;
            NSMutableString *out = [NSMutableString stringWithFormat:@"layers of %@ view %.0fx%.0f clips=%d", NSStringFromClass([v class]), sz.width, sz.height, v.clipsToBounds];
            unsigned budget = 40;
            b2l_layer_dump(v.layer, 0, out, &budget);
            b2l_log(out);
        }
    }
}
static void pkgview_hook(id self, SEL cmd, id desc)
{
    pkgview_was(self, cmd, desc);
    if (![self isKindOfClass:[UIView class]]) return;
    UIView *v = (UIView *)self;
    NSString *d = [desc description];
    static unsigned n;
    if (n < 120) {
        n++;
        b2l_log([NSString stringWithFormat:@"capackageview %@ %@", NSStringFromClass([self class]), d.length > 240 ? [d substringToIndex:240] : d]);
    }
    if ([d containsString:@"Brightness"] || [d containsString:@"Volume"]) return;
    if (objc_getAssociatedObject(v, b2l_overlay_key)) { b2l_pkg_refresh(v); return; }
    UIImageView *iv = [[UIImageView alloc] initWithFrame:v.frame];
    iv.userInteractionEnabled = NO;
    iv.contentMode = UIViewContentModeScaleToFill;
    CALayer *mask = [CALayer layer];
    for (NSString *k in @[@"LowPower", @"Timer", @"replaykit", @"Mirroring", @"Brightness", @"OrientationLock"])
        if ([d containsString:k]) { objc_setAssociatedObject(v, b2l_custom_key, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC); break; }
    objc_setAssociatedObject(v, b2l_overlay_key, iv, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(v, b2l_mask_key, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    v.layer.mask = mask;
    __weak UIView *wv = v;
    [NSTimer scheduledTimerWithTimeInterval:0.4 repeats:YES block:^(NSTimer *t) {
        UIView *sv = wv;
        if (!sv) { [t invalidate]; return; }
        b2l_pkg_refresh(sv);
    }];
    dispatch_async(dispatch_get_main_queue(), ^{ UIView *sv = wv; if (sv) b2l_pkg_refresh(sv); });
    b2l_log([NSString stringWithFormat:@"cpu package overlay %@", d.length > 120 ? [d substringToIndex:120] : d]);
}
static void b2l_extension_census(void)
{
    static BOOL started;
    if (started) return;
    started = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *points = @[@"com.apple.widgetkit-extension", @"com.apple.widget-extension", @"com.apple.posterkit.provider",
                            @"com.apple.PosterKit.provider", @"com.apple.photo-poster", @"com.apple.extensionkit.poster",
                            @"com.apple.watchkit", @"com.apple.intents-service", @"com.apple.share-services"];
        Class ex = NSClassFromString(@"NSExtension");
        SEL sel = NSSelectorFromString(@"extensionsWithMatchingAttributes:error:");
        for (NSString *pt in points) {
            NSUInteger count = 0;
            NSMutableString *ids = [NSMutableString string];
            NSString *err = @"";
            if (ex && [ex respondsToSelector:sel]) {
                NSError *e = nil;
                NSArray *(*f)(id, SEL, NSDictionary *, NSError **) = (NSArray *(*)(id, SEL, NSDictionary *, NSError **))[ex methodForSelector:sel];
                NSArray *r = f(ex, sel, @{ @"NSExtensionPointIdentifier": pt }, &e);
                count = r.count;
                for (id x in r) {
                    NSString *i = [x respondsToSelector:NSSelectorFromString(@"identifier")] ? [x valueForKey:@"identifier"] : [x description];
                    if (ids.length < 600) [ids appendFormat:@" %@", i];
                }
                if (e) err = [NSString stringWithFormat:@" err=%@", e.localizedDescription];
            } else err = @" no-nsextension-api";
            b2l_log([NSString stringWithFormat:@"extension census %@ count=%lu%@%@", pt, (unsigned long)count, err, ids]);
        }
        Class rec = NSClassFromString(@"LSApplicationExtensionRecord");
        SEL es = NSSelectorFromString(@"enumeratorWithExtensionPointIdentifier:options:");
        if (rec && [rec respondsToSelector:es]) {
            for (NSString *pt in points) {
                NSEnumerator *(*f)(id, SEL, NSString *, NSUInteger) = (NSEnumerator *(*)(id, SEL, NSString *, NSUInteger))[rec methodForSelector:es];
                NSEnumerator *en = f(rec, es, pt, 0);
                NSUInteger n = 0;
                NSMutableString *ids = [NSMutableString string];
                for (id r in en) {
                    n++;
                    NSString *i = [r respondsToSelector:NSSelectorFromString(@"bundleIdentifier")] ? [r valueForKey:@"bundleIdentifier"] : @"?";
                    if (ids.length < 400) [ids appendFormat:@" %@", i];
                }
                b2l_log([NSString stringWithFormat:@"ls extension records %@ count=%lu%@", pt, (unsigned long)n, ids]);
            }
        } else b2l_log(@"ls extension records: no LSApplicationExtensionRecord api");
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *path in @[@"/System/Library/xpc/extensions.plist", @"/private/var/preferences/FeatureFlags/Domain/ExtensionKit.plist",
                                 @"/Library/Wallpaper/Collections/Collections.plist", @"/private/var/mobile/Library/Caches/com.apple.LaunchServices"]) {
            NSDictionary *a = [fm attributesOfItemAtPath:path error:nil];
            b2l_log([NSString stringWithFormat:@"extension path %@ %@", path, a ? [NSString stringWithFormat:@"size=%llu", [a fileSize]] : @"MISSING"]);
        }
    });
}
static void hook_package_lookups(void)
{
    static BOOL done;
    if (done) return;
    Class cap = objc_getClass("CAPackage");
    if (cap) {
        Method m = class_getClassMethod(cap, NSSelectorFromString(@"packageWithContentsOfURL:type:options:error:"));
        if (m) { pkg_was = (id (*)(id, SEL, NSURL *, NSString *, id, NSError **))method_setImplementation(m, (IMP)pkg_hook); done = YES; }
    }
    Class pv = objc_getClass("CCUICAPackageView");
    if (pv) {
        Method m = class_getInstanceMethod(pv, NSSelectorFromString(@"setPackageDescription:"));
        if (m) pkgview_was = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)pkgview_hook);
    }
    if (done) b2l_log(@"capackage lookups hooked");
}
static UIImage *(*bun0_was)(id, SEL, NSString *, NSBundle *);
static UIImage *bun0_hook(id self, SEL cmd, NSString *name, NSBundle *bundle)
{
    UIImage *r = b2l_repair_named_glyph(name, bun0_was(self, cmd, name, bundle));
    b2l_image_note("imageNamed:inBundle:plain", name, bundle.bundlePath.lastPathComponent, r);
    return r;
}
static void hook_image_lookups(void)
{
    static BOOL done;
    if (done) return;
    done = YES;
    Class meta = object_getClass([UIImage class]);
    Method m = class_getInstanceMethod(meta, NSSelectorFromString(@"systemImageNamed:"));
    if (m) sys1_was = (UIImage *(*)(id, SEL, NSString *))method_setImplementation(m, (IMP)sys1_hook);
    m = class_getInstanceMethod(meta, NSSelectorFromString(@"systemImageNamed:withConfiguration:"));
    if (m) sys2_was = (UIImage *(*)(id, SEL, NSString *, id))method_setImplementation(m, (IMP)sys2_hook);
    m = class_getInstanceMethod(meta, NSSelectorFromString(@"imageNamed:inBundle:"));
    if (m) bun0_was = (UIImage *(*)(id, SEL, NSString *, NSBundle *))method_setImplementation(m, (IMP)bun0_hook);
    m = class_getInstanceMethod(meta, NSSelectorFromString(@"imageNamed:inBundle:compatibleWithTraitCollection:"));
    if (m) bun1_was = (UIImage *(*)(id, SEL, NSString *, NSBundle *, id))method_setImplementation(m, (IMP)bun1_hook);
    m = class_getInstanceMethod(meta, NSSelectorFromString(@"imageNamed:inBundle:withConfiguration:"));
    if (m) bun2_was = (UIImage *(*)(id, SEL, NSString *, NSBundle *, id))method_setImplementation(m, (IMP)bun2_hook);
    b2l_log([NSString stringWithFormat:@"image lookups hooked: %d %d %d %d", sys1_was != NULL, sys2_was != NULL, bun1_was != NULL, bun2_was != NULL]);
}
static unsigned b2l_wd_count;
static id b2l_no_policy(id self, SEL sel, id process, id ctx)
{
    (void)self; (void)sel; (void)process; (void)ctx;
    if (b2l_wd_count++ < 20) b2l_log(@"watchdog policy answered none");
    return nil;
}
static void b2l_spare(id self, SEL sel, id wd, id process, id reason)
{
    (void)self; (void)sel; (void)wd; (void)reason;
    if (b2l_wd_count++ < 20) b2l_log([NSString stringWithFormat:@"watchdog termination of %s not carried out", process ? object_getClassName(process) : "?"]);
}
static void b2l_watchdogs_off(void)
{
    Protocol *prov = objc_getProtocol("FBProcessWatchdogProviding");
    SEL pol = sel_registerName("watchdogPolicyForProcess:eventContext:");
    SEL term = sel_registerName("watchdog:requestsTerminationOf:forReason:");
    unsigned n = 0, hooked = 0;
    Class *cl = objc_copyClassList(&n);
    for (unsigned i = 0; cl && i < n; i++) {
        unsigned mc = 0;
        Method *ms = class_copyMethodList(cl[i], &mc);
        for (unsigned k = 0; k < mc; k++) {
            SEL name = method_getName(ms[k]);
            const char *t = method_getTypeEncoding(ms[k]);
            if (name == term && t && strncmp(t, "v", 1) == 0 && method_getImplementation(ms[k]) != (IMP)b2l_spare) {
                method_setImplementation(ms[k], (IMP)b2l_spare);
                b2l_log([NSString stringWithFormat:@"watchdog termination hook %s", class_getName(cl[i])]);
                hooked++;
            } else if (name == pol && prov && class_conformsToProtocol(cl[i], prov) && method_getImplementation(ms[k]) != (IMP)b2l_no_policy) {
                method_setImplementation(ms[k], (IMP)b2l_no_policy);
                b2l_log([NSString stringWithFormat:@"watchdog policy hook %s", class_getName(cl[i])]);
                hooked++;
            }
        }
        free(ms);
    }
    free(cl);
    b2l_log([NSString stringWithFormat:@"watchdogs off: %u hooks, protocol %d", hooked, prov != NULL]);
}
static void b2l_watchdogs_later(void)
{
    dispatch_queue_t q = dispatch_queue_create("b2l.watchdogs", DISPATCH_QUEUE_SERIAL);
    int secs[] = {4, 20, 60};
    for (int i = 0; i < 3; i++)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)secs[i] * NSEC_PER_SEC), q, ^{ b2l_watchdogs_off(); });
}
static void b2l_wallpaper_probe(void)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *base = @"/Library/Wallpaper";
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[base stringByAppendingPathComponent:@"DefaultWallpapers~iphone.plist"]];
    b2l_log([NSString stringWithFormat:@"wallpaper defaults %@", d ? [d description] : @"MISSING"]);
    b2l_log([NSString stringWithFormat:@"wallpaper dir %@", [fm contentsOfDirectoryAtPath:base error:NULL]]);
    NSString *cols = [base stringByAppendingPathComponent:@"Collections"];
    for (NSString *c in [fm contentsOfDirectoryAtPath:cols error:NULL]) {
        NSString *w = [[cols stringByAppendingPathComponent:c] stringByAppendingPathComponent:@"Wallpapers"];
        NSArray *items = [fm contentsOfDirectoryAtPath:w error:NULL];
        b2l_log([NSString stringWithFormat:@"wallpaper collection %@ count=%lu first=%@", c, (unsigned long)items.count, items.count ? [items subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)6, items.count))] : @"-"]);
    }
    UIScreen *sc = [UIScreen mainScreen];
    b2l_log([NSString stringWithFormat:@"wallpaper screen bounds=%@ scale=%.2f native=%@", NSStringFromCGRect(sc.bounds), sc.scale, NSStringFromCGRect(sc.nativeBounds)]);
}
static void image_added(const struct mach_header *mh, intptr_t slide)
{
    (void)mh; (void)slide;
    hook_module_caps();
    hook_package_lookups();
    b2l_extension_census();
}

static void b2l_gpu_report(void)
{
    void *h = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY);
    void *(*mk)(void) = h ? (void *(*)(void))dlsym(h, "MTLCreateSystemDefaultDevice") : NULL;
    id dev = mk ? (__bridge_transfer id)mk() : nil;
    b2l_log([NSString stringWithFormat:@"metal device in %s: %@", getprogname(), dev ? [dev description] : @"none"]);
}
static void b2l_gpu_report_later(void)
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ b2l_gpu_report(); });
}

static IMP b2l_poster_orig;
static unsigned b2l_poster_hits;
static UIImage *b2l_poster_cpu_image(UIView *view)
{
    CGSize size = view.bounds.size;
    if (size.width < 1 || size.height < 1) size = CGSizeMake(1, 1);
    UIGraphicsBeginImageContextWithOptions(size, NO, 0);
    CGContextRef c = UIGraphicsGetCurrentContext();
    if (c) [view.layer renderInContext:c];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}
static id b2l_poster_image_for_view(id self, SEL sel, id view)
{
    id result = nil;
    @try {
        result = ((id (*)(id, SEL, id))b2l_poster_orig)(self, sel, view);
    } @catch (NSException *e) {
        if (b2l_poster_hits++ < 20) b2l_log([NSString stringWithFormat:@"poster preview exception caught: %@", e.reason]);
        result = nil;
    }
    if (!result && [view isKindOfClass:[UIView class]]) {
        result = b2l_poster_cpu_image(view);
        if (b2l_poster_hits++ < 20) b2l_log([NSString stringWithFormat:@"poster preview fallback image %@", result]);
    }
    return result;
}
static void b2l_poster_hook(void)
{
    if (b2l_poster_orig) return;
    Class cls = objc_getClass("PBFHomeScreenPreviewImageBuilder");
    SEL sel = sel_registerName("_imageForView:");
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) { b2l_log(@"poster hook: class or method missing"); return; }
    char *ret = method_copyReturnType(m);
    b2l_log([NSString stringWithFormat:@"poster hook: _imageForView: type %s return %s", method_getTypeEncoding(m), ret]);
    BOOL ok = ret && ret[0] == '@';
    free(ret);
    if (!ok) return;
    b2l_poster_orig = method_setImplementation(m, (IMP)b2l_poster_image_for_view);
    b2l_log(@"poster hook installed");
}
#pragma mark - photo wallpapers (v23)
/* SBRendererService draws the wallpapers' snapshots. For a photo it first looks for the main colours (PhotoImaging's
 * _PIParallaxColorAnalysisJob); that needs Core Image kernels compiled from source text, there is no Metal compiler on this
 * port, and Core Image then reads through a null pointer (CIKernelReflection::consolidate): the service died every time and
 * the wallpaper stayed black. Source text now gives no kernels instead of a crash, and when the colours cannot be found
 * the job goes on with neutral ones: they only tint the clock, the photo itself is drawn as it is. */
static char b2l_colors_key;
static IMP b2l_prepare_orig, b2l_render_orig, b2l_complete_orig;
static unsigned b2l_kernel_hits, b2l_color_hits;
static id b2l_no_kernels(id self, SEL sel, NSString *text)
{
    (void)self; (void)sel;
    if (b2l_kernel_hits++ < 12)
        b2l_log([NSString stringWithFormat:@"core image: %lu characters of kernel source refused (%s)", (unsigned long)text.length, getprogname()]);
    return @[];
}
static id b2l_no_hue(id self, SEL sel, id image)
{
    (void)self; (void)sel; (void)image;
    return nil;
}
static id b2l_neutral_color(double r, double g, double b)
{
    static const char *const names[] = { "PFParallaxColorRGB", "PFParallaxColor" };
    SEL init = sel_registerName("initWithRed:green:blue:");
    for (int i = 0; i < 2; i++) {
        Class c = objc_getClass(names[i]);
        if (c && class_getInstanceMethod(c, init)) return ((id (*)(id, SEL, double, double, double))objc_msgSend)([c alloc], init, r, g, b);
    }
    return nil;
}
static BOOL b2l_color_prepare(id self, SEL sel, NSError *__autoreleasing *error)
{
    if (((BOOL (*)(id, SEL, NSError *__autoreleasing *))b2l_prepare_orig)(self, sel, error)) return YES;
    if (error) *error = nil;
    id light = b2l_neutral_color(0.62, 0.64, 0.68), dark = b2l_neutral_color(0.24, 0.26, 0.30);
    ((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setDominantColors:"), light && dark ? @[ light, dark ] : @[]);
    ((void (*)(id, SEL, double))objc_msgSend)(self, sel_registerName("setMedianLuminance:"), 0.4);
    objc_setAssociatedObject(self, &b2l_colors_key, @YES, OBJC_ASSOCIATION_RETAIN);
    if (b2l_color_hits++ < 12) b2l_log([NSString stringWithFormat:@"wallpaper colours: neutral ones used (%s, colour class %@)", getprogname(), [light class]]);
    return YES;
}
static BOOL b2l_color_render(id self, SEL sel, NSError *__autoreleasing *error)
{
    if (objc_getAssociatedObject(self, &b2l_colors_key)) return YES;
    return ((BOOL (*)(id, SEL, NSError *__autoreleasing *))b2l_render_orig)(self, sel, error);
}
static BOOL b2l_color_complete(id self, SEL sel, NSError *__autoreleasing *error)
{
    if (objc_getAssociatedObject(self, &b2l_colors_key)) return YES;
    return ((BOOL (*)(id, SEL, NSError *__autoreleasing *))b2l_complete_orig)(self, sel, error);
}
static void b2l_photo_wallpaper_hooks(void)
{
    static BOOL done;
    if (done) return;
    dlopen("/System/Library/PrivateFrameworks/PhotoImaging.framework/PhotoImaging", RTLD_NOW);
    Class kernel = objc_getClass("CIKernel"), hue = objc_getClass("PIIPTHueChromaFilter"), job = objc_getClass("_PIParallaxColorAnalysisJob");
    Method k = kernel ? class_getClassMethod(kernel, sel_registerName("kernelsWithString:")) : NULL;
    Method h = hue ? class_getClassMethod(hue, sel_registerName("convertRGBImageToHueChroma:")) : NULL;
    Method p = job ? class_getInstanceMethod(job, sel_registerName("prepare:")) : NULL;
    Method r = job ? class_getInstanceMethod(job, sel_registerName("render:")) : NULL;
    Method c = job ? class_getInstanceMethod(job, sel_registerName("complete:")) : NULL;
    b2l_log([NSString stringWithFormat:@"photo wallpapers in %s: kernels %d hue %d prepare %d render %d complete %d", getprogname(), !!k, !!h, !!p, !!r, !!c]);
    if (!k || !h || !p || !r || !c) return;
    done = YES;
    b2l_prepare_orig = method_setImplementation(p, (IMP)b2l_color_prepare);
    b2l_render_orig = method_setImplementation(r, (IMP)b2l_color_render);
    b2l_complete_orig = method_setImplementation(c, (IMP)b2l_color_complete);
    method_setImplementation(h, (IMP)b2l_no_hue);
    method_setImplementation(k, (IMP)b2l_no_kernels);
}
static void b2l_poster_init(void)
{
    b2l_photo_wallpaper_hooks();
    b2l_log(@"b2l-springboard-v23 loaded in PosterBoard");
    b2l_poster_hook();
    b2l_gpu_report_later();
    int secs[] = {1, 3, 8};
    for (int i = 0; i < 3; i++)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)secs[i] * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ b2l_poster_hook(); });
}

static IMP b2l_cg_init_orig;
static unsigned b2l_cg_nil_hits;
static CGImageRef b2l_blank_cg(void)
{
    static CGImageRef blank;
    if (!blank) {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef c = CGBitmapContextCreate(NULL, 8, 8, 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGContextSetRGBFillColor(c, 0.12, 0.12, 0.14, 1);
        CGContextFillRect(c, CGRectMake(0, 0, 8, 8));
        blank = CGBitmapContextCreateImage(c);
        CGContextRelease(c);
        CGColorSpaceRelease(cs);
    }
    return blank;
}
static id b2l_cg_init_safe(id self, SEL sel, CGImageRef image, NSInteger orientation)
{
    if (!image) {
        if (b2l_cg_nil_hits++ < 20) b2l_log(@"UIImage initWithCGImage: got NULL, using a blank image");
        image = b2l_blank_cg();
    }
    return ((id (*)(id, SEL, CGImageRef, NSInteger))b2l_cg_init_orig)(self, sel, image, orientation);
}
static void b2l_prefs_init(void)
{
    b2l_log(@"b2l-springboard-v23 loaded in Preferences");
    b2l_gpu_report_later();
    Method m = class_getInstanceMethod([UIImage class], sel_registerName("initWithCGImage:imageOrientation:"));
    if (!m) { b2l_log(@"prefs hook: initWithCGImage:imageOrientation: missing"); return; }
    b2l_cg_init_orig = method_setImplementation(m, (IMP)b2l_cg_init_safe);
    b2l_log(@"prefs hook installed");
}
#pragma mark - icons (v23)
/* Two icons of the store made on 30 and 31 December are empty, and iOS never draws an icon again that it has stored. The
 * store is put aside once (renamed, not deleted; a second rename onto it fails), before the icon service opens it. */
#define B2L_ICONS "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.lsd.iconscache/Library/Caches/"
#define B2L_ICON_STORE B2L_ICONS "com.apple.IconsCache/AC524191-3C64-3264-8E2B-4CC591996336"
static void b2l_icons_again(void)
{
    if (access(B2L_ICONS "b2l-icons-before-v23", F_OK) == 0) return;
    int e = rename(B2L_ICON_STORE, B2L_ICONS "b2l-icons-before-v23") ? errno : 0;
    b2l_log([NSString stringWithFormat:@"icons: old store put aside: %s", e ? strerror(e) : "yes"]);
}
static void b2l_icons_count(void)
{
    @autoreleasepool {
        NSString *dir = @B2L_ICON_STORE;
        NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
        unsigned all = 0, empty = 0;
        for (NSString *n in names) @autoreleasepool {
            if (![n hasSuffix:@".isdata"]) continue;
            NSData *d = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:n]];
            const uint8_t *b = d.bytes;
            if (d.length <= 48) continue;
            all++;
            size_t i = 48;
            while (i < d.length && !b[i]) i++;
            if (i < d.length) continue;
            empty++;
            b2l_log([NSString stringWithFormat:@"icons: empty: %@", n]);
        }
        b2l_log([NSString stringWithFormat:@"icons: %u stored, %u empty", all, empty]);
    }
}
__attribute__((constructor)) static void b2l_springboard_init(void)
{
    const char *me0 = getprogname();
    if (me0 && strcmp(me0, "SBRendererService") == 0) {
        b2l_log(@"b2l-springboard-v23 loaded in SBRendererService");
        b2l_photo_wallpaper_hooks();
        return;
    }
    if (me0 && strcmp(me0, "Preferences") == 0) {
        b2l_prefs_init();
        return;
    }
    const char *me = getprogname();
    if (me && strcmp(me, "PosterBoard") == 0) {
        b2l_poster_init();
        return;
    }
    b2l_log(@"b2l-springboard-v23 loaded");
    b2l_icons_again();
    for (int i = 0; i < 2; i++)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i ? 600 : 120) * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{ b2l_icons_count(); });
    hook_image_lookups();
    hook_module_caps();
    b2l_watchdogs_later();
    b2l_gpu_report_later();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ b2l_wallpaper_probe(); });
    _dyld_register_func_for_add_image(image_added);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ look(); });
}
