#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define GHOSTTY_STATIC
#include <ghostty/vt.h>

typedef struct {
  GhosttyTerminal terminal;
  GhosttyMouseEncoder mouse_encoder;
  GhosttyMouseEvent mouse_event;
  GhosttyColorScheme scheme;
  GhosttyRenderState render;
  GhosttyRenderStateRowIterator row_iterator;
  GhosttyRenderStateRowCells cells;
  uint16_t cols;
  uint16_t rows;
  uint32_t cell_width;
  uint32_t cell_height;
  uint8_t *replies;
  size_t replies_len;
  size_t replies_cap;
} LsqGhostty;

static int lsq_reserve(uint8_t **data, size_t *len, size_t *cap, size_t extra) {
  if (*len + extra <= *cap) return 1;
  size_t next = *cap == 0 ? 4096 : *cap;
  while (next < *len + extra) next *= 2;
  uint8_t *grown = (uint8_t *)realloc(*data, next);
  if (grown == NULL) return 0;
  *data = grown;
  *cap = next;
  return 1;
}

static int lsq_append(uint8_t **data, size_t *len, size_t *cap,
                      const void *bytes, size_t count) {
  if (!lsq_reserve(data, len, cap, count)) return 0;
  memcpy(*data + *len, bytes, count);
  *len += count;
  return 1;
}

static int lsq_u8(uint8_t **data, size_t *len, size_t *cap, unsigned value) {
  uint8_t byte = (uint8_t)value;
  return lsq_append(data, len, cap, &byte, 1);
}

static int lsq_u16(uint8_t **data, size_t *len, size_t *cap, unsigned value) {
  uint8_t bytes[2] = {
    (uint8_t)((value >> 8) & 0xff),
    (uint8_t)(value & 0xff)
  };
  return lsq_append(data, len, cap, bytes, sizeof(bytes));
}

static int lsq_u32(uint8_t **data, size_t *len, size_t *cap, uint32_t value) {
  uint8_t bytes[4] = {
    (uint8_t)((value >> 24) & 0xff),
    (uint8_t)((value >> 16) & 0xff),
    (uint8_t)((value >> 8) & 0xff),
    (uint8_t)(value & 0xff)
  };
  return lsq_append(data, len, cap, bytes, sizeof(bytes));
}

static int lsq_u64(uint8_t **data, size_t *len, size_t *cap, uint64_t value) {
  uint8_t bytes[8];
  for (int i = 0; i < 8; i++)
    bytes[i] = (uint8_t)((value >> ((7 - i) * 8)) & 0xff);
  return lsq_append(data, len, cap, bytes, sizeof(bytes));
}

static void lsq_patch_u32(uint8_t *data, size_t pos, uint32_t value) {
  data[pos] = (uint8_t)((value >> 24) & 0xff);
  data[pos + 1] = (uint8_t)((value >> 16) & 0xff);
  data[pos + 2] = (uint8_t)((value >> 8) & 0xff);
  data[pos + 3] = (uint8_t)(value & 0xff);
}

static void lsq_reply_write(GhosttyTerminal terminal, void *userdata,
                            const uint8_t *data, size_t len) {
  (void)terminal;
  LsqGhostty *session = (LsqGhostty *)userdata;
  if (session == NULL) return;
  (void)lsq_append(&session->replies, &session->replies_len,
                   &session->replies_cap, data, len);
}

static bool lsq_scheme(GhosttyTerminal terminal, void *userdata, GhosttyColorScheme *out) {
  (void)terminal;
  *out = ((LsqGhostty *)userdata)->scheme;
  return true;
}

static bool lsq_size_report(GhosttyTerminal terminal, void *userdata,
                            GhosttySizeReportSize *out_size) {
  (void)terminal;
  LsqGhostty *session = (LsqGhostty *)userdata;
  if (session == NULL || out_size == NULL) return false;
  out_size->rows = session->rows;
  out_size->columns = session->cols;
  out_size->cell_width = session->cell_width;
  out_size->cell_height = session->cell_height;
  return true;
}

static LsqGhostty *lsq_session(value handle) {
  return (LsqGhostty *)(intnat)Nativeint_val(handle);
}

