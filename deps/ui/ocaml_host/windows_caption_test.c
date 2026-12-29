#include <stdbool.h>
#include <stdio.h>
#include <SDL3/SDL.h>
#include "windows_caption.h"

static SDL_HitTestResult SDLCALL drag(SDL_Window *window, const SDL_Point *p, void *data) {
  (void)window;
  (void)data;
  return p->y < 48 ? SDL_HITTEST_DRAGGABLE : SDL_HITTEST_NORMAL;
}

static void paint(SDL_Renderer *renderer, HWND hwnd) {
  for (int i = 0; i < 24; i++) {
    SDL_PumpEvents();
    SIZE size;
    SDL_Surface *surface = SDL_GetWindowSurface(SDL_GetRenderWindow(renderer));
    if (!surface || !SDL_FillSurfaceRect(surface, NULL, 0xfffafafa)) exit(1);
    if (caption_bounds(hwnd, &size) && !reveal_caption(renderer, size.cx, size.cy))
      exit(1);
    SDL_RenderPresent(renderer);
    SDL_Delay(20);
  }
}

/* An opaque SDL frame can hide the glyphs while hit testing still works.
   Check the middle of each button for contrast against its background. */
static bool visible_button(RECT r) {
  HDC screen = GetDC(NULL);
  int x = (r.left + r.right) / 2, min = 255, max = 0;
  for (int y = r.top + 2; y < r.bottom - 2; y++) {
    int level = GetGValue(GetPixel(screen, x, y));
    if (level < min) min = level;
    if (level > max) max = level;
  }
  ReleaseDC(NULL, screen);
  return max - min > 64;
}

static bool check_buttons(HWND hwnd) {
  SIZE size;
  RECT client;
  POINT origin = {0};
  if (!caption_bounds(hwnd, &size) || !GetClientRect(hwnd, &client) ||
      !ClientToScreen(hwnd, &origin)) {
    fprintf(stderr, "Missing caption bounds\n");
    return false;
  }
  printf("client %ld x %ld, caption %ld x %ld\n", client.right, client.bottom, size.cx, size.cy);
  TITLEBARINFOEX info = caption_info(hwnd);
  bool ok = visible_button(info.rgrect[2]) && visible_button(info.rgrect[3]) &&
            visible_button(info.rgrect[5]);
  if (!ok) fprintf(stderr, "Missing visible caption glyphs\n");
  const int expected[] = {HTCLOSE, HTMAXBUTTON, HTMINBUTTON, HTCAPTION};
  for (int i = 0; i < 4; i++) {
    int x = origin.x + client.right - size.cx * (2*i + 1) / 6;
    int y = origin.y + size.cy / 2;
    int hit = (int)SendMessageW(hwnd, WM_NCHITTEST, 0, MAKELPARAM(x, y));
    printf("hit %d expected %d\n", hit, expected[i]);
    if (hit != expected[i]) ok = false;
  }
  return ok;
}

static void click_button(HWND hwnd, int index) {
  RECT r = caption_info(hwnd).rgrect[index];
  POINT p = {(r.left + r.right) / 2, (r.top + r.bottom) / 2};
  if (WindowFromPoint(p) != hwnd) exit(1);
  SetCursorPos(p.x, p.y);
  SDL_PumpEvents();
  INPUT clicks[2] = {0};
  clicks[0].type = clicks[1].type = INPUT_MOUSE;
  clicks[0].mi.dwFlags = MOUSEEVENTF_LEFTDOWN;
  clicks[1].mi.dwFlags = MOUSEEVENTF_LEFTUP;
  if (SendInput(2, clicks, sizeof(INPUT)) != 2) exit(1);
}

int main(void) {
  if (!SDL_Init(SDL_INIT_VIDEO)) return 1;
  SDL_Window *window = SDL_CreateWindow("Logseq", 680, 360,
      SDL_WINDOW_HIDDEN | SDL_WINDOW_BORDERLESS | SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY);
  SDL_Renderer *renderer = SDL_CreateRenderer(window, "software");
  if (!window || !renderer || !SDL_SetWindowHitTest(window, drag, NULL)) {
    fprintf(stderr, "%s\n", SDL_GetError());
    return 1;
  }
  HWND hwnd = SDL_GetPointerProperty(SDL_GetWindowProperties(window), SDL_PROP_WINDOW_WIN32_HWND_POINTER, NULL);
  if (!hwnd || !install_caption(hwnd)) return 1;
  SDL_ShowWindow(window);
  paint(renderer, hwnd);
  bool ok = check_buttons(hwnd);
  click_button(hwnd, 3);
  paint(renderer, hwnd);
  printf("Maximized %d\n", IsZoomed(hwnd));
  ok = check_buttons(hwnd) && IsZoomed(hwnd) && ok;
  click_button(hwnd, 3);
  paint(renderer, hwnd);
  printf("Restored %d\n", !IsZoomed(hwnd));
  ok = check_buttons(hwnd) && !IsZoomed(hwnd) && ok;
  click_button(hwnd, 2);
  SDL_Delay(250);
  SDL_PumpEvents();
  printf("Minimized %d\n", IsIconic(hwnd));
  SIZE size;
  ok = IsIconic(hwnd) && !caption_bounds(hwnd, &size) && ok;
  BOOL dark = TRUE;
  DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark));
  SDL_RestoreWindow(window);
  paint(renderer, hwnd);
  ok = check_buttons(hwnd) && ok;
  click_button(hwnd, 5);
  SDL_Delay(250);
  SDL_PumpEvents();
  printf("Close requested %d\n", SDL_HasEvent(SDL_EVENT_WINDOW_CLOSE_REQUESTED));
  ok = SDL_HasEvent(SDL_EVENT_WINDOW_CLOSE_REQUESTED) && ok;
  SDL_DestroyRenderer(renderer);
  SDL_DestroyWindow(window);
  SDL_Quit();
  return ok ? 0 : 1;
}
