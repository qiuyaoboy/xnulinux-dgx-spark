#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <IOSurface/IOSurface.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
static IOSurfaceRef gMirrorSurface = NULL;
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define LOG(...) do { fprintf(stderr, "GLFIX24 " __VA_ARGS__); fflush(stderr); } while (0)

static NSMutableArray *gKeep = nil;
static NSMutableDictionary *gPool = nil;
static NSMutableDictionary *gLookupCache = nil;

static IOSurfaceRef cachedLookup(uint32_t sid) {
    if (!sid) return NULL;
    NSNumber *key = @(sid);
    if (!gLookupCache) gLookupCache = [NSMutableDictionary dictionary];
    id held = gLookupCache[key];
    if (held) { gMirrorSurface = (__bridge IOSurfaceRef)held; return gMirrorSurface; }
    IOSurfaceRef s = IOSurfaceLookup(sid);
    if (!s) return NULL;
    gLookupCache[key] = CFBridgingRelease(CFRetain(s));
    CFRelease(s);
    gMirrorSurface = s;
    return s;
}

static IOSurfaceRef makeSurface(uint32_t w, uint32_t h, uint32_t bpe, uint32_t fmt, BOOL global) {
    CFMutableDictionaryRef props = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFNumberRef nw = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &w);
    CFNumberRef nh = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &h);
    uint32_t bpr = (uint32_t)(((size_t)w * bpe + 255) & ~(size_t)255);
    size_t allocSz = (size_t)bpr * h;
    CFNumberRef nb = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &bpr);
    CFNumberRef ns = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &allocSz);
    CFDictionarySetValue(props, kIOSurfaceWidth, nw);
    CFDictionarySetValue(props, kIOSurfaceHeight, nh);
    CFDictionarySetValue(props, kIOSurfaceBytesPerRow, nb);
    CFDictionarySetValue(props, kIOSurfaceAllocSize, ns);
    if (bpe > 1) {
        CFNumberRef nbe = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &bpe);
        CFDictionarySetValue(props, kIOSurfaceBytesPerElement, nbe);
        CFRelease(nbe);
    }
    if (fmt) {
        CFNumberRef nf = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fmt);
        CFDictionarySetValue(props, kIOSurfacePixelFormat, nf);
        CFRelease(nf);
    }
    if (global) CFDictionarySetValue(props, kIOSurfaceIsGlobal, kCFBooleanTrue);
    IOSurfaceRef s = IOSurfaceCreate(props);
    CFRelease(nw); CFRelease(nh); CFRelease(nb); CFRelease(ns); CFRelease(props);
    return s;
}

static void keepSurface(IOSurfaceRef s) {
    if (!s) return;
    if (!gKeep) gKeep = [NSMutableArray array];
    @synchronized(gKeep) { [gKeep addObject:CFBridgingRelease(CFRetain(s))]; }
}

// Pre-allocate a contiguous pool of big surfaces starting at `firstId` so that
// successive GLR bind calls (firstId, firstId+1, ...) always find an exact ID match.
static BOOL fillPool(uint32_t firstId, uint32_t w, uint32_t h) {
    if (!gPool) gPool = [NSMutableDictionary dictionary];
    if (gPool[@(firstId)]) return YES;
    uint32_t cur = 0;
    for (int i = 0; i < 6000; i++) {
        IOSurfaceRef tiny = makeSurface(1, 1, 1, 0, NO);
        cur = tiny ? IOSurfaceGetID(tiny) : 0;
        keepSurface(tiny);
        if (tiny) CFRelease(tiny);
        if (cur && cur >= firstId - 1) break;
    }
    if (cur != firstId - 1) {
        LOG("  fillPool: cannot reach firstId-1=%u (cur=%u)\n", firstId - 1, cur);
        return NO;
    }
    for (int i = 0; i < 12; i++) {
        IOSurfaceRef big = makeSurface(w, h, 4, 0x42475241, YES);
        uint32_t bid = big ? IOSurfaceGetID(big) : 0;
        LOG("  pool[%u] = %p (%ux%u bpr=%lu)\n", bid, (void*)big,
            big ? (unsigned)IOSurfaceGetWidth(big) : 0,
            big ? (unsigned)IOSurfaceGetHeight(big) : 0,
            big ? (unsigned long)IOSurfaceGetBytesPerRow(big) : 0);
        keepSurface(big);
        if (big) CFRelease(big);
        if (bid) gPool[@(bid)] = @(bid);
        if (bid != (uint32_t)(firstId + i)) return NO;
    }
    return YES;
}

