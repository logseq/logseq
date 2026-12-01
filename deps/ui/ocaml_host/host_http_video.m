#if defined(__APPLE__)

#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>

#include "host_http_video.h"
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

@interface LogseqHttpVideo : NSObject
@property(nonatomic, strong) AVPlayer *player;
@property(nonatomic, strong) AVPlayerItemVideoOutput *output;
@property(nonatomic, strong) id failureObserver;
@property(nonatomic) CGAffineTransform transform;
@property(nonatomic) BOOL transformRequested;
@property(nonatomic) BOOL transformReady;
@property(nonatomic) BOOL seeking;
@property(nonatomic) BOOL waitingForFrame;
@property(nonatomic) CFTimeInterval frameDeadline;
@property(nonatomic) NSUInteger seekSerial;
@property(nonatomic) const char *error;
@property(nonatomic) LogseqHttpVideoFrame frame;
@property(nonatomic) char *storage;
@property(nonatomic) size_t storageSize;
@end

@implementation LogseqHttpVideo
- (void)dealloc {
  if (_failureObserver) [[NSNotificationCenter defaultCenter] removeObserver:_failureObserver];
  free(_storage);
}
@end

void *logseq_http_video_open(CFURLRef url) {
  @autoreleasepool {
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:(__bridge NSURL *)url];
    if (!item) return NULL;
    LogseqHttpVideo *video = [LogseqHttpVideo new];
    video.output = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:
      @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) }];
    [item addOutput:video.output];
    video.player = [AVPlayer playerWithPlayerItem:item];
    video.waitingForFrame = YES;
    __weak LogseqHttpVideo *weakVideo = video;
    video.failureObserver = [[NSNotificationCenter defaultCenter]
      addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification object:item
      queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *notice) {
        (void)notice;
        LogseqHttpVideo *current = weakVideo;
        if (current) current.error = "AVPlayer could not finish playing the video";
      }];
    return video.player ? (__bridge_retained void *)video : NULL;
  }
}

void *logseq_http_video_player(void *handle) {
  LogseqHttpVideo *video = (__bridge LogseqHttpVideo *)handle;
  return (__bridge void *)video.player;
}

void logseq_http_video_close(void *handle) {
  @autoreleasepool {
    LogseqHttpVideo *video = (__bridge_transfer LogseqHttpVideo *)handle;
    AVPlayerItem *item = video.player.currentItem;
    [video.player pause];
    [item cancelPendingSeeks];
    [item removeOutput:video.output];
    [video.player replaceCurrentItemWithPlayerItem:nil];
  }
}

void logseq_http_video_seek(void *handle, double seconds) {
  LogseqHttpVideo *video = (__bridge LogseqHttpVideo *)handle;
  NSUInteger serial = video.seekSerial + 1;
  video.seekSerial = serial;
  video.seeking = YES;
  video.frameDeadline = 0;
  __weak LogseqHttpVideo *weakVideo = video;
  [video.player seekToTime:CMTimeMakeWithSeconds(seconds, 1000)
     toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
       dispatch_async(dispatch_get_main_queue(), ^{
         LogseqHttpVideo *current = weakVideo;
         if (current && current.seekSerial == serial) {
           current.seeking = NO;
           current.waitingForFrame = finished || current.frame.generation == 0;
         }
       });
     }];
}

const char *logseq_http_video_error(void *handle) {
  LogseqHttpVideo *video = (__bridge LogseqHttpVideo *)handle;
  return video.error;
}

bool logseq_http_video_pending(void *handle) {
  LogseqHttpVideo *video = (__bridge LogseqHttpVideo *)handle;
  return video.error || video.seeking || video.waitingForFrame;
}

static void logseq_load_video_transform(LogseqHttpVideo *video) {
  AVPlayerItem *item = video.player.currentItem;
  if (video.transformRequested || item.status != AVPlayerItemStatusReadyToPlay) return;
  video.transformRequested = YES;
  AVAssetTrack *track = nil;
  for (AVPlayerItemTrack *candidate in item.tracks) {
    if (candidate.enabled && [candidate.assetTrack.mediaType isEqualToString:AVMediaTypeVideo]) {
      track = candidate.assetTrack;
      break;
    }
  }
  if (!track) {
    video.error = "AVPlayer item has no enabled video track";
    return;
  }
  __weak LogseqHttpVideo *weakVideo = video;
  [track loadValuesAsynchronouslyForKeys:@[@"preferredTransform"] completionHandler:^{
    BOOL loaded = [track statusOfValueForKey:@"preferredTransform" error:NULL] == AVKeyValueStatusLoaded;
    CGAffineTransform transform = loaded ? track.preferredTransform : CGAffineTransformIdentity;
    dispatch_async(dispatch_get_main_queue(), ^{
      LogseqHttpVideo *current = weakVideo;
      if (!current) return;
      if (loaded) {
        current.transform = transform;
        current.transformReady = YES;
      } else current.error = "Unable to load the video display transform";
    });
  }];
}

/* Display bounds are normalized to the host's top-left pixel origin. Core
   Video reports clean aperture in bottom-up image coordinates. */