static void lsq_free_session(LsqGhostty *session) {
  if (session->cells != NULL) ghostty_render_state_row_cells_free(session->cells);
  if (session->row_iterator != NULL) ghostty_render_state_row_iterator_free(session->row_iterator);
  if (session->render != NULL) ghostty_render_state_free(session->render);
  if (session->mouse_event != NULL) ghostty_mouse_event_free(session->mouse_event);
  if (session->mouse_encoder != NULL) ghostty_mouse_encoder_free(session->mouse_encoder);
  if (session->terminal != NULL) ghostty_terminal_free(session->terminal);
  free(session->replies);
  free(session);
}

CAMLprim value logseq_ghostty_create(value vcols, value vrows) {
  CAMLparam2(vcols, vrows);
  CAMLlocal1(result);
  LsqGhostty *session = (LsqGhostty *)calloc(1, sizeof(LsqGhostty));
  if (session == NULL) {
    result = caml_copy_nativeint(0);
    CAMLreturn(result);
  }
  session->cols = (uint16_t)Int_val(vcols);
  session->rows = (uint16_t)Int_val(vrows);
  session->cell_width = 8;
  session->cell_height = 16;

  if (ghostty_terminal_new(NULL, &session->terminal, session->cols, session->rows) != GHOSTTY_SUCCESS ||
      ghostty_mouse_encoder_new(NULL, &session->mouse_encoder) != GHOSTTY_SUCCESS ||
      ghostty_mouse_event_new(NULL, &session->mouse_event) != GHOSTTY_SUCCESS ||
      ghostty_render_state_new(NULL, &session->render) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_iterator_new(NULL, &session->row_iterator) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_cells_new(NULL, &session->cells) != GHOSTTY_SUCCESS) {
    lsq_free_session(session);
    result = caml_copy_nativeint(0);
    CAMLreturn(result);
  }

  GhosttyTerminalModeConfig graphemes = { .mode = GHOSTTY_MODE_GRAPHEME_CLUSTER, .value = true };
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &graphemes);
  ghostty_mouse_encoder_set(session->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL,
                            &(bool){true});
  bool blink = true;
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &blink);
  size_t scrollback_lines = 10000;
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES,
                       &scrollback_lines);
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_USERDATA, session);
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                       (const void *)lsq_reply_write);
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME,
                       (const void *)lsq_scheme);
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_SIZE,
                       (const void *)lsq_size_report);

  result = caml_copy_nativeint((intnat)session);
  CAMLreturn(result);
}

static GhosttyColorRgb lsq_rgb(value packed) {
  unsigned rgb = Int_val(packed);
  return (GhosttyColorRgb){ .r = rgb >> 16, .g = rgb >> 8, .b = rgb };
}

CAMLprim value logseq_ghostty_theme(value handle, value dark, value fg, value bg, value ansi) {
  LsqGhostty *session = lsq_session(handle);
  GhosttyColorRgb ink = lsq_rgb(fg), paper = lsq_rgb(bg), palette[256];
  session->scheme = Bool_val(dark) ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT;
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &ink);
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &paper);
  ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &ink);
  if (ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT,
                           palette) == GHOSTTY_SUCCESS) {
    for (size_t i = 0; i < Wosize_val(ansi) && i < 16; i++) palette[i] = lsq_rgb(Field(ansi, i));
    ghostty_terminal_set(session->terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, palette);
  }
  return Val_unit;
}

