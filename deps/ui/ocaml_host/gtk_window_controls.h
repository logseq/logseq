/* GTK 3 fallback and theme notifications for the native host. */
#if defined(__linux__)
/* GTK supplies the control faces through its real header bar widgets.
   The offscreen window never owns a visible surface or receives input. */
#define WINDOW_CONTROL_FUNCTIONS(F) \
  F(gtk_init_check) F(gtk_settings_get_default) F(gtk_icon_theme_get_default) \
  F(gtk_icon_theme_has_icon) F(gtk_offscreen_window_new) F(gtk_header_bar_new) \
  F(gtk_header_bar_set_show_close_button) F(gtk_header_bar_set_decoration_layout) \
  F(gtk_container_add) F(gtk_container_forall) F(gtk_container_get_type) \
  F(gtk_button_get_type) F(gtk_bin_get_child) F(gtk_image_set_from_icon_name) \
  F(gtk_image_get_type) F(gtk_image_get_icon_name) \
  F(gtk_widget_show_all) F(gtk_widget_destroy) F(gtk_widget_get_style_context) F(gtk_widget_reset_style) \
  F(gtk_widget_get_screen) F(gtk_style_context_has_class) F(gtk_style_context_add_class) \
  F(gtk_style_context_add_provider_for_screen) \
  F(gtk_css_provider_new) F(gtk_css_provider_load_from_data) F(gtk_widget_draw) \
  F(gtk_widget_set_state_flags) F(gtk_widget_unset_state_flags) \
  F(gtk_widget_get_allocated_width) F(gtk_widget_get_allocated_height) \
  F(gtk_window_set_resizable) F(gtk_widget_get_allocation) F(gtk_widget_size_allocate) \
  F(gtk_widget_translate_coordinates) F(gtk_widget_get_preferred_size)

static struct {
  void *library;
  GtkWidget *window;
  GtkWidget *header;
  bool available;
  unsigned int generation;
#define DECLARE(symbol) __typeof__(&symbol) symbol;
  WINDOW_CONTROL_FUNCTIONS(DECLARE)
#undef DECLARE
} window_controls;

static const char *window_roles[] = {"minimize", "maximize", "close"};
static const char *window_symbols[] = {"window-minimize-symbolic", "window-maximize-symbolic",
                                       "window-close-symbolic", "window-restore-symbolic"};

static void window_control_theme_changed(void) {
  window_controls.generation++;
  SDL_Event event = {.type = SDL_EVENT_SYSTEM_THEME_CHANGED};
  SDL_PushEvent(&event);
}

static void decoration_css_changed(GFileMonitor *monitor, GFile *file, GFile *other,
                                   GFileMonitorEvent event, gpointer data) {
  if (event == G_FILE_MONITOR_EVENT_CHANGES_DONE_HINT || event == G_FILE_MONITOR_EVENT_DELETED)
    window_control_theme_changed();
}

static void watch_decoration_style(LogseqWaylandTitlebar *titlebar) {
  g_autofree char *path = g_build_filename(g_get_user_config_dir(), "gtk-4.0", "gtk.css", NULL);
  g_autoptr(GFile) file = g_file_new_for_path(path);
  titlebar->style_monitor = g_file_monitor_file(file, G_FILE_MONITOR_NONE, NULL, NULL);
  if (titlebar->style_monitor)
    g_signal_connect(titlebar->style_monitor, "changed", G_CALLBACK(decoration_css_changed), NULL);

  GSettingsSchemaSource *source = g_settings_schema_source_get_default();
  if (!source) return;
  g_autoptr(GSettingsSchema) schema =
      g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", TRUE);
  if (!schema || !g_settings_schema_has_key(schema, "gtk-theme")) return;
  titlebar->interface_settings = g_settings_new_full(schema, NULL, NULL);
  g_signal_connect(titlebar->interface_settings, "changed::gtk-theme", G_CALLBACK(gnome_scheme_changed), NULL);
  /* GSettings only sends notifications for keys that have been read. */
  g_autoptr(GVariant) theme = g_settings_get_value(titlebar->interface_settings, "gtk-theme");
}

static void window_control_theme_notify(GObject *settings, GParamSpec *property, gpointer data) {
  window_control_theme_changed();
}

static void window_control_icons_changed(GtkIconTheme *theme, gpointer data) {
  window_control_theme_changed();
}

static void find_window_controls(GtkWidget *widget, gpointer data) {
  if (G_TYPE_CHECK_INSTANCE_TYPE(widget, window_controls.gtk_button_get_type())) {
    GtkStyleContext *style = window_controls.gtk_widget_get_style_context(widget);
    for (size_t i = 0; i < SDL_arraysize(window_roles); i++)
      if (window_controls.gtk_style_context_has_class(style, window_roles[i]))
        ((GtkWidget **)data)[i] = widget;
  }
  if (G_TYPE_CHECK_INSTANCE_TYPE(widget, window_controls.gtk_container_get_type()))
    window_controls.gtk_container_forall((GtkContainer *)widget, find_window_controls, data);
}