static int glfix_bindSurface(uint32_t a0, uint32_t a1, uint32_t *a2, uint32_t a3, uint32_t a4) {
    uint32_t targetSid = a2 ? *a2 : 0;
    uint32_t w = a1 ?: 1920;
    uint32_t h = 1080;
    LOG("gfxIODataBindSurface IN a0=%u a1=%u a3=0x%x a4=0x%x targetSid=%u\n",
        a0, a1, a3, a4, targetSid);
    if (targetSid && !gPool[ @(targetSid) ]) {
        LOG("  filling pool from %u\n", targetSid);
        fillPool(targetSid, w, h);
    }
    IOSurfaceRef surf = targetSid ? IOSurfaceLookup(targetSid) : NULL;
    if (surf) {
        LOG("  matched surface %p id=%u %ux%u bpr=%lu\n", (void*)surf,
            IOSurfaceGetID(surf), (unsigned)IOSurfaceGetWidth(surf),
            (unsigned)IOSurfaceGetHeight(surf), (unsigned long)IOSurfaceGetBytesPerRow(surf));
        CFRelease(surf);
        return 0;
    }
    surf = makeSurface(w, h, 4, 0x42475241, YES);
    if (surf) {
        uint32_t sid = IOSurfaceGetID(surf);
        LOG("  fallback surface id=%u (target was %u)\n", sid, targetSid);
        keepSurface(surf);
        CFRelease(surf);
        if (a2) *a2 = sid;
        return 0;
    }
    return 0xE0000003;
}

static void logAddr(const char *tag, void *p) {
    Dl_info info;
    if (p && dladdr(p, &info) && info.dli_sname)
        LOG("%s %p in %s (%s+%#lx)\n", tag, p, info.dli_fname ?: "?", info.dli_sname,
            (unsigned long)((char*)p - (char*)info.dli_saddr));
    else
        LOG("%s %p in %s\n", tag, p, (p && dladdr(p, &info) && info.dli_fname) ? info.dli_fname : "?");
}

static void patchGLDLibrary(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || !strstr(name, "AppleMetalOpenGLRenderer")) continue;
        struct mach_header_64 *hdr = (struct mach_header_64 *)_dyld_get_image_header(i);
        void **slot = (void **)((uintptr_t)hdr + 0x68ec8);
        void *obj = *slot;
        LOG("GLDLibrary %p at %p\n", obj, (void*)slot);
        if (obj) {
            logAddr("  fn2(+0x28)", *(void **)((char*)obj + 40));
            *(void **)((char*)obj + 40) = (void *)glfix_bindSurface;
        }
        return;
    }
}

@interface XcmPoCGLDrawable11 : NSObject {
@public
    IOSurfaceRef _surface;
    unsigned int _sid;
    int _w, _h;
}
@end
@implementation XcmPoCGLDrawable11
- (void)dealloc { LOG("dealloc sid=%u\n", _sid); _surface = NULL; }
- (int)width { return _w ?: 64; }
- (int)height { return _h ?: 64; }
- (int)surfaceWidth { return [self width]; }
- (int)surfaceHeight { return [self height]; }
- (unsigned long long)windowMode { return 0; }
- (int)clearDrawable { _w = _h = 0; return 0; }
- (id)lookupIOSurfaceAtIndex:(unsigned long long)idx {
    LOG("lookupIOSurfaceAtIndex:%llu surface=%p sid=%u rc=%ld\n", idx, (void*)_surface, _sid,
        _surface ? (long)CFGetRetainCount(_surface) : -1L);
    if (idx != 0 || !_surface) return nil;
    CFRetain(_surface);
    return (__bridge id)_surface;
}
- (int)setDrawableSurface:(unsigned int)sid mode:(unsigned long long)mode
           colorDepthMode:(unsigned int)cdm face:(unsigned int)face level:(unsigned int)level
                 volatile:(unsigned int)vol fixedSource:(unsigned int)fs
             scaleOptions:(unsigned int)so scaledWidth:(unsigned int)sw scaledHeight:(unsigned int)sh {
    LOG("setDrawableSurface sid=%u mode=0x%llx cdm=%u sw=%u sh=%u\n", sid, mode, cdm, sw, sh);
    _sid = sid;
    _surface = NULL;
    if (sid) {
        _surface = cachedLookup(sid);
        if (_surface) { _w = (int)IOSurfaceGetWidth(_surface); _h = (int)IOSurfaceGetHeight(_surface); }
        LOG("  IOSurfaceLookup(%u) -> %p %dx%d fmt=0x%x\n", sid, (void*)_surface,
            _w, _h, _surface ? IOSurfaceGetPixelFormat(_surface) : 0);
    }
    return _surface ? 0 : -1;
}
- (int)setSwapInterval:(int)interval limit:(int)limit { return 0; }
- (int)setSwapRectX:(unsigned int)x y:(unsigned int)y w:(unsigned int)w h:(unsigned int)h { return 0; }
- (int)signalSharedEvent:(id)ev value:(unsigned long long)v operation:(unsigned long long)op { return 0; }
@end

