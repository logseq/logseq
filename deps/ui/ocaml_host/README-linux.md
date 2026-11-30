# Logseq experimental native host for Linux

Keep the bundle together and launch it with `./bin/LogseqNative`.

## Embedded video

Web embeds require the system WebKitGTK runtime on X11. On Wayland, install
both the WPE WebKit runtime and the WPEBackend-fdo runtime.

For hosted YouTube playback on Debian and Ubuntu, also install the GStreamer
libav plugin through the system package manager.

```sh
sudo apt install gstreamer1.0-libav
```

The plugin supplies the `avdec_h264` decoder. WebKit loads it from the system
GStreamer installation. Restart Logseq after installing it.