static bool set_window_control_dark(GtkSettings *settings, gboolean dark) {
  gboolean previous;
  g_object_get(settings, "gtk-application-prefer-dark-theme", &previous, NULL);
  if (previous == dark) return false;
  g_object_set(settings, "gtk-application-prefer-dark-theme", dark, NULL);
  return true;
}

static bool load_window_controls(gboolean dark) {
  if (window_controls.library) return window_controls.available;
  window_controls.library = dlopen("libgtk-3.so.0", RTLD_NOW | RTLD_LOCAL);
  if (!window_controls.library) return false;
#define LOAD(symbol) \
  window_controls.symbol = dlsym(window_controls.library, #symbol); \
  if (!window_controls.symbol) return false;
  WINDOW_CONTROL_FUNCTIONS(LOAD)
#undef LOAD
  if (!window_controls.gtk_init_check(NULL, NULL)) return false;
  GtkIconTheme *theme = window_controls.gtk_icon_theme_get_default();
  if (!theme) return false;
  for (size_t i = 0; i < SDL_arraysize(window_symbols); i++)
    if (!window_controls.gtk_icon_theme_has_icon(theme, window_symbols[i])) return false;

  GtkSettings *settings = window_controls.gtk_settings_get_default();
  set_window_control_dark(settings, dark);
  GtkWidget *window = window_controls.gtk_offscreen_window_new();
  GtkWidget *header = window_controls.gtk_header_bar_new();
  window_controls.gtk_window_set_resizable((GtkWindow *)window, TRUE);
  window_controls.gtk_header_bar_set_show_close_button((GtkHeaderBar *)header, TRUE);
  window_controls.gtk_header_bar_set_decoration_layout((GtkHeaderBar *)header, "minimize,maximize,close:");
  window_controls.gtk_container_add((GtkContainer *)window, header);
  /* A snapshot must contain the settled style of the glyph as well as
     the button. Scope the transition override to the offscreen header. */
  window_controls.gtk_style_context_add_class(window_controls.gtk_widget_get_style_context(header),
                                              "logseq-window-snapshot");
  GtkCssProvider *snapshot_style = window_controls.gtk_css_provider_new();
  window_controls.gtk_css_provider_load_from_data(snapshot_style,
      ".logseq-window-snapshot * { transition: none; }", -1, NULL);
  window_controls.gtk_style_context_add_provider_for_screen(window_controls.gtk_widget_get_screen(header),
      (GtkStyleProvider *)snapshot_style, GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  g_object_unref(snapshot_style);
  window_controls.gtk_widget_show_all(window);
  GtkWidget *buttons[3] = {NULL};
  window_controls.gtk_container_forall((GtkContainer *)header, find_window_controls, buttons);
  if (!buttons[0] || !buttons[1] || !buttons[2] ||
      !G_TYPE_CHECK_INSTANCE_TYPE(window_controls.gtk_bin_get_child((GtkBin *)buttons[1]),
                                  window_controls.gtk_image_get_type())) {
    window_controls.gtk_widget_destroy(window);
    return false;
  }
  window_controls.window = window;
  window_controls.header = header;
  window_controls.available = true;
  g_signal_connect(settings, "notify::gtk-theme-name", G_CALLBACK(window_control_theme_notify), NULL);
  g_signal_connect(settings, "notify::gtk-application-prefer-dark-theme", G_CALLBACK(window_control_theme_notify), NULL);
  g_signal_connect(theme, "changed", G_CALLBACK(window_control_icons_changed), NULL);
  return true;
}

#endif

CAMLprim value logseq_gtk_window_controls_available(value dark_v) {
#if defined(__linux__)
  return Val_bool(load_window_controls(Bool_val(dark_v)));
#else
  return Val_false;
#endif
}

CAMLprim value logseq_gtk_window_controls_geometry(value unit_v) {
  CAMLparam1(unit_v);
#if defined(__linux__)
  CAMLlocal1(metrics);
  if (!window_controls.available) CAMLreturn(Val_none);
  GtkRequisition preferred;
  window_controls.gtk_widget_get_preferred_size(window_controls.window, NULL, &preferred);
  GtkAllocation allocation = {0, 0, preferred.width, preferred.height};
  window_controls.gtk_widget_size_allocate(window_controls.window, &allocation);
  GtkWidget *buttons[3] = {NULL};
  GtkWidget *header = window_controls.header;
  window_controls.gtk_container_forall((GtkContainer *)header, find_window_controls, buttons);
  int x[3], y, width[3], height = 0;
  for (int i = 0; i < 3; ++i) {
    if (!buttons[i] || !window_controls.gtk_widget_translate_coordinates(buttons[i], header,
                                                        0, 0, &x[i], &y))
      CAMLreturn(Val_none);
    width[i] = window_controls.gtk_widget_get_allocated_width(buttons[i]);
    height = MAX(height, window_controls.gtk_widget_get_allocated_height(buttons[i]));
    if (width[i] <= 1) CAMLreturn(Val_none);
  }
  if (height <= 1) CAMLreturn(Val_none);
  metrics = caml_alloc_tuple(4);
  Store_field(metrics, 0, Val_int(MAX(width[0], MAX(width[1], width[2]))));
  Store_field(metrics, 1, Val_int(height));
  Store_field(metrics, 2, Val_int(MAX(0, x[1] - x[0] - width[0])));
  Store_field(metrics, 3, Val_int(MAX(0, x[0])));
  CAMLreturn(caml_alloc_some(metrics));
#else
  CAMLreturn(Val_none);
#endif
}

CAMLprim value logseq_gtk_window_controls_set_dark(value dark_v) {
#if defined(__linux__)
  if (window_controls.available) {
    GtkSettings *settings = window_controls.gtk_settings_get_default();
    if (set_window_control_dark(settings, Bool_val(dark_v)))
      window_controls.gtk_widget_reset_style(window_controls.window);
  }
#endif
  return Val_unit;
}

CAMLprim value logseq_gtk_window_control_generation(value unit_v) {
#if defined(__linux__)
  return Val_long(window_controls.generation);
#else
  return Val_long(0);
#endif
}

CAMLprim value logseq_gtk_window_control(value role_v, value geometry_v, value state_v) {
  CAMLparam3(role_v, geometry_v, state_v);
#if defined(__linux__)
  CAMLlocal2(data_v, image_v);
  int role = Int_val(role_v);
  if (!window_controls.available || role < 0 || role > 3) CAMLreturn(Val_none);
  /* GtkHeaderBar can recreate its internal controls on a settings change. */
  GtkWidget *buttons[3] = {NULL};
  window_controls.gtk_container_forall((GtkContainer *)window_controls.header, find_window_controls, buttons);
  GtkWidget *button = buttons[role == 3 ? 1 : role];
  if (!button) CAMLreturn(Val_none);
  GtkStateFlags mask = GTK_STATE_FLAG_PRELIGHT | GTK_STATE_FLAG_ACTIVE | GTK_STATE_FLAG_FOCUSED
                       | GTK_STATE_FLAG_BACKDROP;
  GtkStateFlags state = 0;
  if (Bool_val(Field(state_v, 0))) state |= GTK_STATE_FLAG_PRELIGHT;
  if (Bool_val(Field(state_v, 1))) state |= GTK_STATE_FLAG_ACTIVE;
  if (Bool_val(Field(state_v, 2))) state |= GTK_STATE_FLAG_FOCUSED;
  if (!Bool_val(Field(state_v, 3))) state |= GTK_STATE_FLAG_BACKDROP;
  window_controls.gtk_widget_unset_state_flags(button, mask);
  window_controls.gtk_widget_set_state_flags(button, state, FALSE);

  /* A GtkImage may still hold pixels resolved under the previous style.
     Refresh its symbolic source after setting up the snapshot's state. */
  GtkWidget *image = window_controls.gtk_bin_get_child((GtkBin *)button);
  if (!G_TYPE_CHECK_INSTANCE_TYPE(image, window_controls.gtk_image_get_type())) CAMLreturn(Val_none);
  GtkIconSize icon_size = GTK_ICON_SIZE_MENU;
  window_controls.gtk_image_get_icon_name((GtkImage *)image, NULL, &icon_size);
  window_controls.gtk_image_set_from_icon_name((GtkImage *)image, window_symbols[role], icon_size);

  int width = Int_val(Field(geometry_v, 0)), height = Int_val(Field(geometry_v, 1));
  double scale = Double_val(Field(geometry_v, 2));
  cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, width, height);
  cairo_t *cr = cairo_create(surface);
  /* Reallocate after changing the maximize image or GTK's theme. */
  GtkAllocation allocation;
  window_controls.gtk_widget_get_allocation(window_controls.window, &allocation);
  window_controls.gtk_widget_size_allocate(window_controls.window, &allocation);
  int gtk_width = window_controls.gtk_widget_get_allocated_width(button);
  int gtk_height = window_controls.gtk_widget_get_allocated_height(button);
  double fit = MIN(scale, MIN((double)width / gtk_width, (double)height / gtk_height));
  cairo_translate(cr, floor((width - gtk_width * fit) / 2.0),
                      floor((height - gtk_height * fit) / 2.0));
  cairo_scale(cr, fit, fit);
  window_controls.gtk_widget_draw(button, cr);
  cairo_destroy(cr);
  cairo_surface_flush(surface);

  data_v = caml_alloc_string((size_t)width * height * 4);
  unsigned char *out = (unsigned char *)Bytes_val(data_v);
  const unsigned char *source = cairo_image_surface_get_data(surface);
  int stride = cairo_image_surface_get_stride(surface);
  for (int y = 0; y < height; ++y) {
    const uint32_t *in = (const uint32_t *)(source + (size_t)y * stride);
    for (int x = 0; x < width; ++x, out += 4) {
      uint32_t argb = in[x];
      out[0] = (argb >> 16) & 255;
      out[1] = (argb >> 8) & 255;
      out[2] = argb & 255;
      out[3] = argb >> 24;
    }
  }
  cairo_surface_destroy(surface);
  image_v = caml_alloc_some(data_v);
  CAMLreturn(image_v);
#else
  CAMLreturn(Val_none);
#endif
}
