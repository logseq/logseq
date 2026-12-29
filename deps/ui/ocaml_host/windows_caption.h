#pragma once

#include <windows.h>
#include <commctrl.h>
#include <dwmapi.h>

static bool caption_rect(HWND hwnd, RECT *buttons) {
  TITLEBARINFOEX info = {0};
  info.cbSize = sizeof(info);
  SendMessageW(hwnd, WM_GETTITLEBARINFOEX, 0, (LPARAM)&info);
  return UnionRect(buttons, &info.rgrect[2], &info.rgrect[5]);
}

/* SDL keeps WS_CAPTION on resizable borderless windows and handles
   WM_NCCALCSIZE, including the maximized work area. */
static LRESULT CALLBACK caption_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp,
                                     UINT_PTR id, DWORD_PTR data) {
  (void)data;
  LRESULT result;
  if (msg == WM_NCDESTROY)
    RemoveWindowSubclass(hwnd, caption_proc, id);
  else if (DwmDefWindowProc(hwnd, msg, wp, lp, &result))
    return result;
  else if (msg == WM_NCHITTEST && IsZoomed(hwnd)) {
    /* Maximized SDL windows can report valid caption rectangles without
       DWM claiming the corresponding hits. */
    POINT pt = {(short)LOWORD(lp), (short)HIWORD(lp)};
    TITLEBARINFOEX info = {0};
    info.cbSize = sizeof(info);
    SendMessageW(hwnd, WM_GETTITLEBARINFOEX, 0, (LPARAM)&info);
    if (PtInRect(&info.rgrect[2], pt)) return HTMINBUTTON;
    if (PtInRect(&info.rgrect[3], pt)) return HTMAXBUTTON;
    if (PtInRect(&info.rgrect[5], pt)) return HTCLOSE;
  }
  return DefSubclassProc(hwnd, msg, wp, lp);
}

static bool install_caption(HWND hwnd) {
  UINT dpi = GetDpiForWindow(hwnd);
  int height = GetSystemMetricsForDpi(SM_CYCAPTION, dpi) +
               GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) +
               GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
  MARGINS margins = {0, 0, height, 0};
  return SetWindowSubclass(hwnd, caption_proc, 0, 0) &&
         SUCCEEDED(DwmExtendFrameIntoClientArea(hwnd, &margins));
}

static bool caption_bounds(HWND hwnd, SIZE *size) {
  RECT buttons, client;
  if (IsIconic(hwnd) || !IsWindowVisible(hwnd) || !caption_rect(hwnd, &buttons) ||
      !GetClientRect(hwnd, &client))
    return false;
  MapWindowPoints(NULL, hwnd, (POINT *)&buttons, 2);
  size->cx = client.right - buttons.left;
  size->cy = buttons.bottom;
  return size->cx > 0 && size->cy > 0;
}
