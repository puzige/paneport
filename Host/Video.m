#include "IPC.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#include <arpa/inet.h>
#include <poll.h>
#define K(x) ((__bridge NSString *)kVTCompressionPropertyKey_##x)
#define SPEC(x) ((__bridge NSString *)kVTVideoEncoderSpecification_##x)
#define WAIT(s) dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC))
@interface Live : NSObject <SCStreamOutput, SCStreamDelegate> {
  @public
    VTCompressionSessionRef encoder;
    int fd;
    size_t width, height;
    double lastKey;
    BOOL sent;
    NSMutableData *previous;
}
@property(atomic) BOOL stopped;
@end
@implementation Live
- (void)stream:(SCStream *)s didStopWithError:(NSError *)e {
    self.stopped = YES;
}
- (BOOL)emit:(CMSampleBufferRef)b {
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(b);
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(b);
    if (!block || !fmt)
        return NO;
    size_t n = CMBlockBufferGetDataLength(block);
    if (!n || n > 16000000)
        return NO;
    NSMutableData *raw = [NSMutableData dataWithLength:n];
    if (CMBlockBufferCopyDataBytes(block, 0, n, raw.mutableBytes))
        return NO;
    const uint8_t *bytes = raw.bytes;
    BOOL idr = NO;
    for (size_t i = 0; i < n;) {
        if (n - i < 5)
            return NO;
        uint32_t len;
        memcpy(&len, bytes + i, 4);
        len = ntohl(len);
        i += 4;
        if (!len || len > n - i)
            return NO;
        if ((bytes[i] & 31) == 5)
            idr = YES;
        i += len;
    }
    if (!sent && !idr)
        return NO;
    // Prefix each AVCC access unit with its payload size. Repeat SPS and PPS at each IDR.
    NSMutableData *packet = [NSMutableData dataWithLength:4];
    if (idr) {
        for (int i = 0; i < 2; i++) {
            const uint8_t *p = NULL;
            size_t size = 0;
            int header = 0;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &p, &size, NULL, &header) ||
                header != 4 || !size || (p[0] & 31) != 7 + i)
                return NO;
            uint32_t count = htonl((uint32_t)size);
            [packet appendBytes:&count length:4];
            [packet appendBytes:p length:size];
        }
    }
    [packet appendData:raw];
    uint32_t size = htonl((uint32_t)(packet.length - 4));
    memcpy(packet.mutableBytes, &size, 4);
    if (self.stopped || packet.length - 4 > 16000000 || !writeAll(fd, packet.bytes, packet.length))
        return NO;
    sent = YES;
    return YES;
}

