/* Render libadwaita window controls without loading GTK 4 into the SDL host.
   The default output is a fixed-size sheet of premultiplied RGBA images, ordered by
   state bits (hover, press, keyboard focus, active window) and then role
   (minimize, maximize, close, restore). A failed render exits unsuccessfully. */
#include <adwaita.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static GtkWidget *find_button(GtkWidget *widget, const char *role) {
  if (GTK_IS_BUTTON(widget) && gtk_widget_has_css_class(widget, role)) return widget;
  for (GtkWidget *child = gtk_widget_get_first_child(widget); child;
       child = gtk_widget_get_next_sibling(child)) {
    GtkWidget *result = find_button(child, role);
    if (result) return result;
  }
  return NULL;
}

static gboolean write_button(GtkWidget *button, int width, int height, double scale) {
  GtkWidget *parent = gtk_widget_get_parent(button);
  graphene_rect_t bounds;
  if (!gtk_widget_compute_bounds(button, parent, &bounds) ||
      bounds.size.width <= 0 || bounds.size.height <= 0) return FALSE;

  const double fit = MIN(scale, MIN(width / (double)bounds.size.width,
                                    height / (double)bounds.size.height));
  GtkSnapshot *snapshot = gtk_snapshot_new();
  gtk_widget_snapshot_child(parent, button, snapshot);
  GskRenderNode *node = gtk_snapshot_free_to_node(snapshot);
  if (!node) return FALSE;

  cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height);
  cairo_t *cr = cairo_create(surface);
  cairo_translate(cr, round((width - bounds.size.width * fit) / 2),
                      round((height - bounds.size.height * fit) / 2));
  cairo_scale(cr, fit, fit);
  cairo_translate(cr, -bounds.origin.x, -bounds.origin.y);
  gsk_render_node_draw(node, cr);
  cairo_status_t status = cairo_status(cr);
  cairo_destroy(cr);
  gsk_render_node_unref(node);
  cairo_surface_flush(surface);

  gboolean ok = status == CAIRO_STATUS_SUCCESS;
  if (ok) {
    const unsigned char *pixels = cairo_image_surface_get_data(surface);
    const int stride = cairo_image_surface_get_stride(surface);
    unsigned char row[256 * 4];
    for (int y = 0; y < height && ok; ++y) {
      const uint32_t *line = (const uint32_t *)(pixels + (size_t)y * stride);
      for (int x = 0; x < width; ++x) {
        const uint32_t argb = line[x];
        row[4 * x] = (argb >> 16) & 255;
        row[4 * x + 1] = (argb >> 8) & 255;
        row[4 * x + 2] = argb & 255;
        row[4 * x + 3] = argb >> 24;
      }
      ok = fwrite(row, 4, width, stdout) == (size_t)width;
    }
  }
  cairo_surface_destroy(surface);
  return ok;
}

static void set_snapshot_state(GtkWidget *button, unsigned int bits) {
  GtkStateFlags state = 0;
  if (bits & 1) state |= GTK_STATE_FLAG_PRELIGHT;
  if (bits & 2) state |= GTK_STATE_FLAG_ACTIVE;
  if (bits & 4) state |= GTK_STATE_FLAG_FOCUSED | GTK_STATE_FLAG_FOCUS_VISIBLE;
  if (!(bits & 8)) state |= GTK_STATE_FLAG_BACKDROP;
  gtk_widget_unset_state_flags(button, GTK_STATE_FLAG_BACKDROP);
  gtk_widget_set_state_flags(button, state, FALSE);
}

