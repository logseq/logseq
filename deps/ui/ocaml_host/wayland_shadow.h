/* A synchronized, input-transparent surface below SDL's content. SDL keeps
   ownership of the xdg geometry, input coordinates and parent commit. */
#include <math.h>
#include <sys/mman.h>

typedef struct {
  struct wl_compositor *compositor;
  struct wl_subcompositor *subcompositor;
  struct wl_shm *shm;
  struct wl_surface *surface;
  struct wl_subsurface *sub;
  struct wl_proxy *gtk_surface;
  uint32_t gtk_shell_name;
  int width, height, generation;
  bool focused, dark, tiled;
} WindowShadow;

/* SDL consumes xdg_toplevel.configure without exposing tiled state. Use
   only the v1 get_gtk_surface/configure subset of GTK's gtk-shell.xml
   on Mutter, without replacing SDL's listener or creating a GtkWindow. */
static void shadow_configure(void *data, struct wl_proxy *proxy, struct wl_array *states) {
  WindowShadow *shadow = data;
  uint32_t *state;
  shadow->tiled = false;
  wl_array_for_each(state, states)
    if (*state == 1) shadow->tiled = true; /* GTK_SURFACE1_STATE_TILED */
}

static void shadow_watch_tiles(WindowShadow *shadow, struct wl_registry *registry,
                               uint32_t name, struct wl_surface *parent) {
  static const struct wl_interface *scalar[] = {NULL};
  static const struct wl_message configure = {"configure", "a", scalar};
  static const struct wl_interface surface = {"gtk_surface1", 1, 0, NULL, 1, &configure};
  static const struct wl_interface *args[] = {&surface, &wl_surface_interface};
  static const struct wl_message get_surface = {"get_gtk_surface", "no", args};
  static const struct wl_message capabilities = {"capabilities", "u", scalar};
  static const struct wl_interface shell = {"gtk_shell1", 1, 1, &get_surface, 1, &capabilities};
  static void (*listener[])(void) = {(void (*)(void))shadow_configure};
  struct wl_proxy *gtk = wl_registry_bind(registry, name, &shell, 1);
  if (!gtk) return;
  shadow->gtk_surface = wl_proxy_marshal_constructor(gtk, 0, &surface, NULL, parent);
  if (shadow->gtk_surface) wl_proxy_add_listener(shadow->gtk_surface, listener, shadow);
  wl_proxy_destroy(gtk);
}

static bool shadow_create(WindowShadow *shadow, struct wl_surface *parent) {
  if (!shadow->compositor || !shadow->subcompositor || !shadow->shm) return false;
  shadow->surface = wl_compositor_create_surface(shadow->compositor);
  if (!shadow->surface) return false;
  shadow->sub = wl_subcompositor_get_subsurface(shadow->subcompositor, shadow->surface, parent);
  if (!shadow->sub) return false;
  struct wl_region *empty = wl_compositor_create_region(shadow->compositor);
  if (!empty) return false;
  wl_surface_set_input_region(shadow->surface, empty);
  wl_region_destroy(empty);
  wl_subsurface_place_below(shadow->sub, parent);
  return true;
}

static void shadow_destroy(WindowShadow *shadow) {
  if (shadow->gtk_surface) wl_proxy_destroy(shadow->gtk_surface);
  if (shadow->sub) wl_subsurface_destroy(shadow->sub);
  if (shadow->surface) wl_surface_destroy(shadow->surface);
  if (shadow->shm) wl_shm_destroy(shadow->shm);
  if (shadow->subcompositor) wl_subcompositor_destroy(shadow->subcompositor);
  if (shadow->compositor) wl_compositor_destroy(shadow->compositor);
}

enum { shadow_side = 256, shadow_pad = shadow_side / 4,
       shadow_stride = 1 + 4 * shadow_side * shadow_side };

/* Keep the corners intact and repeat only the center row and column. */
static int shadow_sample(int p, int length) {
  int edge = MIN(length, shadow_side) / 2;
  if (p < edge) return p;
  if (p >= length - edge) return shadow_side - (length - p);
  return shadow_side / 2;
}

