// Opt-in smoke test for a macOS GUI runner. Creates one temporary display.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>

extern void *ws_virtual_create(uint32_t serial, uint32_t *displayID);
extern int ws_virtual_mode(void *handle, uint32_t width, uint32_t height, uint32_t scale, uint32_t oldWidth, uint32_t oldHeight);
extern int ws_virtual_current(void *handle, uint32_t geometry[4]);
extern void ws_virtual_destroy(void *handle);

static BOOL active(CGDirectDisplayID id) {
    CGDirectDisplayID ids[32];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(32, ids, &count) != kCGErrorSuccess) return NO;
    for (uint32_t i = 0; i < count; ++i) if (ids[i] == id) return YES;
    return NO;
}

static BOOL check(void *handle, CGDirectDisplayID id, uint32_t width, uint32_t height, uint32_t scale, uint32_t oldWidth, uint32_t oldHeight) {
    if (!ws_virtual_mode(handle, width, height, scale, oldWidth, oldHeight)) return NO;
    uint32_t actual[4];
    if (!ws_virtual_current(handle, actual) || actual[0] != width * scale ||
        actual[1] != height * scale || actual[2] != width || actual[3] != height) return NO;
    CGRect bounds = CGDisplayBounds(id);
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(id);
    CGImageRef image = CGDisplayCreateImage(id);
    size_t w = mode ? CGDisplayModeGetPixelWidth(mode) : 0;
    size_t h = mode ? CGDisplayModeGetPixelHeight(mode) : 0;
    size_t iw = image ? CGImageGetWidth(image) : 0;
    size_t ih = image ? CGImageGetHeight(image) : 0;
    if (mode) CGDisplayModeRelease(mode);
    if (image) CGImageRelease(image);
    printf("display=%u points=%.0fx%.0f pixels=%zux%zu capture=%zux%zu\n",
        id, bounds.size.width, bounds.size.height, w, h, iw, ih);
    return active(id) && !CGDisplayIsInMirrorSet(id) &&
        bounds.size.width == width && bounds.size.height == height &&
        w == width * scale && h == height * scale && iw == w && ih == h;
}

int main(void) {
    @autoreleasepool {
        CGDirectDisplayID before = CGMainDisplayID(), id = 0;
        unsigned int model = CGDisplayModelNumber(before);
        // A headless WindowServer can replace its synthetic display when the
        // new display becomes its only real output.
        BOOL physical = before && model != 0x76697274;
        void *handle = ws_virtual_create(arc4random() | 1, &id);
        if (!handle) return 1;
        BOOL ok = id != before && check(handle, id, 1327, 862, 2, 0, 0) &&
            check(handle, id, 1032, 912, 2, 1327, 862) &&
            check(handle, id, 1327, 862, 2, 1032, 912);
        BOOL kept = !physical || active(before);
        ws_virtual_destroy(handle);
        for (int i = 0; i < 100 && active(id); ++i) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.025, false);
            [NSThread sleepForTimeInterval:0.025];
        }
        BOOL released = !active(id);
        printf("released=%d physical_preserved=%d previous=%u model=%x current=%u online=%d\n",
            released, kept, before, model, CGMainDisplayID(), CGDisplayIsOnline(id));
        return !(ok && released && kept);
    }
}
