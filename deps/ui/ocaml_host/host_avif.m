#include <caml/mlvalues.h>
#include <caml/memory.h>
#include <caml/fail.h>
#if defined(__APPLE__)
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/threads.h>
#include <arpa/inet.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

/* Keep the original bytes intact. AVFoundation exposes AV1 samples in
   video tracks but does not expose AVIF picture and auxiliary handlers.
   Adapt those handler tags and let AVFoundation read the sample tables. */
static bool adapt_handlers(uint8_t *bytes, size_t begin, size_t end,
                           unsigned depth, unsigned *picture, unsigned *auxiliary) {
  for (size_t pos = begin; pos < end;) {
    if (end - pos < 8) return false;
    uint32_t length;
    memcpy(&length, bytes + pos, sizeof(length));
    size_t size = ntohl(length);
    size_t header = 8;
    if (size == 1) {
      if (end - pos < 16) return false;
      uint64_t long_size;
      memcpy(&long_size, bytes + pos + 8, sizeof(long_size));
      long_size = CFSwapInt64BigToHost(long_size);
      if (long_size > end - pos) return false;
      size = long_size;
      header = 16;
    } else if (size == 0) size = end - pos;
    if (size < header || size > end - pos) return false;
    const uint8_t *type = bytes + pos + 4;
    const char *parents[] = {"moov", "trak", "mdia"};
    if (depth < 3 && !memcmp(type, parents[depth], 4)) {
      if (!adapt_handlers(bytes, pos + header, pos + size, depth + 1,
                          picture, auxiliary)) return false;
    } else if (depth == 2 && !memcmp(type, "tref", 4)) {
      /* Premultiplied color is signaled by a track reference. The
         compositor below accepts straight alpha only. */
      if (size - header != 12 || memcmp(bytes + pos + header + 4, "auxl", 4))
        return false;
    } else if (depth == 3 && !memcmp(type, "hdlr", 4)) {
      if (size - header < 24) return false;
      uint8_t *handler = bytes + pos + header + 8;
      if (!memcmp(handler, "pict", 4)) {
        if (++*picture > 1) return false;
      } else if (!memcmp(handler, "auxv", 4)) {
        if (++*auxiliary > 1) return false;
      } else return false;
      memcpy(handler, "vide", 4);
    }
    pos += size;
  }
  return true;
}

@interface LogseqAvif : NSObject <AVAssetResourceLoaderDelegate>
@property(nonatomic, strong) NSData *data;
@property(nonatomic, strong) NSArray *pictures;
@property(nonatomic, strong) NSArray *masks;
@property(nonatomic, assign) VTDecompressionSessionRef colorSession;
@property(nonatomic, assign) VTDecompressionSessionRef alphaSession;
@end

@implementation LogseqAvif
- (void)closeSessions {
  if (_colorSession) {
    VTDecompressionSessionInvalidate(_colorSession);
    CFRelease(_colorSession);
    _colorSession = NULL;
  }
  if (_alphaSession) {
    VTDecompressionSessionInvalidate(_alphaSession);
    CFRelease(_alphaSession);
    _alphaSession = NULL;
  }
}

- (void)dealloc {
  [self closeSessions];
}

- (BOOL)resourceLoader:(AVAssetResourceLoader *)loader
    shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)request {
  AVAssetResourceLoadingContentInformationRequest *info = request.contentInformationRequest;
  info.contentType = @"public.mpeg-4";
  info.contentLength = self.data.length;
  info.byteRangeAccessSupported = YES;
  AVAssetResourceLoadingDataRequest *data = request.dataRequest;
  if (data) {
    int64_t offset = MAX(data.requestedOffset, data.currentOffset);
    if (offset < data.requestedOffset || offset < 0 || (uint64_t)offset > self.data.length ||
        data.requestedLength < 0 || offset - data.requestedOffset > data.requestedLength) {
      [request finishLoadingWithError:[NSError errorWithDomain:NSCocoaErrorDomain
          code:NSFileReadCorruptFileError userInfo:nil]];
      return YES;
    }
    size_t count = self.data.length - (size_t)offset;
    if (!data.requestsAllDataToEndOfResource)
      count = MIN(count, (size_t)(data.requestedLength - (offset - data.requestedOffset)));
    [data respondWithData:[self.data subdataWithRange:NSMakeRange((size_t)offset, count)]];
  }
  [request finishLoading];
  return YES;
}
@end

