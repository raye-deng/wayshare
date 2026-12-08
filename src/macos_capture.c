#include <stdio.h>
#include <ApplicationServices/ApplicationServices.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <stdlib.h>
#include <string.h>

typedef void (*encoded_fn)(void *, const uint8_t *, size_t);
typedef struct { encoded_fn send; void *ctx; } Sink;
typedef struct {
    VTCompressionSessionRef session;
    CVPixelBufferRef pixel;
    unsigned frame;
} Encoder;

int ws_screen_allowed(void) { return CGPreflightScreenCaptureAccess(); }
int ws_input_allowed(void) { return AXIsProcessTrusted(); }
uint32_t ws_display(void) { return CGMainDisplayID(); }
void ws_display_size(uint32_t display, uint32_t *w, uint32_t *h) {
    *w = (uint32_t)CGDisplayPixelsWide(display);
    *h = (uint32_t)CGDisplayPixelsHigh(display);
}

static int draw(uint32_t display, uint8_t *bytes, size_t stride, size_t w, size_t h, int exact) {
    CGImageRef image = CGDisplayCreateImage(display);
    if (!image) return 0;
    if (exact && (CGImageGetWidth(image) != w || CGImageGetHeight(image) != h)) {
        CGImageRelease(image);
        return 0;
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(bytes, w, h, 8, stride, space,
        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    if (cg) {
        CGContextSetInterpolationQuality(cg, kCGInterpolationMedium);
        CGContextDrawImage(cg, CGRectMake(0, 0, w, h), image);
        CGContextRelease(cg);
    }
    CGImageRelease(image);
    return cg != NULL;
}

int ws_capture(uint32_t display, uint32_t *pixels, size_t width, size_t height, int exact) {
    return draw(display, (uint8_t *)pixels, width * 4, width, height, exact);
}

static void output(void *unused, void *src, OSStatus status,
    VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    (void)unused;
    (void)flags;
    if (status || !sample || !CMSampleBufferDataIsReady(sample)) return;
    Sink *sink = src;
    const uint8_t start[] = {0, 0, 0, 1};
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    size_t count = 0;
    int len_bytes = 0;
    if (!format || CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, 0,
            NULL, NULL, &count, &len_bytes) || len_bytes != 4) return;
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    if (!block) return;
    size_t size = CMBlockBufferGetDataLength(block);
    if (size < 4 || size > 16 * 1024 * 1024) return;
    uint8_t *copy = malloc(size);
    if (!copy) return;
    if (CMBlockBufferCopyDataBytes(block, 0, size, copy)) { free(copy); return; }
    // Prefix the parameter sets so the receiver can start on any refresh frame.
    for (size_t i = 0; i < count; ++i) {
        const uint8_t *param = NULL;
        size_t len = 0;
        if (!CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, i, &param, &len, NULL, NULL)) {
            sink->send(sink->ctx, start, sizeof(start));
            sink->send(sink->ctx, param, len);
        }
    }
    for (size_t pos = 0; pos + 4 <= size;) {
        size_t len = ((uint32_t)copy[pos] << 24) | ((uint32_t)copy[pos+1] << 16) |
            ((uint32_t)copy[pos+2] << 8) | copy[pos+3];
        pos += 4;
        if (len == 0 || len > size - pos) break;
        sink->send(sink->ctx, start, sizeof(start));
        sink->send(sink->ctx, copy + pos, len);
        pos += len;
    }
    free(copy);
}

static void number(VTCompressionSessionRef s, CFStringRef key, int value) {
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &value);
    if (n) { VTSessionSetProperty(s, key, n); CFRelease(n); }
}

void ws_encoder_free(Encoder *e) {
    if (!e) return;
    if (e->session) { VTCompressionSessionInvalidate(e->session); CFRelease(e->session); }
    if (e->pixel) CVPixelBufferRelease(e->pixel);
    free(e);
}