CAMLprim value logseq_ghostty_close(value handle) {
  CAMLparam1(handle);
  LsqGhostty *session = lsq_session(handle);
  if (session != NULL) lsq_free_session(session);
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_ghostty_write(value handle, value bytes, value pos, value len) {
  CAMLparam4(handle, bytes, pos, len);
  LsqGhostty *session = lsq_session(handle);
  size_t start = (size_t)Long_val(pos);
  size_t count = (size_t)Long_val(len);
  if (session != NULL && count > 0)
    ghostty_terminal_vt_write(session->terminal,
                              (const uint8_t *)Bytes_val(bytes) + start, count);
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_ghostty_resize(value handle, value vcols, value vrows,
                                     value vcell_width, value vcell_height) {
  CAMLparam5(handle, vcols, vrows, vcell_width, vcell_height);
  LsqGhostty *session = lsq_session(handle);
  if (session != NULL) {
    session->cols = (uint16_t)Int_val(vcols);
    session->rows = (uint16_t)Int_val(vrows);
    session->cell_width = (uint32_t)Int_val(vcell_width);
    session->cell_height = (uint32_t)Int_val(vcell_height);
    (void)ghostty_terminal_resize(session->terminal, session->cols, session->rows,
                                  session->cell_width, session->cell_height);
  }
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_ghostty_scroll_delta(value handle, value vdelta) {
  CAMLparam2(handle, vdelta);
  LsqGhostty *session = lsq_session(handle);
  if (session != NULL) {
    GhosttyTerminalScrollViewport behavior = {
      .tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA,
      .value = { .delta = (intptr_t)Long_val(vdelta) }
    };
    (void)ghostty_terminal_scroll_viewport(session->terminal, behavior);
  }
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_ghostty_scroll_bottom(value handle) {
  CAMLparam1(handle);
  LsqGhostty *session = lsq_session(handle);
  if (session != NULL) {
    GhosttyTerminalScrollViewport behavior = {
      .tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM,
      .value = { .delta = 0 }
    };
    (void)ghostty_terminal_scroll_viewport(session->terminal, behavior);
  }
  CAMLreturn(Val_unit);
}

static GhosttyPoint viewport_point(value xy) {
  return (GhosttyPoint){ .tag = GHOSTTY_POINT_TAG_VIEWPORT,
    .value.coordinate = { .x = Int_val(Field(xy, 0)), .y = Int_val(Field(xy, 1)) } };
}

CAMLprim value logseq_ghostty_select(value handle, value action) {
  GhosttyTerminal terminal = lsq_session(handle)->terminal;
  GhosttySelection selection = {0};
  GhosttyResult status;
  if (Is_long(action)) {
    if (Int_val(action) == 0) {
      ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, NULL);
      return Val_unit;
    }
    status = ghostty_terminal_select_all(terminal, &selection);
  } else {
    GhosttyGridRef start = {0};
    if (ghostty_terminal_grid_ref(terminal, viewport_point(Field(action, 0)), &start) != GHOSTTY_SUCCESS)
      return Val_unit;
    switch (Tag_val(action)) {
      case 0: { /* Word */
        GhosttyTerminalSelectWordOptions opts = GHOSTTY_INIT_SIZED(GhosttyTerminalSelectWordOptions);
        opts.ref = start;
        status = ghostty_terminal_select_word(terminal, &opts, &selection);
        break;
      }
      case 1: { /* Line */
        GhosttyTerminalSelectLineOptions opts = GHOSTTY_INIT_SIZED(GhosttyTerminalSelectLineOptions);
        opts.ref = start;
        status = ghostty_terminal_select_line(terminal, &opts, &selection);
        break;
      }
      default: /* Range */
        selection.start = start;
        status = ghostty_terminal_grid_ref(terminal, viewport_point(Field(action, 1)), &selection.end);
    }
  }
  ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION,
                       status == GHOSTTY_SUCCESS ? &selection : NULL);
  return Val_unit;
}

CAMLprim value logseq_ghostty_selected(value handle, value xy) {
  GhosttyTerminal terminal = lsq_session(handle)->terminal;
  GhosttySelection selection;
  bool inside = false;
  if (ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) == GHOSTTY_SUCCESS)
    ghostty_terminal_selection_contains(terminal, &selection, viewport_point(xy), &inside);
  return Val_bool(inside);
}

CAMLprim value logseq_ghostty_selection_text(value handle) {
  CAMLparam1(handle);
  CAMLlocal1(text);
  GhosttyTerminal terminal = lsq_session(handle)->terminal;
  GhosttySelection selection;
  GhosttyFormatter formatter;
  if (ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &selection) != GHOSTTY_SUCCESS ||
      ghostty_formatter_terminal_new(NULL, &formatter, terminal) != GHOSTTY_SUCCESS)
    CAMLreturn(Val_none);
  uint8_t *data = NULL;
  size_t len = 0;
  bool unwrap = true;
  bool ok = ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS &&
    ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap) == GHOSTTY_SUCCESS &&
    ghostty_formatter_format_alloc(formatter, NULL, &data, &len) == GHOSTTY_SUCCESS;
  ghostty_formatter_free(formatter);
  if (!ok) CAMLreturn(Val_none);
  if (!len) {
    ghostty_free(NULL, data, len);
    CAMLreturn(Val_none);
  }
  text = caml_alloc_initialized_string(len, (const char *)data);
  ghostty_free(NULL, data, len);
  CAMLreturn(caml_alloc_some(text));
}

