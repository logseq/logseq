# Logseq experimental native host for Linux

Keep the bundle together and launch it with `./bin/LogseqNative`.
The bundle includes libjpeg-turbo for JPEG decoding and encoding,
the Little CMS runtime used to convert ICC-tagged
still images to sRGB for publishing, and the WebP runtimes used for decoding
and animated playback.

Animated GIF playback uses the distribution's GdkPixbuf GIF loader
(`libgdk-pixbuf-2.0-0` on Debian and Ubuntu). Without it, GIFs display
their first frame.

## Omarchy themes

With the system appearance selected, the native app reads Omarchy's generated
`~/.local/state/omarchy/current/theme/colors.toml` and follows live palette
changes, including switches between two dark themes. A manually selected
appearance or an installed custom theme takes precedence. If no usable
palette is present, the app uses the desktop appearance reported by SDL.

## Pasting files

In a block editor, paste a copied file from a Linux file manager and
confirm the local path to import a copy into the graph. Logseq reads these
paths from the clipboard's file-list format at paste time. The dialog
shows the paths before opening them and defaults to Cancel. After
confirmation, Logseq imports only regular files at the displayed paths.
Entries reached through symbolic links, including symlinked parent
directories, are skipped. A local file list takes precedence if the
clipboard also offers a rendered image.

Chromium's clipboard event gives the editor file payloads through
`clipboardData.files`, while Linux clipboard file lists convey paths.
Plain text pasted into Logseq stays on the text paste path. Images whose
bytes are available directly from the clipboard can be imported immediately.

## Inline input method composition on X11

With the default launch settings, IBus over XIM shows the uncommitted text
and candidate list in its own panel. On systems with libX11 1.8.2 or later,
or a distribution backport of the
[`XNSpotLocation` fix](https://gitlab.freedesktop.org/xorg/lib/libx11/-/commit/62c3337d89d31e0d3ed807004e73ad711fad3342),
you can opt in to showing the uncommitted text in the editor while IBus
keeps its candidate list next to the caret.

```sh
SDL_IME_IMPLEMENTED_UI=composition ./bin/LogseqNative
```

Ubuntu 22.04's libX11 1.7.5 rejects candidate coordinates in this mode,
placing the panel at the bottom-left of the window. If you see this, relaunch
with `SDL_IME_IMPLEMENTED_UI` unset. The opt-in was tested with IBus and
libpinyin on X11.

## Video playback

Imported local audio and video use GStreamer. HTTP(S) video links and
hosted players such as YouTube use the system WebKit runtime, which can
load decoders from the same GStreamer installation. On X11, install
WebKitGTK. On Wayland, install WPE WebKit and WPEBackend-fdo.

An MP4 can contain H.264 video and AAC audio. If an MP4 fails to play or
an embedded player stays on a still frame, check for both decoders. On
Debian and Ubuntu, install the distribution's GStreamer libav plugin,
then fully quit and relaunch Logseq.

```sh
sudo apt install gstreamer1.0-libav
```

On Debian and Ubuntu, `gstreamer1.0-tools` provides the diagnostic commands.
With the libav plugin installed, both commands should list a decoder.

```sh
gst-inspect-1.0 avdec_h264
gst-inspect-1.0 avdec_aac
```

If both decoders are present and an imported MP4 still fails, check
`gst-inspect-1.0 playbin` and `gst-inspect-1.0 appsink`. Debian and Ubuntu
provide both elements in `gstreamer1.0-plugins-base`. If an HTTP(S) video
still stalls, compare the same URL in a browser that uses system WebKit.

## Packaging

The experimental native Linux build produces a directory bundle without
a package-manager manifest. It uses the distribution's WebKit,
GStreamer, and codec plugins. The Linux Electron release has a separate
build and media stack. A future Debian or Ubuntu package for the native
host can declare `Recommends: gstreamer1.0-libav` to have the package
manager install the distro plugin by default when available.
[Debian package relationships](https://www.debian.org/doc/debian-policy/ch-relationships.html)

The distro plugin links to that distribution's FFmpeg and GStreamer
libraries. If Logseq distributes codec binaries itself, the release
maintainer is responsible for matching those libraries and meeting the
notice and source obligations of the exact builds shipped. FFmpeg build
options can change the applicable license. H.264 and AAC patent rights
are a separate question and depend on the intended distribution and
jurisdictions.
[GStreamer licensing](https://gstreamer.freedesktop.org/documentation/frequently-asked-questions/licensing.html) · [FFmpeg legal](https://ffmpeg.org/legal.html)

## Window decorations

SDL owns the window. On GNOME Wayland, Logseq places the window controls
alongside the workspace tabs and follows the GNOME button layout. Settings
shows only the close control when present. Quick Capture, other desktops
and sessions without client decorations keep SDL's decoration negotiation.

The optional GTK 4 helper uses the installed libadwaita theme to render
controls and shadows and measure the corner radius. On Debian and Ubuntu
the runtime packages are `libgtk-4-1` and `libadwaita-1-0`. Changes to the
GTK theme or `gtk-4.0/gtk.css` refresh the artwork. When the helper is
unavailable, the host uses GTK 3 controls and a fallback shadow. The shadow
does not receive input. Tiled, maximized and fullscreen windows have square
corners and no shadow.

## Global Quick Capture

Bind `/absolute/path/to/bin/LogseqNative --quick-capture` in your desktop's
shortcut settings. The shortcut works while the main window is closed.
The panel uses the last capture graph and keeps a separate draft per graph.
Use **Add to today** to save to the journal. Closing the window keeps the draft.

On Omarchy with Lua configuration, add the following to
`~/.config/hypr/bindings.lua`. Adjust the bundle path and choose an unused
shortcut. The window rule floats only the capture panel. Repeating the
shortcut focuses the existing panel without submitting its contents.

```lua
o.window("LogseqQuickCapture", { float = true, center = true })
o.bind("SUPER + SHIFT + L", "Logseq Quick Capture",
  "omarchy-launch-or-focus LogseqQuickCapture -- ~/.local/opt/logseq-native/bin/LogseqNative --quick-capture")
```