static id xcm_newGLDrawable(id self, SEL _cmd) {
    XcmPoCGLDrawable11 *d = [[XcmPoCGLDrawable11 alloc] init];
    LOG("newGLDrawable -> %p\n", (__bridge void*)d);
    return (__bridge id)CFBridgingRetain(d);
}
static int xcm_getSurfaceMode(id self, SEL _cmd, uint64_t *mode, unsigned int *w,
                              unsigned int *h, unsigned int sid) {
    IOSurfaceRef surf = cachedLookup(sid);
    if (mode) *mode = 0;
    if (w) *w = surf ? (unsigned int)IOSurfaceGetWidth(surf) : 0;
    if (h) *h = surf ? (unsigned int)IOSurfaceGetHeight(surf) : 0;
    return 0;
}
static void dumpSurfaces(void) {
    if (!gLookupCache) return;
    for (NSNumber *key in gLookupCache) {
        IOSurfaceRef s = (__bridge IOSurfaceRef)gLookupCache[key];
        if (!s) continue;
        IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
        void *base = IOSurfaceGetBaseAddress(s);
        size_t bpr = IOSurfaceGetBytesPerRow(s), h = IOSurfaceGetHeight(s);
        char path[256];
        snprintf(path, sizeof(path), "/tmp/glfix/s19_%u.raw", IOSurfaceGetID(s));
        FILE *f = fopen(path, "wb");
        if (f && base) {
            fwrite(base, 1, bpr * h, f);
            unsigned char *b = (unsigned char *)base;
            LOG("dump %s %zux%zu bpr=%zu sample=%02x%02x%02x%02x mid=%02x%02x%02x%02x\n",
                path, IOSurfaceGetWidth(s), h, bpr,
                b[0],b[1],b[2],b[3],
                b[(h/2)*bpr + (IOSurfaceGetWidth(s)/2)*4 + 0],
                b[(h/2)*bpr + (IOSurfaceGetWidth(s)/2)*4 + 1],
                b[(h/2)*bpr + (IOSurfaceGetWidth(s)/2)*4 + 2],
                b[(h/2)*bpr + (IOSurfaceGetWidth(s)/2)*4 + 3]);
        }
        if (f) fclose(f);
        IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
    }
}
static void freeRGBData(void *info, const void *data, size_t size) { free((void*)data); }

@interface XcmMirrorView : NSView
@end
@implementation XcmMirrorView
- (BOOL)isOpaque { return NO; }
static size_t gSourceY = (size_t)-1;
static size_t detectSourceY(const uint8_t *src, size_t w, size_t h, size_t bpr) {
    for (size_t y = 0; y < h && y < 220; y++) {
        const uint8_t *row = src + y * bpr;
        unsigned long sum = 0;
        size_t step = w / 64 ? w / 64 : 1;
        for (size_t x = 0; x < w; x += step)
            sum += row[x*4] + row[x*4+1] + row[x*4+2];
        if (sum > (w / step) * 45) return y;  // first non-black content row
    }
    return 0;
}
- (void)drawRect:(NSRect)dirty {
    IOSurfaceRef s = gMirrorSurface;
    if (!s) return;
    if (IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL) != kIOReturnSuccess) return;
    size_t w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s), bpr = IOSurfaceGetBytesPerRow(s);
    const uint8_t *src = (const uint8_t *)IOSurfaceGetBaseAddress(s);
    if (!src) { IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL); return; }
    NSRect bounds = [self bounds];
    if (gSourceY == (size_t)-1) {
        gSourceY = detectSourceY(src, w, h, bpr);
        LOG("detected source Y offset = %zu (surface %zux%zu)\n", gSourceY, w, h);
    }
    size_t availH = h > gSourceY ? h - gSourceY : 0;
    size_t dw = MIN(w, (size_t)bounds.size.width);
    size_t dh = MIN(availH, (size_t)bounds.size.height);
    if (!dw || !dh) { IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL); return; }
    size_t outBpr = dw * 4;
    uint8_t *rgb = (uint8_t *)malloc(outBpr * dh);
    if (rgb) {
        for (size_t y = 0; y < dh; y++) {
            const uint8_t *in = src + (y + gSourceY) * bpr;
            uint8_t *out = rgb + y * outBpr;
            for (size_t x = 0; x < dw; x++) {
                out[x*4+0] = in[x*4+2];
                out[x*4+1] = in[x*4+1];
                out[x*4+2] = in[x*4+0];
                out[x*4+3] = 255;
            }
        }
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef dp = CGDataProviderCreateWithData(NULL, rgb, outBpr * dh, freeRGBData);
        CGImageRef img = CGImageCreate(dw, dh, 8, 32, outBpr, cs,
            (CGBitmapInfo)(kCGBitmapByteOrder32Big | kCGImageAlphaNoneSkipLast),
            dp, NULL, false, kCGRenderingIntentDefault);
        CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
        if (ctx && img) {
            CGContextSaveGState(ctx);
            CGContextDrawImage(ctx, CGRectMake(0, 0, dw, dh), img);
            CGContextRestoreGState(ctx);
        }
        if (img) CGImageRelease(img);
        if (dp) CGDataProviderRelease(dp);
        if (cs) CGColorSpaceRelease(cs);
    }
    IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
}
@end