CAMLprim value logseq_ghostty_mouse_tracking(value handle, value shift) {
  GhosttyTerminal terminal = lsq_session(handle)->terminal;
  bool tracking = false, capture_shift = false;
  ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking);
  if (!tracking) return Val_false;
  GhosttyTerminalScrollbar view;
  if (ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &view) != GHOSTTY_SUCCESS ||
      view.offset + view.len < view.total)
    return Val_false;
  if (Bool_val(shift)) {
    ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MOUSE_SHIFT_CAPTURE, &capture_shift);
    return Val_bool(capture_shift);
  }
  return Val_true;
}

CAMLprim value logseq_ghostty_mouse(value handle, value action, value button,
                                   value mods, value position) {
  CAMLparam5(handle, action, button, mods, position);
  LsqGhostty *session = lsq_session(handle);
  GhosttyMouseEncoder encoder = session->mouse_encoder;
  GhosttyMouseEvent event = session->mouse_event;
  GhosttyMouseEncoderSize size = GHOSTTY_INIT_SIZED(GhosttyMouseEncoderSize);
  size.cell_width = session->cell_width;
  size.cell_height = session->cell_height;
  size.screen_width = session->cols * size.cell_width;
  size.screen_height = session->rows * size.cell_height;
  ghostty_mouse_encoder_set_from_terminal(encoder, session->terminal);
  ghostty_mouse_encoder_set(encoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size);

  // Ghostty.mouse_action, Ghostty.mouse_button and Lui_window.Input.mods.
  static const GhosttyMouseAction actions[] = {
    GHOSTTY_MOUSE_ACTION_PRESS, GHOSTTY_MOUSE_ACTION_RELEASE, GHOSTTY_MOUSE_ACTION_MOTION
  };
  static const GhosttyMouseButton buttons[] = {
    GHOSTTY_MOUSE_BUTTON_LEFT, GHOSTTY_MOUSE_BUTTON_MIDDLE, GHOSTTY_MOUSE_BUTTON_RIGHT,
    GHOSTTY_MOUSE_BUTTON_FOUR, GHOSTTY_MOUSE_BUTTON_FIVE
  };
  GhosttyMouseAction kind = actions[Int_val(action)];
  bool held = kind != GHOSTTY_MOUSE_ACTION_RELEASE;
  ghostty_mouse_encoder_set(encoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &held);
  ghostty_mouse_event_set_action(event, kind);
  ghostty_mouse_event_set_button(event, buttons[Int_val(button)]);
  ghostty_mouse_event_set_mods(event,
      (Bool_val(Field(mods, 0)) ? GHOSTTY_MODS_CTRL : 0) |
      (Bool_val(Field(mods, 1)) ? GHOSTTY_MODS_SHIFT : 0) |
      (Bool_val(Field(mods, 2)) ? GHOSTTY_MODS_ALT : 0) |
      (Bool_val(Field(mods, 3)) ? GHOSTTY_MODS_SUPER : 0));
  ghostty_mouse_event_set_position(event, (GhosttyMousePosition){
      .x = Int_val(Field(position, 0)), .y = Int_val(Field(position, 1)) });

  uint8_t buf[128];
  size_t len = 0;
  if (ghostty_mouse_encoder_encode(encoder, event, buf, sizeof(buf), &len) != GHOSTTY_SUCCESS)
    len = 0;
  CAMLreturn(caml_alloc_initialized_string(len, (const char *)buf));
}

CAMLprim value logseq_ghostty_mode(value handle, value vmode) {
  CAMLparam2(handle, vmode);
  LsqGhostty *session = lsq_session(handle);
  int enabled = 0;
  if (session != NULL) {
    GhosttyTerminalModeConfig config = {
      .mode = (GhosttyMode)Int_val(vmode),
      .value = false
    };
    if (ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_MODE, &config) == GHOSTTY_SUCCESS)
      enabled = config.value ? 1 : 0;
  }
  CAMLreturn(enabled ? Val_true : Val_false);
}

static int lsq_style_color_rgb(const GhosttyStyleColor *color,
                               const GhosttyRenderStateColors *colors,
                               int *rgb) {
  if (color->tag == GHOSTTY_STYLE_COLOR_RGB) {
    *rgb = ((int)color->value.rgb.r << 16) | ((int)color->value.rgb.g << 8) |
           (int)color->value.rgb.b;
    return 1;
  }
  if (color->tag == GHOSTTY_STYLE_COLOR_PALETTE) {
    GhosttyColorRgb resolved = colors->palette[color->value.palette];
    *rgb = ((int)resolved.r << 16) | ((int)resolved.g << 8) | (int)resolved.b;
    return 1;
  }
  return 0;
}

