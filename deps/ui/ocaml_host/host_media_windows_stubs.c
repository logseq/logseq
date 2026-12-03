#include <caml/mlvalues.h>
#include <caml/memory.h>

#if defined(_WIN32)

#define COBJMACROS
#include <windows.h>
#include <dxgiformat.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfmediaengine.h>
#include <wincodec.h>

#include <caml/alloc.h>
#include <caml/fail.h>
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Media Foundation owns A/V sync and audio output. The host pulls frames
   through WIC so the shared scene owns painting, clipping and input. All
   player operations belong to the SDL host thread. */
typedef struct {
  IMFMediaEngine *engine;
  IWICBitmap *bitmap;
  unsigned char *pixels;
  DWORD width, height;
  unsigned int generation;
  double seek_ratio;
  BOOL video;
  const char *error_at;
  HRESULT error;
} WindowsMedia;

static WindowsMedia *players;
static size_t player_capacity;
static HMODULE mfplat;
static BOOL com_initialized, mf_started;
static HRESULT (WINAPI *mf_startup)(ULONG, DWORD);
static HRESULT (WINAPI *mf_shutdown)(void);
static HRESULT (WINAPI *mf_create_attributes)(IMFAttributes **, UINT32);
static HRESULT (WINAPI *mf_create_file)(MF_FILE_ACCESSMODE, MF_FILE_OPENMODE,
    MF_FILE_FLAGS, LPCWSTR, IMFByteStream **);

static void stop_media_foundation(void) {
  if (mf_started) mf_shutdown();
  if (mfplat) FreeLibrary(mfplat);
  if (com_initialized) CoUninitialize();
  mf_started = FALSE;
  mfplat = NULL;
  com_initialized = FALSE;
}

static HRESULT start_media_foundation(void) {
  if (mf_started) return S_OK;
  HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
  if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return hr;
  com_initialized = SUCCEEDED(hr);
  mfplat = LoadLibraryExW(L"mfplat.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!mfplat) {
    hr = HRESULT_FROM_WIN32(GetLastError());
  } else {
    mf_startup = (void *)GetProcAddress(mfplat, "MFStartup");
    mf_shutdown = (void *)GetProcAddress(mfplat, "MFShutdown");
    mf_create_attributes = (void *)GetProcAddress(mfplat, "MFCreateAttributes");
    mf_create_file = (void *)GetProcAddress(mfplat, "MFCreateFile");
    if (mf_startup && mf_shutdown && mf_create_attributes && mf_create_file)
      hr = mf_startup(MF_VERSION, MFSTARTUP_FULL);
    else
      hr = HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);
  }
  if (SUCCEEDED(hr)) mf_started = TRUE;
  else stop_media_foundation();
  return hr;
}

/* This immutable, process-lifetime IUnknown has no host state. Media
   Foundation can call it from its work queue, including during Shutdown. */
static HRESULT STDMETHODCALLTYPE notify_query(IMFMediaEngineNotify *notify,
    REFIID iid, void **out) {
  *out = NULL;
  if (!IsEqualIID(iid, &IID_IUnknown) && !IsEqualIID(iid, &IID_IMFMediaEngineNotify))
    return E_NOINTERFACE;
  *out = notify;
  IMFMediaEngineNotify_AddRef(notify);
  return S_OK;
}

static ULONG STDMETHODCALLTYPE notify_add_ref(IMFMediaEngineNotify *notify) {
  (void)notify;
  return 2;
}

static ULONG STDMETHODCALLTYPE notify_release(IMFMediaEngineNotify *notify) {
  (void)notify;
  return 1;
}

static HRESULT STDMETHODCALLTYPE notify_event(IMFMediaEngineNotify *notify,
    DWORD event, DWORD_PTR arg, DWORD detail) {
  /* The host polls playback state and does not request stable-state notifications. */
  (void)notify;
  (void)event;
  (void)arg;
  (void)detail;
  return S_OK;
}

static IMFMediaEngineNotifyVtbl notify_vtable = {
  notify_query, notify_add_ref, notify_release, notify_event
};
static IMFMediaEngineNotify media_notify = {&notify_vtable};

static BOOL drive_path(const wchar_t *path) {
  return ((path[0] >= L'A' && path[0] <= L'Z') ||
          (path[0] >= L'a' && path[0] <= L'z')) &&
    path[1] == L':' && (path[2] == L'\\' || path[2] == L'/');
}

