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

/* DWM composites the buttons behind the extended client area. Clear the
   software framebuffer after the opaque application texture is copied. */
static bool reveal_caption(SDL_Renderer *renderer, int width, int height) {
  if (!SDL_FlushRenderer(renderer)) return false;
  SDL_Surface *surface = SDL_GetWindowSurface(SDL_GetRenderWindow(renderer));
  if (!surface) return false;
  SDL_Rect rect = {surface->w - width, 0, width, height};
  return SDL_FillSurfaceRect(surface, &rect, 0);
}
