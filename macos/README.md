# Ambient Noise for macOS

Ambient Noise is a menu-bar app for macOS 13 and later. **Soft rush** is the default and generates stereo noise with an emphasis on the low mids.

## Install on your Mac

Install Apple’s Command Line Tools if needed with `xcode-select --install`. Open Terminal in this `macos` folder and run the build script.

```bash
./build.sh --install
```

This builds for your Mac’s architecture and opens **Ambient Noise.app** from `~/Applications`. For a build in the current folder, run `./build.sh` and open `build/Ambient Noise.app`.

When updating, choose **Quit Ambient Noise** from the menu first so macOS opens the new build.

## Controls

- Click the waveform in the menu bar to start or stop playback.
- Scroll over the waveform to adjust volume in 5% steps. The percentage appears beside the icon.
- Right-click or Control-click the waveform for the noise presets and volume slider.
- Enable **Allow volume above 100%** to raise the volume limit to 150%. Turning it off brings the volume back to 100%.
- Enable **Play at login** to open the app and start playback when you sign in. With that option enabled, playback also starts when you open the app manually.

The app remembers your volume and preset. The audio engine runs during playback and uses your default macOS audio output.

## Menu-bar artwork

The PDFs in `Resources/` are vector exports of the [Cinnamon waveform SVGs](../cinnamon/ambient-noise@ambient-noise/icons). To refresh the PDFs after editing the SVGs, run this from the `macos` folder with `rsvg-convert` installed.

```bash
for svg in ../cinnamon/ambient-noise@ambient-noise/icons/waveform*-symbolic.svg; do
    name=$(basename "$svg" .svg)
    sed 's/#2e3436/#000000/g' "$svg" |
        rsvg-convert --format=pdf --dpi-x=72 --dpi-y=72 --output="Resources/$name.pdf"
done
```