static gboolean write_geometry(GtkWidget *header, GtkWidget **buttons) {
  graphene_rect_t first, second;
  if (!gtk_widget_compute_bounds(buttons[0], header, &first) ||
      !gtk_widget_compute_bounds(buttons[1], header, &second)) return FALSE;
  double w = 0, h = 0;
  for (int i = 0; i < 4; ++i) {
    graphene_rect_t bounds;
    if (!gtk_widget_compute_bounds(buttons[i], gtk_widget_get_parent(buttons[i]), &bounds))
      return FALSE;
    w = MAX(w, bounds.size.width);
    h = MAX(h, bounds.size.height);
  }
  /* The layout is measured in GTK logical pixels. Keep the protocol
     independent of the producer's byte order. */
  const int metrics[] = { (int)ceil(w), (int)ceil(h),
      (int)round(fabs(second.origin.x - first.origin.x) - first.size.width),
      (int)round(first.origin.x) };
  for (size_t i = 0; i < G_N_ELEMENTS(metrics); ++i)
    if (metrics[i] < 0 || metrics[i] > 255 || fputc(metrics[i], stdout) == EOF)
      return FALSE;
  return TRUE;
}

static gboolean render_state(unsigned int state, int width, int height, double scale) {
  GtkWidget *window = adw_window_new();
  GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  GtkWidget *header = adw_header_bar_new();
  GtkWidget *restore_header = adw_header_bar_new();
  adw_header_bar_set_decoration_layout(ADW_HEADER_BAR(header), "minimize,maximize,close:");
  adw_header_bar_set_decoration_layout(ADW_HEADER_BAR(restore_header), "maximize:");
  gtk_box_append(GTK_BOX(box), header);
  gtk_box_append(GTK_BOX(box), restore_header);
  adw_window_set_content(ADW_WINDOW(window), box);
  GtkWidget *buttons[] = { find_button(header, "minimize"), find_button(header, "maximize"),
                          find_button(header, "close"), find_button(restore_header, "maximize") };
  gboolean ok = FALSE;
  for (size_t i = 0; i < G_N_ELEMENTS(buttons); ++i)
    if (!buttons[i]) goto done;
  GtkWidget *image = gtk_button_get_child(GTK_BUTTON(buttons[3]));
  if (!GTK_IS_IMAGE(image)) goto done;
  gtk_image_set_from_icon_name(GTK_IMAGE(image), "window-restore-symbolic");

  /* A hidden native surface has no frame ticks to validate queued style
     changes. Root a fresh tree for each state and map only the child. */
  gtk_widget_realize(window);
  /* An unpresented surface has no compositor capabilities. SDL applies
     the window commands, so snapshot the GTK controls as enabled. */
  for (size_t i = 0; i < G_N_ELEMENTS(buttons); ++i) {
    gtk_widget_set_sensitive(buttons[i], TRUE);
    set_snapshot_state(buttons[i], state);
  }
  gtk_widget_map(box);
  int natural_width, natural_height;
  gtk_widget_measure(box, GTK_ORIENTATION_HORIZONTAL, -1, NULL, &natural_width, NULL, NULL);
  gtk_widget_measure(box, GTK_ORIENTATION_VERTICAL, natural_width, NULL, &natural_height, NULL, NULL);
  gtk_widget_allocate(box, natural_width, natural_height, -1, NULL);
  if (!width) {
    ok = write_geometry(header, buttons);
    goto done;
  }
  for (size_t i = 0; i < G_N_ELEMENTS(buttons); ++i)
    if (!write_button(buttons[i], width, height, scale)) goto done;
  ok = TRUE;
done:
  gtk_window_destroy(GTK_WINDOW(window));
  return ok;
}

/* Render only the outer decoration. The SDL content must remain visible
   through the center, including the antialiased corners of its own mask. */
static void draw_shadows(GskRenderNode *node, cairo_t *cr, int *radius) {
  if (gsk_render_node_get_node_type(node) == GSK_CONTAINER_NODE) {
    for (guint i = 0; i < gsk_container_node_get_n_children(node); ++i)
      draw_shadows(gsk_container_node_get_child(node, i), cr, radius);
  } else if (gsk_render_node_get_node_type(node) == GSK_ROUNDED_CLIP_NODE) {
    *radius = (int)round(gsk_rounded_clip_node_get_clip(node)->corner[0].width);
  } else if (gsk_render_node_get_node_type(node) == GSK_OUTSET_SHADOW_NODE) {
    const GskRoundedRect *outline = gsk_outset_shadow_node_get_outline(node);
    *radius = (int)round(outline->corner[0].width);
    gsk_render_node_draw(node, cr);
  }
}

