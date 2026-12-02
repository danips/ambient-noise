# Ambient Noise for Cinnamon

Click the panel icon to start or stop playback. **Soft rush** is the default. Right-click the applet and select **Configure** to choose a generated preset.

**Soft rush** uses filtered stereo noise with most of its energy in the low mids. It generates fresh noise during playback.

The **Play / stop preview** button lets you hear your selection at the saved volume. Noise type changes apply while you listen after a short pause.

Scroll up or down over the icon to change the noise volume in 5% steps. Cinnamon shows the percentage as you scroll, and the applet remembers it for future playback, including after logout.
To go above 100%, select **Configure** and enable **Allow volume above 100%**. The volume can then reach 150%, and turning the option off brings it back to 100%.

To start playback at your saved volume when you log in, right-click the applet, select **Configure**, and enable **Play ambient noise at login**. The setting is off by default.

At login, Ambient Noise waits for Cinnamon to report a stable default audio output before starting playback. If the first stream fails to connect, the applet checks the output again before retrying.

The applet runs inside Cinnamon and launches one audio-only GStreamer process during playback. It uses the desktop’s default audio output via PulseAudio or PipeWire’s PulseAudio compatibility service.

## Install

On Linux Mint, the required packages are `gstreamer1.0-tools`, `gstreamer1.0-plugins-base`, and `gstreamer1.0-plugins-good`.

From this directory, copy the applet into Cinnamon’s user applets folder.

```bash
applet=ambient-noise@ambient-noise
destination="${XDG_DATA_HOME:-$HOME/.local/share}/cinnamon/applets/$applet"
install -d "$destination/icons"
install -m 644 "$applet/applet.js" "$applet/metadata.json" "$applet/settings-schema.json" "$destination/"
install -m 644 "$applet/icons/"*.svg "$destination/icons/"
```

Open Cinnamon’s **Applets** settings, select **Ambient Noise**, and click **+** to add it to the panel.
