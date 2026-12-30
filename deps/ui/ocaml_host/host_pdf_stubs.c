#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/callback.h>
#include <caml/memory.h>
#include <caml/intext.h>
#include <caml/fail.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <stdint.h>

typedef struct { double x; double y; } host_point_t;

#if defined(__APPLE__)
#include <objc/objc.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreFoundation/CoreFoundation.h>
#include <ImageIO/ImageIO.h>
#include <dlfcn.h>
#include <float.h>
#include <pthread.h>

typedef struct { double width; double height; } host_size_t;
typedef struct { host_point_t origin; host_size_t size; } host_rect_t;

static pthread_once_t pdfkit_once = PTHREAD_ONCE_INIT;
static Class pdf_document_class;

static void load_pdfkit(void) {
  /* Keep PDFKit loaded for the lifetime of its Objective-C classes. */
  if (dlopen("/System/Library/Frameworks/PDFKit.framework/Versions/A/PDFKit",
             RTLD_LAZY | RTLD_LOCAL))
    pdf_document_class = objc_getClass("PDFDocument");
}

static id pdf_class(const char *name) { return (id)objc_getClass(name); }
static SEL pdf_sel(const char *name) { return sel_registerName(name); }
static id pdf_id0(id obj, const char *name) {
  return ((id (*)(id, SEL))objc_msgSend)(obj, pdf_sel(name));
}
static unsigned long pdf_ulong0(id obj, const char *name) {
  return ((unsigned long (*)(id, SEL))objc_msgSend)(obj, pdf_sel(name));
}
static host_rect_t pdf_rect1long(id obj, const char *name, long arg) {
#if defined(__x86_64__)
  return ((host_rect_t (*)(id, SEL, long))objc_msgSend_stret)(obj, pdf_sel(name), arg);
#else
  return ((host_rect_t (*)(id, SEL, long))objc_msgSend)(obj, pdf_sel(name), arg);
#endif
}
static host_rect_t pdf_rect1id(id obj, const char *name, id arg) {
#if defined(__x86_64__)
  return ((host_rect_t (*)(id, SEL, id))objc_msgSend_stret)(obj, pdf_sel(name), arg);
#else
  return ((host_rect_t (*)(id, SEL, id))objc_msgSend)(obj, pdf_sel(name), arg);
#endif
}

typedef struct { CGSize size; CGAffineTransform transform; } pdfkit_display;

static pdfkit_display pdfkit_page_display(id page) {
  host_rect_t crop = pdf_rect1long(page, "boundsForBox:", 1);
#if defined(__x86_64__)
  CGAffineTransform transform = ((CGAffineTransform (*)(id, SEL, long))objc_msgSend_stret)(
      page, pdf_sel("transformForBox:"), 1);
#else
  CGAffineTransform transform = ((CGAffineTransform (*)(id, SEL, long))objc_msgSend)(
      page, pdf_sel("transformForBox:"), 1);
#endif
  CGRect bounds = CGRectMake(crop.origin.x, crop.origin.y, crop.size.width, crop.size.height);
  return (pdfkit_display){CGRectApplyAffineTransform(bounds, transform).size, transform};
}

static host_point_t pdfkit_page_point(pdfkit_display display, host_point_t point) {
  /* The viewer uses top-left coordinates in the rotated crop. */
  CGPoint viewport = CGPointMake(point.x * display.size.width, (1 - point.y) * display.size.height);
  CGPoint page = CGPointApplyAffineTransform(viewport, CGAffineTransformInvert(display.transform));
  return (host_point_t){page.x, page.y};
}

static CGRect pdfkit_display_rect(pdfkit_display display, host_rect_t rect) {
  return CGRectApplyAffineTransform(
      CGRectMake(rect.origin.x, rect.origin.y, rect.size.width, rect.size.height),
      display.transform);
}
static id pdf_string(const char *utf8) {
  return ((id (*)(id, SEL, const char *))objc_msgSend)(
      pdf_class("NSString"), pdf_sel("stringWithUTF8String:"), utf8);
}
static const char *pdf_utf8(id s) {
  if (!s) return "";
  const char *utf8 = ((const char *(*)(id, SEL))objc_msgSend)(s, pdf_sel("UTF8String"));
  if (utf8) return utf8;

  /* PDFKit preserves unpaired surrogates from malformed ToUnicode maps. */
  CFMutableStringRef repaired = CFStringCreateMutableCopy(NULL, 0, (CFStringRef)s);
  if (!repaired) caml_raise_out_of_memory();
  pdf_id0((id)repaired, "autorelease");
  CFIndex length = CFStringGetLength(repaired);
  for (CFIndex i = 0; i < length; i++) {
    UniChar u = CFStringGetCharacterAtIndex(repaired, i);
    if (CFStringIsSurrogateHighCharacter(u) && i + 1 < length &&
        CFStringIsSurrogateLowCharacter(CFStringGetCharacterAtIndex(repaired, i + 1))) {
      i++;
    } else if (CFStringIsSurrogateHighCharacter(u) || CFStringIsSurrogateLowCharacter(u)) {
      CFStringReplace(repaired, CFRangeMake(i, 1), CFSTR("\uFFFD"));
    }
  }
  utf8 = ((const char *(*)(id, SEL))objc_msgSend)((id)repaired, pdf_sel("UTF8String"));
  if (!utf8) caml_failwith("Cannot encode PDF text as UTF-8");
  return utf8;
}
static id pdf_document(const char *path) {
  id url = ((id (*)(id, SEL, id))objc_msgSend)(
      pdf_class("NSURL"), pdf_sel("fileURLWithPath:"), pdf_string(path));
  if (!url) return nil;
  id doc = pdf_id0((id)pdf_document_class, "alloc");
  return ((id (*)(id, SEL, id))objc_msgSend)(doc, pdf_sel("initWithURL:"), url);
}
static id pdf_page(id doc, long page_index) {
  return ((id (*)(id, SEL, unsigned long))objc_msgSend)(
      doc, pdf_sel("pageAtIndex:"), (unsigned long)page_index);
}
static void pdf_autorelease_pool_open(id *pool) {
  *pool = ((id (*)(id, SEL))objc_msgSend)(pdf_class("NSAutoreleasePool"), pdf_sel("new"));
}
static void pdf_autorelease_pool_close(id pool) {
  if (pool) pdf_id0(pool, "drain");
}
#endif

#if !defined(__APPLE__)
#if defined(_WIN32)
#include <windows.h>
#else
#include <dlfcn.h>
#endif
#if defined(__linux__)
#include <limits.h>
#include <unistd.h>
#endif

typedef struct { float left; float top; float right; float bottom; } pdfium_rectf;

typedef struct {
  void *handle;
  void (*init)(void);
  void *(*load_document)(const char *, const char *);
  unsigned long (*last_error)(void);
  void (*close_document)(void *);
  int (*page_count)(void *);
  int (*page_size)(void *, int, double *, double *);
  void *(*load_page)(void *, int);
  void (*close_page)(void *);
  int (*page_bounds)(void *, pdfium_rectf *);
  int (*get_rotation)(void *);
  void (*set_rotation)(void *, int);
  void *(*bitmap_create)(int, int, int, void *, int);
  void (*bitmap_fill)(void *, int, int, int, int, unsigned long);
  void (*render)(void *, void *, int, int, int, int, int, int);
  void *(*bitmap_buffer)(void *);
  void (*bitmap_destroy)(void *);
  void *(*text_load)(void *);
  void (*text_close)(void *);
  int (*text_count)(void *);
  unsigned int (*text_unicode)(void *, int);
  int (*text_is_hyphen)(void *, int);
  int (*text_loose_char_box)(void *, int, pdfium_rectf *);
  int (*page_to_device)(void *, int, int, int, int, int, double, double, int *, int *);
  int (*device_to_page)(void *, int, int, int, int, int, int, int, double *, double *);
  void *(*find_start)(void *, const unsigned short *, unsigned long, int);
  int (*find_next)(void *);
  int (*find_index)(void *);
  int (*find_count)(void *);
  void (*find_close)(void *);
  int (*text_count_rects)(void *, int, int);
  int (*text_get_rect)(void *, int, double *, double *, double *, double *);
  void *(*bookmark_first)(void *, void *);
  void *(*bookmark_next)(void *, void *);
  unsigned long (*bookmark_title)(void *, void *, unsigned long);
  void *(*bookmark_dest)(void *, void *);
  void *(*bookmark_action)(void *);
  unsigned long (*action_type)(void *);
  void *(*action_dest)(void *, void *);
  int (*dest_page)(void *, void *);
  int (*dest_location)(void *, int *, int *, int *, float *, float *, float *);
  int (*file_version)(void *, int *);
  unsigned long (*meta_text)(void *, const char *, void *, unsigned long);
  unsigned long (*catalog_language)(void *, unsigned short *, unsigned long);
} pdfium_api;

