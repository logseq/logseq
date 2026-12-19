# OCaml native host (experimental)

The desktop release workflow packages this self-drawn host using the pinned LUI SDK
and the current `logseq_ui_native` application library. Windows 11 on Arm has a
separate LUI WebView2 package. Both use the native SQLite worker.

The application name and bundle identifier explicitly identify this backend
as experimental. Only the native SQLite database worker is shipped; SQLite WASM
and zvec binaries are rejected by the builder. Platform-specific source and
stub builds do not establish runtime acceptance on another operating system.

The SDL host has build targets for macOS, Linux, and Windows. It uses LUI's
CoreText/AppKit backends on macOS, Pango/Fontconfig and `lui.shell_linux` on Linux,
and DirectWrite and `lui.shell_windows` on Windows.
macOS uses Core Animation presentation of rasterized IOSurface bands,
using four raster workers by default. `LUI_GPU=metal` selects Metal and
measures FPS from drawable presentation feedback. Linux uses OpenGL.
In-app menus use AppKit on macOS and the shared LUI overlay on Linux.
On Linux, `LUI_GPU=cpu` selects LUI's software rasterizer and SDL presentation
without requesting an OpenGL window or context. Linux graphics failures
are reported rather than silently switching to an invisible renderer.
Windows uses LUI's software rasterizer and exposes semantic controls through
Windows UI Automation.

On Wayland, embedded web pages and providers use the WPE WebKit runtime
and WPEBackend-fdo shared-memory backend. Install the distribution's WPE
WebKit and WPEBackend-fdo runtime packages to use embeds in a native
Wayland session. On X11, embeds use WebKitGTK 4.1 or 4.0.
The Wayland webview accepts mouse, scroll and keyboard events. Input
method composition inside embedded pages requires additional support.

The native entry requires an explicit JSON caret capability before mounting
views. This host passes `{"paintsCaret":true}` because its glyph-layout painter
owns the caret. Hosts using the shared measured overlay must pass `false` instead.
Neither the platform nor `GenericHost` implies caret ownership. Empty startup
payloads are invalid; rebuild the launcher and OCaml entry together.

## Quick capture on macOS

Open the installed app once, then press Command–Shift–L from any app,
even after quitting Logseq. For the default profile in /Applications or
~/Applications, macOS launchd starts the shortcut listener at sign-in
and restarts it after termination. The shortcut is unavailable briefly
during recovery or if macOS blocks background activity. The editor runs
only while the panel is open. The database worker has its own lifetime.
Change, disable, or reset **Global Quick Add** in **Settings → Shortcuts**.
Disabling it stops the listener and removes the login job. Development
builds and custom profiles register the shortcut for the current session.

Use the graph menu at the top of Quick Add to switch between local graphs.
Each graph keeps its own draft. Quick Add remembers the last destination
independently of the main window. **Add to today** submits the blocks to
that graph's journal. Press the same shortcut again in the foreground panel
to submit the entire draft, even with blocks selected. From another app,
the shortcut brings the panel forward without submitting. Launching the
native executable with `--quick-capture`
also opens the panel directly. The panel grows to 80% of the current
display's usable height, then scrolls the editor.

## Native code blocks

The SDL host mounts a CodeMirror ML editor for each retained block-role code
textarea. CodeMirror owns the document, directed selection, and undo history.
LUI supplies text shaping, caret and selection paint, clipboard, IME, and
accessibility. Logseq receives accepted input through its existing save path.
Shift-Enter still inserts a sibling, and calc output follows accepted edits.
CodeMirror treats LF, CRLF, and CR as logical line breaks. Source events use
the mounted block's first line separator throughout, defaulting to LF for
a block with no line breaks. This preserves the separator of uniform
sources and normalizes mixed separators after the first edit.

