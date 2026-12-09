#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <string.h>
#include <stdlib.h>

#if defined(__APPLE__)
#include <CoreGraphics/CoreGraphics.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreText/CoreText.h>

typedef struct {
  CGContextRef pdf;
  double width;
  double height;
  int in_page;
  int closed;
} pdf_export_ctx;

#define Pdf_ctx_val(v) (*(pdf_export_ctx **)Data_custom_val(v))

static void pdf_export_finalize(value v) {
  pdf_export_ctx *ctx = Pdf_ctx_val(v);
  if (ctx) {
    if (ctx->pdf) {
      if (ctx->in_page) CGPDFContextEndPage(ctx->pdf);
      if (!ctx->closed) CGPDFContextClose(ctx->pdf);
      CFRelease(ctx->pdf);
    }
    free(ctx);
  }
}

static struct custom_operations pdf_export_ops = {
  "logseq_pdf_export_ctx",
  pdf_export_finalize,
  custom_compare_default,
  custom_hash_default,
  custom_serialize_default,
  custom_deserialize_default,
  custom_compare_ext_default,
  custom_fixed_length_default
};

static pdf_export_ctx *pdf_live(value v) {
  pdf_export_ctx *ctx = Pdf_ctx_val(v);
  if (!ctx || !ctx->pdf || ctx->closed)
    caml_failwith("PDF export context is closed");
  return ctx;
}

CAMLprim value logseq_pdf_export_create(value vpath, value vwidth, value vheight) {
  CAMLparam3(vpath, vwidth, vheight);
  CAMLlocal1(vout);
  CFStringRef path = CFStringCreateWithBytes(NULL, (const UInt8 *)String_val(vpath),
      (CFIndex)caml_string_length(vpath), kCFStringEncodingUTF8, false);
  if (!path) caml_failwith("PDF export path is not valid UTF-8");
  CFURLRef url = CFURLCreateWithFileSystemPath(NULL, path, kCFURLPOSIXPathStyle, false);
  CFRelease(path);
  if (!url) caml_failwith("Could not create PDF export URL");
  CGRect media = CGRectMake(0, 0, Double_val(vwidth), Double_val(vheight));
  CGContextRef pdf = CGPDFContextCreateWithURL(url, &media, NULL);
  CFRelease(url);
  if (!pdf) caml_failwith("Could not create PDF export context");

  pdf_export_ctx *ctx = (pdf_export_ctx *)malloc(sizeof(pdf_export_ctx));
  if (!ctx) {
    CFRelease(pdf);
    caml_raise_out_of_memory();
  }
  ctx->pdf = pdf;
  ctx->width = Double_val(vwidth);
  ctx->height = Double_val(vheight);
  ctx->in_page = 0;
  ctx->closed = 0;
  vout = caml_alloc_custom(&pdf_export_ops, sizeof(pdf_export_ctx *), 1, 16);
  Pdf_ctx_val(vout) = ctx;
  CAMLreturn(vout);
}

