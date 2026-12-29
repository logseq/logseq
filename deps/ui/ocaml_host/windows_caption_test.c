#include <stdbool.h>
#include <stdio.h>
#include <SDL3/SDL.h>
#include "windows_caption.h"

static SDL_HitTestResult SDLCALL drag(SDL_Window *window, const SDL_Point *p, void *data) {
  (void)window;
  (void)data;
  return p->y < 48 ? SDL_HITTEST_DRAGGABLE : SDL_HITTEST_NORMAL;
}

static void paint(SDL_Window *window, SDL_Renderer *renderer, HWND hwnd, int variant) {
  SDL_Surface *surface = SDL_GetWindowSurface(window);
  SDL_Texture *tex = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_ARGB8888, SDL_TEXTUREACCESS_STREAMING, surface->w, surface->h);
  Uint32 *pixels = SDL_malloc(surface->w * surface->h * 4);
  for (int j=0; j < surface->w * surface->h; j++) pixels[j] = 0xfffafafa;
  SDL_UpdateTexture(tex, NULL, pixels, surface->w * 4);
  SDL_free(pixels);
  for (int i = 0; i < 30; i++) {
    SDL_PumpEvents();
    SDL_RenderTexture(renderer,tex,NULL,NULL);
    SDL_FlushRenderer(renderer);
    SIZE size;
    if (caption_bounds(hwnd, &size)) {
      if (i == 29) printf("format %s pixel %x\n", SDL_GetPixelFormatName(surface->format), *(Uint32*)surface->pixels);
      for(int y = 0; y < 48; y++) {
        Uint32 *row = (Uint32*)((char*)surface->pixels + surface->pitch*y);
        for(int x = 0; x < surface->w; x++) {
          if (variant == 1 || variant == 2) row[x] |= 0xff000000;
          if (variant == 2 && x >= surface->w - size.cx && y < size.cy) row[x] = 0;
        }
      }
    }
    SDL_RenderPresent(renderer);
    SDL_Delay(20);
  }
  SDL_DestroyTexture(tex);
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
  bool ok = true;
  for(int i=0;i<3;i++) {
    printf("variant %d\n",i);
    paint(window,renderer,hwnd,i);
    char path[64];
    snprintf(path, sizeof(path), "caption-window-%d.bmp", i);
    snapshot(hwnd, path);
    ok = check_buttons(hwnd) && ok;
    SDL_MaximizeWindow(window);
    paint(window,renderer,hwnd,i);
    snprintf(path, sizeof(path), "caption-max-%d.bmp", i);
    snapshot(hwnd, path);
    ok = check_buttons(hwnd) && ok;
    SDL_RestoreWindow(window);
    paint(window,renderer,hwnd,i);
  }
  SDL_DestroyRenderer(renderer);
  SDL_DestroyWindow(window);
  SDL_Quit();
  return ok ? 0 : 1;
}
