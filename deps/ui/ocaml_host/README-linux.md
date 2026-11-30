# Logseq experimental native host for Linux

Keep the bundle together and launch it with `./bin/LogseqNative`.

## Embedded video

Web embeds use the system's WebKitGTK runtime on X11 or WPE WebKit on
Wayland. For hosted YouTube playback on Debian and Ubuntu, install the
GStreamer libav plugin through the system package manager before launching
Logseq.

```sh
sudo apt install gstreamer1.0-libav
```

The plugin supplies the `avdec_h264` decoder. WebKit loads it from the system
GStreamer installation. Restart Logseq after installing it.
