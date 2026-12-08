#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdint.h>

enum { Rate = 48000, Channels = 2, Frames = 480, MaxAU = 1400, QueueDepth = 12 };

typedef struct { AudioConverterRef ref; } Eld;
typedef struct { const int16_t *pcm; UInt32 used; } PCMInput;

static OSStatus pcmInput(AudioConverterRef converter, UInt32 *count, AudioBufferList *list,
                         AudioStreamPacketDescription **desc, void *context) {
    (void)converter;
    PCMInput *input = context;
    *count = MIN(*count, Frames - input->used);
    list->mNumberBuffers = 1;
    list->mBuffers[0] = (AudioBuffer){Channels, *count * Channels * sizeof(int16_t),
                                    (void *)(input->pcm + input->used * Channels)};
    input->used += *count;
    if (desc) *desc = NULL;
    return noErr;
}

static BOOL newEncoder(Eld *encoder) {
    AudioStreamBasicDescription pcm = {Rate, kAudioFormatLinearPCM,
        kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, Channels, 16, 0};
    AudioStreamBasicDescription eld = {Rate, kAudioFormatMPEG4AAC_ELD, 0, 0, Frames, 0, Channels, 0, 0};
    if (AudioConverterNew(&pcm, &eld, &encoder->ref)) return NO;
    UInt32 bitRate = 128000;
    UInt32 size = sizeof(eld);
    if (AudioConverterSetProperty(encoder->ref, kAudioConverterEncodeBitRate, sizeof(bitRate), &bitRate) ||
        AudioConverterGetProperty(encoder->ref, kAudioConverterCurrentOutputStreamDescription, &size, &eld) ||
        eld.mFramesPerPacket != Frames) {
        AudioConverterDispose(encoder->ref);
        encoder->ref = NULL;
        return NO;
    }
    return YES;
}

static int encode(Eld *encoder, const int16_t *pcm, uint8_t *out) {
    PCMInput input = { pcm, 0 };
    UInt32 packets = 1;
    AudioBufferList list = {1, {{Channels, MaxAU, out}}};
    AudioStreamPacketDescription packet = {0};
    OSStatus result = AudioConverterFillComplexBuffer(encoder->ref, pcmInput, &input, &packets, &list, &packet);
    if (result || input.used != Frames) return -1;
    if (!packets) return 0;
    if (packet.mDataByteSize > MaxAU || packet.mStartOffset != 0) return -1;
    return (int)packet.mDataByteSize;
}

// Unit-test bridge uses synthetic PCM and no ScreenCaptureKit permission.
int ws_test_eld_encode(const int16_t *pcm, uint8_t *output) {
    Eld encoder = {0};
    if (!newEncoder(&encoder)) return -1;
    int result = encode(&encoder, pcm, output);
    AudioConverterDispose(encoder.ref);
    return result;
}

typedef struct {
    uint16_t length;
    uint64_t ordinal;
    uint8_t bytes[MaxAU];
} AU;

@interface WayshareSystemAudio : NSObject <SCStreamOutput, SCStreamDelegate> {
    Eld _encoder;
    int16_t _pcm[Frames * Channels];
    size_t _pending;
    uint64_t _ordinal;
    AU _packets[QueueDepth];
    size_t _read, _count;
}
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) NSLock *lock;
@property(nonatomic, strong) SCStream *stream;
@property(atomic) BOOL stopped;
@property(atomic) BOOL failed;
- (bool)open:(CGDirectDisplayID)display;
- (void)close;
- (int)read:(uint8_t *)buffer ordinal:(uint64_t *)ordinal;
@end

@implementation WayshareSystemAudio
- (bool)open:(CGDirectDisplayID)display {
    if (!newEncoder(&_encoder)) return false;
    self.lock = [[NSLock alloc] init];
    self.queue = dispatch_queue_create("cn.makesall.wayshare.system-audio", DISPATCH_QUEUE_SERIAL);
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO
        completionHandler:^(SCShareableContent *content, NSError *error) {
            dispatch_async(self.queue, ^{
                if (self.stopped) return;
                SCDisplay *target = nil;
                for (SCDisplay *d in content.displays) {
                    if (d.displayID == display) { target = d; break; }
                }
                if (error || !target) { self.failed = YES; return; }
                SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
                SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
                cfg.capturesAudio = YES;
                cfg.excludesCurrentProcessAudio = YES;
                cfg.sampleRate = Rate;
                cfg.channelCount = Channels;
                cfg.showsCursor = NO;
                cfg.width = 64;
                cfg.height = 64;
                cfg.minimumFrameInterval = CMTimeMake(1, 5);
                SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
                NSError *outputError = nil;
                if (![stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:self.queue error:&outputError]) {
                    self.failed = YES;
                    return;
                }
                self.stream = stream;
                [stream startCaptureWithCompletionHandler:^(NSError *startError) {
                    if (startError && !self.stopped) self.failed = YES;
                }];
            });
        }];
    return true;
}

