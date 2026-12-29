/* Included after the shared SDL hit test and window state helpers.
   Keep Wayland objects and native input handling local to each window. */
#if defined(__linux__)
#include "wayland_shadow.h"
static GSettings *gnome_wm_settings;
static bool gnome_layout_changed;

static void gnome_button_layout_changed(GSettings *settings, gchar *key, gpointer data) {
  gnome_layout_changed = true;
}

typedef struct {
  WindowShadow shadow;
  GFileMonitor *style_monitor;
  GSettings *interface_settings;
  SDL_Window *window;
  struct wl_surface *surface;
  struct wl_registry *registry;
  GList *seats;
  bool server_decorations, double_click;
} LogseqWaylandTitlebar;

typedef struct {
  LogseqWaylandTitlebar *titlebar;
  uint32_t name;
  struct wl_seat *seat;
  struct wl_pointer *pointer;
  SDL_Point point, last_click;
  uint32_t last_time;
  bool focused, have_click, decorating;
} LogseqWaylandSeat;

static void titlebar_pointer_enter(void *data, struct wl_pointer *pointer, uint32_t serial,
                                   struct wl_surface *surface, wl_fixed_t x, wl_fixed_t y) {
  LogseqWaylandSeat *seat = data;
  seat->decorating = false;
  seat->focused = surface == seat->titlebar->surface;
  seat->point = (SDL_Point){wl_fixed_to_int(x), wl_fixed_to_int(y)};
}

static void titlebar_pointer_leave(void *data, struct wl_pointer *pointer, uint32_t serial,
                                   struct wl_surface *surface) {
  ((LogseqWaylandSeat *)data)->focused = false;
}

static void titlebar_pointer_motion(void *data, struct wl_pointer *pointer, uint32_t time,
                                    wl_fixed_t x, wl_fixed_t y) {
  LogseqWaylandSeat *seat = data;
  seat->point = (SDL_Point){wl_fixed_to_int(x), wl_fixed_to_int(y)};
  if (seat->have_click &&
      (abs(seat->point.x - seat->last_click.x) > 5 ||
       abs(seat->point.y - seat->last_click.y) > 5)) {
    seat->have_click = false;
  }
}

static void titlebar_pointer_button(void *data, struct wl_pointer *pointer, uint32_t serial,
                                    uint32_t time, uint32_t button, uint32_t button_state) {
  LogseqWaylandSeat *seat = data;
  LogseqWaylandTitlebar *titlebar = seat->titlebar;
  if (button == BTN_LEFT) seat->decorating = false;
  if (button_state != WL_POINTER_BUTTON_STATE_PRESSED) return;
  SDL_HitTestResult hit = seat->focused
      ? logseq_hit_test(titlebar->window, &seat->point,
                       logseq_get_window_data(titlebar->window, logseq_window_key))
      : SDL_HITTEST_NORMAL;
  if (button != BTN_LEFT) {
    seat->have_click = false;
    if (button == BTN_RIGHT && hit == SDL_HITTEST_DRAGGABLE) {
      struct wl_proxy *toplevel = SDL_GetPointerProperty(SDL_GetWindowProperties(titlebar->window),
          SDL_PROP_WINDOW_WAYLAND_XDG_TOPLEVEL_POINTER, NULL);
      /* SDL owns the xdg-shell proxy. Use the stable v1 request with the
         same seat and serial that delivered this secondary press. */
      enum { XDG_TOPLEVEL_SHOW_WINDOW_MENU = 4 };
      if (toplevel) wl_proxy_marshal(toplevel, XDG_TOPLEVEL_SHOW_WINDOW_MENU,
                                    seat->seat, serial, seat->point.x, seat->point.y);
    }
    return;
  }
  /* Mutter temporarily withdraws keyboard focus during its move/resize
     grab. Preserve the active decoration until the pointer returns. */
  seat->decorating = hit != SDL_HITTEST_NORMAL;
  if (hit != SDL_HITTEST_DRAGGABLE) {
    seat->have_click = false;
    return;
  }
  if (seat->have_click && time - seat->last_time <= 400 &&
      abs(seat->point.x - seat->last_click.x) <= 5 &&
      abs(seat->point.y - seat->last_click.y) <= 5) {
    seat->have_click = false;
    titlebar->double_click = true;
    /* SDL consumes both titlebar presses while requesting compositor moves.
       Wake the host so it can toggle maximize outside Wayland dispatch. */
    SDL_Event event = { .window = {
      .type = SDL_EVENT_WINDOW_HIT_TEST, .windowID = SDL_GetWindowID(titlebar->window)
    }};
    SDL_PushEvent(&event);
  } else {
    seat->have_click = true;
    seat->last_click = seat->point;
    seat->last_time = time;
  }
}

