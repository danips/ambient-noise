const Applet = imports.ui.applet;
const Main = imports.ui.main;
const Settings = imports.ui.settings;
const { Clutter, Cvc, Gio, GLib } = imports.gi;

const PLAYER_ID = "local.ambientnoise.Cinnamon";
const VOLUME_STEP = 5;
// With the cubic volume curve, 150% is +10.6 dB.
const AMPLIFIED_MAX_VOLUME = 150;
const AUTOPLAY_RETRY_DELAYS_MS = [500, 1000, 2000, 4000, 8000];
const AUTOPLAY_STARTUP_WINDOW_US = 5 * GLib.USEC_PER_SEC;
const AUTOPLAY_OUTPUT_TIMEOUT_MS = 15_000;
const AUTOPLAY_OUTPUT_SETTLE_MS = 500;
const DEFAULT_NOISE = "mp3-match";
const NOISE_GAIN = {
    "red-noise": 0.20,
    "pink-noise": 0.35,
    "white-noise": 0.097,
    "gaussian-noise": 0.056,
    "blue-noise": 0.35,
    "violet-noise": 0.20,
    // Uniform noise scaled by √3 has the level of Gaussian noise at 0.142.
    "mp3-match": 0.142 * Math.sqrt(3),
};
// Soft rush is fitted to a measured stereo noise spectrum at 44.1 kHz.
const MP3_MATCH_FILTER = [
    "!", "equalizer-nbands", "num-bands=3",
    "band0::type=low-shelf", "band0::freq=32", "band0::bandwidth=58", "band0::gain=-8",
    "band1::type=peak", "band1::freq=207", "band1::bandwidth=541", "band1::gain=12",
    "band2::type=high-shelf", "band2::freq=2265", "band2::bandwidth=4083", "band2::gain=-18.8",
    "!", "audiocheblimit", "mode=low-pass", "cutoff=4765", "poles=2", "type=1", "ripple=0",
];

class AmbientNoiseApplet extends Applet.IconApplet {
    constructor(metadata, orientation, panelHeight, instanceId) {
        super(orientation, panelHeight, instanceId);
        this._iconDir = `${metadata.path}/icons`;
        this._player = null;
        this._playRequested = false;
        this._stopping = false;
        this._mixer = null;
        this._soundUpdateId = 0;
        this._autoplayRetryId = 0;
        this._autoplayOutputWait = null;

        this._settings = new Settings.AppletSettings(this, metadata.uuid, instanceId);
        const savedVolume = this._settings.isReady ? this._settings.getValue("volume") : null;
        this._volume = Number.isFinite(savedVolume) ?
            Math.min(this._maxVolume(), Math.max(0, Math.round(savedVolume))) : 100;
        if (this._settings.isReady) {
            this._settings.connect("changed::noise-type", () => this._scheduleSoundUpdate());
            this._settings.connect("changed::allow-amplified-volume", () => {
                if (this._volume > this._maxVolume())
                    this._setVolume(this._maxVolume());
            });

            // The settings window can save an older copy of the wheel volume.
            this._settings.connect("changed::volume", () => this._settings.setValue("volume", this._volume));
        }
        this._volumeIcon = Gio.ThemedIcon.new("audio-volume-high-symbolic");
        this.actor.connect("scroll-event", (actor, event) => this._onScroll(event));
        this._updateAppearance();
    }

    on_applet_added_to_panel() {
        // The panel also calls this hook when applets are added or moved later.
        if (!Main.AppletManager.appletsLoaded && this._settings.isReady &&
            this._settings.getValue("autoplay") === true)
            this._requestPlayback(true);
    }

    on_applet_clicked() {
        if (this._playRequested) {
            this._stopPlayback();
            this._updateAppearance();
            return;
        }

        this._requestPlayback();
    }

    on_applet_removed_from_panel() {
        this._stopPlayback();
        this._settings.finalize();
    }

    _requestPlayback(autoplay = false) {
        this._playRequested = true;
        this._updateAppearance();
        if (this._player || this._autoplayRetryId || this._autoplayOutputWait)
            return;

        if (autoplay)
            this._waitForAutoplayOutput(0);
        else
            this._startPlayback();
    }

    _updateAppearance() {
        const icon = this._playRequested ? "waveform-active-symbolic.svg" : "waveform-symbolic.svg";
        this.set_applet_icon_symbolic_path(`${this._iconDir}/${icon}`);
        this._updateTooltip();
    }