The textarea paints left-side line numbers and syntax colors from native
Lezer grammars and OCaml stream modes. Parser updates and editing use
the same CodeMirror state. The macOS bundle loads its signed CodeMirror
library when a code block mounts or the language picker opens.
The `logseq-native-modes` package supplies the Logseq catalog, including
names, aliases, extensions, file
names and MIME types. Its README lists gaps relative to Logseq master.
Modes without a native provider use plain text with line numbers. Caret
reveal uses the containing LUI scroll area. For languages with fold ranges,
place the caret on the opening line and press Cmd-Option-[ (macOS) or
Ctrl-Shift-[ to fold it. The matching ] shortcut unfolds it. Ctrl-Alt-[
and Ctrl-Alt-] fold or unfold all top-level ranges. Folded text appears as
an ellipsis, and the gutter keeps the original line numbers. Copy and save
use the full source. Fold state lasts for the mounted editor. Other
CodeMirror view decorations still require native rendering support.

## Desktop releases

Run **Build-Desktop-Release** on the desired branch. On `master` and
`refactor/lui` in logseq/logseq, even the default `non-release` target
signs and notarizes macOS apps and signs Windows executables. It uploads
CI artifacts without publishing a release or signing a Sparkle feed.
Other branches and forks can build unsigned test artifacts only.
For a WebView2-only signed build, reuse desktop runs from the same branch
with an already signed Windows worker. Choose `nightly`, `beta`, or
`stable` on an official branch for a release.
The workflow starts in draft mode. Each release uses its own
`native-<channel>-<version>-<build>` tag and the selected commit.

- macOS ships signed and notarized ZIPs for arm64 and x64. The bundle
  checks for updates with Sparkle and asks before installing. Local builds
  use the beta channel by default. Settings offers a manual check under
  General and automatic checks under Advanced.
- Linux ships x64 and arm64 tarballs. Windows ships an x64 ZIP.
  These packages require manual upgrades.
- The Windows on Arm ZIP launches `LogseqWeb/app.exe` with Microsoft
  Edge WebView2. Both the host and worker are x64 binaries and require
  Windows 11 x64 emulation. Validate this build on Windows on Arm.
  The WebView host supports Markdown Mirror. The scheduled native snapshot
  service runs only in the self-drawn host.

The release job reuses the Apple and Azure signing credentials and reads
`LOGSEQ_NATIVE_SPARKLE_PRIVATE_KEY` only in the macOS signing step.
The signer verifies the archive against the public key in the app, then
signs the architecture-specific appcast. A public release promotes the
feeds to the rolling `native-<channel>` tag. Publishing a draft through
GitHub requires the workflow on the default branch to handle the
`release.published` event. Direct publication promotes the feeds in the
same run. Draft and non-release builds never advance the feed.

## Local graph data

The self-drawn host asks the running SQLite worker for a snapshot on
graph open and then hourly. A recent snapshot defers the next run to
its original deadline. The graph's `backup/` directory retains the newest
12 automatic database snapshots and preserves manual backups. Copy assets
separately. Enable Markdown Mirror in Settings under Features to write
changed pages under `mirror/markdown/`. Use Regenerate to export existing
pages. Changes to these files do not flow back into SQLite.

## Build

Use the approved Logseq OCaml toolchain: OCaml 5.5.2, opam 2.6.1, Dune 3.24.2,
Melange 7.0.1-55, and js_of_ocaml 6.5.0 (with js_of_ocaml-compiler 6.5.0), with
dune-build-info 3.24.2, dune-configurator 3.24.2, and js_of_ocaml-ppx 6.5.0
when used. Native-only host compilation invokes OCaml and Dune; Web frontend
targets in the same UI project also invoke Melange and js_of_ocaml, so keep the
whole switch on these exact versions. Do not upgrade any tool independently.
Toolchain changes require explicit coordinated approval and updates to
`scripts/ocaml-toolchain.sh`, CI/Cloud Agent bootstraps, lock files, build docs,
and cache keys, followed by the CLI, db-worker, UI and ocaml-e2e checks. Verify
the active switch with `bash scripts/ocaml-toolchain.sh check` after installing
dependencies and before builds. Use the LUI revision pinned by the repository
installer. The opt-in build and test commands are:

```sh
pnpm ui:native:experimental:build
pnpm ui:native:experimental:test
LOGSEQ_ROOT_DIR=/tmp/logseq-native-test LOGSEQ_UI_STATE_DIR=/tmp/logseq-native-ui \
  pnpm ui:native:experimental:run
```

After the LUI pin changes, rerun `(cd deps/ui && sh scripts/install-opam-deps.sh)`
from the repository root in the switch used for host tests. If you build the
SDK separately, check that any LUI entry in `OCAMLPATH` points to the current
build. An older SDK can compile successfully and then reject the native sidebar
menu trigger's transparent background during the host tests.

For an uninstalled local SDK, use
`python3 deps/ui/ocaml_host/build.py --lui-source /absolute/path/to/lui`.
It builds the SDK into its isolated Dune install tree without repinning the
active opam switch. Build metadata records the application revision and whether its checkout is dirty,
plus the SDK revision and checkout state when a local SDK is supplied. Generated packages live in `deps/ui/_build/native-experimental`.
The macOS builder embeds SDL3 directly in `Contents/Frameworks`, checks that
no SDL2 or development-machine dependencies remain, and signs the bundle.
End users do not need to install SDL3. Credential requests use the macOS Keychain and the
Windows Credential Manager. Linux loads libsecret at runtime and uses the Secret Service
when it is available through the process session bus. When libsecret, the session bus,
or a Secret Service is unavailable, Linux stores credentials in the mode-0600
`credentials-basic-text.json` file under the UI state directory; that fallback is
plaintext-equivalent and is not OS encryption.

On macOS, use `--identity` or set `LOGSEQ_MACOS_SIGNING_IDENTITY` to a local
code signing identity. Use the same identity for each installed build so that
Keychain can carry its authorization forward. The first launch after switching
from an ad hoc signature may require granting the signed app Keychain access.

Linux needs the tools and development packages listed in the workflow,
including Pango, Cairo, Fontconfig, SDL3, OpenGL, SQLite, libjpeg, libpng,
Little CMS, libwebp-dev, libffi, and GMP. The bundle includes the Little CMS
and WebP runtimes and uses `patchelf` to locate them relative to the executable.
For a custom build, set `LCMS2_LICENSE_FILE` or `LIBWEBP_LICENSE_FILE` to the
corresponding license notice.
For hosted YouTube playback, install the system GStreamer libav plugin
(`gstreamer1.0-libav` on Debian and Ubuntu). The Linux bundle includes
[these runtime instructions](README-linux.md) as its top-level README.
Linux native text uses grayscale antialiasing by default. Set
`LUI_TEXT_ANTIALIAS=rgb` before launch to use horizontal RGB subpixel
antialiasing on a matching panel.
Animated WebP publishing uses libwebpdemux to decode the first frame.
The Linux publisher converts supported ICC-tagged stills to sRGB before
resizing, as browser canvas does, and serves the larger variant at the
base URL. Like browser canvas, Linux uses the first frame of animated PNG
and WebP for the base image and both sizes.
AVIF/HEIC decoding and its tests also need the runtime libheif shared library, which the host loads dynamically. On plugin-split distributions such as Ubuntu 24.04, HEIC decoding also needs the libde265 plugin package.
On macOS, install `pkg-config sqlite3 sdl3 libffi gmp webp` with Homebrew.
The macOS publisher uses Image I/O for PNG and JPEG variants and libwebp for WebP.
Select Xcode 16.2 or a newer supported SDK before installing the OCaml
dependencies. The current LUI Metal backend uses `MTLCompileOptions.mathMode`,
which is absent from Xcode 15.4's SDK. CI runs on macOS 15 with Xcode 16.2
(macOS 15.2 SDK); it does not establish compatibility with older macOS
runtimes. Set `DEVELOPER_DIR` to the selected Xcode's `Contents/Developer`
directory and check `xcodebuild -version` and
`xcrun --sdk macosx --show-sdk-version`.

The Windows x64 host requires Windows 10 or later, including its
DirectWrite private font collection APIs. Building requires a native
OCaml/MinGW opam switch, Node.js with the
repository's JavaScript dependencies installed, Python 3, Git Bash, and
`pkg-config` on `PATH`. Create the opam switch under a short root such as
`C:\opamroot`; native package build paths otherwise exceed the Win32
`MAX_PATH` limit. The dependency scripts reject roots longer than 48
characters unless `LOGSEQ_ALLOW_LONG_OPAM_ROOT=1` is set.
Set `SDL3_DIR` to the SDL3 MinGW x64 SDK directory
that contains `bin/SDL3.dll`. Keep Git Bash ahead of the WSL Bash shim on
`PATH` for the Dune rules. Set `LIBWEBP_DIR` to the MinGW x64 libwebp SDK
prefix, such as the extracted `mingw64` directory from the MSYS2
`mingw-w64-x86_64-libwebp` package. The package builder adds its
`lib/pkgconfig` to the build environment. For direct Dune builds and tests,
add that directory to `PKG_CONFIG_PATH` alongside the SDL3 configuration.
The pinned LUI SDK includes the Windows UI
Automation, DirectWrite, and WebView2 fixes from
[LUI #446](https://github.com/logseq/lui/pull/446),
[LUI #447](https://github.com/logseq/lui/pull/447), and
[LUI #445](https://github.com/logseq/lui/pull/445). Set `SDL3_DIR` before
running the opam dependency script below so LUI compiles with SDL3 support.
If LUI was already built without SDL3, use a fresh switch or pass a checkout
of the pinned revision with `--lui-source`. Use a short build path to stay
within toolchain path limits:

```powershell
python deps/ui/ocaml_host/build.py --build-root ../native-build
```

The Windows package starts from `logseq-native/bin/LogseqNative.exe`. Keep
the worker and DLLs in `bin` and the assets in the sibling `Resources`
directory. WebView2 overlays require the Microsoft Edge WebView2 Runtime.
Animated WebP playback and WebP publishing use statically linked libwebp
and libwebpdemux. Still WebP, AVIF, and HEIC viewing depends on the WIC
codecs installed on the system.

Responsive publishing uses WIC for PNG and JPEG. WebP publishing works
without an installed WebP extension.
The host applies source orientation, caps the longest edge to the requested
size without upscaling, and converts embedded ICC profiles to sRGB.
APNG and animated WebP variants use the first animation frame. A separate
APNG poster is skipped, and partial first frames are composited on a
transparent canvas. The base asset uses the bytes of the larger variant.

At startup the Windows host registers the Inter and KaTeX font files in
`Resources/fonts` with an app-private DirectWrite collection. The native
text and KaTeX renderers use those bundled families without installing them
on the machine. DirectWrite still uses system fallback for glyphs outside
the bundled font families.

From the repository root, with the OCaml switch selected:

```sh
(cd deps/db-worker && sh scripts/install-opam-deps.sh)
(cd deps/ui && sh scripts/install-opam-deps.sh)
opam install -y uri mtime
(cd deps/db-worker && opam exec -- dune build bin/main.exe)
(cd deps/ui && opam exec -- dune build ocaml_host/logseq_native.exe)
(cd deps/ui && opam exec -- dune runtest ocaml_host)
```

Outputs:

- `deps/db-worker/_build/default/bin/main.exe`
- `deps/ui/_build/default/ocaml_host/logseq_native.exe`

The platform test shapes and rasterizes text without opening a window.
The host itself needs a desktop display and a working graphics backend.
Build each target on its own operating system; Linux build success does
not validate a macOS binary.

Linux stores UI state under `$XDG_STATE_HOME/logseq`, or
`~/.local/state/logseq` when the XDG variable is unset, empty, or relative.
`LOGSEQ_UI_STATE_DIR` overrides this location. macOS retains its existing
Application Support location and LaunchAgent behavior. Linux does not
install a LaunchAgent. On Linux, System mode follows the desktop color
scheme that SDL reports at startup and while the app runs.
Windows stores UI state under `%LOCALAPPDATA%\Logseq` and also accepts
`LOGSEQ_UI_STATE_DIR`.

## Native semantic test control

Set `LOGSEQ_NATIVE_TEST_DIR` to enable the native host's test endpoint
on Linux or macOS.
Use a fresh, short absolute path owned by the running user with mode 0700.
The host requires `LOGSEQ_ROOT_DIR`, `LOGSEQ_GRAPHS_DIR` and
`LOGSEQ_UI_STATE_DIR` to point to that directory's `root`, `graphs` and
`state` children, respectively. Those directories must also be owned by
the running user with mode 0700. Use canonical paths and disposable data.
The host binds a mode-0600 Unix socket named `control.sock` in the test
directory. Startup fails if a socket already occupies that path.
Child windows use the same isolated profile. The socket belongs to the
host process started with the opt-in.

After building the host and worker, run this from the repository root in
an X11 session. For a private display, run the shell under
`xvfb-run -a -s "-screen 0 1280x900x24"`.

```sh
test_dir=$(mktemp -d /tmp/ls-e2e.XXXXXX)
mkdir -m 700 "$test_dir"/root "$test_dir"/graphs "$test_dir"/state
LOGSEQ_NATIVE_TEST_DIR="$test_dir" \
  LOGSEQ_ROOT_DIR="$test_dir"/root \
  LOGSEQ_GRAPHS_DIR="$test_dir"/graphs \
  LOGSEQ_UI_STATE_DIR="$test_dir"/state \
  LOGSEQ_DB_WORKER_BIN="$PWD/deps/db-worker/_build/default/bin/main.exe" \
  SDL_VIDEODRIVER=x11 LUI_GPU=cpu deps/ui/_build/default/ocaml_host/logseq_native.exe &
node deps/ui/ocaml_host/native_test_control_smoke.mjs "$test_dir"/control.sock
```

On a fresh profile the app creates its Demo graph and opens the journal.
The client opens a blank block editor, types text, checks the UTF-8
caret offset, closes the editor and waits for the block title to appear
in the journal model. Close the app and stop its disposable DB worker
before removing the test directory.

To test an auxiliary window, start the isolated host directly with
`--settings-window logseq_db_Demo` or `--quick-capture logseq_db_Demo`.
Keep the Settings host's standard input open to simulate the parent
window. Pass `--settings` or `--quick-capture` after the socket path in
the smoke command. The Settings checks also run at the minimum window
size with `LOGSEQ_WIDTH=700 LOGSEQ_HEIGHT=360`. On macOS the checks
cover recording a global shortcut and showing it on hover in Quick Add.

Run `python3 deps/ui/ocaml_host/native_relaunch_smoke.py /path/to/LogseqNative.app`
to exercise Launch Services after quitting the main application, with the
shortcut listener alone and with a Quick Add panel open. The test uses a
temporary, separately signed bundle and disposable profile.
Run the same command with `--managed` to test recovery after forced
termination and removal of the login job on disable. This mode registers
a temporary per-user launchd job and sends Control–Option–Shift–9
using CoreGraphics. It requires permission to post keyboard events.

The experimental macOS editor lane uses the same protocol and directory
checks. On macOS, resolve `/tmp` to its canonical path before passing a
fixture directory to the host. See the
[macOS starter lane](../../../ocaml-e2e/docs/shared-driver.md#macos-starter-lane)
for the app bundle and runner requirements.

### Protocol v1

Use one newline-terminated JSON request per connection. The host writes
one JSON line and closes the connection. Requests are limited to 65536
bytes before the newline. Send requests sequentially. Every request
carries `"v":1` and `"op"`. Replies are
`{"v":1,"ok":true,"result":{...}}` or
`{"v":1,"ok":false,"error":{"code":"...","message":"..."}}`.

| Operation | Request fields | Result |
| --- | --- | --- |
| `tree` | Optional `target` and `visible` boolean | `frame` and `nodes` in retained preorder. Nodes report `id`, `parent`, `kind`, `identifier`, `label`, `text`, `parentBlockUuid`, `cmdkItemKey`, `focused`, and `rect`. |
| `state` | None | `frame`, `phase`, `repo`, `route` path, current `page`, loaded `journals`, `rightSidebarOpen`, selected block UUIDs in `selected`, `editing`, and RTC sync state when the worker has broadcast it. Pages carry `uuid`, `title` and recursive `blocks`. Blocks carry `uuid`, `title` and `children`. RTC state carries `localTx`, `remoteTx`, `pendingLocal`, `pendingServer`, and `pendingAsset`. |
| `navigate` | `path` such as `#/graphs` | `frame` at enqueue. This test-only navigation shortcut updates the same in-memory hash route used by product navigation. |
| `click`, `activate` | `target` | `frame` at enqueue. Both send a primary click at the visible center of a unique node in the current hit path. |
| `type` | `text` with committed UTF-8 text | `frame` at enqueue. |
| `key` | SDL scancode name in `key`, optional `modifiers` array of `Ctrl`, `Shift`, `Alt`, `Meta` | `frame` at enqueue. Examples of key names include `Return`, `Escape`, `Left` and `A`. |
| `wait` | Optional `afterFrame`, `cmdkQuery` and `timeoutMs` (default 5000, maximum 10000) | `frame` after the host has rendered and the event and render loop has been quiet for at least 50 ms. `afterFrame` requires a strictly newer frame. `cmdkQuery` requires both the open command palette input and the query that produced its result groups to match the supplied text. |
| `export-pdf` | None | `bytes` and base64 `data-b64` for the current page exported through the product PDF exporter. |
| `invoke` | `name`, optional structured `args` array | Worker invoke result as lossless JSON `wire` plus a `transit` string. JSON objects `{ "kw": "..." }`, `{ "uuid": "..." }`, `{ "list": [...] }`, `{ "set": [...] }`, and `{ "map": [[key, value], ...] }` select non-string wire variants. |

A target is an object with exact-match fields drawn from `id`, `kind`,
`identifier`, `label`, `text`, `parentBlockUuid` and `cmdkItemKey`. All supplied fields
must match. Identifiers and labels are the retained accessibility properties.
`parentBlockUuid` identifies the parent of a journal's add-block control.
`cmdkItemKey` selects the command palette row by its item key, even if the
row was remounted when search results arrived.
Node IDs are valid only for the current mount. A `rect` gives the
viewport- and scroll-clipped bounds in window-relative device pixels
(`x`, `y`, `width`, `height`), or null for a node without visible
bounds. Block editing state contains `uuid`, `scope`, `text`, `caret`
and `anchor`. Offsets count UTF-8 bytes. A null anchor means the
selection is collapsed.

Input enters the native host at the decoded SDL event boundary and uses
the same hit testing, focus and input dispatch as window events. The
endpoint covers committed text, key presses and a primary click. IME
composition, raw pointer gestures and embedded WebKit input still use
platform automation. `wait` is a host render/mailbox barrier. For worker
effects, poll the expected semantic state with a deadline. Explicit
worker transaction barriers and graph-wide validation are outside v1.

## macOS accessibility

The SDL content view exposes the retained LUI accessibility tree to AppKit
through `lui.ax`. Control frames follow layout, clipping, scrolling, and window
geometry. Accessibility focus and actions use the host's focus, control
dispatch, and text-input paths. Standard editable fields support whole-value
replacement through AXValue. An active custom block editor exposes an
`AXTextArea` with its source text, caret, and selection. AppKit clients can
read composed-character ranges and set the caret or selection in UTF-16
units. The editor reports wrapped visual lines from the painted layout and
uses logical lines while the layout is unavailable or marked text is active.
Range bounds use visible shaped text and the current caret, clipped to
the editor's viewport. During marked-text composition or layout updates,
range bounds are unavailable. Hidden markup has no independent bounds.

The painted caret follows the editor's ancestor scroll clips. It disappears
when scrolled fully out of view while the editor retains focus.

To smoke-test the Metal host, launch a local app bundle with fresh
`LOGSEQ_ROOT_DIR` and `LOGSEQ_UI_STATE_DIR` directories, the explicit native
`LOGSEQ_DB_WORKER_BIN` path, and `LOGSEQ_NO_LOGIN_DAEMON=1`.

On macOS, the host registers Inter and KaTeX from the app's
`Contents/Resources/fonts` or the executable-relative development font
directory. A standalone executable with neither directory registers the
same bundled faces from a private temporary directory. Font discovery is
independent of the launch directory.

1. In Accessibility Inspector, select the experimental Logseq process. Inspect
   the main window for Search, the sidebar controls, and journal content.
2. Point to Search and verify the inspector identifies the button. Activate
   Search through VoiceOver or the inspector and verify that focus moves to the
   search field. Type a query and confirm the field's reported value follows it.
3. In the isolated journal, click a block and type text containing an emoji.
   Check the focused `AXTextArea`, its value and `AXSelectedTextRange`. Query
   the emoji with `AXRangeForIndex` and `AXStringForRange`, select it through
   `AXSelectedTextRange`, and replace it by typing. Click away and reopen the
   app to check that the edited block was saved.
4. Scroll the journal and move and resize the window. Verify the inspector
   follows the new locations and stops hitting clipped content at old locations.
   On a wrapped block, compare `AXRangeForLine` with `AXLineForIndex`.
   Query a visible character with `AXBoundsForRange` and repeat after moving
   or narrowing the window. A fully clipped range reports zero bounds. Scroll
   the focused editor fully above the journal and check that its caret
   disappears without painting over the title bar. Scroll back to see it again.
5. On a wrapped block, start an IME composition and check that AX still
   reports the committed text, logical line ranges, and empty range bounds.
   Cancel the composition and check that the original visual lines and
   screen bounds return.

Linux exposes the semantic tree through AT-SPI.
Windows publishes the same semantic tree through UI Automation. Inspect
the SDL window with a UI Automation client and repeat the control,
editor, and geometry checks above.

## Local PDF annotations

Native and Electron both require a graph Asset to save annotations. For an
absolute local PDF, use Annotations or choose a highlight tool to register it.
The graph stores a link to the existing file. Reopen the Asset to save text or
area annotations. Native also resolves the `assets://localhost/logseq__file/`
URLs that Electron can store for local PDFs.

The native Create asset dialog derives a title and URL from the open PDF.
You can edit both fields or select a PDF with the system file picker. Native
uses this form for readable local PDFs entered as absolute paths or file URLs.
Electron uses the same form for external assets. The SDL host uses a system
file dialog, which opens a GTK chooser on Linux.

## Packaging

LUI already provides `lui package --exe PATH --no-build`, including
`--platform linux --tar`, `--deb`, or `--appimage`, and
`--platform mac --dmg`. This requires an already working native host;
it does not translate macOS bindings into Linux implementations.

A complete Logseq distribution also needs its DB worker, fonts, and icon
resources. The current CLI's resource option only bundles web assets;
do not treat a package containing only the host executable as a complete
Logseq distribution. LUI's existing `Lui_pkg` and platform packagers
support explicit resources for future application packaging integration.

For a macOS Logseq bundle, copy [Info.plist](Info.plist) into
`Contents/Info.plist` before signing. Install the host as
`Contents/MacOS/LogseqNative`, the worker as
`Contents/Resources/logseq-db-worker`, and fonts under
`Contents/Resources/fonts`. Copy the existing `resources/img/{light,dark,system}-theme.png` files to
`Contents/Resources/img/` for the Settings theme thumbnails. Keep the native
libraries from the tested build. The signed shortcut listener and Quick Add
editor belong in `Contents/Helpers`. Putting either under `Contents/MacOS`
can route Dock launches to that process after the main window quits.

The Linux builder downloads the pinned pdfium-binaries `chromium/8179` archive
(checksum-verified, cached under `deps/ui/_build/pdfium`) and installs
`lib/libpdfium.so` beside `bin/LogseqNative`, with its licenses under
`Resources/licenses/pdfium`. The host loads only `PDFIUM_LIBRARY` when set;
otherwise the bundled `../lib/libpdfium.so`, then `libpdfium.so` from the
loader path.
Only Linux x86_64 has a pinned archive.

Copy `resources/dicts/*.edn` to `Contents/Resources/dicts/`, preserving their
filenames. English remains embedded; the selected non-English dictionary loads
from this directory before the first view is constructed. Missing or malformed
packaged dictionaries fail startup instead of silently showing English. Only
requested locales are parsed and retained in memory.

The shared application resource service emits relative URLs on Web and local
file URLs on native. Theme cards use the same URL image kind and typed cover
fitting on both hosts. Relative native resource paths resolve under
`Contents/Resources`. For a direct development executable, set
`LOGSEQ_NATIVE_ASSET_DIR` to the repository's absolute `resources` directory. Local file URLs decode their percent-encoded
paths before reading; Unicode, spaces and literal percent sequences retain their
filesystem names. URL images and local files share the host decoder. PNG, GIF,
BMP and PNM use `imagelib`; JPEGs use Image I/O on macOS and libjpeg on Linux,
both with EXIF display orientation and opaque RGBA output. Decoded URL pixels
belong to mounted image owners and are released after their final owner
disappears. Local files also use the existing bounded resource cache.
The template enables `MallocSpaceEfficient=1` at process startup so the allocator
can reclaim unused backing memory. The bundled worker inherits this policy.
Direct executable launches require the same environment setting to reproduce
bundle memory measurements. Report physical footprint and RSS separately;
reclaimable pages can remain resident until the system needs them.

## Interaction metrics and acceptance

The FPS overlay uses display feedback from Metal drawable presentations
during interaction. Keyboard input and scrolling keep the presentation
cadence active. Clicks, hover, and drag interactions repaint when they
change the scene. The overlay shows Idle between
interactions and reports when a renderer cannot measure FPS. The dialog
button opens a live metrics split.
Scrollbars start hidden, appear during scrolling, and hide after 800 ms without movement.

On macOS, automatic titlebar dragging is disabled before mouse input arrives.
A press in a draggable header region starts a native window drag only after
four points of pointer movement; controls retain ordinary button input.
Stationary presses and pointer jitter leave the window in place. Hover paint
includes the owning control's descendants, so icons and labels do not interrupt
the button, navigation-item or bullet background.
Sidebar dropdowns use retained trigger anchors, viewport collision handling and
shared menu chrome. Context menus retain the context-click rectangle. Pressing
the owning trigger again closes its menu. Open menus, popups and dialogs suppress
chrome tooltips, including delayed tooltip callbacks. Page-title disclosure is
hover-only for collapsable titles; arrow direction and page properties update
together when the title is expanded or collapsed.
Selection-toolbar property and tag pickers await the trigger's measured rectangle
before replacing the toolbar with a compact anchored popup. Batch checkbox
properties offer explicit True/False choices without writing an initial value.
Long form labels wrap within their measured width on the native text path.
Completely transparent popup frames emit no chrome or backdrop paint, preventing
the blank-shell flash at the start of dialog entrance animations.

Software frame pacing uses interruptible SDL waits. Mailbox and input events
can wake the loop before the next display deadline; those wakeups retain the
deadline and coalesce view updates before layout and paint. The 120 Hz pacing
target and the platform's vsync path are unchanged. macOS reads its system
theme directly from Core Foundation preferences without launching `defaults`.
Linux reads it from SDL.

Set `LOGSEQ_NATIVE_METRICS` to a JSONL file path to retain phase timings,
actual presentation intervals, and received key/text counters. Input
latency measures the SDL event timestamp to host-frame completion;
it excludes GPU/display delay. `LUI_FLEX_PROFILE=1` enables layout call
counts. `LUI_METAL_CAPTURE` captures a serializable scene on frame 30;
creating `<capture-path>.request` captures the next rendered scene.
Close the app before an offscreen GPU replay to avoid competing workloads.

`native_acceptance.py` validates a recorded scenario against CPU/GPU,
display, input, and layout budgets. It requires observed functional
evidence as well as timing data before reporting overall acceptance.
For typing, the evidence contains `expected_text`, `actual_text`,
`input_duration_s`, `caret_correct`, `ime_expected_text`, and
`ime_actual_text`. It requires 200 characters at 20 characters/s and a
correct non-ASCII IME commit. Enter evidence contains `expected_text`,
`actual_text`, `input_duration_s`, `enter_presses`, `before_blocks`,
`after_blocks`, and `final_block_focused`; 50 presses at 10 presses/s must
create exactly 50 blocks and retain editor focus. Read persisted data from the same running worker;
using a global CLI with a different revision can replace that worker.

```sh
python3 deps/ui/ocaml_host/native_acceptance.py recording.jsonl \
  --scenario typing --refresh-hz 100 --warmup-s 5 --evidence typing-evidence.json
```

The workload target is 120 FPS (8.33 ms). Editing requires at least
60 actual FPS, with CPU/layout p95 at most 16.67 ms. A lower-refresh
display cannot certify 120 physical FPS. These budgets are enforced by
the scenario validator and tested under `dune runtest ocaml_host`.
Run hardware GPU budget tests with `dune runtest -j 1` and close the
application first so other Metal test processes do not compete for the
same GPU. The default Metal suite includes the native modal composition;
captured-scene replay remains available for diagnosing a specific graph.

The experimental host uses the SDL3 OCaml binding pinned by LUI. Mouse
coordinates and wheel deltas retain fractional precision; event latency uses
nanosecond timestamps. Text input and IME rectangles belong to their specific
SDL3 window. The event adapter copies text and drop strings before another
event can invalidate their native storage.
Pointer coordinates and movement deltas use JSON number encoding, including
whole numbers; OCaml float display strings are not valid wire encodings.

Document key handlers run before the editor conduit. A handler that consumes
an editing shortcut must prevent its default action; the host then skips the
conduit delivery, so navigation and deletion occur once per keydown. An initial
block click keeps the native caret hidden until its hit-tested offset is ready,
matching the shared editor overlay's pending-focus behavior.
Empty block titles use a zero-width single-line placeholder, so entering or
leaving edit mode preserves the same line height as a one-line text block.

The macOS builder packages the linked SDL3 runtime and its dependencies in
`Contents/Frameworks`, adds the runtime-loading alias, and verifies the signed
bundle. Inspect the running process's loaded-library paths during acceptance:
all SDL3 mappings must come from this bundle, with no SDL2 compatibility layer.
Do not modify Homebrew's links or rely on a development-only
`DYLD_LIBRARY_PATH` or `SDL3_LIBRARY` for release launches.