static void titlebar_pointer_axis(void *data, struct wl_pointer *pointer, uint32_t time,
                                  uint32_t axis, wl_fixed_t value) {}

static void titlebar_pointer_frame(void *data, struct wl_pointer *pointer) {}
static void titlebar_pointer_axis_source(void *data, struct wl_pointer *pointer, uint32_t source) {}
static void titlebar_pointer_axis_stop(void *data, struct wl_pointer *pointer, uint32_t time,
                                       uint32_t axis) {}
static void titlebar_pointer_axis_discrete(void *data, struct wl_pointer *pointer, uint32_t axis,
                                           int32_t discrete) {}

static const struct wl_pointer_listener titlebar_pointer_listener = {
  .enter = titlebar_pointer_enter, .leave = titlebar_pointer_leave,
  .motion = titlebar_pointer_motion, .button = titlebar_pointer_button,
  .axis = titlebar_pointer_axis, .frame = titlebar_pointer_frame,
  .axis_source = titlebar_pointer_axis_source, .axis_stop = titlebar_pointer_axis_stop,
  .axis_discrete = titlebar_pointer_axis_discrete
};

static void titlebar_seat_capabilities(void *data, struct wl_seat *wl_seat, uint32_t caps) {
  LogseqWaylandSeat *seat = data;
  if (caps & WL_SEAT_CAPABILITY_POINTER) {
    if (!seat->pointer) {
      seat->pointer = wl_seat_get_pointer(wl_seat);
      if (seat->pointer) wl_pointer_add_listener(seat->pointer, &titlebar_pointer_listener, seat);
    }
  } else if (seat->pointer) {
    wl_pointer_release(seat->pointer);
    seat->pointer = NULL;
    seat->decorating = false;
    seat->focused = false;
    seat->have_click = false;
  }
}

static void titlebar_seat_name(void *data, struct wl_seat *seat, const char *name) {}

static const struct wl_seat_listener titlebar_seat_listener = {
  .capabilities = titlebar_seat_capabilities, .name = titlebar_seat_name
};

static void titlebar_registry_global(void *data, struct wl_registry *registry, uint32_t name,
                                     const char *interface, uint32_t version) {
  LogseqWaylandTitlebar *titlebar = data;
  WindowShadow *shadow = &titlebar->shadow;
  if (!strcmp(interface, wl_compositor_interface.name))
    shadow->compositor = wl_registry_bind(registry, name, &wl_compositor_interface, 1);
  if (!strcmp(interface, wl_subcompositor_interface.name))
    shadow->subcompositor = wl_registry_bind(registry, name, &wl_subcompositor_interface, 1);
  if (!strcmp(interface, wl_shm_interface.name))
    shadow->shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
  if (!strcmp(interface, "gtk_shell1"))
    shadow->gtk_shell_name = name;
  if (strcmp(interface, "zxdg_decoration_manager_v1") == 0) titlebar->server_decorations = true;
  if (strcmp(interface, wl_seat_interface.name) != 0 || version < 5) return;

  LogseqWaylandSeat *seat = g_new0(LogseqWaylandSeat, 1);
  seat->seat = wl_registry_bind(registry, name, &wl_seat_interface, 5);
  if (!seat->seat) {
    g_free(seat);
    return;
  }
  seat->titlebar = titlebar;
  seat->name = name;
  wl_seat_add_listener(seat->seat, &titlebar_seat_listener, seat);
  titlebar->seats = g_list_prepend(titlebar->seats, seat);
}