static struct wl_buffer *shadow_buffer(WindowShadow *shadow, int width, int height,
                                       int radius, bool focused, bool dark, const unsigned char *image) {
  if (width > INT_MAX - 2 * shadow_pad || height > INT_MAX - 2 * shadow_pad) return NULL;
  int w = width + 2 * shadow_pad, h = height + 2 * shadow_pad;
  if (w > INT_MAX / 4 / h) return NULL;
  int size = w * h * 4;
  int fd = memfd_create("logseq-shadow", MFD_CLOEXEC);
  if (fd < 0) return NULL;
  struct wl_buffer *buffer = NULL;
  if (ftruncate(fd, size) == 0) {
    uint32_t *pixels = mmap(NULL, size, PROT_WRITE, MAP_SHARED, fd, 0);
    if (pixels != MAP_FAILED) {
      /* The new file is zero-filled. Skip the transparent center and
         compute only the rounded perimeter in surface coordinates. */
      for (int y = 0; y < h; ++y) {
        double dy = fmax(0, shadow_pad + radius - fmin(y + .5, h - y - .5));
        for (int x = 0; x < w; ++x) {
          if (dy == 0 && x == shadow_pad + radius) x = w - shadow_pad - radius;
          if (image) {
            int index = shadow_sample(y, h) * shadow_side + shadow_sample(x, w);
            memcpy(&pixels[y * w + x], image + 4 * index, 4);
            continue;
          }
          /* GTK 3 fallback when the libadwaita helper is unavailable. */
          double dx = fmax(0, shadow_pad + radius - fmin(x + .5, w - x - .5));
          double d = sqrt(dx * dx + dy * dy) - radius;
          if (d < -1 || d >= shadow_pad) continue;
          double blur = (focused ? 53 : 26) * exp(-fmax(0, d) / 15) *
                        (1 - d / shadow_pad) * (0.75 + 0.5 * y / h);
          double line = fmax(0, 1 - fabs(d - .5)) * (dark ? 40 : 33);
          uint32_t alpha = (uint32_t)(blur + line);
          pixels[y * w + x] = (alpha << 24) | (dark ? (uint32_t)line * 0x010101 : 0);
        }
      }
      munmap(pixels, size);
      struct wl_shm_pool *pool = wl_shm_create_pool(shadow->shm, fd, size);
      if (pool) {
        buffer = wl_shm_pool_create_buffer(pool, 0, w, h, w * 4, WL_SHM_FORMAT_ARGB8888);
        wl_shm_pool_destroy(pool);
      }
    }
  }
  close(fd);
  return buffer;
}

static void shadow_update(WindowShadow *shadow, SDL_Window *window, int radius,
                          bool dark, bool floating, bool focused, int generation,
                          const unsigned char *image) {
  int w = 0, h = 0;
  if (floating) {
    if (!SDL_GetWindowSize(window, &w, &h) || w <= 0 || h <= 0) return;
  }
  if (shadow->width == w && shadow->height == h &&
      (!w || (shadow->focused == focused && shadow->dark == dark &&
              shadow->generation == generation))) return;
  struct wl_buffer *buffer = NULL;
  if (w) {
    buffer = shadow_buffer(shadow, w, h, MIN(radius, MIN(w, h) / 2), focused, dark, image);
    if (!buffer) return;
    wl_subsurface_set_position(shadow->sub, -shadow_pad, -shadow_pad);
  }
  wl_surface_attach(shadow->surface, buffer, 0, 0);
  wl_surface_damage(shadow->surface, 0, 0, INT_MAX, INT_MAX);
  wl_surface_commit(shadow->surface);
  /* Immutable, one-shot buffers can be released immediately after commit. */
  if (buffer) wl_buffer_destroy(buffer);
  shadow->width = w;
  shadow->height = h;
  shadow->focused = focused;
  shadow->dark = dark;
  shadow->generation = generation;
}
