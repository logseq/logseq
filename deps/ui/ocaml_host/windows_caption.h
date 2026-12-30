#pragma once

#include <stdbool.h>
#include <SDL3/SDL.h>
#include <windows.h>
#include <commctrl.h>
#include <dwmapi.h>

static bool extend_caption(HWND hwnd) {
  UINT dpi = GetDpiForWindow(hwnd);
  int height = GetSystemMetricsForDpi(SM_CYCAPTION, dpi) +
               GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) +
               GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
  MARGINS margins = {0, 0, height, 0};
  return SUCCEEDED(DwmExtendFrameIntoClientArea(hwnd, &margins));
}

static TITLEBARINFOEX caption_info(HWND hwnd) {
  TITLEBARINFOEX info = {0};
  info.cbSize = sizeof(info);
  SendMessageW(hwnd, WM_GETTITLEBARINFOEX, 0, (LPARAM)&info);
  return info;
}

/* SDL keeps WS_CAPTION on resizable borderless windows and handles
   WM_NCCALCSIZE, including the maximized work area. */
static LRESULT CALLBACK caption_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp,
                                     UINT_PTR id, DWORD_PTR data) {
  (void)data;
  LRESULT result;
  if (msg == WM_NCDESTROY)
    RemoveWindowSubclass(hwnd, caption_proc, id);
  else if (msg == WM_DPICHANGED || msg == WM_SETTINGCHANGE)
    extend_caption(hwnd);
  else if ((GetWindowLongW(hwnd, GWL_STYLE) & WS_CAPTION) != WS_CAPTION)
    return DefSubclassProc(hwnd, msg, wp, lp);
  else if (DwmDefWindowProc(hwnd, msg, wp, lp, &result))
    return result;
  else if (msg == WM_NCHITTEST && IsZoomed(hwnd)) {
    /* Maximized SDL windows can report valid caption rectangles without
       DWM claiming the corresponding hits. */
    POINT pt = {(short)LOWORD(lp), (short)HIWORD(lp)};
    TITLEBARINFOEX info = caption_info(hwnd);
    if (PtInRect(&info.rgrect[2], pt)) return HTMINBUTTON;
    if (PtInRect(&info.rgrect[3], pt)) return HTMAXBUTTON;
    if (PtInRect(&info.rgrect[5], pt)) return HTCLOSE;
  }
  return DefSubclassProc(hwnd, msg, wp, lp);
}

static bool install_caption(HWND hwnd) {
  return SetWindowSubclass(hwnd, caption_proc, 0, 0) && extend_caption(hwnd);
}

static bool caption_bounds(HWND hwnd, SIZE *size) {
  TITLEBARINFOEX info = caption_info(hwnd);
  RECT buttons, client;
  if (IsIconic(hwnd) || !IsWindowVisible(hwnd) ||
      !UnionRect(&buttons, &info.rgrect[2], &info.rgrect[5]) ||
      !GetClientRect(hwnd, &client))
    return false;
  MapWindowPoints(NULL, hwnd, (POINT *)&buttons, 2);
  if (buttons.left < 0 || buttons.left >= client.right || buttons.bottom <= 0) return false;
  size->cx = client.right - buttons.left;
  size->cy = buttons.bottom;
  return true;
}

static void set_caption_theme(HWND hwnd, BOOL dark) {
  BOOL previous;
  if (SUCCEEDED(DwmGetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE,
                                      &previous, sizeof(previous))) && previous == dark)
    return;
  if (FAILED(DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark))))
    return;
  /* Older DWM versions cache frame colors until nonclient activation changes. */
  BOOL active = GetForegroundWindow() == hwnd;
  SendMessageW(hwnd, WM_NCACTIVATE, !active, 0);
  SendMessageW(hwnd, WM_NCACTIVATE, active, 0);
}

/* DWM composites behind the client. Retain RGB over a black frame; over
   white, let the frame supply the common white component of each pixel. */
static bool reveal_caption(SDL_Renderer *renderer, int width, int height, bool dark) {
  if (!SDL_FlushRenderer(renderer)) return false;
  SDL_Surface *surface = SDL_GetWindowSurface(SDL_GetRenderWindow(renderer));
  if (!surface) return false;
  SDL_Rect rect = {surface->w - width, 0, width, height};
  if (surface->format != SDL_PIXELFORMAT_XRGB8888 &&
      surface->format != SDL_PIXELFORMAT_ARGB8888)
    return SDL_FillSurfaceRect(surface, &rect, 0);
  if (!SDL_LockSurface(surface)) return false;
  for (int y = 0; y < SDL_min(height, surface->h); ++y) {
    Uint32 *row = (Uint32 *)((Uint8 *)surface->pixels + y * surface->pitch);
    for (int x = SDL_max(0, rect.x); x < surface->w; ++x) {
      Uint32 rgb = row[x] & 0x00ffffff;
      /* Keep at least half of the native glyph contrast even on saturated
         headers: e.g. pure yellow would otherwise mask the buttons entirely. */
      Uint32 r = GetRValue(rgb), g = GetGValue(rgb), b = GetBValue(rgb);
      if (dark) {
        row[x] = RGB(SDL_min(r, 127u), SDL_min(g, 127u), SDL_min(b, 127u));
      } else {
        Uint32 white = SDL_max(128u, SDL_min(SDL_min(r, g), b));
        row[x] = ((255u - white) << 24) |
                 RGB(SDL_max(r, white) - white, SDL_max(g, white) - white,
                     SDL_max(b, white) - white);
      }
    }
  }
  SDL_UnlockSurface(surface);
  return true;
}