/* Two native-endian Cairo ARGB32 nine-slices, active first. The logical
   window occupies the middle half of each square. No window is presented. */
static gboolean write_shadow(int side, gboolean active) {
  GtkWidget *window = adw_window_new();
  gtk_widget_realize(window);
  gtk_widget_add_css_class(window, "csd");
  if (active) gtk_widget_unset_state_flags(window, GTK_STATE_FLAG_BACKDROP);
  else gtk_widget_set_state_flags(window, GTK_STATE_FLAG_BACKDROP, FALSE);
  GtkSnapshot *snapshot = gtk_snapshot_new();
  G_GNUC_BEGIN_IGNORE_DEPRECATIONS
  GtkStyleContext *context = gtk_widget_get_style_context(window);
  gtk_snapshot_render_background(snapshot, context, side / 4, side / 4, side / 2, side / 2);
  gtk_snapshot_render_frame(snapshot, context, side / 4, side / 4, side / 2, side / 2);
  G_GNUC_END_IGNORE_DEPRECATIONS
  GskRenderNode *node = gtk_snapshot_free_to_node(snapshot);
  cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, side, side);
  cairo_t *cr = cairo_create(surface);
  int radius = 0;
  if (node) draw_shadows(node, cr, &radius);
  gboolean ok = node && radius >= 0 && radius < side / 4 &&
                cairo_status(cr) == CAIRO_STATUS_SUCCESS;
  cairo_destroy(cr);
  cairo_surface_flush(surface);
  if (ok) ok = fputc(radius, stdout) != EOF &&
      fwrite(cairo_image_surface_get_data(surface), 4, side * side, stdout) == (size_t)side * side;
  cairo_surface_destroy(surface);
  if (node) gsk_render_node_unref(node);
  gtk_window_destroy(GTK_WINDOW(window));
  return ok;
}

static int dimension(const char *text) {
  char *end;
  const long n = strtol(text, &end, 10);
  return *end || n < 1 || n > 256 ? 0 : (int)n;
}

int main(int argc, char **argv) {
  gboolean measure = argc == 3 && g_str_equal(argv[1], "--geometry");
  gboolean shadow = argc == 4 && g_str_equal(argv[1], "--shadow");
  if (!measure && !shadow && argc != 5) return EXIT_FAILURE;
  const int width = measure || shadow ? 0 : dimension(argv[1]);
  const int height = measure ? 0 : dimension(argv[2]);
  const char *mode = argv[argc - 1];
  char *end;
  const double scale = g_ascii_strtod(measure || shadow ? "1" : argv[3], &end);
  if ((!measure && !shadow && (!width || !height)) || *end || !isfinite(scale) || scale <= 0 ||
      !(g_str_equal(mode, "dark") || g_str_equal(mode, "light")))
    return EXIT_FAILURE;

  gdk_set_allowed_backends("wayland");
  if (!gtk_init_check()) return EXIT_FAILURE;
  adw_init();
  gtk_widget_set_default_direction(GTK_TEXT_DIR_LTR);
  adw_style_manager_set_color_scheme(adw_style_manager_get_default(),
      g_str_equal(mode, "dark") ? ADW_COLOR_SCHEME_FORCE_DARK : ADW_COLOR_SCHEME_FORCE_LIGHT);
  g_object_set(gtk_settings_get_default(), "gtk-enable-animations", FALSE, NULL);

  if (shadow)
    return height && height % 4 == 0 && write_shadow(height, TRUE) &&
           write_shadow(height, FALSE) && fflush(stdout) == 0 ? EXIT_SUCCESS : EXIT_FAILURE;

  for (unsigned int state = 0; state < (measure ? 1u : 16u); ++state)
    if (!render_state(state, width, height, scale)) return EXIT_FAILURE;
  return fflush(stdout) == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
