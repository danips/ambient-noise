# Ambient Noise for macOS

Ambient Noise is a menu-bar app for macOS 13 and later. **Soft rush** is the default and generates stereo noise with an emphasis on the low mids.

## Install on your Mac

Install Apple’s Command Line Tools if needed with `xcode-select --install`. Open Terminal in this `macos` folder and run the build script.

```bash
./build.sh --install
```

This builds for your Mac’s architecture and opens **Ambient Noise.app** from `~/Applications`. For a build in the current folder, run `./build.sh` and open `build/Ambient Noise.app`.

## Controls

- Click the waveform in the menu bar to start or stop playback.
- Scroll over the waveform to adjust volume in 5% steps. The percentage appears beside the icon.
- Right-click or Control-click the waveform for the noise presets, volume slider, and **Play preview** or **Stop preview**.
- Enable **Play at login** to open the app and start playback when you sign in. With that option enabled, playback also starts when you open the app manually.

The app remembers your volume and preset. The audio engine runs during playback and uses your default macOS audio output.