- (void)dealloc { if (_encoder.ref) AudioConverterDispose(_encoder.ref); }

- (void)close {
    self.stopped = YES;
    dispatch_async(self.queue, ^{
        SCStream *stream = self.stream;
        self.stream = nil;
        if (!stream) return;
        [stream removeStreamOutput:self type:SCStreamOutputTypeAudio error:NULL];
        [stream stopCaptureWithCompletionHandler:^(__unused NSError *error) {}];
    });
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    if (!self.stopped) self.failed = YES;
}

static int16_t pcmSample(const AudioBuffer *buf, size_t index, BOOL isFloat) {
    if (!isFloat) return ((const int16_t *)buf->mData)[index];
    float value = ((const float *)buf->mData)[index];
    if (!isfinite(value)) return 0;
    return (int16_t)lrintf(fmaxf(-32768, fminf(32767, value * 32768)));
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (self.stopped || self.failed || type != SCStreamOutputTypeAudio || !CMSampleBufferDataIsReady(sample)) return;
    CMAudioFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    const AudioStreamBasicDescription *asbd = format ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : NULL;
    if (!asbd || asbd->mFormatID != kAudioFormatLinearPCM || asbd->mSampleRate != Rate ||
        asbd->mChannelsPerFrame != Channels) { self.failed = YES; return; }
    BOOL floating = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) && asbd->mBitsPerChannel == 32;
    BOOL signed16 = (asbd->mFormatFlags & kAudioFormatFlagIsSignedInteger) && asbd->mBitsPerChannel == 16;
    if (!floating && !signed16) { self.failed = YES; return; }
    struct { UInt32 count; AudioBuffer entries[Channels]; } storage = {0};
    AudioBufferList *list = (AudioBufferList *)&storage;
    CMBlockBufferRef retained = NULL;
    OSStatus rc = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, NULL, list, sizeof(storage),
        kCFAllocatorDefault, kCFAllocatorDefault, 0, &retained);
    if (rc) { if (retained) CFRelease(retained); self.failed = YES; return; }
    size_t frames = (size_t)CMSampleBufferGetNumSamples(sample);
    BOOL interleaved = list->mNumberBuffers == 1 && list->mBuffers[0].mNumberChannels == Channels;
    BOOL planar = list->mNumberBuffers == Channels &&
        list->mBuffers[0].mNumberChannels == 1 && list->mBuffers[1].mNumberChannels == 1;
    if (!interleaved && !planar) { self.failed = YES; frames = 0; }
    for (UInt32 i = 0; frames && i < list->mNumberBuffers; i++) {
        const AudioBuffer *b = &list->mBuffers[i];
        if (!b->mData || frames > b->mDataByteSize / (b->mNumberChannels * (floating ? 4 : 2))) {
            self.failed = YES;
            frames = 0;
        }
    }
    for (size_t i = 0; i < frames && !self.stopped; i++) {
        for (size_t ch = 0; ch < Channels; ch++) {
            _pcm[_pending * Channels + ch] = pcmSample(&list->mBuffers[interleaved ? 0 : ch],
                interleaved ? i * Channels + ch : i, floating);
        }
        if (++_pending != Frames) continue;
        _pending = 0;
        AU packet;
        int length = encode(&_encoder, _pcm, packet.bytes);
        if (length < 0) { self.failed = YES; break; }
        if (!length) continue;
        packet.length = (uint16_t)length;
        packet.ordinal = _ordinal++;
        [self.lock lock];
        if (_count == QueueDepth) { _read = (_read + 1) % QueueDepth; _count--; }
        AU *slot = &_packets[(_read + _count) % QueueDepth];
        slot->length = packet.length;
        slot->ordinal = packet.ordinal;
        memcpy(slot->bytes, packet.bytes, packet.length);
        _count++;
        [self.lock unlock];
    }
    if (retained) CFRelease(retained);
}