// Compare active NV12 rows only. Never retain a surface from the SCStream pool.
- (BOOL)changed:(CVPixelBufferRef)image {
    if (CVPixelBufferGetPlaneCount(image) != 2 ||
        CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly)) {
        self.stopped = YES;
        return NO;
    }
    BOOL changed = !previous;
    if (!previous)
        previous = [NSMutableData dataWithLength:width * height * 3 / 2];
    uint8_t *dst = previous.mutableBytes;
    for (int i = 0; i < 2; i++) {
        const uint8_t *src = CVPixelBufferGetBaseAddressOfPlane(image, i);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(image, i);
        for (size_t y = 0; y < (i ? height / 2 : height); y++, dst += width, src += stride) {
            if (!changed && memcmp(dst, src, width))
                changed = YES;
            if (changed)
                memcpy(dst, src, width);
        }
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    return changed;
}
- (void)stream:(SCStream *)s didOutputSampleBuffer:(CMSampleBufferRef)b ofType:(SCStreamOutputType)t {
    @autoreleasepool {
        if (self.stopped || t != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(b))
            return;
        NSArray *info = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(b, false);
        if (!info.count || [info[0][SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete)
            return;
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(b);
        if (!image)
            return;
        if (CVPixelBufferGetWidth(image) != width || CVPixelBufferGetHeight(image) != height) {
            self.stopped = YES;
            return;
        }
        if (![self changed:image])
            return;
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(b);
        double now = CMTimeGetSeconds(pts);
        BOOL force = !lastKey || now - lastKey >= 0.90;
        if (force)
            lastKey = now;
        NSDictionary *opts =
            force ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
        VTEncodeInfoFlags flags = 0;
        OSStatus r = VTCompressionSessionEncodeFrameWithOutputHandler(
            encoder, image, pts, kCMTimeInvalid, (__bridge CFDictionaryRef)opts, &flags,
            ^(OSStatus status, VTEncodeInfoFlags f, CMSampleBufferRef sample) {
                @autoreleasepool {
                    if (status || !sample || (f & kVTEncodeInfo_FrameDropped) || ![self emit:sample])
                        self.stopped = YES;
                }
            });
        if (r || (flags & kVTEncodeInfo_FrameDropped))
            self.stopped = YES;
    }
}
- (BOOL)prepare {
    NSDictionary *spec = @{SPEC(RequireHardwareAcceleratedVideoEncoder) : @YES};
    if (VTCompressionSessionCreate(NULL, (int)width, (int)height, kCMVideoCodecType_H264,
                                   (__bridge CFDictionaryRef)spec, NULL, NULL, NULL, NULL, &encoder))
        return NO;
    NSDictionary *opts = @{
        K(RealTime) : @YES,
        K(AllowFrameReordering) : @NO,
        K(ExpectedFrameRate) : @60,
        K(MaxKeyFrameInterval) : @55,
        K(MaxKeyFrameIntervalDuration) : @0.95,
        K(AverageBitRate) : @(MIN(64000000, MAX(6000000, width * height * 7))),
        K(ProfileLevel) : (__bridge NSString *)kVTProfileLevel_H264_High_AutoLevel
    };
    for (NSString *key in opts)
        if (VTSessionSetProperty(encoder, (__bridge CFStringRef)key, (__bridge CFTypeRef)opts[key]))
            return NO;
    if (VTCompressionSessionPrepareToEncodeFrames(encoder))
        return NO;
    CFTypeRef hw = NULL;
    OSStatus r = VTSessionCopyProperty(
        encoder, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, NULL, &hw);
    BOOL ok = !r && hw == kCFBooleanTrue;
    if (hw)
        CFRelease(hw);
    return ok;
}
- (void)finish {
    if (encoder) {
        VTCompressionSessionCompleteFrames(encoder, kCMTimeInvalid);
        VTCompressionSessionInvalidate(encoder);
        CFRelease(encoder);
        encoder = NULL;
    }
}
@end

static int startupStatus(int fd, const char *message) {
#ifdef PANEPORT_EMBEDDED
    // The embedded transport carries AVCC only. A failed start ends at EOF.
    (void)fd;
    (void)message;
    return 0;
#else
    return dprintf(fd, "%s", message);
#endif
}

void sendVideo(int fd, SCContentFilter *filter, SCStreamConfiguration *config) {
    if ((config.width | config.height) & 1) {
        startupStatus(fd, "ERR H.264 requires even dimensions\n");
        return;
    }
    config.minimumFrameInterval = CMTimeMake(1, 60);
    config.queueDepth = 3;
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    Live *live = [Live new];
    live->fd = fd;
    live->width = config.width;
    live->height = config.height;
    if (![live prepare]) {
        [live finish];
        startupStatus(fd, "ERR Hardware H.264 encoder unavailable at this size\n");
        return;
    }

    dispatch_queue_t q = dispatch_queue_create("app.paneport.host.samples", DISPATCH_QUEUE_SERIAL);
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:live];
    if (![stream addStreamOutput:live type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:NULL]) {
        [live finish];
        startupStatus(fd, "ERR ScreenCaptureKit output failed\n");
        return;
    }
    // Ensure the startup reply precedes the first frame, even on an idle desktop.
    dispatch_suspend(q);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL started = NO;
    [stream startCaptureWithCompletionHandler:^(NSError *error) {
        started = !error;
        dispatch_semaphore_signal(done);
    }];
    if (WAIT(done) || !started) {
        live.stopped = YES;
        startupStatus(fd, "ERR ScreenCaptureKit start failed\n");
    } else if (startupStatus(fd, "OK stream\n") < 0)
        live.stopped = YES;
    dispatch_resume(q);

    struct pollfd p = {fd, POLLIN, 0};
    while (!live.stopped) {
        int result = poll(&p, 1, 80);
        if (result > 0 || (result < 0 && errno != EINTR))
            break;
    }
    live.stopped = YES;
    dispatch_semaphore_t end = dispatch_semaphore_create(0);
    [stream stopCaptureWithCompletionHandler:^(NSError *error) {
        (void)error;
        dispatch_semaphore_signal(end);
    }];
    WAIT(end);
    [stream removeStreamOutput:live type:SCStreamOutputTypeScreen error:NULL];
    // Drain in-flight sample submissions before releasing the encoder.
    dispatch_sync(q, ^{});
    [live finish];
}