static BOOL separator(wchar_t c) {
  return c == L'\\' || c == L'/';
}

/* Resolve only disk paths. Check each component before passing it to the
   decoder so UNC paths, mapped network drives and reparse targets are not
   used for local playback. */
static HRESULT local_path(const char *source, size_t length, wchar_t **out) {
  if (length == 0 || length >= INT_MAX || memchr(source, 0, length))
    return E_INVALIDARG;
  int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, source, -1, NULL, 0);
  if (!count) return HRESULT_FROM_WIN32(GetLastError());
  wchar_t *input = malloc((size_t)count * sizeof(*input));
  if (!input) return E_OUTOFMEMORY;
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, source, -1, input, count);
  BOOL is_drive_path = drive_path(input);
  if ((!is_drive_path && (separator(input[0]) || wcschr(input, L':'))) ||
      (is_drive_path && wcschr(input + 2, L':'))) {
    free(input);
    return E_INVALIDARG;
  }
  DWORD capacity = GetFullPathNameW(input, 0, NULL, NULL);
  wchar_t *path = capacity ? malloc((size_t)capacity * sizeof(*path)) : NULL;
  DWORD written = path ? GetFullPathNameW(input, capacity, path, NULL) : 0;
  free(input);
  if (!written || written >= capacity || !drive_path(path)) {
    free(path);
    return E_INVALIDARG;
  }
  wchar_t root[] = {path[0], L':', L'\\', 0};
  UINT drive = GetDriveTypeW(root);
  HRESULT hr = E_ACCESSDENIED;
  if (drive == DRIVE_FIXED || drive == DRIVE_REMOVABLE ||
      drive == DRIVE_CDROM || drive == DRIVE_RAMDISK) {
    for (wchar_t *end = path + 3;; ++end) {
      if (*end && !separator(*end)) continue;
      wchar_t saved = *end;
      *end = 0;
      DWORD flags = GetFileAttributesW(path);
      *end = saved;
      if (flags == INVALID_FILE_ATTRIBUTES) {
        hr = HRESULT_FROM_WIN32(GetLastError());
        break;
      }
      if (flags & FILE_ATTRIBUTE_REPARSE_POINT) break;
      if (!saved) {
        if (!(flags & FILE_ATTRIBUTE_DIRECTORY)) hr = S_OK;
        break;
      }
    }
  }
  if (SUCCEEDED(hr)) *out = path;
  else free(path);
  return hr;
}

static void close_player(WindowsMedia *player) {
  if (player->engine) {
    IMFMediaEngine_Shutdown(player->engine);
    IMFMediaEngine_Release(player->engine);
  }
  if (player->bitmap) IWICBitmap_Release(player->bitmap);
  free(player->pixels);
  *player = (WindowsMedia){0};
}

static WindowsMedia *get_player(value handle_v) {
  intnat handle = Long_val(handle_v);
  if (handle < 0 || (size_t)handle >= player_capacity ||
      !players[handle].engine) caml_invalid_argument("Invalid Windows media handle");
  return &players[handle];
}

static size_t available_player_slot(void) {
  for (size_t index = 0; index < player_capacity; ++index)
    if (!players[index].engine) return index;

  if (player_capacity > SIZE_MAX / sizeof(*players) / 2) caml_raise_out_of_memory();
  size_t capacity = player_capacity ? player_capacity * 2 : 8;
  WindowsMedia *grown = realloc(players, capacity * sizeof(*players));
  if (!grown) caml_raise_out_of_memory();
  memset(grown + player_capacity, 0, (capacity - player_capacity) * sizeof(*players));
  size_t index = player_capacity;
  players = grown;
  player_capacity = capacity;
  return index;
}

static void fail_media(const char *operation, HRESULT hr) {
  char error[128];
  snprintf(error, sizeof(error), "%s (0x%08lx)", operation, (unsigned long)hr);
  caml_failwith(error);
}