- (int)read:(uint8_t *)buffer ordinal:(uint64_t *)ordinal {
    if (self.failed) return -1;
    [self.lock lock];
    int length = 0;
    if (_count) {
        AU *packet = &_packets[_read];
        length = packet->length;
        memcpy(buffer, packet->bytes, length);
        *ordinal = packet->ordinal;
        _read = (_read + 1) % QueueDepth;
        _count--;
    }
    [self.lock unlock];
    return length;
}
@end

void *ws_audio_open(uint32_t display) {
    @autoreleasepool {
        WayshareSystemAudio *audio = [[WayshareSystemAudio alloc] init];
        return [audio open:display] ? (__bridge_retained void *)audio : NULL;
    }
}

int ws_audio_read(void *handle, uint8_t *out, uint64_t *ordinal) {
    @autoreleasepool { return [(__bridge WayshareSystemAudio *)handle read:out ordinal:ordinal]; }
}

void ws_audio_close(void *handle) {
    @autoreleasepool {
        WayshareSystemAudio *audio = (__bridge_transfer WayshareSystemAudio *)handle;
        [audio close];
    }
}

// Extract the system arrow at its intrinsic point size. RFB transports straight ARGB.
int ws_macos_arrow(uint32_t *pixels, size_t length, uint16_t geometry[4]) {
    @autoreleasepool {
        NSCursor *cursor = NSCursor.arrowCursor;
        NSSize points = cursor.image.size;
        size_t width = (size_t)ceil(points.width), height = (size_t)ceil(points.height);
        if (!width || !height || width > 64 || height > 64) { width = 17; height = 24; }
        if (width * height > length) return 0;
        CGRect proposed = CGRectMake(0, 0, width, height);
        CGImageRef image = [cursor.image CGImageForProposedRect:&proposed context:nil hints:nil];
        memset(pixels, 0, width * height * sizeof(uint32_t));
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!space) return 0;
        CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, width * 4, space,
            kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(space);
        if (!context) return 0;
        CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
        if (image) {
            CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
        } else {
            // Login/SSH sessions can have no AppKit cursor representation. Draw
            // an antialiased, outlined arrow instead of the old 1-bit test cursor.
            CGContextTranslateCTM(context, 0, height);
            CGContextScaleCTM(context, width / 17.0, -(height / 24.0));
            CGContextSetLineJoin(context, kCGLineJoinRound);
            CGContextSetLineWidth(context, 1.7);
            CGContextSetRGBFillColor(context, 0.03, 0.03, 0.03, 1);
            CGContextSetRGBStrokeColor(context, 1, 1, 1, 1);
            CGContextMoveToPoint(context, 2, 2);
            CGContextAddLineToPoint(context, 14, 13.6);
            CGContextAddLineToPoint(context, 9, 13.6);
            CGContextAddLineToPoint(context, 12, 20.7);
            CGContextAddLineToPoint(context, 9.6, 21.8);
            CGContextAddLineToPoint(context, 6.5, 14.6);
            CGContextAddLineToPoint(context, 2, 18.3);
            CGContextClosePath(context);
            CGContextDrawPath(context, kCGPathFillStroke);
        }
        CGContextRelease(context);
        for (size_t i = 0; i < width * height; i++) {
            uint32_t p = pixels[i], a = p >> 24;
            if (a && a != 255) {
                uint32_t r = MIN(255u, (((p >> 16) & 255u) * 255u + a / 2u) / a);
                uint32_t g = MIN(255u, (((p >> 8) & 255u) * 255u + a / 2u) / a);
                uint32_t b = MIN(255u, ((p & 255u) * 255u + a / 2u) / a);
                pixels[i] = (a << 24) | (r << 16) | (g << 8) | b;
            }
        }
        geometry[0] = (uint16_t)width;
        geometry[1] = (uint16_t)height;
        geometry[2] = (uint16_t)fmax(0, fmin(width - 1, image ? round(cursor.hotSpot.x) : 2));
        geometry[3] = (uint16_t)fmax(0, fmin(height - 1, image ? round(cursor.hotSpot.y) : 2));
        return 1;
    }
}

