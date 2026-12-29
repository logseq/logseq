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
    SDL_SetRenderDrawColor(renderer, 250, 250, 250, 255);
    SDL_RenderClear(renderer);
    if (caption_bounds(hwnd, &size) && !reveal_caption(renderer, size.cx, size.cy))
      exit(1);
    SDL_RenderPresent(renderer);
    SDL_Delay(20);
  }
}

static void snapshot(HWND hwnd, const char *path) {
  POINT origin = {0};
  RECT r;
  GetClientRect(hwnd, &r);
  ClientToScreen(hwnd, &origin);
  HDC screen = GetDC(NULL), memory = CreateCompatibleDC(screen);
  HBITMAP bmp = CreateCompatibleBitmap(screen, r.right, 100);
  HGDIOBJ prev = SelectObject(memory, bmp);
  BitBlt(memory, 0, 0, r.right, 100, screen, origin.x, origin.y, SRCCOPY);
  SelectObject(memory, prev);
  BITMAPINFO info = {0};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = r.right;
  info.bmiHeader.biHeight = -100;
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  SDL_Surface *surface = SDL_CreateSurface(r.right, 100, SDL_PIXELFORMAT_XRGB8888);
  GetDIBits(memory, bmp, 0, 100, surface->pixels, &info, DIB_RGB_COLORS);
  SDL_SaveBMP(surface, path);
  SDL_DestroySurface(surface);
  DeleteObject(bmp);
  DeleteDC(memory);
  ReleaseDC(NULL, screen);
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
  bool ok = true;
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
  snapshot(hwnd, "caption-window.bmp");
  bool ok = check_buttons(hwnd);
  click_button(hwnd, 3);
  paint(renderer, hwnd);
  printf("Maximized %d\n", IsZoomed(hwnd));
  ok = check_buttons(hwnd) && IsZoomed(hwnd) && ok;
  snapshot(hwnd, "caption-max.bmp");
  click_button(hwnd, 3);
  paint(renderer, hwnd);
  printf("Restored %d\n", !IsZoomed(hwnd));
  ok = check_buttons(hwnd) && !IsZoomed(hwnd) && ok;
  click_button(hwnd, 2);
  SDL_Delay(250);
  SDL_PumpEvents();
  printf("Minimized %d\n", IsIconic(hwnd));
  ok = IsIconic(hwnd) && ok;
  SDL_RestoreWindow(window);
  paint(renderer, hwnd);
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
