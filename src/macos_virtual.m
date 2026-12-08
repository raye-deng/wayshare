// Runtime interface to the private CoreGraphics display classes. No private
// symbols are linked, so non-HP operation can still work if they are absent.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <stdio.h>

@interface WSVirtualDescriptor : NSObject
@property unsigned int vendorID, productID, serialNum, serialNumber;
@property unsigned int maxPixelsWide, maxPixelsHigh;
@property CGSize sizeInMillimeters;
@property CGPoint whitePoint, redPrimary, greenPrimary, bluePrimary;
@property(copy) NSString *name;
@property(strong) dispatch_queue_t queue;
@end

@interface WSVirtualMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end

@interface WSVirtualSettings : NSObject
@property unsigned int hiDPI;
@property(strong) NSArray *modes;
@end

@interface WSVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(WSVirtualDescriptor *)descriptor;
@property(readonly) CGDirectDisplayID displayID;
- (BOOL)applySettings:(WSVirtualSettings *)settings;
@end

void *ws_virtual_create(uint32_t serial, uint32_t *displayID) {
    @autoreleasepool {
        WSVirtualDescriptor *descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
        Class displayClass = NSClassFromString(@"CGVirtualDisplay");
        if (!descriptor || ![displayClass instancesRespondToSelector:@selector(initWithDescriptor:)] ||
            ![displayClass instancesRespondToSelector:@selector(applySettings:)] ||
            ![displayClass instancesRespondToSelector:@selector(displayID)]) return NULL;
        descriptor.name = @"Wayshare Virtual Display";
        descriptor.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        descriptor.vendorID = 0x5753;
        descriptor.productID = 1;
        descriptor.serialNum = serial;
        if ([descriptor respondsToSelector:@selector(setSerialNumber:)]) descriptor.serialNumber = serial;
        descriptor.maxPixelsWide = 4096;
        descriptor.maxPixelsHigh = 4096;
        descriptor.sizeInMillimeters = CGSizeMake(430, 270);
        descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
        descriptor.redPrimary = CGPointMake(0.64, 0.33);
        descriptor.greenPrimary = CGPointMake(0.30, 0.60);
        descriptor.bluePrimary = CGPointMake(0.15, 0.06);
        WSVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
        *displayID = display.displayID;
        return *displayID ? (__bridge_retained void *)display : NULL;
    }
}

static BOOL matches(CGDisplayModeRef mode, uint32_t width, uint32_t height, uint32_t scale) {
    return mode && CGDisplayModeGetWidth(mode) == width &&
        CGDisplayModeGetHeight(mode) == height &&
        CGDisplayModeGetPixelWidth(mode) == width * scale &&
        CGDisplayModeGetPixelHeight(mode) == height * scale;
}

