// Opt-in smoke test for a macOS GUI runner. Creates one temporary display.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <spawn.h>
#include <sys/wait.h>

extern char **environ;

extern void *ws_virtual_create(uint32_t serial, uint32_t *displayID);
extern int ws_virtual_mode(void *handle, uint32_t width, uint32_t height, uint32_t scale, uint32_t oldWidth, uint32_t oldHeight);
extern int ws_virtual_current(void *handle, uint32_t geometry[4]);
extern void *ws_virtual_make_primary(uint32_t display);
extern void ws_virtual_restore_primary(void *token);
extern int ws_virtual_resize_primary(void *handle, void *token, uint32_t width, uint32_t height,
                                     uint32_t scale, uint32_t oldWidth, uint32_t oldHeight);
extern void ws_virtual_destroy(void *handle);

static BOOL active(CGDirectDisplayID id) {
    CGDirectDisplayID ids[32];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(32, ids, &count) != kCGErrorSuccess) return NO;
    for (uint32_t i = 0; i < count; ++i) if (ids[i] == id) return YES;
    return NO;
}

static BOOL check(void *handle, void *layout, CGDirectDisplayID id, uint32_t width, uint32_t height, uint32_t scale, uint32_t oldWidth, uint32_t oldHeight) {
    int result = layout ? ws_virtual_resize_primary(handle, layout, width, height, scale, oldWidth, oldHeight) :
        ws_virtual_mode(handle, width, height, scale, oldWidth, oldHeight);
    if (result != 1) return NO;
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

static BOOL releasedInNewProcess(const char *program, CGDirectDisplayID id) {
    char display[16];
    snprintf(display, sizeof(display), "%u", id);
    char *args[] = {(char *)program, display, NULL};
    pid_t pid;
    int status;
    return posix_spawnp(&pid, program, NULL, NULL, args, environ) == 0 &&
        waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

int main(int argc, char **argv) {
    if (argc == 2) return active((CGDirectDisplayID)strtoul(argv[1], NULL, 10)) ? 1 : 0;
    @autoreleasepool {
        CGDirectDisplayID before = CGMainDisplayID(), id = 0;
        unsigned int model = CGDisplayModelNumber(before);
        // A headless WindowServer can replace its synthetic display when the
        // new display becomes its only real output.
        BOOL physical = before && model != 0x76697274;
        void *handle = ws_virtual_create(arc4random() | 1, &id);
        if (!handle) return 1;
        CGPoint oldOrigin = CGDisplayBounds(before).origin;
        BOOL ok = id != before && check(handle, NULL, id, 1327, 862, 2, 0, 0);
        void *layout = ok ? ws_virtual_make_primary(id) : NULL;
        BOOL becamePrimary = layout && CGMainDisplayID() == id;
        ok = becamePrimary && check(handle, layout, id, 1032, 912, 2, 1327, 862) &&
            check(handle, layout, id, 1327, 862, 2, 1032, 912) && CGMainDisplayID() == id;
        BOOL kept = !physical || active(before);
        if (layout) ws_virtual_restore_primary(layout);
        BOOL restored = !physical || (CGMainDisplayID() == before &&
            CGPointEqualToPoint(CGDisplayBounds(before).origin, oldOrigin));
        printf("virtual_primary=%d original_primary_restored=%d\n", becamePrimary, restored);
        ws_virtual_destroy(handle);
        // The owning process can keep a stale Quartz display-list cache.
        BOOL released = NO;
        for (int i = 0; i < 12 && !released; ++i) {
            released = releasedInNewProcess(argv[0], id);
            if (!released) [NSThread sleepForTimeInterval:0.1];
        }
        printf("released=%d physical_preserved=%d previous=%u model=%x current=%u online=%d\n",
            released, kept, before, model, CGMainDisplayID(), CGDisplayIsOnline(id));
        return !(ok && restored && released && kept);
    }
}