    _updateTooltip() {
        if (this._autoplayOutputWait || this._autoplayRetryId) {
            this.set_applet_tooltip("Waiting for audio output. Click to cancel.");
            return;
        }
        const action = this._playRequested ? "stop" : "play";
        this.set_applet_tooltip(`Click to ${action} ambient noise (${this._volume}%)`);
    }

    _onScroll(event) {
        const direction = event.get_scroll_direction();
        if (direction !== Clutter.ScrollDirection.UP && direction !== Clutter.ScrollDirection.DOWN)
            return Clutter.EVENT_PROPAGATE;

        const step = direction === Clutter.ScrollDirection.UP ? VOLUME_STEP : -VOLUME_STEP;
        const volume = Math.min(this._maxVolume(), Math.max(0, this._volume + step));
        if (volume !== this._volume)
            this._setVolume(volume);

        if (global.settings.get_boolean("show-media-keys-osd")) {
            const monitor = Main.layoutManager.findMonitorIndexForActor(this.actor);
            Main.osdWindowManager.show(monitor, this._volumeIcon, `Ambient Noise ${volume}%`, volume);
        } else {
            this._applet_tooltip.show();
        }
        return Clutter.EVENT_STOP;
    }

    _maxVolume() {
        const amplify = this._settings.isReady && this._settings.getValue("allow-amplified-volume") === true;
        return amplify ? AMPLIFIED_MAX_VOLUME : 100;
    }

    _setVolume(volume) {
        this._volume = volume;
        this._updateTooltip();
        if (this._playRequested && this._player && !this._stopping)
            this._updateStreamVolume();
        if (this._settings.isReady)
            this._settings.setValue("volume", volume);
    }

    _updateStreamVolume() {
        if (!this._mixer) {
            this._mixer = new Cvc.MixerControl({ name: "Ambient Noise Volume Control" });
            this._streamAddedId = this._mixer.connect("stream-added", (mixer, id) => {
                this._applyStreamVolume(mixer.lookup_stream_id(id));
            });
            this._mixer.open();
            return;
        }

        const stream = this._mixer.get_sink_inputs().find(input => input.application_id === PLAYER_ID);
        this._applyStreamVolume(stream);
    }

    _applyStreamVolume(stream) {
        if (!(stream instanceof Cvc.MixerSinkInput) || stream.application_id !== PLAYER_ID)
            return;

        stream.volume = Math.round(this._mixer.get_vol_max_norm() * this._volume / 100);
        stream.push_volume();
    }

    _closeMixer() {
        if (!this._mixer)
            return;

        this._mixer.disconnect(this._streamAddedId);
        this._mixer.close();
        this._mixer = null;
    }

