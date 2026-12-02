const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { test } = require("node:test");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "../ambient-noise@ambient-noise/applet.js"), "utf8");
const streamError = "pulsesink: Sink not negotiated before eos event.";

function makeSession() {
    let time = 0;
    let nextTimer = 0;
    let sink = null;
    let ready = false;
    const timers = new Map();
    const players = [];
    const mixers = [];
    const errors = [];
    const GLib = {
        USEC_PER_SEC: 1_000_000,
        PRIORITY_DEFAULT: 0,
        SOURCE_REMOVE: false,
        get_monotonic_time: () => time,
        timeout_add(_priority, delay, callback) {
            timers.set(++nextTimer, { due: time + delay * 1000, callback });
            return nextTimer;
        },
        source_remove(id) { timers.delete(id); },
    };
    const Cvc = {
        MixerControlState: { READY: 1, CONNECTING: 2 },
        MixerControl: class {
            constructor() {
                this.handlers = new Map();
                this.closed = false;
                mixers.push(this);
            }
            connect(signal, callback) {
                this.handlers.set(signal, callback);
                return signal;
            }
            disconnect(id) { this.handlers.delete(id); }
            open() { this.handlers.get("state-changed")?.(); }
            close() { this.closed = true; }
            get_state() { return ready ? 1 : 2; }
            get_default_sink() { return sink; }
        },
    };
    const Gio = {
        ThemedIcon: { new: () => ({}) },
        SubprocessFlags: { STDOUT_SILENCE: 1, STDERR_PIPE: 2 },
        Subprocess: {
            new() {
                const player = {
                    communicate_utf8_async(_input, _cancellable, callback) { this.complete = callback; },
                    communicate_utf8_finish() { return [true, null, streamError]; },
                };
                players.push(player);
                return player;
            },
        },
    };
    const imports = {
        gi: { Cvc, Gio, GLib },
        ui: {
            applet: { IconApplet: class {
                constructor() { this.actor = { connect() {} }; }
                set_applet_icon_symbolic_path(icon) { this.iconPath = icon; }
                set_applet_tooltip() {}
            } },
            main: { AppletManager: { appletsLoaded: false } },
            settings: { AppletSettings: class {
                isReady = true;
                getValue(key) { return { autoplay: true, volume: 75, "noise-type": "mp3-match" }[key]; }
                connect() {}
                finalize() {}
            } },
        },
    };
    const context = vm.createContext({ imports, global: { logError: message => errors.push(message) } });
    const appletPath = path.resolve(__dirname, "../ambient-noise@ambient-noise");
    const applet = vm.runInContext(`${source}\nmain({ uuid: "ambient-noise@ambient-noise", path: ${JSON.stringify(appletPath)} }, 0, 0, 0)`, context);
    function advance(ms) {
        const end = time + ms * 1000;
        for (;;) {
            const next = [...timers.entries()].sort((a, b) => a[1].due - b[1].due)[0];
            if (!next || next[1].due > end)
                break;
            const [id, { due, callback }] = next;
            time = due;
            timers.delete(id);
            callback();
        }
        time = end;
    }
    return {
        applet, timers, players, mixers, errors, advance,
        setOutput(name, connected = true) {
            sink = name ? { get_name: () => name, get_id: () => name } : null;
            ready = connected;
            for (const mixer of mixers) {
                mixer.handlers.get("state-changed")?.();
                mixer.handlers.get("default-sink-changed")?.();
            }
        },
        failAfter(ms = 400) {
            advance(ms);
            const player = players.at(-1);
            player.complete(player);
        },
    };
}

test("autoplay waits for a connected, stable default output", () => {
    const session = makeSession();
    session.setOutput("speakers", false);
    session.applet.on_applet_added_to_panel();
    session.advance(1000);
    session.setOutput("auto_null");
    session.advance(1000);
    session.setOutput("speakers");
    session.advance(400);
    session.setOutput("headphones");
    session.advance(499);
    assert.equal(session.players.length, 0);
    session.advance(1);
    assert.equal(session.players.length, 1);
    assert.equal(session.mixers[0].closed, true);
    assert.equal(session.timers.size, 0);
});

test("autoplay rechecks the output before retrying and reports a later playback failure", () => {
    const session = makeSession();
    session.setOutput("speakers");
    session.applet.on_applet_added_to_panel();
    session.advance(500);
    session.failAfter();
    assert.equal(session.applet._playRequested, true);
    assert.deepEqual(session.errors, []);
    session.setOutput(null);
    session.advance(2000);
    assert.equal(session.players.length, 1);
    assert.equal(session.mixers.length, 2);
    session.setOutput("headphones");
    session.advance(500);
    assert.equal(session.players.length, 2);
    assert.equal(session.timers.size, 0);

    session.failAfter(6000);
    assert.equal(session.applet._playRequested, false);
    assert.equal(session.timers.size, 0);
    assert.equal(session.errors.length, 1);
});

test("autoplay stops retrying after its startup budget is exhausted", () => {
    const session = makeSession();
    session.setOutput("speakers");
    session.applet.on_applet_added_to_panel();
    session.advance(500);
    for (const delay of [500, 1000, 2000, 4000, 8000]) {
        session.failAfter();
        const attempts = session.players.length;
        session.advance(delay - 1);
        assert.equal(session.players.length, attempts);
        session.advance(501);
        assert.equal(session.players.length, attempts + 1);
    }
    session.failAfter();
    assert.equal(session.players.length, 6);
    assert.equal(session.timers.size, 0);
    assert.equal(session.applet._playRequested, false);
    assert.equal(session.errors.length, 1);
});

test("no playable output causes a timeout without starting a player", () => {
    const session = makeSession();
    session.setOutput("auto_null");
    session.applet.on_applet_added_to_panel();
    session.advance(15_000);
    assert.equal(session.players.length, 0);
    assert.equal(session.applet._playRequested, false);
    assert.equal(session.mixers[0].closed, true);
    assert.match(session.errors[0], /waiting for a default audio output/);
});

for (const action of ["on_applet_clicked", "on_applet_removed_from_panel"]) {
    for (const pending of ["output wait", "retry"]) {
        test(`${action} cancels a pending ${pending}`, () => {
            const session = makeSession();
            session.setOutput("speakers");
            session.applet.on_applet_added_to_panel();
            if (pending === "retry") {
                session.advance(500);
                session.failAfter();
            }
            const attempts = session.players.length;
            session.applet[action]();
            session.advance(16_000);
            assert.equal(session.players.length, attempts);
            assert.equal(session.timers.size, 0);
            assert.equal(session.mixers[0].closed, true);
            assert.equal(session.applet._playRequested, false);
        });
    }
}

test("a failed manual start reports the error immediately", () => {
    const session = makeSession();
    assert.equal(path.basename(session.applet.iconPath), "waveform-symbolic.svg");
    assert(fs.existsSync(session.applet.iconPath));
    session.applet.on_applet_clicked();
    assert.equal(path.basename(session.applet.iconPath), "waveform-active-symbolic.svg");
    assert(fs.existsSync(session.applet.iconPath));
    session.failAfter();
    assert.equal(path.basename(session.applet.iconPath), "waveform-symbolic.svg");
    assert.equal(session.players.length, 1);
    assert.equal(session.mixers.length, 0);
    assert.equal(session.timers.size, 0);
    assert.equal(session.errors.length, 1);
});