static NSWindow *gMirrorWindow = nil;
static void startMirror(void) {
    if (gMirrorWindow) return;
    NSRect frame = NSMakeRect(119, 20, 1800, 968);
    for (NSWindow *w in [NSApp windows]) {
        NSString *t = [w title] ?: @"";
        NSRect cl = [w convertRectToScreen:[w contentLayoutRect]];
        LOG("NSWindow '%s' frame=%s contentLayoutScreen=%s\n",
            [t UTF8String], [[NSStringFromRect([w frame]) description] UTF8String],
            [[NSStringFromRect(cl) description] UTF8String]);
        if (!gMirrorWindow && [t containsString:@"FreeCAD"] && NSWidth([w frame]) > 800) {
            if (cl.size.width > 100 && cl.size.height > 100) frame = cl;
            else frame = [w frame];
        }
    }
    gMirrorWindow = [[NSWindow alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    [gMirrorWindow setBackgroundColor:[NSColor clearColor]];
    [gMirrorWindow setOpaque:NO];
    [gMirrorWindow setIgnoresMouseEvents:YES];
    [gMirrorWindow setLevel:NSNormalWindowLevel + 1];
    XcmMirrorView *v = [[XcmMirrorView alloc] initWithFrame:frame];
    [gMirrorWindow setContentView:v];
    [gMirrorWindow orderFront:nil];
    [NSTimer scheduledTimerWithTimeInterval:0.1 target:v selector:@selector(setNeedsDisplay:) userInfo:nil repeats:YES];
    LOG("mirror window started frame=%s\n", [[NSStringFromRect(frame) description] UTF8String]);
}
__attribute__((constructor)) static void glfix11_init(void) {
    if (strcmp(getprogname(), "freecad") != 0) return;  // only activate in FreeCAD's inner binary
    Protocol *proto = objc_getProtocol("MTLGLDrawable");
    if (proto) class_addProtocol([XcmPoCGLDrawable11 class], proto);
    LOG("loaded pid=%d\n", getpid());
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ startMirror(); });
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        for (int i = 0; i < 800; i++) {
            Class c = objc_getClass("XcmBackendDevice");
            if (c) {
                Method m1 = class_getInstanceMethod(c, @selector(newGLDrawable));
                if (!m1) { usleep(10000); continue; }
                if (method_getImplementation(m1) != (IMP)xcm_newGLDrawable)
                    method_setImplementation(m1, (IMP)xcm_newGLDrawable);
                SEL s2 = sel_registerName("getSurfaceMode:width:height:forId:");
                Method m2 = class_getInstanceMethod(c, s2);
                if (!m2) class_addMethod(c, s2, (IMP)xcm_getSurfaceMode, "i44@0:8^Q16^I24^I32I40");
                else if (method_getImplementation(m2) != (IMP)xcm_getSurfaceMode)
                    method_setImplementation(m2, (IMP)xcm_getSurfaceMode);
                patchGLDLibrary();
                return;
            }
            usleep(10000);
        }
        LOG("timeout\n");
    });
}