static bool compatible_track(AVAssetTrack *track, size_t width, size_t height, bool alpha) {
  if (track.formatDescriptions.count != 1 || !CGAffineTransformIsIdentity(track.preferredTransform))
    return false;
  CMVideoFormatDescriptionRef format = (__bridge CMVideoFormatDescriptionRef)track.formatDescriptions[0];
  CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format);
  if (CMFormatDescriptionGetMediaSubType(format) != kCMVideoCodecType_AV1 ||
      size.width != width || size.height != height) return false;
  NSDictionary *atoms = (__bridge NSDictionary *)CMFormatDescriptionGetExtension(
    format, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
  NSData *configuration = atoms[@"av1C"];
  const uint8_t *config = configuration.bytes;
  if (configuration.length < 4 || config[0] != 0x81 ||
      (config[1] >> 5) != 0 || (config[2] & 0x40)) return false;
  /* Main profile, 8-bit. The auxiliary track must be monochrome. */
  return alpha ? (config[2] & 0x10) != 0 : (config[2] & 0x1c) == 0x0c;
}

static AVAssetReaderTrackOutput *add_output(AVAssetReader *reader, AVAssetTrack *track) {
  AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:track
    outputSettings:nil];
  if (![reader canAddOutput:output]) return nil;
  output.alwaysCopiesSampleData = NO;
  [reader addOutput:output];
  return output;
}

static id next_sample(AVAssetReaderTrackOutput *output) {
  /* AVAssetReader may emit empty samples for movie edit boundaries. */
  for (unsigned i = 0; i < 8; i++) {
    CMSampleBufferRef sample = [output copyNextSampleBuffer];
    if (!sample) return nil;
    if (CMSampleBufferGetTotalSampleSize(sample) > 0) return CFBridgingRelease(sample);
    CFRelease(sample);
  }
  return nil;
}

static bool sample_matches(CMSampleBufferRef sample, double time, double delay, size_t *remaining) {
  if (!sample || CMSampleBufferGetNumSamples(sample) != 1) return false;
  size_t size = CMSampleBufferGetTotalSampleSize(sample);
  if (size > *remaining) return false;
  CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
  CMTime duration = CMSampleBufferGetDuration(sample);
  if (!CMTIME_IS_NUMERIC(pts) || !CMTIME_IS_NUMERIC(duration) ||
      fabs(CMTimeGetSeconds(pts) - time) > 0.001 ||
      fabs(CMTimeGetSeconds(duration) - delay) > 0.001) return false;
  *remaining -= size;
  return true;
}

static bool read_samples(LogseqAvif *avif, AVURLAsset *asset, AVAssetTrack *picture,
                         AVAssetTrack *alpha, NSArray<NSNumber *> *delays) {
  AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:NULL];
  AVAssetReaderTrackOutput *color = reader ? add_output(reader, picture) : nil;
  AVAssetReaderTrackOutput *mask = reader && alpha ? add_output(reader, alpha) : nil;
  if (!color || (alpha && !mask) || ![reader startReading]) return false;
  NSMutableArray *pictures = [NSMutableArray arrayWithCapacity:delays.count];
  NSMutableArray *masks = mask ? [NSMutableArray arrayWithCapacity:delays.count] : nil;
  double time = 0;
  size_t remaining = avif.data.length;
  for (NSNumber *delay in delays) {
    id pictureSample = next_sample(color);
    id alphaSample = next_sample(mask);
    if (!sample_matches((__bridge CMSampleBufferRef)pictureSample, time, delay.doubleValue, &remaining) ||
        (mask && !sample_matches((__bridge CMSampleBufferRef)alphaSample, time, delay.doubleValue, &remaining))) {
      [reader cancelReading];
      return false;
    }
    [pictures addObject:pictureSample];
    if (mask) [masks addObject:alphaSample];
    time += delay.doubleValue;
  }
  if (next_sample(color) || next_sample(mask) || reader.status != AVAssetReaderStatusCompleted) {
    [reader cancelReading];
    return false;
  }
  avif.pictures = pictures;
  avif.masks = masks;
  return true;
}

