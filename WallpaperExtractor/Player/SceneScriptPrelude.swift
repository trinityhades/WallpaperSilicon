import Foundation

/// The JavaScript half of SceneScript: the classes and globals Wallpaper Engine documents for
/// scripts, plus the scheduler that runs every bound script once per frame. Scripts only see plain
/// scene data. Anything they change is reported back as `<object id>/<property>` values.
nonisolated enum SceneScriptPrelude {
    static let source = #"""
    (function (global) {
    "use strict";
    const RealDate = Date, EPS = 1e-5, D2R = Math.PI / 180, R2D = 180 / Math.PI;
    let now = RealDate.now();
    // Scripts read the wallpaper's clock, so a paused or simulated clock applies to them too.
    class SceneDate extends RealDate {
        constructor(...a) { if (a.length) super(...a); else super(now); }
        static now() { return now; }
    }
    global.Date = SceneDate;

    // ---- Vectors -------------------------------------------------------------------------
    function vectorClass(axes) {
        const pick = (o, k) => typeof o === "number" ? o : (o && o[k] !== undefined ? o[k] : 0);
        class Vector {
            constructor(...a) {
                let v = a[0];
                if (typeof v === "string") { a = v.trim().split(/[\s,]+/).map(parseFloat); v = a[0]; }
                if (v && typeof v === "object") axes.forEach(k => { this[k] = +v[k] || 0; });
                else if (a.length <= 1) axes.forEach(k => { this[k] = v === undefined ? 0 : +v; });
                else axes.forEach((k, i) => { this[k] = a[i] === undefined ? 0 : +a[i]; });
            }
            _map(f) { const r = new this.constructor(); axes.forEach(k => { r[k] = f(this[k], k); }); return r; }
            _sum(f) { return axes.reduce((s, k) => s + f(this[k], k), 0); }
            copy() { return this._map(v => v); }
            // A smaller vector leaves the missing axes alone.
            add(o) { return this._map((v, k) => v + pick(o, k)); }
            subtract(o) { return this._map((v, k) => v - pick(o, k)); }
            multiply(o) { return this._map((v, k) => typeof o === "number" ? v * o : o[k] === undefined ? v : v * o[k]); }
            divide(o) { return this._map((v, k) => typeof o === "number" ? v / o : o[k] === undefined ? v : v / o[k]); }
            negate() { return this._map(v => -v); }
            lengthSqr() { return this._sum(v => v * v); }
            length() { return Math.sqrt(this.lengthSqr()); }
            distanceSqr(o) { return this.subtract(o).lengthSqr(); }
            distance(o) { return Math.sqrt(this.distanceSqr(o)); }
            normalize() { const l = this.length(); return l ? this.divide(l) : this.copy(); }
            dot(o) { return this._sum((v, k) => v * pick(o, k)); }
            equals(o) { return !!o && axes.every(k => Math.abs(this[k] - o[k]) < EPS); }
            isFinite() { return axes.every(k => Number.isFinite(this[k])); }
            mix(o, t) { return this._map((v, k) => v + (pick(o, k) - v) * pick(t, k)); }
            min(o) { return this._map((v, k) => Math.min(v, pick(o, k))); }
            max(o) { return this._map((v, k) => Math.max(v, pick(o, k))); }
            clamp(a, b) { return this._map((v, k) => Math.max(pick(a, k), Math.min(pick(b, k), v))); }
            abs() { return this._map(Math.abs); }
            sign() { return this._map(Math.sign); }
            round() { return this._map(Math.round); }
            floor() { return this._map(Math.floor); }
            ceil() { return this._map(Math.ceil); }
            fract() { return this._map(v => v - Math.floor(v)); }
            mod(o) { return this._map((v, k) => { const m = pick(o, k); return v - m * Math.floor(v / m); }); }
            step(e) { return this._map((v, k) => v < pick(e, k) ? 0 : 1); }
            smoothStep(a, b) { return this._map((v, k) => WEMath.smoothStep(pick(a, k), pick(b, k), v)); }
            reflect(n) { return this.subtract(n.multiply(2 * this.dot(n))); }
            project(o) { const d = o.lengthSqr(); return d ? o.multiply(this.dot(o) / d) : new this.constructor(0); }
            toString() { return axes.map(k => this[k]).join(" "); }
            toConfigString() { return this.toString(); }
        }
        return Vector;
    }
    const WEMath = {
        deg2rad: D2R, rad2deg: R2D,
        smoothStep(a, b, v) { const x = Math.max(0, Math.min(1, (v - a) / (b - a))); return x * x * (3 - 2 * x); },
        mix(a, b, v) { return a + (b - a) * v; }
    };
    class Vec2 extends vectorClass(["x", "y"]) {
        perpendicular() { return new Vec2(this.y, -this.x); }
        angle() { return Math.atan2(this.y, this.x) * R2D; }
        angleBetween(o) { return Math.atan2(this.x * o.y - this.y * o.x, this.dot(o)) * R2D; }
        rotate(deg) { const c = Math.cos(deg * D2R), s = Math.sin(deg * D2R); return new Vec2(c * this.x - s * this.y, s * this.x + c * this.y); }
    }
    const colorAliases = { r: "x", g: "y", b: "z" };
    class Vec3 extends vectorClass(["x", "y", "z"]) {
        static fromSpherical(r, theta, phi) {
            const s = Math.sin(theta * D2R);
            return new Vec3(r * s * Math.cos(phi * D2R), r * Math.cos(theta * D2R), r * s * Math.sin(phi * D2R));
        }
        toSpherical() {
            const r = this.length();
            return r ? new Vec3(r, Math.acos(this.y / r) * R2D, Math.atan2(this.z, this.x) * R2D) : new Vec3(0);
        }
        cross(o) { return new Vec3(this.y * o.z - this.z * o.y, this.z * o.x - this.x * o.z, this.x * o.y - this.y * o.x); }
        refract(n, eta) {
            const d = n.dot(this), k = 1 - eta * eta * (1 - d * d);
            return k < 0 ? new Vec3(0) : this.multiply(eta).subtract(n.multiply(eta * d + Math.sqrt(k)));
        }
        angleBetween(o) {
            const l = Math.sqrt(this.lengthSqr() * o.lengthSqr());
            return l ? Math.acos(Math.max(-1, Math.min(1, this.dot(o) / l))) * R2D : 0;
        }
    }
    for (const alias in colorAliases) Object.defineProperty(Vec3.prototype, alias, {
        get() { return this[colorAliases[alias]]; }, set(v) { this[colorAliases[alias]] = v; } });
    class Vec4 extends vectorClass(["x", "y", "z", "w"]) {}
    function matrixClass(n) {
        return class Matrix {
            constructor(m) {
                this.m = m && m.m ? m.m.slice() : Array.isArray(m) ? m.slice()
                    : Array.from({ length: n * n }, (_, i) => i % (n + 1) ? 0 : 1);
            }
            copy() { return new this.constructor(this); }
            multiply(o) {
                const r = new this.constructor();
                for (let c = 0; c < n; c++) for (let w = 0; w < n; w++) {
                    let s = 0; for (let k = 0; k < n; k++) s += this.m[k * n + w] * o.m[c * n + k];
                    r.m[c * n + w] = s;
                }
                return r;
            }
            translation(v) {
                const at = n * (n - 1);
                if (v === undefined) return n === 4 ? new Vec3(this.m[at], this.m[at + 1], this.m[at + 2]) : new Vec2(this.m[at], this.m[at + 1]);
                this.m[at] = v.x; this.m[at + 1] = v.y; if (n === 4) this.m[at + 2] = v.z || 0; return this;
            }
            toString() { return this.m.join(" "); }
        };
    }
    const Mat3 = matrixClass(3), Mat4 = matrixClass(4);
    const modules = {
        WEMath,
        WEVector: {
            angleVector2(a) { return new Vec2(Math.cos(a * D2R), Math.sin(a * D2R)); },
            vectorAngle2(v) { return Math.atan2(v.y, v.x) * R2D; }
        },
        WEColor: {
            rgb2hsv(c) {
                const hi = Math.max(c.x, c.y, c.z), d = hi - Math.min(c.x, c.y, c.z);
                let h = 0;
                if (d) h = hi === c.x ? ((c.y - c.z) / d + 6) % 6 : hi === c.y ? (c.z - c.x) / d + 2 : (c.x - c.y) / d + 4;
                return new Vec3(h / 6, hi ? d / hi : 0, hi);
            },
            hsv2rgb(c) {
                const f = n => { const k = (n + c.x * 6) % 6; return c.z - c.z * c.y * Math.max(0, Math.min(k, 4 - k, 1)); };
                return new Vec3(f(5), f(3), f(1));
            },
            normalizeColor(c) { return c.divide(255); },
            expandColor(c) { return c.multiply(255); }
        }
    };
    class MediaPlaybackEvent { constructor(state) { this.state = state; } }
    MediaPlaybackEvent.PLAYBACK_STOPPED = 0; MediaPlaybackEvent.PLAYBACK_PLAYING = 1; MediaPlaybackEvent.PLAYBACK_PAUSED = 2;
    Object.assign(global, { Vec2, Vec3, Vec4, Mat3, Mat4, MediaPlaybackEvent });

    // ---- Reporting -----------------------------------------------------------------------
    let changes = new Map(), messages = [];
    const sent = new Map();
    const reported = new Set();
    function report(text) {
        if (reported.size > 40 || reported.has(text)) return;
        reported.add(text); messages.push(text);
    }
    function describe(error) { return error && error.message ? error.message : String(error); }
    global.console = {
        log(...a) { report("log: " + a.map(String).join(" ").slice(0, 300)); },
        error(...a) { report("error: " + a.map(String).join(" ").slice(0, 300)); }
    };

    // ---- Values --------------------------------------------------------------------------
    const vectors = { 2: Vec2, 3: Vec3, 4: Vec4 };
    const isVector = v => v instanceof Vec2 || v instanceof Vec3 || v instanceof Vec4;
    const own = (o, k) => Object.prototype.hasOwnProperty.call(o, k);
    let userProperties = {};
    // Authored settings are either a literal or {user, value, condition}.
    function resolve(raw) {
        if (raw === null || typeof raw !== "object" || Array.isArray(raw)) return raw;
        let name = raw.user, condition;
        if (name && typeof name === "object") { condition = name.condition; name = name.name; }
        if (name !== undefined && own(userProperties, name)) {
            const value = userProperties[name];
            return condition === undefined ? value : String(value).trim() === String(condition).trim();
        }
        return resolve(raw.value);
    }
    const layerKinds = { origin: "vec3", angles: "vec3", scale: "vec3", color: "vec3", backgroundcolor: "vec3",
        parallaxDepth: "vec2", size: "vec2", text: "text", visible: "bool" };
    function convert(value, kind) {
        if (kind === "bool") return typeof value === "string" ? value === "true" || value === "1" : value !== false && value !== 0 && value !== null;
        if (kind === "text") return value === undefined || value === null ? "" : String(value);
        const wanted = kind === "vec3" ? Vec3 : kind === "vec2" ? Vec2 : null;
        if (wanted) return value === undefined || value === null ? new wanted(0) : Array.isArray(value) ? new wanted(...value) : new wanted(value);
        if (Array.isArray(value)) return vectors[value.length] ? new vectors[value.length](...value) : value;
        if (typeof value === "string") {
            const parts = value.trim().split(/\s+/).map(Number);
            if (parts.every(Number.isFinite) && value.trim() !== "")
                return parts.length === 1 ? parts[0] : vectors[parts.length] ? new vectors[parts.length](...parts) : value;
        }
        return value;
    }
    const copy = v => isVector(v) ? v.copy() : v;
    function emit(key, value) {
        if (isVector(value) || typeof value !== "object") {
            const print = typeof value + String(value);
            if (sent.get(key) === print) return;
            sent.set(key, print);
        } else if (value === null) sent.delete(key);
        if (isVector(value)) {
            if (!value.isFinite()) return;
            let list = value.toString().split(" ").map(Number);
            if (key.endsWith("/angles")) list = list.map(a => (a % 360) * D2R);
            changes.set(key, list);
        } else if (typeof value === "number") { if (Number.isFinite(value)) changes.set(key, value); }
        else if (value === null || typeof value === "boolean" || typeof value === "string") changes.set(key, value);
    }

    // ---- Animations ----------------------------------------------------------------------
    class Animation {
        constructor(config, key, clear) {
            this.key = key; this._clear = clear; this.name = config.name || "";
            this.fps = config.fps || 30; this.frameCount = config.length || 0; this.rate = 1;
            this._time = 0; this._playing = !config.startpaused; this._mode = config.mode || "single";
            this._controlled = !!config.startpaused; this._ended = [];
            if (this._controlled) this._publish();
        }
        get duration() { return this.frameCount / this.fps; }
        _publish() { if (this.key) emit("@animation/" + this.key, this._time); }
        _take() { this._controlled = true; if (this._clear) this._clear(); this._publish(); }
        play() { if (this._finished()) this._time = 0; this._playing = true; this._take(); }
        pause() { this._playing = false; this._take(); }
        stop() { this._playing = false; this._time = 0; this._take(); }
        isPlaying() { return this._playing && !this._finished(); }
        getFrame() { return Math.min(this.frameCount || Infinity, this._time * this.fps); }
        setFrame(f) { this._time = f / this.fps; this._take(); }
        addEndedCallback(f) { this._ended.push(f); }
        join() {}
        _finished() { return this._mode === "single" && this.frameCount > 0 && this._time >= this.duration; }
        _advance(dt) {
            if (!this._playing) return;
            const before = this._finished(); this._time += dt * this.rate;
            if (this._controlled || this.rate !== 1) this._publish();
            if (!before && this._finished()) this._ended.forEach(f => guard("animation callback", f));
        }
    }
    const inert = () => new Animation({}, null, null);
    let animations = [];

    // ---- Layers and effects --------------------------------------------------------------
    let layers = [], layersByID = new Map(), handlers = {};
    class Effect {
        constructor(layer, config) {
            this._layer = layer; this._key = config.key; this.name = config.name || ""; this._raw = config.visible;
            this._visible = convert(resolve(config.visible), "bool");
        }
        get visible() { return this._visible; }
        set visible(v) { this._visible = !!v; emit(this._key + "/visible", this._visible); }
        getMaterialCount() { return 1; }
        getMaterial() { return this; }
        setMaterialProperty(name, value) { emit(this._key + "/material/" + String(name).toLowerCase(), convert(value)); }
        executeMaterialFunction() {}
        getAnimation(name) { return this._layer.getAnimation(name); }
    }
    class Layer {
        constructor(config) {
            this.id = config.id; this.name = config.name || ""; this._parent = config.parent;
            this._raw = config.values || {}; this._state = {}; this._animations = {};
            this._effects = (config.effects || []).map(e => new Effect(this, e));
            this._animationLayers = (config.animationLayers || []).map(a => { const l = inert(); l.name = a.name || ""; l.visible = true; l.blend = 1; return l; });
            for (const k in this._raw) this._load(k);
            for (const [k, d] of [["origin", 0], ["angles", 0], ["scale", 1], ["color", 1]])
                if (this._state[k] === undefined) this._state[k] = new Vec3(d);
            if (this._state.size === undefined) this._state.size = new Vec2(0);
            if (this._state.visible === undefined) this._state.visible = true;
            if (this._state.alpha === undefined) this._state.alpha = 1;
            this.instance = {}; this.volume = 1; this._sound = !!config.sound;
        }
        _load(k) {
            let v = convert(resolve(this._raw[k]), layerKinds[k]);
            // Scene files store radians; scripts read and write degrees.
            if (k === "angles") v = v._map(a => Math.abs(a) > Math.PI * 2 ? a : a * R2D);
            this._state[k] = v;
        }
        _set(k, value) {
            this._state[k] = convert(value, layerKinds[k]);
            if (this.id >= 0) emit(this.id + "/" + k, this._state[k]);
        }
        getAnimation(name) {
            if (name === undefined) return Object.values(this._animations)[0] || inert();
            return Object.values(this._animations).find(a => a.name === name) || inert();
        }
        getParent() { return layersByID.get(this._parent); }
        getChildren() { return layers.filter(l => l._parent === this.id); }
        setParent() { report("setParent is not supported"); }
        getEffectCount() { return this._effects.length; }
        getEffect(n) { return typeof n === "number" ? this._effects[n] : this._effects.find(e => e.name === n); }
        getAnimationLayerCount() { return this._animationLayers.length; }
        getAnimationLayer(n) { return (typeof n === "number" ? this._animationLayers[n] : this._animationLayers.find(a => a.name === n)) || inert(); }
        createAnimationLayer() { return inert(); }
        playSingleAnimation() { return inert(); }
        destroyAnimationLayer() { return false; }
        getTextureAnimation() { return this._texture || (this._texture = inert()); }
        getVideoTexture() { return this._video || (this._video = Object.assign(inert(), { getCurrentTime() { return this._time; }, setCurrentTime(t) { this._time = t; } })); }
        _playback(state) { this._playing = state === "play"; emit("@playback/" + this.id, state); }
        play() { this._playback("play"); } pause() { this._playback("pause"); } stop() { this._playback("stop"); }
        isPlaying() { return this._playing === undefined ? true : this._playing; }
        emitParticles() {}
        getTransformMatrix() { return new Mat4().translation(this.origin); }
        rotateObjectSpace(a) { this.angles = this.angles.add(a); }
        lookAt() {} lookAtYaw() {}
        getBoneCount() { return 0; } getBoneIndex() { return -1; } getBoneParentIndex() { return -1; }
        getBoneTransform() { return new Mat4(); } setBoneTransform() {} getLocalBoneTransform() { return new Mat4(); } setLocalBoneTransform() {}
        getLocalBoneAngles() { return new Vec3(0); } setLocalBoneAngles() {} getLocalBoneOrigin() { return new Vec3(0); } setLocalBoneOrigin() {}
        applyBonePhysicsImpulse() {} resetBonePhysicsSimulation() {}
        getBlendShapeIndex() { return -1; } getBlendShapeWeight() { return 0; } setBlendShapeWeight() {}
        getAttachmentIndex() { return -1; } getAttachmentMatrix() { return new Mat4(); }
        getAttachmentOrigin() { return this.origin; } getAttachmentAngles() { return this.angles; }
        transformAttachmentToTexture() { return new Mat3(); }
    }
    for (const k of ["origin", "angles", "scale", "color", "alpha", "visible", "text", "size", "parallaxDepth", "pointsize",
        "font", "padding", "horizontalalign", "verticalalign", "anchor", "limitrows", "maxrows", "limitwidth", "maxwidth",
        "opaquebackground", "backgroundcolor", "alignment", "perspective", "solid"])
        Object.defineProperty(Layer.prototype, k, { get() { return copy(this._state[k]); }, set(v) { this._set(k, v); } });

    function findLayer(n) {
        if (n instanceof Layer) return n;
        return typeof n === "number" ? layers[n] : layers.find(l => l.name === n);
    }
    const scene = {
        getLayer: findLayer,
        getLayerByID(id) { return layersByID.get(+id); },
        getLayerCount() { return layers.length; },
        enumerateLayers() { return layers.slice(); },
        getLayerIndex(l) { return layers.indexOf(findLayer(l)); },
        createLayer(config) {
            report("createLayer is not supported; the new layer stays hidden");
            return new Layer({ id: -1 - Math.floor(Math.random() * 1e9), name: config && config.name, values: {} });
        },
        destroyLayer(l) { const t = findLayer(l); if (t) t.visible = false; return !!t; },
        sortLayer() { report("sortLayer is not supported"); return false; },
        getInitialLayerConfig(l) { const t = findLayer(l); return t ? Object.assign({ name: t.name }, t._raw) : undefined; },
        getCameraTransforms() { return { eye: new Vec3(0, 0, 1), center: new Vec3(0), up: new Vec3(0, 1, 0), zoom: 1 }; },
        setCameraTransforms() { report("setCameraTransforms is not supported"); },
        getAnimation() { return inert(); }, createModelData() { return {}; }, destroyModelData() {}
    };
    global.thisScene = scene;

    // ---- Engine, input, storage ----------------------------------------------------------
    const audio = {};
    function silence(n) { return { left: new Float32Array(n), right: new Float32Array(n), average: new Float32Array(n) }; }
    let timers = [];
    function timer(callback, delay, repeats) {
        const t = { at: engine.runtime + (delay || 0) / 1000, every: repeats ? Math.max(0.001, (delay || 0) / 1000) : 0, callback };
        timers.push(t);
        return () => { t.cancelled = true; };
    }
    const engine = {
        AUDIO_RESOLUTION_16: 16, AUDIO_RESOLUTION_32: 32, AUDIO_RESOLUTION_64: 64,
        canvasSize: new Vec2(1920, 1080), screenResolution: new Vec2(1920, 1080),
        frametime: 0, runtime: 0, timeOfDay: 0,
        get userProperties() { return userProperties; },
        registerAudioBuffers(n) { n = [16, 32, 64].includes(n) ? n : 64; return audio[n] || (audio[n] = silence(n)); },
        registerAsset(file) { return { file }; },
        setTimeout(f, d) { return timer(f, d, false); }, setInterval(f, d) { return timer(f, d, true); },
        openUserShortcut() { return false; },
        isRunningInEditor() { return false; }, isDesktopDevice() { return true; }, isMobileDevice() { return false; },
        isWallpaper() { return true; }, isScreensaver() { return false; },
        isPortrait() { return this.screenResolution.y > this.screenResolution.x; }, isLandscape() { return !this.isPortrait(); }
    };
    global.engine = engine;
    global.input = { cursorWorldPosition: new Vec3(0), cursorScreenPosition: new Vec2(0), cursorLeftDown: false };
    global.shared = {};
    const stored = {};
    global.localStorage = {
        LOCATION_GLOBAL: "global", LOCATION_SCREEN: "screen",
        get(k) { return stored[k]; }, set(k, v) { stored[k] = v; },
        delete(k) { const had = own(stored, k); delete stored[k]; return had; }, clear() { for (const k in stored) delete stored[k]; }
    };
    global.renderContext = {};

    // ---- Script modules ------------------------------------------------------------------
    const exportsWanted = ["init", "update", "destroy", "applyUserProperties", "applyGeneralSettings", "resizeScreen",
        "cursorEnter", "cursorLeave", "cursorMove", "cursorDown", "cursorUp", "cursorClick", "mediaStatusChanged",
        "mediaPlaybackChanged", "mediaPropertiesChanged", "mediaThumbnailChanged", "mediaTimelineChanged", "animationEvent"];
    // Scripts are ES modules. Each becomes a function with its own scope that returns its handlers.
    function compile(source) {
        const body = source
            .replace(/\bimport\s*\*\s*as\s+([\w$]+)\s+from\s*['"]([\w$]+)['"]\s*;?/g, "const $1 = __modules.$2;")
            .replace(/\bimport\s*\{([^}]*)\}\s*from\s*['"]([\w$]+)['"]\s*;?/g, (_, names, module) =>
                "const {" + names.replace(/\s+as\s+/g, ": ") + "} = __modules." + module + ";")
            .replace(/(^|[;}\s])export\s+(?=(?:async\s+)?(?:function|var|let|const|class)\b)/g, "$1")
            .replace(/(^|[;}\s])export\s*\{[^}]*\}\s*;?/g, "$1");
        const collect = exportsWanted.map(n => n + ": typeof " + n + " === 'function' ? " + n + " : undefined").join(", ");
        return new Function("thisLayer", "thisObject", "createScriptProperties", "__modules",
            ";" + body + "\n;return {" + collect + "};");
    }
    let bindings = [], overrides = {}, active = null;
    function guard(label, f, ...a) {
        try { return f(...a); } catch (e) { report(label + ": " + describe(e)); return undefined; }
    }
    class Binding {
        constructor(config) {
            this.config = config; this.key = config.key; this.layer = layersByID.get(config.layer);
            this.kind = config.property ? layerKinds[config.property] : undefined;
            this.label = (this.layer && this.layer.name ? this.layer.name + " " : "") + config.key;
            this.defaults = {}; this.properties = {}; this.failures = 0;
            const layer = this.layer || new Layer({ id: 0, values: {} });
            let object = layer;
            if (config.effect !== undefined && layer._effects[config.effect]) object = layer._effects[config.effect];
            if (config.animationLayer !== undefined && layer._animationLayers[config.animationLayer]) object = layer._animationLayers[config.animationLayer];
            this.object = object;
            this.animation = animations.find(a => a.key === this.key);
            if (this.animation) {
                const animation = this.animation;
                object = Object.create(object, { getAnimation: { value: name => name === undefined ? animation : layer.getAnimation(name) } });
                // Property writes must reach the real object, not this wrapper.
                object = new Proxy(object, {
                    get: (t, k) => { const v = k === "getAnimation" ? t[k] : Reflect.get(this.object, k); return typeof v === "function" && k !== "getAnimation" ? v.bind(this.object) : v; },
                    set: (t, k, v) => { this.object[k] = v; return true; }
                });
            }
            this.loadValue();
            this.handlers = guard(this.label, () => compile(config.script)(layer, object, () => this.builder(), modules)) || {};
        }
        loadValue() {
            if (this.config.property && this.layer) { this.layer._load(this.config.property); return; }
            if (this.config.target === "effect") return;
            this.current = convert(resolve(this.config.value), this.kind);
        }
        get value() {
            if (this.config.property && this.layer) return copy(this.layer._state[this.config.property]);
            if (this.config.target === "effect") return this.object.visible;
            return copy(this.current);
        }
        store(value) {
            if (value === undefined) return;
            if (this.config.property && this.layer) return this.layer._set(this.config.property, value);
            // Authors leave template scripts here that return a number. Only a boolean counts.
            if (this.config.target === "effect") { if (typeof value === "boolean") this.object.visible = value; return; }
            if (isVector(this.current) && typeof value === "number") value = new this.current.constructor(value);
            this.current = value; emit(this.key, value);
        }
        builder() {
            const result = this.properties, defaults = this.defaults, self = this, chain = {};
            for (const n of ["addSlider", "addCheckbox", "addText", "addCombo", "addColor", "addFile", "addDirectory", "addTexture", "addTextInput", "addUserShortcut"])
                chain[n] = o => {
                    let v = o.value;
                    if (v === undefined && o.options && o.options.length) v = o.options[0].value;
                    defaults[o.name] = { value: v, color: n === "addColor" }; return chain;
                };
            chain.finish = () => { self.refreshProperties(); return result; };
            return chain;
        }
        refreshProperties() {
            const saved = this.config.properties || {}, live = overrides[this.config.group] || {};
            for (const k of new Set([...Object.keys(this.defaults), ...Object.keys(saved)])) {
                const base = this.defaults[k] || {};
                let v = own(live, k) ? live[k] : own(saved, k) ? resolve(saved[k]) : base.value;
                // Keep the declared type: "2" and 2 differ under ===.
                if (typeof base.value === "string" && typeof v === "number") v = String(v);
                if (typeof base.value === "number" && typeof v === "string" && v.trim() !== "" && Number.isFinite(+v)) v = +v;
                if (typeof base.value === "boolean" && typeof v !== "boolean") v = convert(v, "bool");
                this.properties[k] = base.color && !isVector(v) ? new Vec3(v) : v;
            }
        }
        call(name, ...a) {
            const f = this.handlers[name];
            if (!f || this.failures > 30) return undefined;
            active = this;
            try { const r = f(...a); this.failures = 0; active = null; return r; }
            catch (e) { active = null; this.failures++; report(this.label + " " + name + ": " + describe(e)); return undefined; }
        }
    }

    // ---- Host interface ------------------------------------------------------------------
    function flush() {
        const out = { values: Object.fromEntries(changes), messages };
        changes = new Map(); messages = [];
        return JSON.stringify(out);
    }
    function adoptProperties(update) {
        const next = {}, changed = {};
        for (const k in update.user) {
            const p = update.user[k];
            next[k] = p.color ? new Vec3(p.value) : p.value;
            if (!own(userProperties, k) || String(userProperties[k]) !== String(next[k])) changed[k] = next[k];
        }
        userProperties = next; overrides = update.groups || {};
        return changed;
    }
    global.__sceneStart = function (text) {
        const config = JSON.parse(text);
        now = config.now; engine.canvasSize = new Vec2(...config.canvas); engine.screenResolution = new Vec2(...config.canvas);
        engine.timeOfDay = config.timeOfDay;
        const user = adoptProperties(config.properties);
        layers = config.layers.map(l => new Layer(l)); layersByID = new Map(layers.map(l => [l.id, l]));
        animations = config.animations.map(a => {
            const layer = layersByID.get(a.layer);
            const animation = new Animation(a, a.key, layer && a.property ? () => emit(a.layer + "/" + a.property, null) : null);
            if (layer) layer._animations[a.key] = animation;
            return animation;
        });
        bindings = config.bindings.map(b => new Binding(b));
        for (const b of bindings) if (b.handlers.init) b.store(b.call("init", b.value));
        for (const b of bindings) b.call("applyUserProperties", user);
        for (const b of bindings) for (const n of exportsWanted) if (b.handlers[n] && n.startsWith("cursor") && b.layer)
            (handlers[n] = handlers[n] || []).push(b.layer.id);
        return JSON.stringify({ handlers, audio: Object.keys(audio).map(Number) });
    };
    global.__sceneFrame = function (text) {
        const frame = JSON.parse(text);
        // The host stops code that runs too long, which skips the reset in call().
        if (active) { active.failures = Infinity; report(active.label + " was stopped because it ran too long"); active = null; }
        now = frame.now; engine.timeOfDay = frame.timeOfDay;
        engine.frametime = Math.max(0, Math.min(0.25, frame.time - engine.runtime)); engine.runtime = frame.time;
        if (frame.screen) engine.screenResolution = new Vec2(...frame.screen);
        for (const n in frame.audio) if (audio[n]) for (const c of ["left", "right", "average"]) audio[n][c].set(frame.audio[n][c]);
        if (frame.properties) {
            const before = userProperties, changed = adoptProperties(frame.properties);
            for (const b of bindings) b.refreshProperties();
            const touches = raw => raw && typeof raw === "object" && raw.user !== undefined
                && own(changed, typeof raw.user === "object" ? raw.user.name : raw.user);
            for (const l of layers) {
                for (const k in l._raw) if (touches(l._raw[k])) { l._load(k); emit(l.id + "/" + k, null); }
                for (const e of l._effects) if (touches(e._raw)) { e._visible = convert(resolve(e._raw), "bool"); emit(e._key + "/visible", null); }
            }
            for (const b of bindings) if (touches(b.config.value) && !b.config.property) b.loadValue();
            if (Object.keys(changed).length) for (const b of bindings) b.call("applyUserProperties", changed);
        }
        const cursor = frame.cursor;
        if (cursor) {
            input.cursorWorldPosition = new Vec3(cursor[0], cursor[1], 0);
            input.cursorScreenPosition = new Vec2(cursor[2], cursor[3]); input.cursorLeftDown = !!cursor[4];
        }
        for (const e of frame.events || []) {
            const media = e.type.startsWith("media");
            let event = Object.assign({}, e.data);
            if (media) for (const k in event) if (k.endsWith("Color")) event[k] = new Vec3(...event[k]);
            if (!media) {
                event = { worldPosition: input.cursorWorldPosition.copy() };
            }
            for (const b of bindings) if (media || e.type === "cursorMove" || (b.layer && b.layer.id === e.layer)) {
                if (!media && b.layer) event.localPosition = event.worldPosition.subtract(b.layer.origin);
                b.call(e.type, event);
            }
        }
        const due = timers.filter(t => !t.cancelled && t.at <= engine.runtime);
        for (const t of due) { if (t.every) t.at = engine.runtime + t.every; else t.cancelled = true; guard("timer", t.callback); }
        timers = timers.filter(t => !t.cancelled);
        for (const a of animations) a._advance(engine.frametime);
        for (const b of bindings) if (b.handlers.update) {
            const sampled = frame.animated && frame.animated[b.key];
            let value = b.value;
            if (sampled !== undefined) {
                value = convert(sampled, b.kind);
                if (b.config.property === "angles") value = value.multiply(R2D);
            }
            b.store(b.call("update", value));
        }
        return flush();
    };
    })(globalThis);
    """#
}