// Only used if Quartz cannot return a native-size frame from the virtual output.
@interface WayshareVideoCapture : NSObject <SCStreamOutput, SCStreamDelegate> {
    CVPixelBufferRef _latest;
}
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) NSLock *videoLock;
@property(nonatomic, strong) SCStream *videoStream;
@property(atomic) BOOL closed;
@property(atomic) BOOL failed;
- (void)openDisplay:(CGDirectDisplayID)display width:(size_t)w height:(size_t)h;
- (void)close;
- (CVPixelBufferRef)copyFrame CF_RETURNS_RETAINED;
@end

@implementation WayshareVideoCapture
- (void)openDisplay:(CGDirectDisplayID)display width:(size_t)w height:(size_t)h {
    self.videoLock = [[NSLock alloc] init];
    self.queue = dispatch_queue_create("cn.makesall.wayshare.video", DISPATCH_QUEUE_SERIAL);
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO
        completionHandler:^(SCShareableContent *content, NSError *error) {
            dispatch_async(self.queue, ^{
                if (self.closed) return;
                SCDisplay *target = nil;
                for (SCDisplay *d in content.displays) {
                    if (d.displayID == display) { target = d; break; }
                }
                if (error || !target) {
                    self.failed = YES;
                    NSLog(@"virtual video display %u unavailable to ScreenCaptureKit: %@", display, error);
                    return;
                }
                SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
                SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
                cfg.width = w;
                cfg.height = h;
                cfg.pixelFormat = kCVPixelFormatType_32BGRA;
                cfg.minimumFrameInterval = CMTimeMake(1, 30);
                cfg.showsCursor = NO;
                cfg.capturesAudio = NO;
                cfg.queueDepth = 3;
                SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
                NSError *addError = nil;
                if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self.queue error:&addError]) {
                    self.failed = YES;
                    NSLog(@"virtual video output registration failed: %@", addError);
                    return;
                }
                self.videoStream = stream;
                [stream startCaptureWithCompletionHandler:^(NSError *startError) {
                    if (startError && !self.closed) {
                        self.failed = YES;
                        NSLog(@"virtual video capture failed: %@", startError);
                    }
                }];
            });
        }];
}

- (void)dealloc { if (_latest) CVPixelBufferRelease(_latest); }

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    if (!self.closed) {
        self.failed = YES;
        NSLog(@"virtual video capture stopped: %@", error);
    }
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (self.closed || type != SCStreamOutputTypeScreen || !CMSampleBufferDataIsReady(sample)) return;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (!attachments || !CFArrayGetCount(attachments)) return;
    NSDictionary *metadata = (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
    NSNumber *status = metadata[SCStreamFrameInfoStatus];
    if (!status || status.integerValue != SCFrameStatusComplete) return;
    CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
    if (!image) return;
    [self.videoLock lock];
    if (_latest) CVPixelBufferRelease(_latest);
    _latest = CVPixelBufferRetain(image);
    [self.videoLock unlock];
}

- (CVPixelBufferRef)copyFrame {
    [self.videoLock lock];
    CVPixelBufferRef image = _latest ? CVPixelBufferRetain(_latest) : NULL;
    [self.videoLock unlock];
    return image;
}

- (void)close {
    self.closed = YES;
    dispatch_async(self.queue, ^{
        SCStream *stream = self.videoStream;
        self.videoStream = nil;
        if (!stream) return;
        [stream removeStreamOutput:self type:SCStreamOutputTypeScreen error:NULL];
        [stream stopCaptureWithCompletionHandler:^(__unused NSError *error) {}];
    });
}
@end

void *ws_video_start(uint32_t id, size_t w, size_t h) {
    @autoreleasepool {
        WayshareVideoCapture *capture = [[WayshareVideoCapture alloc] init];
        [capture openDisplay:id width:w height:h];
        return (__bridge_retained void *)capture;
    }
}

int ws_video_read(void *handle, CVPixelBufferRef *frame) {
    @autoreleasepool {
        WayshareVideoCapture *capture = (__bridge WayshareVideoCapture *)handle;
        if (capture.failed) return -1;
        *frame = [capture copyFrame];
        return *frame != NULL;
    }
}

void ws_video_stop(void *handle) {
    @autoreleasepool {
        WayshareVideoCapture *capture = CFBridgingRelease(handle);
        [capture close];
    }
}