static VTDecompressionSessionRef open_session(id sample, OSType format) {
  CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription((__bridge CMSampleBufferRef)sample);
  VTDecompressionSessionRef session = NULL;
  NSDictionary *attributes = @{ (NSString *)kCVPixelBufferPixelFormatTypeKey : @(format) };
  OSStatus status = VTDecompressionSessionCreate(NULL, description, NULL,
    (__bridge CFDictionaryRef)attributes, NULL, &session);
  return status == noErr ? session : NULL;
}

static bool start_play(LogseqAvif *avif) {
  [avif closeSessions];
  avif.colorSession = open_session(avif.pictures[0], kCVPixelFormatType_32BGRA);
  if (avif.masks) avif.alphaSession = open_session(avif.masks[0], kCVPixelFormatType_OneComponent8);
  return avif.colorSession && (!avif.masks || avif.alphaSession);
}

static LogseqAvif *create_decoder(NSMutableData *data, size_t width, size_t height,
                                 NSArray<NSNumber *> *delays) {
  @autoreleasepool {
    if (@available(macOS 14.0, *)) {
      unsigned picture = 0, auxiliary = 0;
      if (!adapt_handlers(data.mutableBytes, 0, data.length, 0, &picture, &auxiliary) || picture != 1)
        return nil;
      LogseqAvif *avif = [LogseqAvif new];
      avif.data = data;
      NSString *resource = [NSString stringWithFormat:@"logseq-avif://image/%@.mp4", NSUUID.UUID.UUIDString];
      AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL URLWithString:resource]
        options:@{ AVURLAssetOverrideMIMETypeKey : @"video/mp4" }];
      [asset.resourceLoader setDelegate:avif
        queue:dispatch_queue_create("app.logseq.avif.data", DISPATCH_QUEUE_SERIAL)];
      NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
      if (tracks.count != picture + auxiliary) return nil;
      AVAssetTrack *color = nil, *alpha = nil;
      for (AVAssetTrack *track in tracks) {
        if (track.availableTrackAssociationTypes.count == 0 && !color) color = track;
        else if (track.availableTrackAssociationTypes.count == 1 &&
                 [track.availableTrackAssociationTypes[0] isEqualToString:@"auxl"] && !alpha)
          alpha = track;
        else return nil;
      }
      if (!color || (auxiliary != 0 && !alpha) || !compatible_track(color, width, height, false))
        return nil;
      if (alpha) {
        if (!compatible_track(alpha, width, height, true)) return nil;
        NSArray<AVAssetTrack *> *targets = [alpha associatedTracksOfType:@"auxl"];
        CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)alpha.formatDescriptions[0];
        NSDictionary *extensions = (__bridge NSDictionary *)CMFormatDescriptionGetExtension(
          format, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
        NSData *tag = extensions[@"auxi"];
        static const char alpha_tag[] = "\0\0\0\0urn:mpeg:mpegB:cicp:systems:auxiliary:alpha";
        if (targets.count != 1 || targets[0].trackID != color.trackID ||
            tag.length != sizeof(alpha_tag) || memcmp(tag.bytes, alpha_tag, sizeof(alpha_tag)))
          return nil;
      }
      return read_samples(avif, asset, color, alpha, delays) && start_play(avif) ? avif : nil;
    }
    return nil;
  }
}

static void destroy_decoder(value handle) {
  @autoreleasepool {
    void **payload = Data_custom_val(handle);
    LogseqAvif *avif = (__bridge_transfer LogseqAvif *)*payload;
    *payload = NULL;
    [avif closeSessions];
  }
}

static struct custom_operations avif_operations = {
  "logseq.avif.animation", destroy_decoder,
  custom_compare_default, custom_hash_default, custom_serialize_default,
  custom_deserialize_default, custom_compare_ext_default, custom_fixed_length_default
};

static bool valid_buffer(CVPixelBufferRef buffer, OSType format, size_t width, size_t height) {
  return buffer && CVPixelBufferGetPixelFormatType(buffer) == format &&
    CVPixelBufferGetWidth(buffer) == width && CVPixelBufferGetHeight(buffer) == height;
}