CAMLprim value logseq_native_media_open(value source_v, value video_v) {
  CAMLparam2(source_v, video_v);
  size_t index = available_player_slot();

  BOOL video = Bool_val(video_v);
  wchar_t *path = NULL;
  HRESULT hr = local_path(String_val(source_v), caml_string_length(source_v), &path);
  if (hr == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND) ||
      hr == HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND)) CAMLreturn(Val_int(-1));
  if (FAILED(hr)) fail_media("Resolve local media file", hr);

  IMFMediaEngineClassFactory *factory = NULL;
  IMFAttributes *attrs = NULL;
  IMFMediaEngine *engine = NULL;
  IMFMediaEngineEx *extended = NULL;
  IMFByteStream *stream = NULL;
  BSTR hint = NULL;
  hr = start_media_foundation();
  if (SUCCEEDED(hr)) hr = CoCreateInstance(&CLSID_MFMediaEngineClassFactory, NULL,
      CLSCTX_INPROC_SERVER, &IID_IMFMediaEngineClassFactory, (void **)&factory);
  if (SUCCEEDED(hr)) hr = mf_create_attributes(&attrs, 2);
  if (SUCCEEDED(hr)) hr = IMFAttributes_SetUnknown(attrs, &MF_MEDIA_ENGINE_CALLBACK,
      (IUnknown *)&media_notify);
  if (SUCCEEDED(hr) && video) hr = IMFAttributes_SetUINT32(attrs,
      &MF_MEDIA_ENGINE_VIDEO_OUTPUT_FORMAT, DXGI_FORMAT_B8G8R8X8_UNORM);
  if (SUCCEEDED(hr)) hr = IMFMediaEngineClassFactory_CreateInstance(factory,
      video ? 0 : MF_MEDIA_ENGINE_AUDIOONLY, attrs, &engine);
  if (SUCCEEDED(hr)) hr = IMFMediaEngine_QueryInterface(engine, &IID_IMFMediaEngineEx,
      (void **)&extended);
  if (SUCCEEDED(hr)) hr = IMFMediaEngine_SetPreload(engine, MF_MEDIA_ENGINE_PRELOAD_AUTOMATIC);
  if (SUCCEEDED(hr)) hr = mf_create_file(MF_ACCESSMODE_READ, MF_OPENMODE_FAIL_IF_NOT_EXIST,
      MF_FILEFLAGS_NONE, path, &stream);
  if (SUCCEEDED(hr)) {
    /* This name identifies the container type. Media Engine reads the byte
       stream and never receives a graph path or an HTTP URL. */
    hint = SysAllocString(wcsrchr(path, L'\\') + 1);
    hr = hint ? IMFMediaEngineEx_SetSourceFromByteStream(extended, stream, hint) : E_OUTOFMEMORY;
  }
  SysFreeString(hint);
  if (stream) IMFByteStream_Release(stream);
  if (extended) IMFMediaEngineEx_Release(extended);
  if (attrs) IMFAttributes_Release(attrs);
  if (factory) IMFMediaEngineClassFactory_Release(factory);
  free(path);

  WindowsMedia *player = &players[index];
  *player = (WindowsMedia){.engine = engine, .seek_ratio = -1., .video = video};
  if (FAILED(hr)) {
    close_player(player);
    if (hr == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND) ||
        hr == HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND)) CAMLreturn(Val_int(-1));
    fail_media("Open Windows media", hr);
  }
  CAMLreturn(Val_long(index));
}

static void record_error(WindowsMedia *player, const char *operation, HRESULT hr) {
  if (FAILED(hr) && !player->error_at) {
    player->error = hr;
    player->error_at = operation;
  }
}

static BOOL playback_failed(WindowsMedia *player) {
  if (player->error_at) return TRUE;
  IMFMediaError *error = NULL;
  if (SUCCEEDED(IMFMediaEngine_GetError(player->engine, &error)) && error) {
    HRESULT hr = IMFMediaError_GetExtendedErrorCode(error);
    IMFMediaError_Release(error);
    record_error(player, "Windows media playback", FAILED(hr) ? hr : E_FAIL);
  }
  return player->error_at != NULL;
}

