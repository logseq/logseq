#pragma once

#include <windows.h>
#include <commctrl.h>
#include <dwmapi.h>

/* SDL keeps WS_CAPTION on resizable borderless windows and handles
   WM_NCCALCSIZE, including the maximized work area. Give DWM first
   refusal before SDL maps the entire draggable strip to HTCAPTION. */
static LRESULT CALLBACK caption_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp,
                                     UINT_PTR id, DWORD_PTR data) {
  (void)data;
  LRESULT result;
  if (msg == WM_NCDESTROY)
    RemoveWindowSubclass(hwnd, caption_proc, id);
  else if (DwmDefWindowProc(hwnd, msg, wp, lp, &result))
    return result;
  return DefSubclassProc(hwnd, msg, wp, lp);
}

static bool install_caption(HWND hwnd) {
  MARGINS margins = {0, 0, GetSystemMetricsForDpi(SM_CYCAPTION, GetDpiForWindow(hwnd)), 0};
  return SetWindowSubclass(hwnd, caption_proc, 0, 0) &&
         SUCCEEDED(DwmExtendFrameIntoClientArea(hwnd, &margins));
}

static bool caption_bounds(HWND hwnd, SIZE *size) {
  RECT buttons, window, client;
  POINT origin = {0};
  if (IsIconic(hwnd) || !IsWindowVisible(hwnd) ||
      FAILED(DwmGetWindowAttribute(hwnd, DWMWA_CAPTION_BUTTON_BOUNDS, &buttons, sizeof buttons)) ||
      IsRectEmpty(&buttons) || !GetWindowRect(hwnd, &window) ||
      !GetClientRect(hwnd, &client) || !ClientToScreen(hwnd, &origin))
    return false;
  size->cx = origin.x + client.right - window.left - buttons.left;
  size->cy = window.top + buttons.bottom - origin.y;
  return size->cx > 0 && size->cy > 0;
}
