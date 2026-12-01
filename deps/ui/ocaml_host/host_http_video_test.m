#import <Foundation/Foundation.h>

#include "host_http_video.h"
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

int main(void) {
  @autoreleasepool {
    /* The two middle columns are the clean aperture. Their pixels are twice
       as wide as they are tall. Storage is BGRA, the expectation is RGBA. */
    uint8_t padded[] = {
      0,0,0,255, 0,0,255,255, 0,255,0,255, 0,0,0,255,
      0,0,0,255, 255,0,0,255, 0,255,255,255, 0,0,0,255,
    };
    CVPixelBufferRef buffer = NULL;
    CVReturn result = CVPixelBufferCreateWithBytes(NULL, 4, 2, kCVPixelFormatType_32BGRA,
      padded, 16, NULL, NULL, NULL, &buffer);
    assert(result == kCVReturnSuccess);
    CVBufferSetAttachment(buffer, kCVImageBufferCleanApertureKey, (__bridge CFDictionaryRef)@{
      (id)kCVImageBufferCleanApertureWidthKey: @2,
      (id)kCVImageBufferCleanApertureHeightKey: @2,
      (id)kCVImageBufferCleanApertureHorizontalOffsetKey: @0,
      (id)kCVImageBufferCleanApertureVerticalOffsetKey: @0,
    }, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferPixelAspectRatioKey, (__bridge CFDictionaryRef)@{
      (id)kCVImageBufferPixelAspectRatioHorizontalSpacingKey: @2,
      (id)kCVImageBufferPixelAspectRatioVerticalSpacingKey: @1,
    }, kCVAttachmentMode_ShouldPropagate);

    char *pixels = NULL;
    size_t capacity = 0;
    int width, height;
    CGAffineTransform orientation = CGAffineTransformMake(0, 1, -1, 0, 5, 9);
    bool converted = logseq_http_video_convert_pixels(buffer, orientation, &pixels, &capacity,
      &width, &height);
    assert(converted);
    assert(width == 2 && height == 4);
    uint8_t expected[] = {
      0,0,255,255, 255,0,0,255,
      0,0,255,255, 255,0,0,255,
      255,255,0,255, 0,255,0,255,
      255,255,0,255, 0,255,0,255,
    };
    assert(memcmp(pixels, expected, sizeof(expected)) == 0);
    free(pixels);
    CVPixelBufferRelease(buffer);
  }
}