CAMLprim value logseq_pdf_export_begin_page(value vctx) {
  CAMLparam1(vctx);
  pdf_export_ctx *ctx = pdf_live(vctx);
  if (ctx->in_page) caml_failwith("PDF export page already open");
  CGPDFContextBeginPage(ctx->pdf, NULL);
  ctx->in_page = 1;
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_pdf_export_end_page(value vctx) {
  CAMLparam1(vctx);
  pdf_export_ctx *ctx = pdf_live(vctx);
  if (!ctx->in_page) caml_failwith("PDF export page is not open");
  CGPDFContextEndPage(ctx->pdf);
  ctx->in_page = 0;
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_pdf_export_close(value vctx) {
  CAMLparam1(vctx);
  pdf_export_ctx *ctx = Pdf_ctx_val(vctx);
  if (!ctx || !ctx->pdf) CAMLreturn(Val_unit);
  if (ctx->in_page) {
    CGPDFContextEndPage(ctx->pdf);
    ctx->in_page = 0;
  }
  if (!ctx->closed) {
    CGPDFContextClose(ctx->pdf);
    ctx->closed = 1;
  }
  CFRelease(ctx->pdf);
  ctx->pdf = NULL;
  CAMLreturn(Val_unit);
}

static CGPathRef pdf_path(pdf_export_ctx *ctx, double x, double y, double w, double h, double radius) {
  CGRect rect = CGRectMake(x, ctx->height - y - h, w, h);
  if (w <= 0 || h <= 0) return NULL;
  if (radius > 0.5)
    return CGPathCreateWithRoundedRect(rect, radius, radius, NULL);
  return CGPathCreateWithRect(rect, NULL);
}

static void pdf_set_rgb_fill(CGContextRef pdf, double r, double g, double b, double a) {
  CGContextSetRGBFillColor(pdf, r / 255.0, g / 255.0, b / 255.0, a / 255.0);
}

static void pdf_set_rgb_stroke(CGContextRef pdf, double r, double g, double b, double a) {
  CGContextSetRGBStrokeColor(pdf, r / 255.0, g / 255.0, b / 255.0, a / 255.0);
}

/* Float array groups of 14:
   x y w h radius fill-r fill-g fill-b fill-a stroke-r stroke-g stroke-b stroke-a stroke-width. */
CAMLprim value logseq_pdf_export_fill_boxes(value vctx, value vparts) {
  CAMLparam2(vctx, vparts);
  pdf_export_ctx *ctx = pdf_live(vctx);
  if (!ctx->in_page) caml_failwith("PDF export fill outside a page");
  mlsize_t len = Wosize_val(vparts);
  if (len % 14) caml_invalid_argument("PDF fill box payload length");
  for (mlsize_t i = 0; i + 13 < len; i += 14) {
    double x = Double_field(vparts, i);
    double y = Double_field(vparts, i + 1);
    double w = Double_field(vparts, i + 2);
    double h = Double_field(vparts, i + 3);
    double radius = Double_field(vparts, i + 4);
    double fa = Double_field(vparts, i + 8);
    double sa = Double_field(vparts, i + 12);
    double sw = Double_field(vparts, i + 13);
    CGPathRef path = pdf_path(ctx, x, y, w, h, radius);
    if (!path) continue;
    /* Begin explicitly so independent scene fills never accumulate and
       repeatedly repaint earlier geometry. */
    CGContextBeginPath(ctx->pdf);
    CGContextAddPath(ctx->pdf, path);
    if (fa > 0.) {
      pdf_set_rgb_fill(ctx->pdf, Double_field(vparts, i + 5), Double_field(vparts, i + 6),
                       Double_field(vparts, i + 7), fa);
      if (sa > 0. && sw > 0.) {
        pdf_set_rgb_stroke(ctx->pdf, Double_field(vparts, i + 9), Double_field(vparts, i + 10),
                           Double_field(vparts, i + 11), sa);
        CGContextSetLineWidth(ctx->pdf, sw);
        CGContextDrawPath(ctx->pdf, kCGPathFillStroke);
      } else {
        CGContextDrawPath(ctx->pdf, kCGPathFill);
      }
    } else if (sa > 0. && sw > 0.) {
      pdf_set_rgb_stroke(ctx->pdf, Double_field(vparts, i + 9), Double_field(vparts, i + 10),
                         Double_field(vparts, i + 11), sa);
      CGContextSetLineWidth(ctx->pdf, sw);
      CGContextDrawPath(ctx->pdf, kCGPathStroke);
    }
    CGPathRelease(path);
  }
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_pdf_export_push_clip(value vctx, value vparts) {
  CAMLparam2(vctx, vparts);
  pdf_export_ctx *ctx = pdf_live(vctx);
  if (!ctx->in_page) caml_failwith("PDF export clip outside a page");
  if (Wosize_val(vparts) != 5) caml_invalid_argument("PDF clip payload length");
  double x = Double_field(vparts, 0), y = Double_field(vparts, 1);
  double w = Double_field(vparts, 2), h = Double_field(vparts, 3);
  double radius = Double_field(vparts, 4);
  CGPathRef path = pdf_path(ctx, x, y, w, h, radius);
  CGContextSaveGState(ctx->pdf);
  if (path) {
    CGContextBeginPath(ctx->pdf);
    CGContextAddPath(ctx->pdf, path);
    CGContextClip(ctx->pdf);
    CGPathRelease(path);
  } else {
    CGContextClipToRect(ctx->pdf, CGRectZero);
  }
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_pdf_export_pop_clip(value vctx) {
  CAMLparam1(vctx);
  pdf_export_ctx *ctx = pdf_live(vctx);
  if (!ctx->in_page) caml_failwith("PDF export clip outside a page");
  CGContextRestoreGState(ctx->pdf);
  CAMLreturn(Val_unit);
}

/* Geometry: x y w h source-x source-y source-w source-h opacity grayscale. */
CAMLprim value logseq_pdf_export_draw_image(value vctx, value vgeom, value vpixels,
                                            value vwidth, value vheight) {
  CAMLparam5(vctx, vgeom, vpixels, vwidth, vheight);
  pdf_export_ctx *ctx = pdf_live(vctx);
  if (!ctx->in_page) caml_failwith("PDF export image outside a page");
  if (Wosize_val(vgeom) != 10) caml_invalid_argument("PDF image geometry payload length");
  int iw = Int_val(vwidth), ih = Int_val(vheight);
  mlsize_t need = (mlsize_t)iw * (mlsize_t)ih * 4;
  if (iw <= 0 || ih <= 0 || caml_string_length(vpixels) < need)
    caml_invalid_argument("PDF image pixel payload length");

  CFDataRef data = CFDataCreate(NULL, (const UInt8 *)Bytes_val(vpixels), (CFIndex)need);
  if (!data) caml_raise_out_of_memory();
  CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
  CFRelease(data);
  CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
  CGBitmapInfo info = kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big;
  CGImageRef image = CGImageCreate((size_t)iw, (size_t)ih, 8, 32, (size_t)iw * 4,
      space, info, provider, NULL, false, kCGRenderingIntentDefault);
  CGDataProviderRelease(provider);
  CGColorSpaceRelease(space);
  if (image) {
    double sx = Double_field(vgeom, 4), sy = Double_field(vgeom, 5);
    double sw = Double_field(vgeom, 6), sh = Double_field(vgeom, 7);
    CGImageRef drawn = image;
    if (sw > 0. && sh > 0. && ((int)sx != 0 || (int)sy != 0 || (int)sw != iw || (int)sh != ih)) {
      drawn = CGImageCreateWithImageInRect(image, CGRectMake(sx, sy, sw, sh));
    } else {
      CGImageRetain(drawn);
    }
    double x = Double_field(vgeom, 0), y = Double_field(vgeom, 1);
    double w = Double_field(vgeom, 2), h = Double_field(vgeom, 3);
    double opacity = Double_field(vgeom, 8);
    CGContextSaveGState(ctx->pdf);
    CGContextSetAlpha(ctx->pdf, opacity);
    /* Export geometry is top-left based, while the PDF context is
       bottom-left based. Place the destination rectangle directly in PDF
       space; CGImageDrawing already maps the first bitmap row to the top
       of that rectangle. An extra vertical flip mirrors every image. */
    CGContextDrawImage(ctx->pdf, CGRectMake(x, ctx->height - y - h, w, h), drawn);
    CGContextRestoreGState(ctx->pdf);
    CGImageRelease(drawn);
    CGImageRelease(image);
  }
  CAMLreturn(Val_unit);
}

/* Geometry: x baseline-y red green blue alpha (0..255) font-scale. The font value is a
   macOS Lui_text font custom block wrapping a CTFontRef. CoreText subsetting
   is emitted by the PDF context, keeping the text searchable/selectable. */
CAMLprim value logseq_pdf_export_draw_text(value vctx, value vgeom, value vfont, value vtext) {
  CAMLparam4(vctx, vgeom, vfont, vtext);
  pdf_export_ctx *ctx = pdf_live(vctx);
  if (!ctx->in_page) caml_failwith("PDF export text outside a page");
  if (Wosize_val(vgeom) != 7) caml_invalid_argument("PDF text geometry payload length");
  mlsize_t text_len = caml_string_length(vtext);
  if (text_len == 0) CAMLreturn(Val_unit);

  CTFontRef font = *(CTFontRef *)Data_custom_val(vfont);
  double font_scale = Double_field(vgeom, 6);
  CTFontRef scaled_font = NULL;
  if (font_scale != 1.0) {
    scaled_font = CTFontCreateCopyWithAttributes(font, CTFontGetSize(font) * font_scale, NULL, NULL);
    if (scaled_font) font = scaled_font;
  }
  CFStringRef text = CFStringCreateWithBytes(NULL, (const UInt8 *)String_val(vtext),
      (CFIndex)text_len, kCFStringEncodingUTF8, false);
  if (!text) CAMLreturn(Val_unit);
  CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
  CGFloat rgba[] = {
    (CGFloat)(Double_field(vgeom, 2) / 255.0),
    (CGFloat)(Double_field(vgeom, 3) / 255.0),
    (CGFloat)(Double_field(vgeom, 4) / 255.0),
    (CGFloat)(Double_field(vgeom, 5) / 255.0)
  };
  CGColorRef color = CGColorCreate(space, rgba);
  CGColorSpaceRelease(space);
  const void *keys[] = { kCTFontAttributeName, kCTForegroundColorAttributeName };
  const void *values[] = { font, color };
  CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, values, 2,
      &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFAttributedStringRef attributed = CFAttributedStringCreate(NULL, text, attrs);
  CFRelease(attrs);
  CFRelease(color);
  CFRelease(text);
  if (attributed) {
    CTLineRef line = CTLineCreateWithAttributedString(attributed);
    CFRelease(attributed);
    if (line) {
      CGContextSetTextMatrix(ctx->pdf, CGAffineTransformIdentity);
      CGContextSetTextPosition(ctx->pdf, Double_field(vgeom, 0),
                               ctx->height - Double_field(vgeom, 1));
      CTLineDraw(line, ctx->pdf);
      CFRelease(line);
    }
  }
  if (scaled_font) CFRelease(scaled_font);
  CAMLreturn(Val_unit);
}

static CFURLRef pdf_file_url(value vpath) {
  CFStringRef path = CFStringCreateWithBytes(NULL, (const UInt8 *)String_val(vpath),
      (CFIndex)caml_string_length(vpath), kCFStringEncodingUTF8, false);
  if (!path) return NULL;
  CFURLRef url = CFURLCreateWithFileSystemPath(NULL, path, kCFURLPOSIXPathStyle, false);
  CFRelease(path);
  return url;
}

/* Concatenate same-page-size PDFs produced by this exporter. CoreGraphics
   draws each source page into the destination context as PDF content rather
   than flattening it to a bitmap. */
CAMLprim value logseq_pdf_export_merge_files(value vpaths, value voutpath) {
  CAMLparam2(vpaths, voutpath);
  size_t count = (size_t)Wosize_val(vpaths);
  int wrote = 0;
  CGRect first_media = CGRectZero;
  int have_media = 0;

  for (size_t i = 0; i < count && !have_media; i++) {
    CFURLRef url = pdf_file_url(Field(vpaths, i));
    if (!url) continue;
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL(url);
    CFRelease(url);
    if (!doc) continue;
    CGPDFPageRef page = CGPDFDocumentGetPage(doc, 1);
    if (page) {
      first_media = CGPDFPageGetBoxRect(page, kCGPDFMediaBox);
      have_media = 1;
    }
    CGPDFDocumentRelease(doc);
  }
  if (!have_media) CAMLreturn(Val_false);

  CFURLRef outurl = pdf_file_url(voutpath);
  if (!outurl) CAMLreturn(Val_false);
  CGContextRef out = CGPDFContextCreateWithURL(outurl, &first_media, NULL);
  CFRelease(outurl);
  if (!out) CAMLreturn(Val_false);

  for (size_t i = 0; i < count; i++) {
    CFURLRef url = pdf_file_url(Field(vpaths, i));
    if (!url) continue;
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL(url);
    CFRelease(url);
    if (!doc) continue;
    size_t pages = CGPDFDocumentGetNumberOfPages(doc);
    for (size_t p = 1; p <= pages; p++) {
      CGPDFPageRef page = CGPDFDocumentGetPage(doc, p);
      if (!page) continue;
      CGPDFContextBeginPage(out, NULL);
      CGContextDrawPDFPage(out, page);
      CGPDFContextEndPage(out);
      wrote = 1;
    }
    CGPDFDocumentRelease(doc);
  }
  CGPDFContextClose(out);
  CFRelease(out);
  CAMLreturn(Val_bool(wrote));
}

#else

CAMLprim value logseq_pdf_export_create(value vpath, value vwidth, value vheight) {
  (void)vpath; (void)vwidth; (void)vheight;
  caml_failwith("PDF export requires macOS CoreGraphics");
  return Val_unit;
}

CAMLprim value logseq_pdf_export_begin_page(value vctx) {
  (void)vctx; caml_failwith("PDF export requires macOS CoreGraphics"); return Val_unit;
}
CAMLprim value logseq_pdf_export_end_page(value vctx) {
  (void)vctx; caml_failwith("PDF export requires macOS CoreGraphics"); return Val_unit;
}
CAMLprim value logseq_pdf_export_close(value vctx) {
  (void)vctx; caml_failwith("PDF export requires macOS CoreGraphics"); return Val_unit;
}
CAMLprim value logseq_pdf_export_fill_boxes(value vctx, value vparts) {
  (void)vctx; (void)vparts; caml_failwith("PDF export requires macOS CoreGraphics"); return Val_unit;
}
CAMLprim value logseq_pdf_export_push_clip(value vctx, value vparts) {
  (void)vctx; (void)vparts; caml_failwith("PDF export requires macOS CoreGraphics"); return Val_unit;
}
CAMLprim value logseq_pdf_export_pop_clip(value vctx) {
  (void)vctx; caml_failwith("PDF export requires macOS CoreGraphics"); return Val_unit;
}
CAMLprim value logseq_pdf_export_draw_image(value vctx, value vgeom, value vpixels,
                                            value vwidth, value vheight) {
  (void)vctx; (void)vgeom; (void)vpixels; (void)vwidth; (void)vheight;
  caml_failwith("PDF export requires macOS CoreGraphics"); return Val_unit;
}
CAMLprim value logseq_pdf_export_draw_text(value vctx, value vgeom, value vfont, value vtext) {
  (void)vctx; (void)vgeom; (void)vfont; (void)vtext;
  caml_failwith("PDF export requires macOS CoreGraphics"); return Val_unit;
}
CAMLprim value logseq_pdf_export_merge_files(value vpaths, value voutpath) {
  (void)vpaths; (void)voutpath;
  caml_failwith("PDF export requires macOS CoreGraphics"); return Val_unit;
}

#endif
