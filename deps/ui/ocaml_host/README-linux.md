# Logseq experimental native host for Linux

Keep the bundle together and launch it with `./bin/LogseqNative`.
The bundle includes the Little CMS runtime used to convert ICC-tagged
still images to sRGB for publishing.
WebP publishing uses the system libwebp runtime (`libwebp7` on Debian
and Ubuntu). Install `libwebpdemux2` as well for animated WebP publishing.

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

## Embedded video

Web embeds require the system WebKitGTK runtime on X11. On Wayland, install
both the WPE WebKit runtime and the WPEBackend-fdo runtime.

If an embedded YouTube player stays black or never starts playing, check
whether your system WebKit can load an H.264 decoder. On Debian and Ubuntu,
install the GStreamer libav plugin, then fully quit and relaunch Logseq.

```sh
sudo apt install gstreamer1.0-libav
```

WebKit loads the decoder from the system GStreamer installation. If the
problem persists, run `gst-inspect-1.0 avdec_h264` to check whether GStreamer
can find the decoder supplied by libav. On Debian and Ubuntu, the
`gstreamer1.0-tools` package provides this diagnostic command. If the decoder
is listed and the video still fails, try the same video in your browser.

## Packaging

The experimental native Linux build produces a directory bundle. It uses
the distribution's WebKit, GStreamer, and FFmpeg stack. A Debian or Ubuntu
package for this host should declare `Recommends: gstreamer1.0-libav` so a
normal install includes the decoder while the host can still run without
embedded playback. [Debian package relationships](https://www.debian.org/doc/debian-policy/ch-relationships.html)

The distro plugin links to distro-specific FFmpeg and GStreamer libraries.
Redistributing those binaries would require a compatible library set and
review of the exact FFmpeg build's license obligations and codec patent
rights for the intended distribution. [GStreamer licensing](https://gstreamer.freedesktop.org/documentation/frequently-asked-questions/licensing.html) · [FFmpeg legal](https://ffmpeg.org/legal.html)