static void titlebar_seat_free(gpointer data) {
  LogseqWaylandSeat *seat = data;
  if (seat->pointer) wl_pointer_release(seat->pointer);
  wl_seat_release(seat->seat);
  g_free(seat);
}

static void titlebar_registry_remove(void *data, struct wl_registry *registry, uint32_t name) {
  LogseqWaylandTitlebar *titlebar = data;
  for (GList *link = titlebar->seats; link; link = link->next) {
    LogseqWaylandSeat *seat = link->data;
    if (seat->name == name) {
      titlebar->seats = g_list_delete_link(titlebar->seats, link);
      titlebar_seat_free(seat);
      return;
    }
  }
}

static const struct wl_registry_listener titlebar_registry_listener = {
  .global = titlebar_registry_global, .global_remove = titlebar_registry_remove
};

static void titlebar_destroy(void *data) {
  LogseqWaylandTitlebar *titlebar = data;
  g_clear_object(&titlebar->style_monitor);
  g_clear_object(&titlebar->interface_settings);
  shadow_destroy(&titlebar->shadow);
  g_list_free_full(titlebar->seats, titlebar_seat_free);
  if (titlebar->registry) wl_registry_destroy(titlebar->registry);
  g_free(titlebar);
}

static void watch_decoration_style(LogseqWaylandTitlebar *titlebar);
static const char *wayland_titlebar_key = "logseq-wayland-titlebar";
#endif

CAMLprim value logseq_gnome_enable_csd(value id) {
#if defined(__linux__)
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id));
  SDL_PropertiesID props = SDL_GetWindowProperties(window);
  struct wl_display *display = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_DISPLAY_POINTER, NULL);
  struct wl_surface *surface = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, NULL);
  if (!display || !surface) return Val_false;

  /* SDL has the initial toplevel size and has yet to present a client buffer.
     Leave decoration negotiation to SDL on compositors offering server frames. */
  LogseqWaylandTitlebar *titlebar = g_new0(LogseqWaylandTitlebar, 1);
  titlebar->window = window;
  titlebar->surface = surface;
  titlebar->registry = wl_display_get_registry(display);
  LogseqWindowState *state = logseq_window_state(window);
  if (!titlebar->registry ||
      wl_registry_add_listener(titlebar->registry, &titlebar_registry_listener, titlebar) != 0 ||
      wl_display_roundtrip(display) < 0 || titlebar->server_decorations || !titlebar->seats ||
      !shadow_create(&titlebar->shadow, surface) ||
      !SDL_SetWindowHitTest(window, logseq_hit_test, state)) {
    titlebar_destroy(titlebar);
    return Val_false;
  }
  if (!SDL_SetWindowBordered(window, false)) {
    SDL_SetWindowHitTest(window, NULL, NULL);
    titlebar_destroy(titlebar);
    return Val_false;
  }
  if (titlebar->shadow.gtk_shell_name)
    shadow_watch_tiles(&titlebar->shadow, titlebar->registry, titlebar->shadow.gtk_shell_name, surface);
  watch_decoration_style(titlebar);
  state->client_decorated = true;
  logseq_set_window_data(window, wayland_titlebar_key, titlebar);
  return Val_true;
#else
  return Val_false;
#endif
}

#if defined(__linux__)
static bool decoration_active(LogseqWaylandTitlebar *titlebar) {
  if (SDL_GetWindowFlags(titlebar->window) & SDL_WINDOW_INPUT_FOCUS) return true;
  for (GList *link = titlebar->seats; link; link = link->next)
    if (((LogseqWaylandSeat *)link->data)->decorating) return true;
  return false;
}
#endif