    _waitForAutoplayOutput(attempt) {
        const mixer = new Cvc.MixerControl({ name: "Ambient Noise Startup" });
        const wait = { mixer, signals: [], timeoutId: 0, settleId: 0 };
        this._autoplayOutputWait = wait;
        this._updateTooltip();

        const readySink = () => {
            if (mixer.get_state() !== Cvc.MixerControlState.READY)
                return null;
            const sink = mixer.get_default_sink();
            const name = sink?.get_name();
            return name && name !== "auto_null" ? sink : null;
        };
        const checkOutput = () => {
            if (wait.settleId) {
                GLib.source_remove(wait.settleId);
                wait.settleId = 0;
            }
            const sink = readySink();
            if (!sink)
                return;

            // Login can briefly expose a default output before its profile settles.
            const sinkId = sink.get_id();
            wait.settleId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, AUTOPLAY_OUTPUT_SETTLE_MS, () => {
                wait.settleId = 0;
                if (readySink()?.get_id() === sinkId) {
                    this._clearAutoplayOutputWait();
                    this._updateTooltip();
                    this._startPlayback(attempt);
                } else {
                    checkOutput();
                }
                return GLib.SOURCE_REMOVE;
            });
        };
        for (const signal of ["state-changed", "default-sink-changed", "active-output-update"])
            wait.signals.push(mixer.connect(signal, checkOutput));
        wait.timeoutId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, AUTOPLAY_OUTPUT_TIMEOUT_MS, () => {
            wait.timeoutId = 0;
            this._clearAutoplayOutputWait();
            this._playbackFailed("Timed out waiting for a default audio output.");
            return GLib.SOURCE_REMOVE;
        });
        mixer.open();
    }

    _clearAutoplayOutputWait() {
        const wait = this._autoplayOutputWait;
        if (!wait)
            return;

        this._autoplayOutputWait = null;
        for (const id of [wait.timeoutId, wait.settleId]) {
            if (id)
                GLib.source_remove(id);
        }
        for (const id of wait.signals)
            wait.mixer.disconnect(id);
        wait.mixer.close();
    }

    _scheduleSoundUpdate() {
        if (!this._player || !this._playRequested || this._stopping)
            return;

        this._cancelSoundUpdate();
        this._soundUpdateId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 200, () => {
            this._soundUpdateId = 0;
            this._stopPlayer();
            return GLib.SOURCE_REMOVE;
        });
    }

    _cancelSoundUpdate() {
        if (this._soundUpdateId) {
            GLib.source_remove(this._soundUpdateId);
            this._soundUpdateId = 0;
        }
    }

    _sourcePipeline() {
        const noise = this._settings.isReady ? this._settings.getValue("noise-type") : DEFAULT_NOISE;
        const preset = Object.hasOwn(NOISE_GAIN, noise) ? noise : DEFAULT_NOISE;
        const match = preset === "mp3-match";
        // Uniform noise costs less to generate, and the filters make the output close to Gaussian.
        const wave = match ? "white-noise" : preset;
        // Bring the generated presets close to the same average signal level.
        return [
            "audiotestsrc", "is-live=true", "samplesperbuffer=4096",
            `wave=${wave}`, `volume=${NOISE_GAIN[preset]}`, "!",
            "audio/x-raw,format=F32LE,channels=2,rate=44100",
            ...(match ? MP3_MATCH_FILTER : []),
        ];
    }

    _startPlayback(autoplayAttempt = null) {
        this._cancelSoundUpdate();
        // PulseAudio percentages use a cubic scale, while pulsesink takes linear gain.
        const linearVolume = (this._volume / 100) ** 3;
        const command = [
            "gst-launch-1.0", "-q",
            ...this._sourcePipeline(), "!",
            // Larger audio blocks and a longer sink interval reduce playback wakeups.
            "pulsesink", "client-name=Ambient Noise", "latency-time=80000",
            `stream-properties=props,application.id=(string)${PLAYER_ID}`,
            `volume=${linearVolume}`,
        ];
        const startedAt = GLib.get_monotonic_time();
        try {
            this._player = Gio.Subprocess.new(command,
                Gio.SubprocessFlags.STDOUT_SILENCE | Gio.SubprocessFlags.STDERR_PIPE);
        } catch (error) {
            this._playbackFailed(error.message);
            return;
        }

        this._player.communicate_utf8_async(null, null, (player, result) => {
            const wasStopping = this._stopping;
            this._player = null;
            this._stopping = false;
            this._closeMixer();

            let stderr;
            try {
                [, , stderr] = player.communicate_utf8_finish(result);
            } catch (error) {
                if (this._playRequested)
                    this._playbackFailed(error.message);
                return;
            }

            if (!this._playRequested)
                return;

            if (wasStopping) {
                this._startPlayback();
            } else if (autoplayAttempt !== null && autoplayAttempt < AUTOPLAY_RETRY_DELAYS_MS.length &&
                GLib.get_monotonic_time() - startedAt < AUTOPLAY_STARTUP_WINDOW_US) {
                // A reported output can still reject the first stream during login.
                this._autoplayRetryId = GLib.timeout_add(GLib.PRIORITY_DEFAULT,
                    AUTOPLAY_RETRY_DELAYS_MS[autoplayAttempt], () => {
                        this._autoplayRetryId = 0;
                        if (this._playRequested && !this._player)
                            this._waitForAutoplayOutput(autoplayAttempt + 1);
                        return GLib.SOURCE_REMOVE;
                    });
                this._updateTooltip();
            } else {
                this._playbackFailed(stderr.trim() || "GStreamer exited unexpectedly.");
            }
        });
    }

    _stopPlayback() {
        this._playRequested = false;
        this._cancelSoundUpdate();
        this._clearAutoplayOutputWait();
        if (this._autoplayRetryId) {
            GLib.source_remove(this._autoplayRetryId);
            this._autoplayRetryId = 0;
        }
        this._stopPlayer();
    }

    _stopPlayer() {
        this._closeMixer();
        if (this._player && !this._stopping) {
            this._stopping = true;
            this._player.force_exit();
        }
    }

    _playbackFailed(message) {
        this._playRequested = false;
        this._cancelSoundUpdate();
        this._updateAppearance();
        this.set_applet_tooltip("Ambient Noise could not play. Click to retry.");
        global.logError(`Ambient Noise: ${message}`);
    }
}

function main(metadata, orientation, panelHeight, instanceId) {
    return new AmbientNoiseApplet(metadata, orientation, panelHeight, instanceId);
}