bool logseq_http_video_convert_pixels(CVPixelBufferRef buffer, CGAffineTransform transform,
  char **storage, size_t *capacity, int *out_width, int *out_height) {
  if (CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_32BGRA) return false;
  CGRect aperture = CVImageBufferGetCleanRect(buffer);
  CGSize display = CVImageBufferGetDisplaySize(buffer);
  double determinant = transform.a * transform.d - transform.b * transform.c;
  if (CGRectIsEmpty(aperture) || !(display.width > 0 && display.height > 0) ||
      !isfinite(determinant) || determinant == 0) return false;
  CGRect bounds = CGRectIntegral(CGRectApplyAffineTransform(
    (CGRect){CGPointZero, display}, transform));
  /* Bound the decoded display image before multiplying untrusted dimensions. */
  if (!(bounds.size.width >= 1 && bounds.size.height >= 1 &&
        bounds.size.width <= 8192 && bounds.size.height <= 8192 &&
        bounds.size.width * bounds.size.height <= 8192 * 4320)) return false;
  int width = (int)bounds.size.width;
  int height = (int)bounds.size.height;
  size_t size = (size_t)width * height * 4;
  if (size > *capacity) {
    char *resized = realloc(*storage, size);
    if (!resized) return false;
    *storage = resized;
    *capacity = size;
  }

  if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
    return false;
  const uint8_t *source = CVPixelBufferGetBaseAddress(buffer);
  if (!source) {
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return false;
  }
  size_t sourceWidth = CVPixelBufferGetWidth(buffer);
  size_t sourceHeight = CVPixelBufferGetHeight(buffer);
  size_t stride = CVPixelBufferGetBytesPerRow(buffer);
  double top = (double)sourceHeight - CGRectGetMaxY(aperture);
  double sx = aperture.size.width / display.width;
  double sy = aperture.size.height / display.height;
  CGAffineTransform inverse = CGAffineTransformInvert(transform);
  uint8_t *dest = (uint8_t *)*storage;
  for (int y = 0; y < height; y++) {
    CGPoint start = CGPointApplyAffineTransform(
      (CGPoint){bounds.origin.x + 0.5, bounds.origin.y + y + 0.5}, inverse);
    for (int x = 0; x < width; x++, dest += 4) {
      double dx = start.x + x * inverse.a, dy = start.y + x * inverse.b;
      double px = aperture.origin.x + dx * sx, py = top + dy * sy;
      if (dx >= 0 && dx < display.width && dy >= 0 && dy < display.height &&
          px >= 0 && px < sourceWidth && py >= 0 && py < sourceHeight) {
        const uint8_t *pixel = source + (size_t)py * stride + (size_t)px * 4;
        dest[0] = pixel[2];
        dest[1] = pixel[1];
        dest[2] = pixel[0];
        dest[3] = pixel[3];
      } else memset(dest, 0, 4);
    }
  }
  CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);

  *out_width = width;
  *out_height = height;
  return true;
}

LogseqHttpVideoFrame logseq_http_video_frame(void *handle, long seen_generation) {
  @autoreleasepool {
    LogseqHttpVideo *video = (__bridge LogseqHttpVideo *)handle;
    logseq_load_video_transform(video);
    if (video.transformReady && !video.seeking && !video.error) {
      CFTimeInterval now = CACurrentMediaTime();
      CMTime time = video.player.rate == 0 ? video.player.currentTime
        : [video.output itemTimeForHostTime:now];
      if (video.waitingForFrame && video.frameDeadline == 0) video.frameDeadline = now + 8;
      if (CMTIME_IS_NUMERIC(time) && [video.output hasNewPixelBufferForItemTime:time]) {
        CMTime pts = kCMTimeInvalid;
        CVPixelBufferRef buffer = [video.output copyPixelBufferForItemTime:time itemTimeForDisplay:&pts];
        if (buffer) {
          char *storage = video.storage;
          size_t capacity = video.storageSize;
          int width, height;
          bool converted = logseq_http_video_convert_pixels(buffer, video.transform,
            &storage, &capacity, &width, &height);
          video.storage = storage;
          video.storageSize = capacity;
          if (converted) {
            /* A seek can move PTS backwards. Only newly published pixels advance generation. */
            video.frame = (LogseqHttpVideoFrame){ width, height, video.frame.generation + 1,
              CMTimeGetSeconds(pts), storage };
            if (video.waitingForFrame && getenv("LOGSEQ_NATIVE_MEDIA_DEBUG")) {
              fprintf(stderr, "HTTP video frame generation=%ld pts=%.3f size=%dx%d\n",
                video.frame.generation, video.frame.pts, width, height);
            }
            video.waitingForFrame = NO;
          } else video.error = "Unable to convert the decoded video frame";
          CVPixelBufferRelease(buffer);
        }
      }
      /* At the exact end time the output may have no new sample. Keep the
         last image after waiting for a paused seek target. */
      if (video.waitingForFrame && now >= video.frameDeadline) {
        video.waitingForFrame = NO;
        if (video.frame.generation == 0) video.error = "AVPlayer produced no video frame";
      }
    }
    LogseqHttpVideoFrame frame = video.frame;
    if (video.error || video.seeking || frame.generation == seen_generation) frame.pixels = NULL;
    return frame;
  }
}

#else

typedef int logseq_http_video_macos_only;

#endif