CAMLprim value logseq_gnome_decoration_active(value id) {
#if defined(__linux__)
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id));
  LogseqWaylandTitlebar *titlebar = logseq_get_window_data(window, wayland_titlebar_key);
  if (titlebar) return Val_bool(decoration_active(titlebar));
#endif
  return Val_false;
}

CAMLprim value logseq_gnome_update_shadow(value id, value fallback_radius, value dark,
                                          value generation, value sheet) {
#if defined(__linux__)
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id));
  LogseqWaylandTitlebar *titlebar = logseq_get_window_data(window, wayland_titlebar_key);
  if (titlebar) {
    SDL_WindowFlags flags = SDL_GetWindowFlags(window);
    bool floating = !titlebar->shadow.tiled && !(flags & (SDL_WINDOW_MAXIMIZED | SDL_WINDOW_FULLSCREEN));
    bool active = decoration_active(titlebar);
    const unsigned char *image = NULL;
    int radius = Int_val(fallback_radius);
    if (Is_some(sheet)) {
      value data = Some_val(sheet);
      if (caml_string_length(data) != 2 * shadow_stride) caml_invalid_argument("shadow sheet");
      image = Bytes_val(data) + (active ? 0 : shadow_stride);
      radius = *image++;
      if (radius >= shadow_pad) caml_invalid_argument("shadow radius");
    }
    shadow_update(&titlebar->shadow, window, radius, Bool_val(dark), floating,
                  active, Int_val(generation), image);
    return Val_int(floating ? radius : 0);
  }
#endif
  return Val_int(0);
}

CAMLprim value logseq_gnome_take_double_click(value id) {
#if defined(__linux__)
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id));
  LogseqWaylandTitlebar *titlebar = logseq_get_window_data(window, wayland_titlebar_key);
  if (titlebar && titlebar->double_click) {
    titlebar->double_click = false;
    return Val_true;
  }
#endif
  return Val_false;
}

CAMLprim value logseq_gnome_disable_csd(value id) {
#if defined(__linux__)
  SDL_Window *window = SDL_GetWindowFromID(Int_val(id));
  LogseqWaylandTitlebar *titlebar = logseq_get_window_data(window, wayland_titlebar_key);
  if (titlebar) {
    logseq_set_window_data(window, wayland_titlebar_key, NULL);
    titlebar_destroy(titlebar);
    ((LogseqWindowState *)logseq_get_window_data(window, logseq_window_key))->client_decorated = false;
  }
#endif
  return Val_unit;
}

CAMLprim value logseq_gnome_button_layout(value unit_v) {
  CAMLparam1(unit_v);
#if defined(__linux__)
  if (!gnome_wm_settings) {
    GSettingsSchemaSource *source = g_settings_schema_source_get_default();
    if (source) {
      g_autoptr(GSettingsSchema) schema =
          g_settings_schema_source_lookup(source, "org.gnome.desktop.wm.preferences", TRUE);
      if (schema && g_settings_schema_has_key(schema, "button-layout")) {
        gnome_wm_settings = g_settings_new_full(schema, NULL, NULL);
        g_signal_connect(gnome_wm_settings, "changed::button-layout",
                         G_CALLBACK(gnome_button_layout_changed), NULL);
      }
    }
  }
  if (gnome_wm_settings) {
    g_autofree char *layout = g_settings_get_string(gnome_wm_settings, "button-layout");
    CAMLreturn(caml_alloc_some(caml_copy_string(layout)));
  }
#endif
  CAMLreturn(Val_none);
}

CAMLprim value logseq_gnome_take_layout_change(value unit_v) {
#if defined(__linux__)
  bool changed = gnome_layout_changed;
  gnome_layout_changed = false;
  return Val_bool(changed);
#else
  return Val_false;
#endif
}