CAMLprim value logseq_native_media_close(value handle_v) {
  CAMLparam1(handle_v);
  close_player(get_player(handle_v));
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_media_set_playing(value handle_v, value playing_v) {
  CAMLparam2(handle_v, playing_v);
  WindowsMedia *player = get_player(handle_v);
  IMFMediaEngine *engine = player->engine;
  if (!playback_failed(player)) {
    HRESULT hr = S_OK;
    if (Bool_val(playing_v)) {
      if (IMFMediaEngine_IsEnded(engine)) hr = IMFMediaEngine_SetCurrentTime(engine, 0.);
      if (SUCCEEDED(hr)) hr = IMFMediaEngine_Play(engine);
    } else {
      hr = IMFMediaEngine_Pause(engine);
    }
    record_error(player, "Change media playback state", hr);
  }
  CAMLreturn(Val_unit);
}

CAMLprim value logseq_native_media_playing(value handle_v) {
  CAMLparam1(handle_v);
  WindowsMedia *player = get_player(handle_v);
  CAMLreturn(Val_bool(!playback_failed(player) &&
      !IMFMediaEngine_IsPaused(player->engine) && !IMFMediaEngine_IsEnded(player->engine)));
}

CAMLprim value logseq_native_media_set_muted(value handle_v, value muted_v) {
  CAMLparam2(handle_v, muted_v);
  WindowsMedia *player = get_player(handle_v);
  HRESULT hr = IMFMediaEngine_SetMuted(player->engine, Bool_val(muted_v));
  CAMLreturn(Val_bool(SUCCEEDED(hr)));
}

CAMLprim value logseq_native_media_set_volume(value handle_v, value volume_v) {
  CAMLparam2(handle_v, volume_v);
  WindowsMedia *player = get_player(handle_v);
  HRESULT hr = IMFMediaEngine_SetVolume(player->engine, Double_val(volume_v));
  CAMLreturn(Val_bool(SUCCEEDED(hr)));
}

CAMLprim value logseq_native_media_rate(value handle_v, value rate_v) {
  CAMLparam2(handle_v, rate_v);
  IMFMediaEngine *engine = get_player(handle_v)->engine;
  if (Is_block(rate_v)) IMFMediaEngine_SetPlaybackRate(engine, Double_val(Field(rate_v, 0)));
  CAMLreturn(caml_copy_double(IMFMediaEngine_GetPlaybackRate(engine)));
}

static void apply_seek(WindowsMedia *player, double duration) {
  if (player->seek_ratio < 0. || !isfinite(duration) || duration <= 0. ||
      IMFMediaEngine_GetReadyState(player->engine) < MF_MEDIA_ENGINE_READY_HAVE_METADATA)
    return;
  double seconds = player->seek_ratio * duration;
  player->seek_ratio = -1.;
  record_error(player, "Seek in media", IMFMediaEngine_SetCurrentTime(player->engine, seconds));
}

static int as_ms(double time) {
  if (!isfinite(time) || time <= 0.) return 0;
  return time >= INT_MAX / 1000. ? INT_MAX : (int)(time * 1000.);
}

CAMLprim value logseq_native_media_position(value handle_v) {
  CAMLparam1(handle_v);
  CAMLlocal1(result_v);
  WindowsMedia *player = get_player(handle_v);
  IMFMediaEngine *engine = player->engine;
  double duration = IMFMediaEngine_GetDuration(engine);
  if (!playback_failed(player)) apply_seek(player, duration);
  int duration_ms = as_ms(duration);
  int position_ms = IMFMediaEngine_IsEnded(engine) ? duration_ms :
    as_ms(IMFMediaEngine_GetCurrentTime(engine));
  result_v = caml_alloc_tuple(2);
  Store_field(result_v, 0, Val_int(position_ms));
  Store_field(result_v, 1, Val_int(duration_ms));
  CAMLreturn(result_v);
}

CAMLprim value logseq_native_media_seek_ratio(value handle_v, value ratio_v) {
  CAMLparam2(handle_v, ratio_v);
  WindowsMedia *player = get_player(handle_v);
  double ratio = Double_val(ratio_v);
  if (isfinite(ratio) && !playback_failed(player)) {
    player->seek_ratio = fmin(1., fmax(0., ratio));
    apply_seek(player, IMFMediaEngine_GetDuration(player->engine));
  }
  CAMLreturn(Val_unit);
}

static HRESULT ensure_bitmap(WindowsMedia *player, DWORD width, DWORD height) {
  if (player->bitmap && player->width == width && player->height == height) return S_OK;
  if (!width || !height || width > UINT_MAX / 4 || height > UINT_MAX / (width * 4))
    return E_INVALIDARG;
  IWICImagingFactory *factory = NULL;
  IWICBitmap *bitmap = NULL;
  HRESULT hr = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
      &IID_IWICImagingFactory, (void **)&factory);
  if (SUCCEEDED(hr)) {
    hr = IWICImagingFactory_CreateBitmap(factory, width, height, &GUID_WICPixelFormat32bppBGR,
        WICBitmapCacheOnLoad, &bitmap);
    IWICImagingFactory_Release(factory);
  }
  if (FAILED(hr)) return hr;

  unsigned char *pixels = realloc(player->pixels, (size_t)width * height * 4);
  if (!pixels) {
    IWICBitmap_Release(bitmap);
    return E_OUTOFMEMORY;
  }
  if (player->bitmap) IWICBitmap_Release(player->bitmap);
  player->bitmap = bitmap;
  player->pixels = pixels;
  player->width = width;
  player->height = height;
  return S_OK;
}