static pdfium_api pdfium;
static int pdfium_state = 0;

static void *pdfium_sym(void *handle, const char *name) {
#if defined(_WIN32)
  return (void *)GetProcAddress((HMODULE)handle, name);
#else
  return dlsym(handle, name);
#endif
}

#if defined(__linux__)
/* Release packages ship PDFium at <package>/lib next to <package>/bin. */
static void *pdfium_open_bundled(void) {
  char path[PATH_MAX];
  ssize_t n = readlink("/proc/self/exe", path, sizeof(path) - 1);
  if (n <= 0) return NULL;
  path[n] = 0;
  char *slash = strrchr(path, '/');
  if (!slash) return NULL;
  *slash = 0;
  const char *suffix = "/../lib/libpdfium.so";
  if (strlen(path) + strlen(suffix) >= sizeof(path)) return NULL;
  strcat(path, suffix);
  return dlopen(path, RTLD_NOW | RTLD_LOCAL);
}
#endif

static int pdfium_load(void) {
  if (pdfium_state) return pdfium_state > 0;
  void *h = NULL;
#if defined(_WIN32)
  /* Wide APIs keep non-ASCII override paths intact. The bundled fallback
     resolves next to the executable or in System32, never the CWD or PATH. */
  const wchar_t *custom = _wgetenv(L"PDFIUM_LIBRARY");
  if (custom && *custom) h = (void *)LoadLibraryW(custom);
  else h = (void *)LoadLibraryExW(L"pdfium.dll", NULL, LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
#else
  const char *custom = getenv("PDFIUM_LIBRARY");
  if (custom && *custom) h = dlopen(custom, RTLD_NOW | RTLD_LOCAL);
  else {
#if defined(__linux__)
    h = pdfium_open_bundled();
#endif
    if (!h) h = dlopen("libpdfium.so", RTLD_NOW | RTLD_LOCAL);
  }
#endif
  if (!h) { pdfium_state = -1; return 0; }
#define PDFIUM_OPTIONAL(field, symbol) \
  (*(void **)(&pdfium.field) = pdfium_sym(h, symbol))
#define PDFIUM_SYM(field, symbol) \
  do { \
    PDFIUM_OPTIONAL(field, symbol); \
    if (!pdfium.field) { pdfium_state = -1; return 0; } \
  } while (0)
  memset(&pdfium, 0, sizeof(pdfium));
  pdfium.handle = h;
  PDFIUM_SYM(init, "FPDF_InitLibrary");
  PDFIUM_SYM(load_document, "FPDF_LoadDocument");
  PDFIUM_SYM(last_error, "FPDF_GetLastError");
  PDFIUM_SYM(close_document, "FPDF_CloseDocument");
  PDFIUM_SYM(page_count, "FPDF_GetPageCount");
  PDFIUM_SYM(page_size, "FPDF_GetPageSizeByIndex");
  PDFIUM_SYM(load_page, "FPDF_LoadPage");
  PDFIUM_SYM(close_page, "FPDF_ClosePage");
  PDFIUM_SYM(page_bounds, "FPDF_GetPageBoundingBox");
  PDFIUM_SYM(get_rotation, "FPDFPage_GetRotation");
  PDFIUM_SYM(set_rotation, "FPDFPage_SetRotation");
  PDFIUM_SYM(bitmap_create, "FPDFBitmap_CreateEx");
  PDFIUM_SYM(bitmap_fill, "FPDFBitmap_FillRect");
  PDFIUM_SYM(render, "FPDF_RenderPageBitmap");
  PDFIUM_SYM(bitmap_buffer, "FPDFBitmap_GetBuffer");
  PDFIUM_SYM(bitmap_destroy, "FPDFBitmap_Destroy");
  PDFIUM_SYM(text_load, "FPDFText_LoadPage");
  PDFIUM_SYM(text_close, "FPDFText_ClosePage");
  PDFIUM_SYM(text_count, "FPDFText_CountChars");
  PDFIUM_SYM(text_unicode, "FPDFText_GetUnicode");
  PDFIUM_OPTIONAL(text_is_hyphen, "FPDFText_IsHyphen");
  PDFIUM_SYM(text_loose_char_box, "FPDFText_GetLooseCharBox");
  PDFIUM_SYM(page_to_device, "FPDF_PageToDevice");
  PDFIUM_SYM(device_to_page, "FPDF_DeviceToPage");
  PDFIUM_SYM(find_start, "FPDFText_FindStart");
  PDFIUM_SYM(find_next, "FPDFText_FindNext");
  PDFIUM_SYM(find_index, "FPDFText_GetSchResultIndex");
  PDFIUM_SYM(find_count, "FPDFText_GetSchCount");
  PDFIUM_SYM(find_close, "FPDFText_FindClose");
  PDFIUM_SYM(text_count_rects, "FPDFText_CountRects");
  PDFIUM_SYM(text_get_rect, "FPDFText_GetRect");
  PDFIUM_SYM(bookmark_first, "FPDFBookmark_GetFirstChild");
  PDFIUM_SYM(bookmark_next, "FPDFBookmark_GetNextSibling");
  PDFIUM_SYM(bookmark_title, "FPDFBookmark_GetTitle");
  PDFIUM_SYM(bookmark_dest, "FPDFBookmark_GetDest");
  PDFIUM_SYM(bookmark_action, "FPDFBookmark_GetAction");
  PDFIUM_SYM(action_type, "FPDFAction_GetType");
  PDFIUM_SYM(action_dest, "FPDFAction_GetDest");
  PDFIUM_SYM(dest_page, "FPDFDest_GetDestPageIndex");
  PDFIUM_SYM(dest_location, "FPDFDest_GetLocationInPage");
  PDFIUM_OPTIONAL(file_version, "FPDF_GetFileVersion");
  PDFIUM_OPTIONAL(meta_text, "FPDF_GetMetaText");
  PDFIUM_OPTIONAL(catalog_language, "FPDFCatalog_GetLanguage");
#undef PDFIUM_SYM
#undef PDFIUM_OPTIONAL
  pdfium.init();
  pdfium_state = 1;
  return 1;
}

static void pdfium_utf8_append(char **cur, size_t *rem, unsigned int u) {
  unsigned char bytes[4];
  int len;
  if (u < 0x80) { bytes[0] = (unsigned char)u; len = 1; }
  else if (u < 0x800) {
    bytes[0] = 0xc0 | (u >> 6); bytes[1] = 0x80 | (u & 0x3f); len = 2;
  } else if (u < 0x10000) {
    bytes[0] = 0xe0 | (u >> 12); bytes[1] = 0x80 | ((u >> 6) & 0x3f);
    bytes[2] = 0x80 | (u & 0x3f); len = 3;
  } else {
    bytes[0] = 0xf0 | (u >> 18); bytes[1] = 0x80 | ((u >> 12) & 0x3f);
    bytes[2] = 0x80 | ((u >> 6) & 0x3f); bytes[3] = 0x80 | (u & 0x3f); len = 4;
  }
  if ((size_t)len + 1 >= *rem) return;
  memcpy(*cur, bytes, (size_t)len);
  *cur += len; *rem -= (size_t)len;
  **cur = 0;
}

typedef struct { double x1; double y1; double x2; double y2; } pdfium_norm_rect;

/* PDFium char boxes are in unrotated PDF user space. Map them through the
   page display transform (crop box origin and /Rotate) into a fixed device
   space, then normalize to top-left page coordinates like the rendered
   bitmap and the macOS backend. */
#define PDFIUM_NORM_DEVICE 1000000
static int pdfium_char_rect(void *page, const pdfium_rectf *box, pdfium_norm_rect *out) {
  double xs[2] = { box->left, box->right }, ys[2] = { box->bottom, box->top };
  int first = 1;
  for (int a = 0; a < 2; a++) for (int b = 0; b < 2; b++) {
    int dx = 0, dy = 0;
    if (!pdfium.page_to_device(page, 0, 0, PDFIUM_NORM_DEVICE, PDFIUM_NORM_DEVICE, 0,
            xs[a], ys[b], &dx, &dy)) return 0;
    double nx = (double)dx / PDFIUM_NORM_DEVICE, ny = (double)dy / PDFIUM_NORM_DEVICE;
    if (first) { out->x1 = out->x2 = nx; out->y1 = out->y2 = ny; first = 0; }
    else {
      out->x1 = nx < out->x1 ? nx : out->x1;
      out->x2 = nx > out->x2 ? nx : out->x2;
      out->y1 = ny < out->y1 ? ny : out->y1;
      out->y2 = ny > out->y2 ? ny : out->y2;
    }
  }
  return 1;
}

static void pdfium_union_rect(pdfium_norm_rect *into, const pdfium_norm_rect *r) {
  into->x1 = r->x1 < into->x1 ? r->x1 : into->x1;
  into->x2 = r->x2 > into->x2 ? r->x2 : into->x2;
  into->y1 = r->y1 < into->y1 ? r->y1 : into->y1;
  into->y2 = r->y2 > into->y2 ? r->y2 : into->y2;
}

static int pdfium_push_rect(pdfium_norm_rect **rects, size_t *cap, size_t *len, pdfium_norm_rect r) {
  if (*len == *cap) {
    pdfium_norm_rect *grown = (pdfium_norm_rect *)realloc(*rects, *cap * 2 * sizeof(**rects));
    if (!grown) return 0;
    *rects = grown;
    *cap *= 2;
  }
  (*rects)[(*len)++] = r;
  return 1;
}

typedef struct {
  double x, y;
  double line_distance, char_distance;
  int index;
} pdfium_text_caret;

static void pdfium_nearest_caret(pdfium_text_caret *caret, pdfium_rectf box,
    int index, int end_index) {
  double line_distance = fmax(0, fmax(box.bottom - caret->y, caret->y - box.top));
  double middle = (box.left + box.right) / 2;
  double char_distance = fabs(caret->x - middle);
  if (line_distance < caret->line_distance ||
      (line_distance == caret->line_distance && char_distance < caret->char_distance)) {
    caret->line_distance = line_distance;
    caret->char_distance = char_distance;
    caret->index = caret->x < middle ? index : end_index;
  }
}

/* Use the unrotated page space for caret placement. The display transform
   still applies when exporting the highlight rectangles. */
static int pdfium_caret_point(void *page, const host_point_t *point, pdfium_text_caret *caret) {
  return point && pdfium.device_to_page(page, 0, 0, PDFIUM_NORM_DEVICE, PDFIUM_NORM_DEVICE, 0,
      (int)lround(point->x * PDFIUM_NORM_DEVICE), (int)lround(point->y * PDFIUM_NORM_DEVICE),
      &caret->x, &caret->y);
}

static int pdfium_clip_char_box(pdfium_rectf *box, const pdfium_rectf *crop) {
  if (box->right < crop->left || box->left > crop->right ||
      box->top < crop->bottom || box->bottom > crop->top) return 0;
  box->left = fmaxf(box->left, crop->left);
  box->right = fminf(box->right, crop->right);
  box->bottom = fmaxf(box->bottom, crop->bottom);
  box->top = fminf(box->top, crop->top);
  return 1;
}
#endif

CAMLprim value logseq_pdf_open(value path_v, value password_v) {
  CAMLparam2(path_v, password_v);
  CAMLlocal2(handle, result);
  const char *password = Is_block(password_v) ? String_val(Field(password_v, 0)) : NULL;
#if defined(__APPLE__)
  pthread_once(&pdfkit_once, load_pdfkit);
  if (!pdf_document_class) caml_failwith("PDFKit framework is unavailable");
  id pool; pdf_autorelease_pool_open(&pool);
  id doc = pdf_document(String_val(path_v));
  if (doc && ((BOOL (*)(id, SEL))objc_msgSend)(doc, pdf_sel("isLocked"))) {
    id secret = password ? pdf_string(password) : nil;
    if (!secret || !((BOOL (*)(id, SEL, id))objc_msgSend)(
                       doc, pdf_sel("unlockWithPassword:"), secret)) {
      pdf_id0(doc, "release");
      pdf_autorelease_pool_close(pool);
      CAMLreturn(Val_int(0)); /* Password_required */
    }
  }
  pdf_autorelease_pool_close(pool);
#else
  if (!pdfium_load()) CAMLreturn(Val_int(1)); /* Unavailable */
  void *doc = pdfium.load_document(String_val(path_v), password);
  if (!doc && pdfium.last_error() == 4) /* FPDF_ERR_PASSWORD */
    CAMLreturn(Val_int(0)); /* Password_required */
#endif
  if (!doc) CAMLreturn(Val_int(1)); /* Unavailable */
  handle = caml_copy_nativeint((intnat)doc);
  result = caml_alloc_small(1, 0); /* Opened of document */
  Field(result, 0) = handle;
  CAMLreturn(result);
}

CAMLprim value logseq_pdf_close(value doc_v) {
  CAMLparam1(doc_v);
#if defined(__APPLE__)
  id doc = (id)Nativeint_val(doc_v);
  if (doc) {
    id pool; pdf_autorelease_pool_open(&pool);
    pdf_id0(doc, "release");
    pdf_autorelease_pool_close(pool);
  }
#else
  void *doc = (void *)Nativeint_val(doc_v);
  if (doc && pdfium_load()) pdfium.close_document(doc);
#endif
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_pdf_page_count(value doc_v) {
  CAMLparam1(doc_v);
  long count = 0;
#if defined(__APPLE__)
  id doc = (id)Nativeint_val(doc_v);
  if (doc) {
    id pool; pdf_autorelease_pool_open(&pool);
    count = (long)pdf_ulong0(doc, "pageCount");
    pdf_autorelease_pool_close(pool);
  }
#else
  void *doc = (void *)Nativeint_val(doc_v);
  if (doc && pdfium_load()) count = pdfium.page_count(doc);
#endif
  CAMLreturn(Val_long(count));
}

CAMLprim value logseq_pdf_page_size(value doc_v, value page_v) {
  CAMLparam2(doc_v, page_v);
  CAMLlocal1(out);
  double w = 0, h = 0;
#if defined(__APPLE__)
  id doc = (id)Nativeint_val(doc_v);
  if (doc) {
    id pool; pdf_autorelease_pool_open(&pool);
    id page = pdf_page(doc, Long_val(page_v));
    if (page) {
      CGSize display = pdfkit_page_display(page).size;
      w = display.width; h = display.height;
    }
    pdf_autorelease_pool_close(pool);
  }
#else
  void *doc = (void *)Nativeint_val(doc_v);
  if (doc && pdfium_load())
    pdfium.page_size(doc, (int)Long_val(page_v), &w, &h);
#endif
  out = caml_alloc_tuple(2);
  Store_field(out, 0, caml_copy_double(w));
  Store_field(out, 1, caml_copy_double(h));
  CAMLreturn(out);
}

CAMLprim value logseq_pdf_render_ppm(value doc_v, value page_v, value scale_v) {
  CAMLparam3(doc_v, page_v, scale_v);
  CAMLlocal1(bytes_v);
  bytes_v = Val_unit;
#if defined(__APPLE__)
  id doc = (id)Nativeint_val(doc_v);
  long page_index = Long_val(page_v);
  double scale = Double_val(scale_v);
  if (!doc || scale <= 0) caml_invalid_argument("invalid PDF render request");
  id pool; pdf_autorelease_pool_open(&pool);
  id page = pdf_page(doc, page_index);
  if (!page) {
    pdf_autorelease_pool_close(pool);
    caml_invalid_argument("PDF page is unavailable");
  }
  CGSize display = pdfkit_page_display(page).size;
  size_t width = (size_t)(display.width * scale + 0.5);
  size_t height = (size_t)(display.height * scale + 0.5);
  if (width == 0 || height == 0 || width > 20000 || height > 20000) {
    pdf_autorelease_pool_close(pool);
    caml_invalid_argument("PDF raster size is invalid");
  }
  size_t stride = width * 4;
  unsigned char *pixels = (unsigned char *)calloc(height, stride);
  if (!pixels) {
    pdf_autorelease_pool_close(pool);
    caml_raise_out_of_memory();
  }
  CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(pixels, width, height, 8, stride, space,
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  if (!ctx) {
    CGColorSpaceRelease(space); free(pixels);
    pdf_autorelease_pool_close(pool);
    caml_failwith("PDF raster context could not be created");
  }
  CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
  CGContextFillRect(ctx, CGRectMake(0, 0, (double)width, (double)height));
  CGContextScaleCTM(ctx, scale, scale);
  ((void (*)(id, SEL, long, CGContextRef))objc_msgSend)(
      page, pdf_sel("drawWithBox:toContext:"), 1, ctx);
  size_t rgb_len = width * height * 3;
  char header[64];
  int header_len = snprintf(header, sizeof(header), "P6\n%zu %zu\n255\n", width, height);
  bytes_v = caml_alloc_string((mlsize_t)(header_len + rgb_len));
  unsigned char *out = (unsigned char *)Bytes_val(bytes_v);
  memcpy(out, header, (size_t)header_len);
  unsigned char *dst = out + header_len;
  for (size_t i = 0; i < width * height; i++) {
    unsigned char *src = pixels + i * 4;
    /* kCGBitmapByteOrder32Big premultiplied-last stores RGBA bytes. */
    dst[0] = src[0]; dst[1] = src[1]; dst[2] = src[2];
    dst += 3;
  }
  CGContextRelease(ctx);
  CGColorSpaceRelease(space);
  free(pixels);
  pdf_autorelease_pool_close(pool);
#else
  void *doc = (void *)Nativeint_val(doc_v);
  long page_index = Long_val(page_v);
  double scale = Double_val(scale_v);
  if (!doc || scale <= 0 || !pdfium_load()) caml_invalid_argument("invalid PDF render request");
  void *page = pdfium.load_page(doc, (int)page_index);
  if (!page) caml_invalid_argument("PDF page is unavailable");
  double pw = 0, ph = 0;
  pdfium.page_size(doc, (int)page_index, &pw, &ph);
  size_t width = (size_t)(pw * scale + 0.5);
  size_t height = (size_t)(ph * scale + 0.5);
  if (width == 0 || height == 0 || width > 20000 || height > 20000) {
    pdfium.close_page(page);
    caml_invalid_argument("PDF raster size is invalid");
  }
  int stride = (int)(width * 4);
  void *bitmap = pdfium.bitmap_create((int)width, (int)height, 4, NULL, stride);
  if (!bitmap) {
    pdfium.close_page(page);
    caml_raise_out_of_memory();
  }
  pdfium.bitmap_fill(bitmap, 0, 0, (int)width, (int)height, 0xffffffffUL);
  pdfium.render(bitmap, page, 0, 0, (int)width, (int)height, 0, 1);
  unsigned char *pixels = (unsigned char *)pdfium.bitmap_buffer(bitmap);
  size_t rgb_len = width * height * 3;
  char header[64];
  int header_len = snprintf(header, sizeof(header), "P6\n%zu %zu\n255\n", width, height);
  bytes_v = caml_alloc_string((mlsize_t)(header_len + rgb_len));
  unsigned char *out = (unsigned char *)Bytes_val(bytes_v);
  memcpy(out, header, (size_t)header_len);
  unsigned char *dst = out + header_len;
  for (size_t i = 0; i < width * height; i++) {
    unsigned char *src = pixels + i * 4;
    dst[0] = src[2]; dst[1] = src[1]; dst[2] = src[0];
    dst += 3;
  }
  pdfium.bitmap_destroy(bitmap);
  pdfium.close_page(page);
#endif
  CAMLreturn(bytes_v);
}

static void json_escape_append(char **cursor, size_t *remaining, const char *text) {
  while (*text && *remaining > 2) {
    unsigned char c = (unsigned char)*text++;
    if (c == '"' || c == '\\') {
      if (*remaining < 3) break;
      (*cursor)[0] = '\\'; (*cursor)[1] = (char)c;
      *cursor += 2; *remaining -= 2;
    } else if (c == '\n') {
      if (*remaining < 3) break;
      (*cursor)[0] = '\\'; (*cursor)[1] = 'n';
      *cursor += 2; *remaining -= 2;
    } else if (c == '\r') {
      if (*remaining < 3) break;
      (*cursor)[0] = '\\'; (*cursor)[1] = 'r';
      *cursor += 2; *remaining -= 2;
    } else if (c < 0x20) {
      (*cursor)[0] = ' '; (*cursor)++; (*remaining)--;
    } else {
      (*cursor)[0] = (char)c; (*cursor)++; (*remaining)--;
    }
  }
  **cursor = 0;
}

#if !defined(__APPLE__)
/* PDFium can expose the two UTF-16 units of a glyph as separate indices. */
static unsigned int pdfium_scalar(void *text, int i, int end, int *next) {
  unsigned int u = pdfium.text_unicode(text, i);
  *next = i + 1;
  if (u >= 0xd800 && u < 0xdc00 && *next < end) {
    unsigned int low = pdfium.text_unicode(text, *next);
    if (low >= 0xdc00 && low < 0xe000) {
      (*next)++;
      return 0x10000 + ((u - 0xd800) << 10) + (low - 0xdc00);
    }
  }
  return (u >= 0xd800 && u < 0xe000) || u > 0x10ffff ? 0xfffd : u;
}

/* A missing endpoint means the logical start or end of this page. */
static value pdfium_selection(void *doc, int page_index, const host_point_t *first,
    const host_point_t *last, int text_only) {
  CAMLparam0();
  CAMLlocal1(result);
  if (!doc || !pdfium_load()) caml_invalid_argument("PDF document is unavailable");
  void *page = pdfium.load_page(doc, page_index);
  if (!page) caml_invalid_argument("PDF page is unavailable");
  pdfium_rectf crop;
  if (!pdfium.page_bounds(page, &crop)) {
    pdfium.close_page(page);
    caml_failwith("PDF page bounds are unavailable");
  }
  /* PDFium orders its text page using the display transform at load time.
     Index the unrotated text, then restore the page's display geometry
     before converting the drag points and highlight rectangles. */
  int rotation = pdfium.get_rotation(page);
  if (rotation > 0) pdfium.set_rotation(page, 0);
  void *textpage = pdfium.text_load(page);
  if (rotation > 0) pdfium.set_rotation(page, rotation);
  if (!textpage) {
    pdfium.close_page(page);
    caml_failwith("PDF text page is unavailable");
  }
  int count = pdfium.text_count(textpage);
  if (count < 0) {
    pdfium.text_close(textpage);
    pdfium.close_page(page);
    caml_failwith("PDF text count is unavailable");
  }
  pdfium_text_caret a = {0, 0, INFINITY, INFINITY, 0};
  pdfium_text_caret b = {0, 0, INFINITY, INFINITY, last ? 0 : count};
  int has_first = pdfium_caret_point(page, first, &a);
  int has_last = pdfium_caret_point(page, last, &b);
  /* Resolve both drag endpoints to carets, then read the contiguous range
     in PDFium's text order. The drag rectangle is not a text filter. */
  for (int i = 0, next; (has_first || has_last) && i < count; i = next) {
    unsigned int u = pdfium_scalar(textpage, i, count, &next);
    if (!u || u == '\r' || u == '\n') continue;
    pdfium_rectf box;
    if (!pdfium.text_loose_char_box(textpage, i, &box) || !pdfium_clip_char_box(&box, &crop) ||
        box.right <= box.left || box.top <= box.bottom) continue;
    if (has_first) pdfium_nearest_caret(&a, box, i, next);
    if (has_last) pdfium_nearest_caret(&b, box, i, next);
  }
  int start = a.index < b.index ? a.index : b.index;
  int end = a.index > b.index ? a.index : b.index;
  size_t cap = 4096 + (size_t)(end - start) * 6;
  char *text = (char *)calloc(cap, 1);
  char *cur = text;
  size_t rem = cap;
  size_t rects_cap = 16, rects_len = 0;
  pdfium_norm_rect *rects = text_only ? NULL : malloc(rects_cap * sizeof(*rects));
  pdfium_norm_rect line = {0, 0, 0, 0};
  int line_has_rect = 0, pending_space = 0, line_break = 0;
  int oom = !text || (!text_only && !rects);
  for (int i = start, next; i < end && !oom; i = next) {
    unsigned int u = pdfium_scalar(textpage, i, end, &next);
    if (!u) continue;
    /* PDFium emits generated CR/LF between text lines it detects. */
    if (u == '\r' || u == '\n') {
      if (cur != text) line_break = 1;
      continue;
    }
    if (u == ' ' || u == 0xa0) {
      if (cur != text) pending_space = 1;
      continue;
    }
    // PDFium's text layer can contain characters outside the rendered crop.
    pdfium_rectf box;
    int has_box = pdfium.text_loose_char_box(textpage, i, &box);
    if (has_box && !pdfium_clip_char_box(&box, &crop)) continue;
    if (line_break) {
      if (line_has_rect && !pdfium_push_rect(&rects, &rects_cap, &rects_len, line)) { oom = 1; break; }
      if (rem > 2) { *cur++ = '\n'; rem--; *cur = 0; }
      line_has_rect = 0;
      line_break = 0;
      pending_space = 0;
    }
    if (pending_space && rem > 2) { *cur++ = ' '; rem--; *cur = 0; }
    pending_space = 0;
    pdfium_utf8_append(&cur, &rem, u);
    pdfium_norm_rect r;
    if (!text_only && has_box &&
        pdfium_char_rect(page, &box, &r) && r.x2 > r.x1 && r.y2 > r.y1) {
      if (line_has_rect) pdfium_union_rect(&line, &r);
      else { line = r; line_has_rect = 1; }
    }
  }
  pdfium.text_close(textpage);
  pdfium.close_page(page);
  if (text_only && !oom) {
    result = caml_copy_string(text);
    free(text);
    CAMLreturn(result);
  }
  if (!oom && line_has_rect && !pdfium_push_rect(&rects, &rects_cap, &rects_len, line)) oom = 1;
  char *json = NULL;
  size_t json_cap = 0;
  if (!oom) {
    json_cap = 1024 + strlen(text) * 2 + rects_len * 192;
    json = (char *)calloc(json_cap, 1);
    oom = !json;
  }
  if (oom) {
    free(rects);
    free(text);
    caml_raise_out_of_memory();
  }
  cur = json; rem = json_cap;
  cur += snprintf(cur, rem, "{\"text\":\""); rem = json_cap - (cur - json);
  json_escape_append(&cur, &rem, text);
  if (rects_len > 0) {
    pdfium_norm_rect b = rects[0];
    for (size_t k = 1; k < rects_len; k++) pdfium_union_rect(&b, &rects[k]);
    cur += snprintf(cur, rem,
        "\",\"bounding\":{\"x1\":%.6f,\"y1\":%.6f,\"x2\":%.6f,\"y2\":%.6f,\"w\":1.0,\"h\":1.0},\"rects\":[",
        b.x1, b.y1, b.x2, b.y2);
    rem = json_cap - (cur - json);
    for (size_t k = 0; k < rects_len; k++) {
      cur += snprintf(cur, rem,
          "%s{\"x1\":%.6f,\"y1\":%.6f,\"x2\":%.6f,\"y2\":%.6f,\"w\":1.0,\"h\":1.0}",
          k ? "," : "", rects[k].x1, rects[k].y1, rects[k].x2, rects[k].y2);
      rem = json_cap - (cur - json);
    }
    snprintf(cur, rem, "]}");
  } else {
    snprintf(cur, rem, "\",\"bounding\":null,\"rects\":[]}");
  }
  free(rects);
  result = caml_copy_string(json);
  free(json);
  free(text);
  CAMLreturn(result);
}
#endif

#if defined(__APPLE__)
static value pdfkit_selection_json(id page, id selection) {
  CAMLparam0();
  CAMLlocal1(json_v);
  pdfkit_display display = pdfkit_page_display(page);
  double pw = display.size.width, ph = display.size.height;
  const char *text = "";
  id lines = nil;
  if (selection) {
    id string = pdf_id0(selection, "string");
    text = string ? pdf_utf8(string) : "";
    lines = pdf_id0(selection, "selectionsByLine");
  }
  size_t cap = 4096 + strlen(text) * 2;
  unsigned long count = lines ? pdf_ulong0(lines, "count") : 0;
  cap += (size_t)count * 192;
  char *json = (char *)calloc(cap, 1);
  char *cur = json;
  size_t rem = cap;
  cur += snprintf(cur, rem, "{\"text\":\""); rem = cap - (cur - json);
  json_escape_append(&cur, &rem, text);
  cur += snprintf(cur, rem, "\",\"bounding\":");
  rem = cap - (cur - json);
  int wrote_rects = 0;
  double bx1 = 0, by1 = 0, bx2 = 0, by2 = 0;
  char *rects_at = cur;
  cur += snprintf(cur, rem, "null,\"rects\":["); rem = cap - (cur - json);
  for (unsigned long i = 0; i < count; i++) {
    id line = ((id (*)(id, SEL, unsigned long))objc_msgSend)(lines, pdf_sel("objectAtIndex:"), i);
    CGRect r = pdfkit_display_rect(display, pdf_rect1id(line, "boundsForPage:", page));
    double nx1 = CGRectGetMinX(r) / pw, ny1 = 1. - CGRectGetMaxY(r) / ph;
    double nx2 = CGRectGetMaxX(r) / pw, ny2 = 1. - CGRectGetMinY(r) / ph;
    if (nx2 <= nx1 || ny2 <= ny1) continue;
    if (!wrote_rects) { bx1 = nx1; by1 = ny1; bx2 = nx2; by2 = ny2; }
    else {
      if (nx1 < bx1) bx1 = nx1; if (ny1 < by1) by1 = ny1;
      if (nx2 > bx2) bx2 = nx2; if (ny2 > by2) by2 = ny2;
    }
    cur += snprintf(cur, rem,
        "%s{\"x1\":%.6f,\"y1\":%.6f,\"x2\":%.6f,\"y2\":%.6f,\"w\":1.0,\"h\":1.0}",
        wrote_rects ? "," : "", nx1, ny1, nx2, ny2);
    rem = cap - (cur - json);
    wrote_rects++;
  }
  cur += snprintf(cur, rem, "]}"); rem = cap - (cur - json);
  if (wrote_rects) {
    char bounding[192];
    snprintf(bounding, sizeof(bounding),
        "{\"x1\":%.6f,\"y1\":%.6f,\"x2\":%.6f,\"y2\":%.6f,\"w\":1.0,\"h\":1.0}",
        bx1, by1, bx2, by2);
    size_t prefix_len = strlen("{\"text\":\"");
    (void)prefix_len;
    /* Replace the temporary null after the text field. */
    char *null_at = strstr(rects_at, "null,\"rects\"");
    if (null_at && strlen(bounding) + strlen(null_at + 4) + 16 < cap) {
      memmove(null_at + strlen(bounding), null_at + 4, strlen(null_at + 4) + 1);
      memcpy(null_at, bounding, strlen(bounding));
    }
  }
  json_v = caml_copy_string(json);
  free(json);
  CAMLreturn(json_v);
}
#endif

CAMLprim value logseq_pdf_selection_json(value doc_v, value page_v,
    value x1_v, value y1_v, value x2_v, value y2_v) {
  CAMLparam5(doc_v, page_v, x1_v, y1_v, x2_v);
  CAMLxparam1(y2_v);
  CAMLlocal1(json_v);
  host_point_t first = {Double_val(x1_v), Double_val(y1_v)};
  host_point_t last = {Double_val(x2_v), Double_val(y2_v)};
#if !defined(__APPLE__)
  json_v = pdfium_selection((void *)Nativeint_val(doc_v), (int)Long_val(page_v),
      &first, &last, 0);
#else
  id doc = (id)Nativeint_val(doc_v);
  if (!doc) caml_invalid_argument("PDF document is unavailable");
  id pool; pdf_autorelease_pool_open(&pool);
  id page = pdf_page(doc, Long_val(page_v));
  pdfkit_display display = pdfkit_page_display(page);
  host_point_t start = pdfkit_page_point(display, first);
  host_point_t end = pdfkit_page_point(display, last);
  id selection = ((id (*)(id, SEL, host_point_t, host_point_t))objc_msgSend)(
      page, pdf_sel("selectionFromPoint:toPoint:"), start, end);
  json_v = pdfkit_selection_json(page, selection);
  pdf_autorelease_pool_close(pool);
#endif
  CAMLreturn(json_v);
}

CAMLprim value logseq_pdf_selection_json_bytecode(value *argv, int argn) {
  (void)argn;
  return logseq_pdf_selection_json(argv[0], argv[1], argv[2], argv[3], argv[4], argv[5]);
}

static value pdf_cons(value head, value tail) {
  CAMLparam2(head, tail);
  CAMLlocal1(pair);
  pair = caml_alloc(2, 0);
  Store_field(pair, 0, head);
  Store_field(pair, 1, tail);
  CAMLreturn(pair);
}

static value pdf_selection_across_pages(value doc_v, value first_page_v,
    value first_point_v, value last_page_v, value last_point_v, int json) {
  CAMLparam5(doc_v, first_page_v, first_point_v, last_page_v, last_point_v);
  CAMLlocal2(text, fragments);
  int first_page = Int_val(first_page_v), last_page = Int_val(last_page_v);
  host_point_t first = {Double_val(Field(first_point_v, 0)), Double_val(Field(first_point_v, 1))};
  host_point_t last = {Double_val(Field(last_point_v, 0)), Double_val(Field(last_point_v, 1))};
  fragments = Val_emptylist;
#if defined(__APPLE__)
  id doc = (id)Nativeint_val(doc_v);
  if (!doc) caml_invalid_argument("PDF document is unavailable");
  id pool; pdf_autorelease_pool_open(&pool);
  id start_page = pdf_page(doc, first_page), end_page = pdf_page(doc, last_page);
  host_point_t start = pdfkit_page_point(pdfkit_page_display(start_page), first);
  host_point_t end = pdfkit_page_point(pdfkit_page_display(end_page), last);
  id selection = ((id (*)(id, SEL, id, host_point_t, id, host_point_t))objc_msgSend)(
      doc, pdf_sel("selectionFromPage:atPoint:toPage:atPoint:"), start_page, start, end_page, end);
  if (json) {
    id lines = selection ? pdf_id0(selection, "selectionsByLine") : nil;
    unsigned long count = lines ? pdf_ulong0(lines, "count") : 0;
    for (int number = last_page; number >= first_page; number--) {
      id page = pdf_page(doc, number);
      id part = ((id (*)(id, SEL, id))objc_msgSend)(
          pdf_id0((id)objc_getClass("PDFSelection"), "alloc"), pdf_sel("initWithDocument:"), doc);
      pdf_id0(part, "autorelease");
      for (unsigned long i = 0; i < count; i++) {
        id line = ((id (*)(id, SEL, unsigned long))objc_msgSend)(lines, pdf_sel("objectAtIndex:"), i);
        id pages = pdf_id0(line, "pages");
        if (((BOOL (*)(id, SEL, id))objc_msgSend)(pages, pdf_sel("containsObject:"), page))
          ((void (*)(id, SEL, id))objc_msgSend)(part, pdf_sel("addSelection:"), line);
      }
      text = pdfkit_selection_json(page, part);
      fragments = pdf_cons(text, fragments);
    }
  } else {
    id string = selection ? pdf_id0(selection, "string") : nil;
    text = caml_copy_string(string ? pdf_utf8(string) : "");
    fragments = pdf_cons(text, fragments);
  }
  pdf_autorelease_pool_close(pool);
#else
  void *doc = (void *)Nativeint_val(doc_v);
  for (int page = last_page; page >= first_page; page--) {
    text = pdfium_selection(doc, page, page == first_page ? &first : NULL,
        page == last_page ? &last : NULL, !json);
    fragments = pdf_cons(text, fragments);
  }
#endif
  CAMLreturn(fragments);
}

CAMLprim value logseq_pdf_selection_across_pages(value doc_v,
    value first_page_v, value first_point_v, value last_page_v, value last_point_v) {
  return pdf_selection_across_pages(doc_v, first_page_v, first_point_v, last_page_v, last_point_v, 0);
}

CAMLprim value logseq_pdf_selection_across_pages_json(value doc_v,
    value first_page_v, value first_point_v, value last_page_v, value last_point_v) {
  return pdf_selection_across_pages(doc_v, first_page_v, first_point_v, last_page_v, last_point_v, 1);
}

static value pdf_rect_cons(value tail, double x1, double y1, double x2, double y2) {
  CAMLparam1(tail);
  CAMLlocal2(box, coord);
  if (!(x2 > x1 && y2 > y1) ||
      !isfinite(x1) || !isfinite(y1) || !isfinite(x2) || !isfinite(y2))
    CAMLreturn(tail);
  box = caml_alloc_tuple(4);
  coord = caml_copy_double(x1); Store_field(box, 0, coord);
  coord = caml_copy_double(y1); Store_field(box, 1, coord);
  coord = caml_copy_double(x2); Store_field(box, 2, coord);
  coord = caml_copy_double(y2); Store_field(box, 3, coord);
  CAMLreturn(pdf_cons(box, tail));
}

#if defined(__APPLE__)
typedef struct { unsigned long location, length; } pdf_range;

static CFStringRef pdfkit_join_hyphenated_lines(CFStringRef text, CFIndex **indices) {
  CFIndex length = CFStringGetLength(text);
  UniChar *characters = calloc((size_t)length, sizeof(*characters));
  CFIndex *original = calloc((size_t)length, sizeof(*original));
  if (!characters || !original) {
    free(characters);
    free(original);
    return NULL;
  }
  CFStringGetCharacters(text, CFRangeMake(0, length), characters);
  CFCharacterSetRef whitespace = CFCharacterSetGetPredefined(kCFCharacterSetWhitespaceAndNewline);
  CFIndex count = 0;
  for (CFIndex i = 0; i < length; i++) {
    // A hyphen following part of a word can mark a line wrap.
    if (i > 0 && i + 1 < length && characters[i] == '-' && characters[i + 1] == '\n'
        && !CFCharacterSetIsCharacterMember(whitespace, characters[i - 1])) {
      i++;
      continue;
    }
    original[count] = i;
    characters[count++] = characters[i];
  }
  CFStringRef joined = CFStringCreateWithCharacters(kCFAllocatorDefault, characters, count);
  free(characters);
  if (joined) *indices = original;
  else free(original);
  return joined;
}
#else
static value pdfium_search_rects(void *page, void *text, int start, int length) {
  CAMLparam0();
  CAMLlocal1(rects);
  rects = Val_emptylist;
  int count = pdfium.text_count_rects(text, start, length);
  for (int i = 0; i < count; i++) {
    double left, top, right, bottom;
    if (pdfium.text_get_rect(text, i, &left, &top, &right, &bottom)) {
      pdfium_rectf area = { (float)left, (float)top, (float)right, (float)bottom };
      pdfium_norm_rect box;
      if (pdfium_char_rect(page, &area, &box))
        rects = pdf_rect_cons(rects, box.x1, box.y1, box.x2, box.y2);
    }
  }
  CAMLreturn(rects);
}

static value pdfium_extra_matches(void *text, value options) {
  CAMLparam1(options);
  CAMLlocal1(chars);
  int supplementary = Bool_val(Field(options, 0));
  int count = pdfium.text_count(text);
  if (count <= 0) CAMLreturn(Val_emptylist);
  if (!supplementary) {
    if (!pdfium.text_is_hyphen) CAMLreturn(Val_emptylist);
    int first = 0;
    while (first < count && pdfium.text_is_hyphen(text, first) != 1) first++;
    if (first == count) CAMLreturn(Val_emptylist);
  }

  // PDFium marks discretionary hyphens separately from literal hyphen glyphs.
  chars = caml_alloc((mlsize_t)count, 0);
  for (int i = 0; i < count; i++) {
    int ch = pdfium.text_is_hyphen && pdfium.text_is_hyphen(text, i) == 1
      ? -1 : (int)pdfium.text_unicode(text, i);
    Store_field(chars, i, Val_int(ch));
  }
  CAMLreturn(caml_callback_exn(Field(options, 1), chars));
}
#endif

/* A list of matches, each containing display-space rectangles. Results are
   built back to front and restored to document order on the OCaml side. */
CAMLprim value logseq_pdf_search_page(value doc_v, value page_v, value query_v,
    value case_v, value extra_search_v) {
  CAMLparam5(doc_v, page_v, query_v, case_v, extra_search_v);
  CAMLlocal3(matches, rects, wraps);
  matches = Val_emptylist;
#if defined(__APPLE__)
  id doc = (id)Nativeint_val(doc_v);
  id pool; pdf_autorelease_pool_open(&pool);
  id page = pdf_page(doc, Long_val(page_v));
  id text = page ? pdf_id0(page, "string") : nil;
  CFStringRef query = CFStringCreateWithBytes(kCFAllocatorDefault,
      (const UInt8 *)String_val(query_v), caml_string_length(query_v) - 2,
      kCFStringEncodingUTF16LE, false);
  if (text && query) {
    pdfkit_display display = pdfkit_page_display(page);
    double pw = display.size.width, ph = display.size.height;
    CFIndex *original = NULL;
    CFStringRef joined = NULL;
    if (CFStringFind((CFStringRef)text, CFSTR("-\n"), 0).location != kCFNotFound) {
      joined = pdfkit_join_hyphenated_lines((CFStringRef)text, &original);
      if (!joined) {
        CFRelease(query);
        pdf_autorelease_pool_close(pool);
        caml_raise_out_of_memory();
      }
      text = (id)joined;
    }
    unsigned long len = pdf_ulong0(text, "length");
    if (CFStringFind(query, CFSTR(" "), 0).location != kCFNotFound) {
      /* PDFKit separates lines with LF. Use a space of the same UTF-16 length
         so match ranges still index the original page for selectionForRange:. */
      text = ((id (*)(id, SEL, id, id))objc_msgSend)(
          text, pdf_sel("stringByReplacingOccurrencesOfString:withString:"),
          (id)CFSTR("\n"), (id)CFSTR(" "));
    }
    /* NSString NSDiacriticInsensitiveSearch and NSCaseInsensitiveSearch. */
    unsigned long options = 128 | (Bool_val(case_v) ? 0 : 1);
    for (unsigned long offset = 0; offset < len;) {
      pdf_range match = ((pdf_range (*)(id, SEL, id, unsigned long, pdf_range))objc_msgSend)(
          text, pdf_sel("rangeOfString:options:range:"), (id)query, options,
          (pdf_range){ offset, len - offset });
      if (!match.length) break;
      offset = match.location + match.length;
      if (original) {
        // Map both endpoints so a match spanning a wrap includes the removed hyphen.
        match.location = (unsigned long)original[match.location];
        match.length = (unsigned long)original[offset - 1] + 1 - match.location;
      }
      id selection = ((id (*)(id, SEL, pdf_range))objc_msgSend)(
          page, pdf_sel("selectionForRange:"), match);
      if (!selection) continue;
      id lines = pdf_id0(selection, "selectionsByLine");
      unsigned long count = lines ? pdf_ulong0(lines, "count") : 0;
      rects = Val_emptylist;
      for (unsigned long i = 0; i < (count ? count : 1); i++) {
        id line = count ? ((id (*)(id, SEL, unsigned long))objc_msgSend)(
            lines, pdf_sel("objectAtIndex:"), i) : selection;
        CGRect r = pdfkit_display_rect(display, pdf_rect1id(line, "boundsForPage:", page));
        rects = pdf_rect_cons(rects,
            CGRectGetMinX(r) / pw, 1. - CGRectGetMaxY(r) / ph,
            CGRectGetMaxX(r) / pw, 1. - CGRectGetMinY(r) / ph);
      }
      matches = pdf_cons(rects, matches);
    }
    free(original);
    if (joined) CFRelease(joined);
  }
  if (query) CFRelease(query);
  pdf_autorelease_pool_close(pool);
#else
  void *doc = (void *)Nativeint_val(doc_v);
  void *page = doc && pdfium_load() ? pdfium.load_page(doc, (int)Long_val(page_v)) : NULL;
  if (!page) CAMLreturn(matches);
  void *text = pdfium.text_load(page);
  if (text) {
    value extra_result = caml_string_length(query_v) > 4
      ? pdfium_extra_matches(text, extra_search_v) : Val_emptylist;
    if (Is_exception_result(extra_result)) {
      pdfium.text_close(text);
      pdfium.close_page(page);
      caml_raise(Extract_exception(extra_result));
    }
    wraps = extra_result;
    void *find = pdfium.find_start(text, (const unsigned short *)String_val(query_v),
        Bool_val(case_v) ? 1 : 0, 0); /* FPDF_MATCHCASE */

    // Merge the two streams before constructing highlights in reverse order.
    int end = 0;
    int found = find && pdfium.find_next(find);
    while (found || wraps != Val_emptylist) {
      int start, length;
      if (wraps != Val_emptylist && (!found || Int_val(Field(Field(wraps, 0), 0)) < pdfium.find_index(find))) {
        value range = Field(wraps, 0);
        start = Int_val(Field(range, 0));
        length = Int_val(Field(range, 1));
        wraps = Field(wraps, 1);
        if (found && start + length > pdfium.find_index(find)) continue;
      } else {
        start = pdfium.find_index(find);
        length = pdfium.find_count(find);
        found = pdfium.find_next(find);
      }
      if (start >= end) {
        rects = pdfium_search_rects(page, text, start, length);
        matches = pdf_cons(rects, matches);
        end = start + length;
      }
    }
    if (find) pdfium.find_close(find);
    pdfium.text_close(text);
  }
  pdfium.close_page(page);
#endif
  CAMLreturn(matches);
}

static value pdf_destination(long page, double x, double y, double zoom) {
  CAMLparam0();
  CAMLlocal4(dest, coord, scale, some);
  dest = caml_alloc_tuple(4);
  Store_field(dest, 0, Val_long(page));
  coord = caml_copy_double(isfinite(x) ? fmin(1., fmax(0., x)) : 0.);
  Store_field(dest, 1, coord);
  coord = caml_copy_double(isfinite(y) ? fmin(1., fmax(0., y)) : 0.);
  Store_field(dest, 2, coord);
  scale = Val_none;
  if (isfinite(zoom) && zoom > 0.) {
    coord = caml_copy_double(zoom);
    scale = caml_alloc_some(coord);
  }
  Store_field(dest, 3, scale);
  some = caml_alloc_small(1, 0);
  Field(some, 0) = dest;
  CAMLreturn(some);
}

#define PDF_OUTLINE_MAX_DEPTH 128

#if defined(__APPLE__)
static value pdf_outline_children(id doc, id parent, unsigned depth) {
  CAMLparam0();
  CAMLlocal5(out, item, title, dest, children);
  out = Val_emptylist;
  if (!parent || depth >= PDF_OUTLINE_MAX_DEPTH) CAMLreturn(out);
  unsigned long count = pdf_ulong0(parent, "numberOfChildren");
  for (unsigned long i = count; i > 0; i--) {
    id node = ((id (*)(id, SEL, unsigned long))objc_msgSend)(
        parent, pdf_sel("childAtIndex:"), i - 1);
    if (!node) continue;
    title = caml_copy_string(pdf_utf8(pdf_id0(node, "label")));
    id destination = pdf_id0(node, "destination");
    id page = destination ? pdf_id0(destination, "page") : nil;
    dest = Val_none;
    if (page) {
      unsigned long index = ((unsigned long (*)(id, SEL, id))objc_msgSend)(
          doc, pdf_sel("indexForPage:"), page);
      if (index < pdf_ulong0(doc, "pageCount")) {
        host_point_t point = ((host_point_t (*)(id, SEL))objc_msgSend)(destination, pdf_sel("point"));
        double x = 0., y = 0.;
        if (fabs(point.x) < 1e12 && fabs(point.y) < 1e12) {
          pdfkit_display display = pdfkit_page_display(page);
          CGPoint viewport = CGPointApplyAffineTransform(CGPointMake(point.x, point.y), display.transform);
          x = viewport.x / display.size.width;
          y = 1. - viewport.y / display.size.height;
        }
        double zoom = ((double (*)(id, SEL))objc_msgSend)(destination, pdf_sel("zoom"));
        /* PDFKit uses FLT_MAX (kPDFDestinationUnspecifiedValue) for null zoom. */
        dest = pdf_destination((long)index + 1, x, y, zoom == FLT_MAX ? 0. : zoom);
      }
    }
    children = pdf_outline_children(doc, node, depth + 1);
    item = caml_alloc_tuple(3);
    Store_field(item, 0, title); Store_field(item, 1, dest); Store_field(item, 2, children);
    out = pdf_cons(item, out);
  }
  CAMLreturn(out);
}
#else
static value pdfium_utf16_string(const unsigned char *source, size_t byte_count) {
  CAMLparam0();
  CAMLlocal1(result);
  /* At most 3 UTF-8 bytes per UTF-16 code unit, plus the NUL terminator. */
  size_t units = byte_count / 2;
  if (units > (SIZE_MAX - 2) / 3) caml_raise_out_of_memory();
  size_t capacity = units * 3 + 2;
  char *utf8 = calloc(capacity, 1);
  if (!utf8) caml_raise_out_of_memory();
  char *cur = utf8;
  for (size_t j = 0; j + 3 < byte_count; j += 2) {
    unsigned int u = source[j] | (source[j + 1] << 8);
    if (u >= 0xd800 && u <= 0xdbff && j + 5 < byte_count) {
      unsigned int low = source[j + 2] | (source[j + 3] << 8);
      if (low >= 0xdc00 && low <= 0xdfff) {
        u = 0x10000 + ((u - 0xd800) << 10) + (low - 0xdc00);
        j += 2;
      }
    }
    if (u >= 0xd800 && u <= 0xdfff) u = 0xfffd;
    pdfium_utf8_append(&cur, &capacity, u);
  }
  result = caml_alloc_initialized_string((mlsize_t)(cur - utf8), utf8);
  free(utf8);
  CAMLreturn(result);
}

static value pdfium_outline_title(void *node) {
  CAMLparam0();
  CAMLlocal2(buffer, title);
  unsigned long size = pdfium.bookmark_title(node, NULL, 0);
  if (size < 2) CAMLreturn(caml_copy_string(""));
  buffer = caml_alloc_string(size);
  if (pdfium.bookmark_title(node, Bytes_val(buffer), size) != size)
    CAMLreturn(caml_copy_string(""));
  title = pdfium_utf16_string(Bytes_val(buffer), size);
  CAMLreturn(title);
}

static value pdf_outline_children(void *doc, void *parent, unsigned depth, unsigned *budget) {
  CAMLparam0();
  CAMLlocal5(out, item, title, dest, children);
  CAMLlocal1(ordered);
  out = Val_emptylist;
  if (depth >= PDF_OUTLINE_MAX_DEPTH) CAMLreturn(out);
  for (void *node = pdfium.bookmark_first(doc, parent); node && *budget;) {
    --*budget;
    title = pdfium_outline_title(node);
    void *destination = pdfium.bookmark_dest(doc, node);
    if (!destination) {
      void *action = pdfium.bookmark_action(node);
      if (action && pdfium.action_type(action) == 1) /* PDFACTION_GOTO */
        destination = pdfium.action_dest(doc, action);
    }
    dest = Val_none;
    int index = destination ? pdfium.dest_page(doc, destination) : -1;
    if (index >= 0 && index < pdfium.page_count(doc)) {
      int has_x, has_y, has_zoom;
      float x, y, zoom;
      double nx = 0., ny = 0.;
      int located = pdfium.dest_location(destination, &has_x, &has_y, &has_zoom, &x, &y, &zoom);
      if (located && (has_x || has_y)) {
        void *page = pdfium.load_page(doc, index);
        if (page) {
          int dx, dy;
          if (pdfium.page_to_device(page, 0, 0, PDFIUM_NORM_DEVICE, PDFIUM_NORM_DEVICE, 0,
                  has_x ? x : 0., has_y ? y : 0., &dx, &dy)) {
            if (has_x) nx = (double)dx / PDFIUM_NORM_DEVICE;
            if (has_y) ny = (double)dy / PDFIUM_NORM_DEVICE;
          }
          pdfium.close_page(page);
        }
      }
      dest = pdf_destination(index + 1, nx, ny, located && has_zoom ? zoom : 0.);
    }
    children = pdf_outline_children(doc, node, depth + 1, budget);
    item = caml_alloc_tuple(3);
    Store_field(item, 0, title); Store_field(item, 1, dest); Store_field(item, 2, children);
    out = pdf_cons(item, out);
    void *next = pdfium.bookmark_next(doc, node);
    if (next == node) break;
    node = next;
  }
  ordered = Val_emptylist;
  while (out != Val_emptylist) {
    ordered = pdf_cons(Field(out, 0), ordered);
    out = Field(out, 1);
  }
  CAMLreturn(ordered);
}
#endif

CAMLprim value logseq_pdf_outline(value doc_v) {
  CAMLparam1(doc_v);
  CAMLlocal1(out);
  out = Val_emptylist;
#if defined(__APPLE__)
  id doc = (id)Nativeint_val(doc_v);
  id pool; pdf_autorelease_pool_open(&pool);
  if (doc) out = pdf_outline_children(doc, pdf_id0(doc, "outlineRoot"), 0);
  pdf_autorelease_pool_close(pool);
#else
  void *doc = (void *)Nativeint_val(doc_v);
  unsigned budget = 50000; /* Bound traversal of malformed cyclic outlines. */
  if (doc && pdfium_load()) out = pdf_outline_children(doc, NULL, 0, &budget);
#endif
  CAMLreturn(out);
}

#if defined(__APPLE__)
static value pdf_metadata_value(CGPDFDictionaryRef dictionary, const char *key) {
  CAMLparam0();
  CAMLlocal1(text);
  CGPDFStringRef pdf_text;
  if (!dictionary || !CGPDFDictionaryGetString(dictionary, key, &pdf_text))
    CAMLreturn(caml_copy_string(""));
  CFStringRef string = CGPDFStringCopyTextString(pdf_text);
  if (!string) CAMLreturn(caml_copy_string(""));
  CFIndex capacity = CFStringGetMaximumSizeForEncoding(CFStringGetLength(string),
      kCFStringEncodingUTF8) + 1;
  char *buffer = malloc((size_t)capacity);
  if (!buffer) {
    CFRelease(string);
    caml_raise_out_of_memory();
  }
  Boolean converted = CFStringGetCString(string, buffer, capacity, kCFStringEncodingUTF8);
  CFRelease(string);
  text = caml_copy_string(converted ? buffer : "");
  free(buffer);
  CAMLreturn(text);
}
#else
static value pdf_metadata_value(void *doc, const char *key, int language) {
  CAMLparam0();
  CAMLlocal2(buffer, text);
  if (language ? !pdfium.catalog_language : !pdfium.meta_text)
    CAMLreturn(caml_copy_string(""));
  unsigned long size = language ? pdfium.catalog_language(doc, NULL, 0)
                                : pdfium.meta_text(doc, key, NULL, 0);
  if (size <= 2) CAMLreturn(caml_copy_string(""));
  buffer = caml_alloc_string(size);
  unsigned long actual = language
      ? pdfium.catalog_language(doc, (unsigned short *)Bytes_val(buffer), size)
      : pdfium.meta_text(doc, key, Bytes_val(buffer), size);
  if (actual != size) CAMLreturn(caml_copy_string(""));
  text = pdfium_utf16_string(Bytes_val(buffer), size);
  CAMLreturn(text);
}
#endif

CAMLprim value logseq_pdf_metadata(value doc_v) {
  CAMLparam1(doc_v);
  CAMLlocal4(out, field, key, text);
  static const char *keys[] = {
    "PDFFormatVersion", "Language", "Title", "Author", "Subject", "Keywords",
    "Creator", "Producer", "CreationDate", "ModDate"
  };
  out = Val_emptylist;
  int major = 0, minor = 0;
#if defined(__APPLE__)
  id doc = (id)Nativeint_val(doc_v);
  CGPDFDocumentRef cg_doc = doc ? (CGPDFDocumentRef)pdf_id0(doc, "documentRef") : NULL;
  if (!cg_doc) CAMLreturn(out);
  CGPDFDocumentGetVersion(cg_doc, &major, &minor);
  CGPDFDictionaryRef info = CGPDFDocumentGetInfo(cg_doc);
  CGPDFDictionaryRef catalog = CGPDFDocumentGetCatalog(cg_doc);
#else
  void *doc = (void *)Nativeint_val(doc_v);
  if (!doc || !pdfium_load()) CAMLreturn(out);
  int version;
  if (pdfium.file_version && pdfium.file_version(doc, &version)) {
    major = version / 10;
    minor = version % 10;
  }
#endif
  for (size_t i = sizeof(keys) / sizeof(keys[0]); i-- > 0;) {
    if (i == 0) {
      if (!major) continue;
      char version_text[32];
      snprintf(version_text, sizeof(version_text), "%d.%d", major, minor);
      text = caml_copy_string(version_text);
    } else {
#if defined(__APPLE__)
      text = i == 1 ? pdf_metadata_value(catalog, "Lang") : pdf_metadata_value(info, keys[i]);
#else
      text = pdf_metadata_value(doc, keys[i], i == 1);
#endif
    }
    if (caml_string_length(text) == 0) continue;
    key = caml_copy_string(keys[i]);
    field = caml_alloc_tuple(2);
    Store_field(field, 0, key);
    Store_field(field, 1, text);
    out = pdf_cons(field, out);
  }
  CAMLreturn(out);
}