static CVPixelBufferRef read_pixels(VTDecompressionSessionRef session, id sample) {
  __block CVPixelBufferRef buffer = NULL;
  OSStatus status = VTDecompressionSessionDecodeFrameWithOutputHandler(session,
    (__bridge CMSampleBufferRef)sample, 0, NULL,
    ^(OSStatus error, VTDecodeInfoFlags flags, CVImageBufferRef image, CMTime pts, CMTime duration) {
      if (error == noErr && image) buffer = CVPixelBufferRetain(image);
    });
  if (status == noErr) return buffer;
  if (buffer) CVPixelBufferRelease(buffer);
  return NULL;
}

static bool decode_frame(LogseqAvif *avif, size_t index, size_t width,
                         size_t height, uint8_t *result) {
  @autoreleasepool {
    if (index >= avif.pictures.count) return false;
    CVPixelBufferRef color = read_pixels(avif.colorSession, avif.pictures[index]);
    CVPixelBufferRef mask = avif.masks ? read_pixels(avif.alphaSession, avif.masks[index]) : NULL;
    bool ok = valid_buffer(color, kCVPixelFormatType_32BGRA, width, height) &&
      (!avif.masks || valid_buffer(mask, kCVPixelFormatType_OneComponent8, width, height));
    if (ok) {
      ok = CVPixelBufferLockBaseAddress(color, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess;
      if (ok) {
        bool mask_locked = mask && CVPixelBufferLockBaseAddress(mask, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess;
        ok = !mask || mask_locked;
        if (ok) {
          const uint8_t *color_bytes = CVPixelBufferGetBaseAddress(color);
          const uint8_t *mask_bytes = mask ? CVPixelBufferGetBaseAddress(mask) : NULL;
          size_t color_stride = CVPixelBufferGetBytesPerRow(color);
          size_t mask_stride = mask ? CVPixelBufferGetBytesPerRow(mask) : 0;
          for (size_t y = 0; y < height; y++) {
            const uint8_t *source = color_bytes + y * color_stride;
            for (size_t x = 0; x < width; x++, source += 4, result += 4) {
              unsigned opacity = mask_bytes ? mask_bytes[y * mask_stride + x] : 255;
              result[0] = (source[2] * opacity + 127) / 255;
              result[1] = (source[1] * opacity + 127) / 255;
              result[2] = (source[0] * opacity + 127) / 255;
              result[3] = opacity;
            }
          }
        }
        if (mask_locked) CVPixelBufferUnlockBaseAddress(mask, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(color, kCVPixelBufferLock_ReadOnly);
      }
    }
    if (color) CVPixelBufferRelease(color);
    if (mask) CVPixelBufferRelease(mask);
    return ok;
  }
}

/* ImageIO supplies the original container's display metadata. Decline
   metadata that would require a transform or HDR handling in the video path. */
static NSArray<NSNumber *> *sequence_delays(NSData *data, size_t *width,
                                             size_t *height, size_t *plays) {
  if (@available(macOS 13.0, *)) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    NSString *key = (__bridge NSString *)kCGImagePropertyAVISDictionary;
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyProperties(source, NULL));
    NSDictionary *avif = properties[key];
    size_t frames = CGImageSourceGetCount(source);
    NSArray *frameInfo = avif[@"FrameInfo"];
    NSArray<NSNumber *> *delays = nil;
    NSNumber *count = avif[@"LoopCount"];
    if (CGImageSourceGetStatus(source) == kCGImageStatusComplete &&
        frames > 1 && frames <= 512 && frameInfo.count == frames &&
        count && count.doubleValue >= 0 && count.doubleValue <= 65536) {
      *width = [avif[@"CanvasPixelWidth"] unsignedIntegerValue];
      *height = [avif[@"CanvasPixelHeight"] unsignedIntegerValue];
      *plays = count.unsignedIntegerValue;
      NSMutableArray<NSNumber *> *result = [NSMutableArray arrayWithCapacity:frames];
      for (size_t index = 0; index < frames; index++) {
        NSDictionary *frame = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
        NSNumber *orientation = frame[(__bridge NSString *)kCGImagePropertyOrientation];
        NSNumber *depth = frame[(__bridge NSString *)kCGImagePropertyDepth];
        NSNumber *headroom = frame[@"Headroom"];
        NSDictionary *timing = frame[key];
        NSNumber *delay = timing[@"UnclampedDelayTime"] ?: timing[@"DelayTime"];
        if (!frame || (orientation && orientation.integerValue != 1) ||
            depth.integerValue != 8 || (headroom && headroom.doubleValue != 1) ||
            !delay || !isfinite(delay.doubleValue) || delay.doubleValue < 0) break;
        [result addObject:delay];
      }
      if (result.count == frames) delays = result;
    }
    CFRelease(source);
    return delays;
  }
  return nil;
}
#endif

CAMLprim value logseq_native_avif_info(value encoded_v) {
  CAMLparam1(encoded_v);
#if defined(__APPLE__)
  CAMLlocal2(result, delays_v);
  @autoreleasepool {
    size_t length = caml_string_length(encoded_v);
    if (length < 16) CAMLreturn(Val_none);
    NSMutableData *data = [NSMutableData dataWithBytes:Bytes_val(encoded_v) length:length];
    /* The caller has checked that ftyp declares avis. ImageIO only exposes
       sequence metadata when avis is the major brand. */
    memcpy((uint8_t *)data.mutableBytes + 8, "avis", 4);
    size_t width = 0, height = 0, plays = 0;
    caml_enter_blocking_section();
    NSArray<NSNumber *> *delays = sequence_delays(data, &width, &height, &plays);
    caml_leave_blocking_section();
    if (!delays || width < 1 || height < 1 || width > 2048 || height > 2048)
      CAMLreturn(Val_none);
    delays_v = caml_alloc_float_array(delays.count);
    for (size_t i = 0; i < delays.count; i++) Store_double_field(delays_v, i, delays[i].doubleValue);
    result = caml_alloc_tuple(4);
    Store_field(result, 0, Val_long(width));
    Store_field(result, 1, Val_long(height));
    Store_field(result, 2, Val_long(plays));
    Store_field(result, 3, delays_v);
    CAMLreturn(caml_alloc_some(result));
  }
#else
  CAMLreturn(Val_none);
#endif
}

CAMLprim value logseq_native_avif_open(value encoded_v, value width_v, value height_v, value delays_v) {
  CAMLparam4(encoded_v, width_v, height_v, delays_v);
#if defined(__APPLE__)
  CAMLlocal1(handle_v);
  @autoreleasepool {
    size_t length = caml_string_length(encoded_v);
    size_t width = Long_val(width_v), height = Long_val(height_v);
    handle_v = caml_alloc_custom_mem(&avif_operations, sizeof(void *), length);
    *(void **)Data_custom_val(handle_v) = NULL;
    NSMutableData *data = [NSMutableData dataWithBytes:Bytes_val(encoded_v) length:length];
    size_t count = caml_array_length(delays_v);
    NSMutableArray *delays = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; i++) [delays addObject:@(Double_field(delays_v, i))];
    caml_enter_blocking_section();
    LogseqAvif *decoder = create_decoder(data, width, height, delays);
    caml_leave_blocking_section();
    if (!decoder) CAMLreturn(Val_none);
    *(void **)Data_custom_val(handle_v) = (__bridge_retained void *)decoder;
    CAMLreturn(caml_alloc_some(handle_v));
  }
#else
  CAMLreturn(Val_none);
#endif
}

CAMLprim value logseq_native_avif_frame(value handle_v, value width_v,
                                         value height_v, value index_v) {
  CAMLparam4(handle_v, width_v, height_v, index_v);
#if defined(__APPLE__)
  CAMLlocal1(pixels_v);
  LogseqAvif *decoder = (__bridge LogseqAvif *)*(void **)Data_custom_val(handle_v);
  if (!decoder) caml_failwith("Animated AVIF decoder is closed");
  @autoreleasepool {
    size_t width = Long_val(width_v), height = Long_val(height_v);
    size_t index = Long_val(index_v);
    size_t length = width * height * 4;
    NSMutableData *pixels = [NSMutableData dataWithLength:length];
    caml_enter_blocking_section();
    bool ok = decode_frame(decoder, index, width, height, pixels.mutableBytes);
    caml_leave_blocking_section();
    if (ok) pixels_v = caml_alloc_initialized_string(length, pixels.bytes);
    if (ok) CAMLreturn(pixels_v);
  }
#endif
  caml_failwith("Cannot decode animated AVIF frame");
}

CAMLprim value logseq_native_avif_close(value handle_v) {
#if defined(__APPLE__)
  destroy_decoder(handle_v);
#else
  (void)handle_v;
#endif
  return Val_unit;
}