static void update_frame(WindowsMedia *player) {
  IMFMediaEngine *engine = player->engine;
  if (playback_failed(player) ||
      IMFMediaEngine_GetReadyState(engine) < MF_MEDIA_ENGINE_READY_HAVE_CURRENT_DATA) return;
  if (!IMFMediaEngine_HasVideo(engine)) {
    record_error(player, "Open video track", MF_E_INVALIDMEDIATYPE);
    return;
  }
  LONGLONG pts = 0;
  HRESULT hr = IMFMediaEngine_OnVideoStreamTick(engine, &pts);
  if (hr == S_OK) {
    DWORD width = 0, height = 0;
    hr = IMFMediaEngine_GetNativeVideoSize(engine, &width, &height);
    if (SUCCEEDED(hr)) hr = ensure_bitmap(player, width, height);
    if (SUCCEEDED(hr)) {
      RECT rect = {0, 0, width, height};
      hr = IMFMediaEngine_TransferVideoFrame(engine, (IUnknown *)player->bitmap, NULL,
          &rect, NULL);
    }
    if (SUCCEEDED(hr)) {
      UINT size = width * height * 4;
      hr = IWICBitmap_CopyPixels(player->bitmap, NULL, width * 4, size, player->pixels);
      if (SUCCEEDED(hr)) {
        for (size_t i = 0; i < size; i += 4) {
          unsigned char blue = player->pixels[i];
          player->pixels[i] = player->pixels[i + 2];
          player->pixels[i + 2] = blue;
          player->pixels[i + 3] = 255;
        }
        ++player->generation;
      }
    }
  }
  record_error(player, "Read video frame", hr);
}

CAMLprim value logseq_native_media_frame(value handle_v, value seen_v) {
  CAMLparam2(handle_v, seen_v);
  CAMLlocal2(result_v, pixels_v);
  WindowsMedia *player = get_player(handle_v);
  if (!player->video) caml_invalid_argument("Audio media has no video frame");
  update_frame(player);
  size_t size = !player->error_at && player->generation != (unsigned int)Long_val(seen_v) ?
    (size_t)player->width * player->height * 4 : 0;
  pixels_v = caml_alloc_initialized_string(size, size ? (const char *)player->pixels : "");
  result_v = caml_alloc_tuple(4);
  Store_field(result_v, 0, Val_long(player->width));
  Store_field(result_v, 1, Val_long(player->height));
  Store_field(result_v, 2, Val_long(player->generation));
  Store_field(result_v, 3, pixels_v);
  CAMLreturn(result_v);
}

CAMLprim value logseq_native_media_error(value handle_v) {
  CAMLparam1(handle_v);
  WindowsMedia *player = get_player(handle_v);
  char error[128] = "";
  if (playback_failed(player)) {
    if (player->error == MF_E_CANNOT_CREATE_SINK && !player->video)
      CAMLreturn(caml_copy_string("audio-output-unavailable"));
    snprintf(error, sizeof(error), "%s (0x%08lx)", player->error_at,
        (unsigned long)player->error);
  }
  CAMLreturn(caml_copy_string(error));
}

#endif

CAMLprim value logseq_native_windows_media_shutdown(value unit_v) {
  CAMLparam1(unit_v);
#if defined(_WIN32)
  for (size_t i = 0; i < player_capacity; ++i)
    if (players[i].engine) close_player(&players[i]);
  free(players);
  players = NULL;
  player_capacity = 0;
  stop_media_foundation();
#endif
  CAMLreturn(Val_unit);
}