static int lsq_append_cell_text(uint8_t **out, size_t *len, size_t *cap,
                                GhosttyRenderStateRowCells cells) {
  GhosttyBuffer query = { .ptr = NULL, .cap = 0, .len = 0 };
  GhosttyResult first = ghostty_render_state_row_cells_get(
      cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &query);
  size_t needed = query.len;
  if ((first != GHOSTTY_SUCCESS && first != GHOSTTY_OUT_OF_SPACE) || needed == 0)
    return lsq_u32(out, len, cap, 0);
  uint8_t *text = (uint8_t *)malloc(needed);
  if (text == NULL) return 0;
  GhosttyBuffer buffer = { .ptr = text, .cap = needed, .len = 0 };
  GhosttyResult second = ghostty_render_state_row_cells_get(
      cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &buffer);
  size_t count = second == GHOSTTY_SUCCESS ? buffer.len : 0;
  int ok = lsq_u32(out, len, cap, (uint32_t)count) &&
           lsq_append(out, len, cap, text, count);
  free(text);
  return ok;
}

CAMLprim value logseq_ghostty_frame(value handle) {
  CAMLparam1(handle);
  CAMLlocal1(result);
  LsqGhostty *session = lsq_session(handle);
  uint8_t *out = NULL;
  size_t len = 0;
  size_t cap = 0;
  int ok = 1;

  if (session == NULL ||
      ghostty_render_state_update(session->render, session->terminal) != GHOSTTY_SUCCESS) {
    result = caml_alloc_string(0);
    CAMLreturn(result);
  }

  uint16_t cols = 0;
  uint16_t rows = 0;
  GhosttyRenderStateCursor cursor = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
  GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
  GhosttyTerminalScrollbar scrollbar = { .total = 0, .offset = 0, .len = 0 };
  (void)ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_COLS, &cols);
  (void)ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_ROWS, &rows);
  (void)ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor);
  (void)ghostty_render_state_get(session->render, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors);
  (void)ghostty_terminal_get(session->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &scrollbar);

  ok = ok && lsq_u32(&out, &len, &cap, 0x47545231u);
  ok = ok && lsq_u16(&out, &len, &cap, cols);
  ok = ok && lsq_u16(&out, &len, &cap, rows);
  ok = ok && lsq_u8(&out, &len, &cap,
                    cursor.viewport_has_value && cursor.visible ? 1 : 0);
  ok = ok && lsq_u8(&out, &len, &cap, (unsigned)cursor.visual_style);
  ok = ok && lsq_u8(&out, &len, &cap, cursor.blinking ? 1 : 0);
  ok = ok && lsq_u8(&out, &len, &cap, cursor.wide_tail ? 1 : 0);
  ok = ok && lsq_u16(&out, &len, &cap, cursor.viewport_x);
  ok = ok && lsq_u16(&out, &len, &cap, cursor.viewport_y);
  ok = ok && lsq_u8(&out, &len, &cap, colors.cursor_has_value ? 1 : 0);
  ok = ok && lsq_u8(&out, &len, &cap, colors.background.r);
  ok = ok && lsq_u8(&out, &len, &cap, colors.background.g);
  ok = ok && lsq_u8(&out, &len, &cap, colors.background.b);
  ok = ok && lsq_u8(&out, &len, &cap, colors.foreground.r);
  ok = ok && lsq_u8(&out, &len, &cap, colors.foreground.g);
  ok = ok && lsq_u8(&out, &len, &cap, colors.foreground.b);
  ok = ok && lsq_u8(&out, &len, &cap, colors.cursor.r);
  ok = ok && lsq_u8(&out, &len, &cap, colors.cursor.g);
  ok = ok && lsq_u8(&out, &len, &cap, colors.cursor.b);
  ok = ok && lsq_u64(&out, &len, &cap, scrollbar.total);
  ok = ok && lsq_u64(&out, &len, &cap, scrollbar.offset);
  ok = ok && lsq_u64(&out, &len, &cap, scrollbar.len);
  size_t row_count_pos = len;
  ok = ok && lsq_u32(&out, &len, &cap, 0);

  uint32_t row_count = 0;
  if (ok && ghostty_render_state_get(session->render,
                                     GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                                     &session->row_iterator) == GHOSTTY_SUCCESS) {
    while (ok && ghostty_render_state_row_iterator_next(session->row_iterator)) {
      int32_t viewport_y = 0;
      (void)ghostty_render_state_row_get(session->row_iterator,
                                         GHOSTTY_RENDER_STATE_ROW_DATA_VIEWPORT_Y,
                                         &viewport_y);
      if (ghostty_render_state_row_get(session->row_iterator,
                                       GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                       &session->cells) != GHOSTTY_SUCCESS)
        continue;
      row_count++;
      ok = ok && lsq_u32(&out, &len, &cap, (uint32_t)viewport_y);
      size_t cell_count_pos = len;
      ok = ok && lsq_u16(&out, &len, &cap, 0);
      uint32_t cell_count = 0;
      while (ok && ghostty_render_state_row_cells_next(session->cells)) {
        GhosttyStyle style;
        ghostty_style_default(&style);
        (void)ghostty_render_state_row_cells_get(session->cells,
                                                 GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE,
                                                 &style);
        GhosttyColorRgb fg = { 0, 0, 0 };
        GhosttyColorRgb bg = { 0, 0, 0 };
        bool selected = false;
        GhosttyResult fg_result = ghostty_render_state_row_cells_get(
            session->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg);
        GhosttyResult bg_result = ghostty_render_state_row_cells_get(
            session->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg);
        (void)ghostty_render_state_row_cells_get(session->cells,
                                                 GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_SELECTED,
                                                 &selected);
        int underline_rgb = 0;
        int underline_has = lsq_style_color_rgb(&style.underline_color, &colors,
                                                &underline_rgb);
        GhosttyCell raw;
        GhosttyCellWide width;
        ok = ghostty_render_state_row_cells_get(session->cells,
              GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw) == GHOSTTY_SUCCESS &&
             ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &width) == GHOSTTY_SUCCESS;
        if (!ok) break;
        unsigned mask = (fg_result == GHOSTTY_SUCCESS ? 1u : 0u) |
                        (bg_result == GHOSTTY_SUCCESS ? 2u : 0u) |
                        (underline_has ? 4u : 0u) |
                        (width == GHOSTTY_CELL_WIDE_WIDE ? 8u : 0u);
        cell_count++;
        ok = ok && lsq_u16(&out, &len, &cap, cell_count - 1);
        ok = ok && lsq_u16(&out, &len, &cap, (unsigned)style.flags);
        ok = ok && lsq_u8(&out, &len, &cap, selected ? 1 : 0);
        ok = ok && lsq_u8(&out, &len, &cap, mask);
        ok = ok && lsq_u8(&out, &len, &cap, fg.r);
        ok = ok && lsq_u8(&out, &len, &cap, fg.g);
        ok = ok && lsq_u8(&out, &len, &cap, fg.b);
        ok = ok && lsq_u8(&out, &len, &cap, bg.r);
        ok = ok && lsq_u8(&out, &len, &cap, bg.g);
        ok = ok && lsq_u8(&out, &len, &cap, bg.b);
        ok = ok && lsq_u8(&out, &len, &cap, (unsigned)((underline_rgb >> 16) & 0xff));
        ok = ok && lsq_u8(&out, &len, &cap, (unsigned)((underline_rgb >> 8) & 0xff));
        ok = ok && lsq_u8(&out, &len, &cap, (unsigned)(underline_rgb & 0xff));
        ok = ok && lsq_append_cell_text(&out, &len, &cap, session->cells);
      }
      if (ok) {
        out[cell_count_pos] = (uint8_t)((cell_count >> 8) & 0xff);
        out[cell_count_pos + 1] = (uint8_t)(cell_count & 0xff);
      }
    }
  }
  if (ok) lsq_patch_u32(out, row_count_pos, row_count);

  if (!ok) {
    free(out);
    result = caml_alloc_string(0);
  } else {
    result = caml_alloc_string(len);
    memcpy(Bytes_val(result), out, len);
    free(out);
  }
  CAMLreturn(result);
}

CAMLprim value logseq_ghostty_take_replies(value handle) {
  CAMLparam1(handle);
  CAMLlocal1(result);
  LsqGhostty *session = lsq_session(handle);
  size_t count = session == NULL ? 0 : session->replies_len;
  result = caml_alloc_string(count);
  if (count > 0) {
    memcpy(Bytes_val(result), session->replies, count);
    session->replies_len = 0;
  }
  CAMLreturn(result);
}