int ws_virtual_mode(void *handle, uint32_t width, uint32_t height, uint32_t scale, uint32_t oldWidth, uint32_t oldHeight) {
    @autoreleasepool {
        WSVirtualDisplay *display = (__bridge WSVirtualDisplay *)handle;
        WSVirtualSettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
        if (![settings respondsToSelector:@selector(setHiDPI:)] ||
            ![settings respondsToSelector:@selector(setModes:)] ||
            ![modeClass instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]) return 0;
        WSVirtualMode *mode = [[modeClass alloc] initWithWidth:width height:height refreshRate:60.0];
        if (!mode) return 0;
        settings.hiDPI = scale == 2;
        CGDirectDisplayID id = display.displayID;
        NSMutableArray *modesToPublish = [NSMutableArray arrayWithObject:mode];
        if (oldWidth >= 2 && oldHeight >= 2 && (oldWidth != width || oldHeight != height)) {
            WSVirtualMode *retained = [[modeClass alloc]
                initWithWidth:oldWidth height:oldHeight refreshRate:60.0];
            if (retained) [modesToPublish addObject:retained];
        }
        // Keep the current mode valid until Quartz selects the new one.
        settings.modes = modesToPublish;
        if (![display applySettings:settings]) {
            fprintf(stderr, "virtual display %u rejected applying %ux%u @%ux\n",
                display.displayID, width, height, scale);
            return 0;
        }

        CGError lastSetError = kCGErrorSuccess;
        BOOL foundCandidate = NO;
        for (int attempt = 0; attempt < 20; ++attempt) {
            CGDisplayModeRef current = CGDisplayCopyDisplayMode(id);
            BOOL selected = matches(current, width, height, scale);
            if (current) CGDisplayModeRelease(current);
            if (selected && CGDisplayIsActive(id) && !CGDisplayIsInMirrorSet(id)) return 1;
            if (!selected) {
                NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
                CFArrayRef modes = CGDisplayCopyAllDisplayModes(id, (__bridge CFDictionaryRef)options);
                if (modes) {
                    for (CFIndex i = 0; i < CFArrayGetCount(modes); ++i) {
                        CGDisplayModeRef candidate = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
                        if (matches(candidate, width, height, scale)) {
                            foundCandidate = YES;
                            lastSetError = CGDisplaySetDisplayMode(id, candidate, NULL);
                            if (lastSetError != kCGErrorSuccess) {
                                CGDisplayConfigRef configuration = NULL;
                                lastSetError = CGBeginDisplayConfiguration(&configuration);
                                if (lastSetError == kCGErrorSuccess) {
                                    lastSetError = CGConfigureDisplayWithDisplayMode(configuration, id, candidate, NULL);
                                    if (lastSetError == kCGErrorSuccess) {
                                        lastSetError = CGCompleteDisplayConfiguration(configuration, kCGConfigureForSession);
                                    } else {
                                        CGCancelDisplayConfiguration(configuration);
                                    }
                                }
                            }
                            break;
                        }
                    }
                    CFRelease(modes);
                }
            }
            [NSThread sleepForTimeInterval:0.025];
        }
        CGDisplayModeRef last = CGDisplayCopyDisplayMode(id);
        fprintf(stderr, "virtual display %u requested %ux%u @%ux, got %zux%zu (%zux%zu pixels), candidate=%d set_error=%d\n",
            id, width, height, scale, last ? CGDisplayModeGetWidth(last) : 0,
            last ? CGDisplayModeGetHeight(last) : 0, last ? CGDisplayModeGetPixelWidth(last) : 0,
            last ? CGDisplayModeGetPixelHeight(last) : 0, foundCandidate, lastSetError);
        if (last) CGDisplayModeRelease(last);
        return 0;
    }
}

// Read back the mode of the display owned by this handle. Never substitute
// CGMainDisplayID or advertise a mode that WindowServer did not activate.
int ws_virtual_current(void *handle, uint32_t geometry[4]) {
    @autoreleasepool {
        WSVirtualDisplay *display = (__bridge WSVirtualDisplay *)handle;
        CGDirectDisplayID id = display.displayID;
        if (!CGDisplayIsActive(id) || CGDisplayIsInMirrorSet(id)) return 0;
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(id);
        if (!mode) return 0;
        geometry[0] = (uint32_t)CGDisplayModeGetPixelWidth(mode);
        geometry[1] = (uint32_t)CGDisplayModeGetPixelHeight(mode);
        geometry[2] = (uint32_t)CGDisplayModeGetWidth(mode);
        geometry[3] = (uint32_t)CGDisplayModeGetHeight(mode);
        CGDisplayModeRelease(mode);
        return 1;
    }
}

void ws_virtual_destroy(void *handle) {
    @autoreleasepool {
        WSVirtualDisplay *display = CFBridgingRelease(handle);
        CGDirectDisplayID id = display.displayID;
        display = nil;
        // Wait for the old display to leave the active set before a replacement.
        // CGDisplayIsOnline does not return a reliable boolean for stale IDs.
        for (int attempt = 0; attempt < 20; ++attempt) {
            CGDirectDisplayID ids[32];
            uint32_t count = 0;
            if (CGGetActiveDisplayList(32, ids, &count) != kCGErrorSuccess) break;
            BOOL found = NO;
            for (uint32_t i = 0; i < count; ++i) if (ids[i] == id) found = YES;
            if (!found) break;
            [NSThread sleepForTimeInterval:0.025];
        }
    }
}
