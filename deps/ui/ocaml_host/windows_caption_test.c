#include <stdbool.h>
#include <stdio.h>
#include <SDL3/SDL.h>
#include "windows_caption.h"

static SDL_HitTestResult SDLCALL drag(SDL_Window *window, const SDL_Point *p, void *data) {
  (void)window;
  (void)data;
  return p->y < 48 ? SDL_HITTEST_DRAGGABLE : SDL_HITTEST_NORMAL;
}

static void paint(SDL_Renderer *renderer) {
  for (int i = 0; i < 30; i++) {
    SDL_PumpEvents();
    SDL_SetRenderDrawColor(renderer, 250, 250, 250, 255);
    SDL_RenderClear(renderer);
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
  RECT r;
  GetWindowRect(hwnd, &r);
  TITLEBARINFOEX info = {0};
  info.cbSize = sizeof(info);
  SendMessage(hwnd, WM_GETTITLEBARINFOEX, 0, (LPARAM)&info);
  RECT close = info.rgrect[5];
  printf("origin %ld,%ld window %ld,%ld style %lx close %ld,%ld,%ld,%ld\n", origin.x, origin.y, r.left, r.top, (unsigned long)GetWindowLong(hwnd, GWL_STYLE),close.left,close.top,close.right,close.bottom);
  for(int y = -8; y <= 40; y += 4) {
    LPARAM p = MAKELPARAM(origin.x + client.right - 22, origin.y + y);
    LRESULT res = 0;
    int handled = DwmDefWindowProc(hwnd,WM_NCHITTEST,0,p,&res);
    int hit = (int)SendMessageW(hwnd, WM_NCHITTEST, 0, p);
    printf("row %d dwm %d/%d default %d hit %d\n", y, handled, (int)res, (int)DefWindowProcW(hwnd, WM_NCHITTEST,0,p), hit);
  }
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
  bool ok = false;
  int heights[] = {1, 32, 48, 0};
  for(int i=0;i<4;i++) {
    printf("margin %d\n",heights[i]);
    MARGINS m = {0,0,heights[i],0};
    DwmExtendFrameIntoClientArea(hwnd, &m);
    SDL_ShowWindow(window);
    paint(renderer);
    char path[64];
    snprintf(path, sizeof(path), "caption-window-%d.bmp", heights[i]);
    snapshot(hwnd, path);
    bool pass = check_buttons(hwnd);
    SDL_MaximizeWindow(window);
    paint(renderer);
    snprintf(path, sizeof(path), "caption-max-%d.bmp", heights[i]);
    snapshot(hwnd, path);
    pass = check_buttons(hwnd) && pass;
    SDL_RestoreWindow(window);
    paint(renderer);
    ok = pass || ok;
  }
  SDL_DestroyRenderer(renderer);
  SDL_DestroyWindow(window);
  SDL_Quit();
  return ok ? 0 : 1;
}
