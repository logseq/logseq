#ifndef LOGSEQ_HOST_HTTP_VIDEO_H
#define LOGSEQ_HOST_HTTP_VIDEO_H

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>
#include <stdbool.h>

/* Owned by the SDL thread. The player pointer is borrowed from the video. */
void *logseq_http_video_open(CFURLRef url);
void *logseq_http_video_player(void *video);
void logseq_http_video_close(void *video);
void logseq_http_video_seek(void *video, double seconds);
bool logseq_http_video_pending(void *video);
const char *logseq_http_video_error(void *video);

typedef struct {
  int width;
  int height;
  long generation;
  double pts;
  const char *pixels;
} LogseqHttpVideoFrame;

LogseqHttpVideoFrame logseq_http_video_frame(void *video, long seen_generation);

/* Writes tightly packed top-down RGBA into caller-owned reusable storage. */
bool logseq_http_video_convert_pixels(CVPixelBufferRef buffer, CGAffineTransform transform,
  char **storage, size_t *capacity, int *out_width, int *out_height);

#endif
