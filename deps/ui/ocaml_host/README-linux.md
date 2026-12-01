# Logseq experimental native host for Linux

Keep the bundle together and launch it with `./bin/LogseqNative`.
The bundle includes the Little CMS runtime used to convert ICC-tagged
still images to sRGB for publishing.
WebP publishing uses the system libwebp runtime (`libwebp7` on Debian
and Ubuntu). Install `libwebpdemux2` as well for animated WebP publishing.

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