Encoder *ws_encoder_new(int w, int h, int bitrate) {
    Encoder *e = calloc(1, sizeof(*e));
    if (!e) return NULL;
    const void *keys[] = {kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder};
    const void *values[] = {kCFBooleanTrue};
    CFDictionaryRef spec = CFDictionaryCreate(NULL, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    OSStatus result = VTCompressionSessionCreate(NULL, w, h, kCMVideoCodecType_HEVC,
        spec, NULL, NULL, output, NULL, &e->session);
    if (spec) CFRelease(spec);
    if (result || !e->session) { ws_encoder_free(e); return NULL; }
    VTSessionSetProperty(e->session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(e->session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(e->session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel);
    number(e->session, kVTCompressionPropertyKey_ExpectedFrameRate, 30);
    number(e->session, kVTCompressionPropertyKey_MaxKeyFrameInterval, 60);
    number(e->session, kVTCompressionPropertyKey_AverageBitRate, bitrate);
    if (VTCompressionSessionPrepareToEncodeFrames(e->session) ||
        CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, NULL, &e->pixel)) {
        ws_encoder_free(e);
        return NULL;
    }
    return e;
}

static int encode_image(Encoder *e, CVPixelBufferRef image, int refresh, encoded_fn send, void *ctx) {
    const void *keys[] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
    const void *values[] = {kCFBooleanTrue};
    CFDictionaryRef props = refresh ? CFDictionaryCreate(NULL, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) : NULL;
    Sink sink = {send, ctx};
    OSStatus result = VTCompressionSessionEncodeFrame(e->session, image, CMTimeMake(e->frame++, 30),
        CMTimeMake(1, 30), props, &sink, NULL);
    if (props) CFRelease(props);
    // CompleteFrames waits for callback delivery before stack storage and the pixel buffer are reused.
    if (!result) result = VTCompressionSessionCompleteFrames(e->session, kCMTimeInvalid);
    if (result) fprintf(stderr, "VideoToolbox frame encoding: %d\n", (int)result);
    return result == 0 ? 1 : -1;
}

// 1: encoded, 0: no valid pixels yet, -1: encoder or capture stream failed.
int ws_encode(Encoder *e, uint32_t display, int refresh, encoded_fn send, void *ctx) {
    if (CVPixelBufferLockBaseAddress(e->pixel, 0)) return -1;
    int ok = draw(display, CVPixelBufferGetBaseAddress(e->pixel),
        CVPixelBufferGetBytesPerRow(e->pixel), CVPixelBufferGetWidth(e->pixel),
        CVPixelBufferGetHeight(e->pixel), 1);
    CVPixelBufferUnlockBaseAddress(e->pixel, 0);
    return ok ? encode_image(e, e->pixel, refresh, send, ctx) : 0;
}

extern int ws_video_read(void *, CVPixelBufferRef *);

int ws_encode_video(Encoder *e, void *capture, int refresh, encoded_fn send, void *ctx) {
    CVPixelBufferRef image = NULL;
    int read = ws_video_read(capture, &image);
    if (read <= 0) return read;
    int result = 0;
    if (CVPixelBufferGetWidth(image) == CVPixelBufferGetWidth(e->pixel) &&
        CVPixelBufferGetHeight(image) == CVPixelBufferGetHeight(e->pixel)) {
        result = encode_image(e, image, refresh, send, ctx);
    }
    CVPixelBufferRelease(image);
    return result;
}

static void post(CGEventRef event) {
    if (event) { CGEventPost(kCGHIDEventTap, event); CFRelease(event); }
}
void ws_key(uint16_t code, int down) { post(CGEventCreateKeyboardEvent(NULL, code, down)); }
void ws_scroll(int32_t x, int32_t y) {
    if (x || y) post(CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 2, y, x));
}
void ws_pointer(uint32_t display, double x, double y, uint8_t old, uint8_t buttons, uint8_t click_count) {
    if (!CGDisplayIsActive(display)) return;
    CGRect bounds = CGDisplayBounds(display);
    CGPoint p = CGPointMake(bounds.origin.x + x * bounds.size.width, bounds.origin.y + y * bounds.size.height);
    // Apple Screen Sharing uses CGMouseButton indices on the wire, unlike
    // the middle/right order of base RFB.
    const CGMouseButton mouse[] = {kCGMouseButtonLeft, kCGMouseButtonRight, kCGMouseButtonCenter};
    const CGEventType press[] = {kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown};
    const CGEventType lift[] = {kCGEventLeftMouseUp, kCGEventRightMouseUp, kCGEventOtherMouseUp};
    const CGEventType drag[] = {kCGEventLeftMouseDragged, kCGEventRightMouseDragged, kCGEventOtherMouseDragged};
    for (unsigned i = 0; i < 3; ++i) {
        uint8_t bit = 1 << i;
        if ((old ^ buttons) & bit) {
            CGEventRef event = CGEventCreateMouseEvent(NULL, (buttons & bit) ? press[i] : lift[i], p, mouse[i]);
            if (event) CGEventSetIntegerValueField(event, kCGMouseEventClickState, click_count ? click_count : 1);
            post(event);
        }
    }
    for (unsigned i = 0; i < 3; ++i) {
        if ((old & buttons) & (1 << i)) { post(CGEventCreateMouseEvent(NULL, drag[i], p, mouse[i])); return; }
    }
    if (old == buttons) post(CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, p, kCGMouseButtonLeft));
}
