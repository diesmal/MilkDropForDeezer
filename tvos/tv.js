// Preset switching, plus native replacements for Butterchurn's heaviest loops.
var samples = new Uint8Array(2048).fill(128), M = new Uint8Array(1024), L = samples.subarray(0, 1024), R = samples.subarray(1024);
var viz = null, r = null, presets = {}, names = [], hist = [], pos = -1, lastSwitch = 0;
var ready = new Map(), job = null, nextName = null, wanted = null, bench = 0, hold = false;

// ---- Native loops ----
var F64 = function (n) { return new Float64Array(n); };
function Eq(kind, src) {   // one translated equation: its variables, and a buffer for them
  this.id = src ? native.find(kind, src) : -1;
  this.names = this.id >= 0 ? native.names(this.id) : null;
  this.buf = this.names ? F64(this.names.length) : null;
}
Eq.prototype.load = function (o) { for (var i = 0, n = this.names, b = this.buf; i < n.length; i++) b[i] = o[n[i]]; };
Eq.prototype.save = function (o) { for (var i = 0, n = this.names, b = this.buf; i < n.length; i++) o[n[i]] = b[i]; };
var PIXEL = 'x y rad ang zoom zoomexp rot warp cx cy dx dy sx sy'.split(' '), WAVE = 'sample value1 value2 x y r g b a'.split(' ');
var SHAPE = ('instance x y rad ang r g b a r2 g2 b2 a2 border_r border_g border_b border_a ' +
             'thickoutline textured tex_zoom tex_ang additive sides').split(' ');
function Plain(names) { this.id = -1; this.names = names; this.buf = F64(names.length); }   // no equation
Plain.prototype = Eq.prototype;
var plainPixel = new Plain(PIXEL), plainWave = new Plain(WAVE), plainShape = new Plain(SHAPE);
function equation(owner, kind, src, plain) {   // null: must run in JavaScript
  if (!src) return plain;
  var k = '$' + kind;
  if (owner[k] === undefined) { var e = new Eq(kind, src); owner[k] = e.id >= 0 ? e : null; }
  return owner[k];
}

function installNative() {
  var fft = r.audio.fft, out = [0, 1, 2].map(function () { return new Float32Array(512); }), turn = 0;
  fft.timeToFrequencyDomain = function (d) { var o = out[turn++ % 3]; native.fft(d, o); return o; };

  var proto = Object.getPrototypeOf(r), slowPixel = proto.runPixelEquations, pp = F64(8);
  r.runPixelEquations = function (preset, frame, run, blending) {
    var e = equation(preset, 'i', run ? preset.pixel_eqs_str : '', plainPixel);
    if (!e) return slowPixel.call(this, preset, frame, run, blending);
    var o = Object.assign({}, frame);
    e.load(o);
    pp[0] = this.mesh_width; pp[1] = this.mesh_height; pp[2] = this.aspectx; pp[3] = this.aspecty;
    pp[4] = this.time * frame.warpanimspeed; pp[5] = 1 / frame.warpscale; pp[6] = blending ? 1 : 0; pp[7] = this.blendProgress;
    native.pixel(e.id, e.buf, frame.megabuf, frame.gmegabuf, pp, this.warpUVs, this.warpColor,
      this.blendPattern.vertInfoA, this.blendPattern.vertInfoC);
    if (e.id >= 0) e.save(o);
    this.mdVSVertex = o;
  };

  var wave = Object.getPrototypeOf(r.customWaveforms[0]), slowWave = wave.generateWaveform, wp = F64(10);
  wave.generateWaveform = function (tl, tr, fl, fr, globals, run, eqs, alpha) {
    if (eqs.baseVals.enabled === 0 || !tl.length) return false;
    var e = equation(eqs, 'o', eqs.point_eqs_str, plainWave), i = this.index;
    if (!e) return slowWave.apply(this, arguments);
    var o = eqs.frame_eqs(Object.assign({}, run.mdVSWaves[i], run.mdVSFrameMapWaves[i], run.mdVSQAfterFrame, run.mdVSTWaveInits[i], globals));
    var sep = Math.floor(o.sep), spectrum = o.spectrum !== 0, dots = o.usedots;
    this.samples = Math.floor(Math.min(512, 'samples' in o ? o.samples : 512)) - sep;
    if (!(this.samples >= 2 || dots !== 0 && this.samples >= 1)) return false;
    wp[0] = this.samples; wp[1] = this.invAspectx; wp[2] = this.invAspecty; wp[3] = alpha;
    wp[4] = spectrum ? 0 : Math.floor((512 - this.samples) / 2 - sep / 2);
    wp[5] = spectrum ? 0 : Math.floor((512 - this.samples) / 2 + sep / 2);
    wp[6] = spectrum ? (512 - sep) / this.samples : 1;
    wp[7] = Math.pow(o.smoothing * 0.98, 0.5);
    wp[8] = (spectrum ? 0.15 : 0.004) * o.scaling * run.mdVS.wave_scale;
    wp[9] = dots === 0 ? 1 : 0;
    e.load(o);
    native.wave(e.id, e.buf, o.megabuf, o.gmegabuf, wp, spectrum ? fl : tl, spectrum ? fr : tr,
      this.positions, this.colors, this.smoothedPositions, this.smoothedColors);
    e.save(o);
    var keep = {}, keys = run.mdVSUserKeysWaves[i];
    for (var k = 0; k < keys.length; k++) keep[keys[k]] = o[keys[k]];
    run.mdVSFrameMapWaves[i] = keep; this.mdVSWaveFrame = o;
    return true;
  };

  var shape = Object.getPrototypeOf(r.customShapes[0]), slowShape = shape.drawCustomShape, sp = F64(7);
  shape.drawCustomShape = function (alpha, globals, run, eqs, prevTexture) {
    if (eqs.baseVals.enabled === 0) return;
    var e = equation(eqs, 'h', eqs.frame_eqs_str, plainShape), i = this.index;
    if (!e) return slowShape.apply(this, arguments);
    this.setupShapeBuffers(run.mdVSFrame);
    var o = Object.assign({}, run.mdVSShapes[i], run.mdVSFrameMapShapes[i], run.mdVSQAfterFrame, run.mdVSTShapeInits[i], globals);
    e.load(o);
    if (!this.locs) this.locs = new Int32Array([this.shaderProgram, this.aPosLocation, this.aColorLocation, this.aUvLocation,
      this.texturedLoc, this.textureLoc, this.borderShaderProgram, this.aBorderPosLoc, this.uBorderColorLoc, this.thickOffsetLoc]);
    sp[0] = Math.min(1024, Math.max(1, o.num_inst)); sp[1] = this.aspecty; sp[2] = alpha; sp[3] = this.texsizeX; sp[4] = this.texsizeY;
    sp[5] = prevTexture; sp[6] = this.mainSampler;
    native.shape(e.id, e.buf, o.megabuf, o.gmegabuf, sp, this.locs);
    e.save(o);
    var keep = {}, keys = run.mdVSUserKeysShapes[i];
    for (var k = 0; k < keys.length; k++) keep[keys[k]] = o[keys[k]];
    run.mdVSFrameMapShapes[i] = keep; this.mdVSShapeFrame = o;
  };
}

// ---- Background preparation: build the next preset's shaders on another thread ----
function Mark(kind, name) { this.kind = kind; this.name = name; }
// Run Butterchurn's own createShader against a recorder to learn sources and lookups.
function record(shader, text) {
  var h = Object.create(shader), src = [], marks = [];
  h.gl = { VERTEX_SHADER: 0, FRAGMENT_SHADER: 1, createProgram: function () { return {}; }, createShader: function (t) { return { t: t }; },
    shaderSource: function (s, x) { src[s.t] = x; }, compileShader: function () {}, attachShader: function () {}, linkProgram: function () {},
    getAttribLocation: function (p, n) { return new Mark(0, n); }, getUniformLocation: function (p, n) { return new Mark(1, n); } };
  h.createShader(text);
  delete h.gl;
  Object.keys(h).forEach(function (k) { if (h[k] instanceof Mark) marks.push([h, k]); });
  h.userTextures.forEach(function (u) { marks.push([u, 'textureLoc']); });
  return { h: h, src: src, marks: marks, program: 0 };
}
function build(rec, name) { rec.token = gl.compileAsync(rec.src[0], rec.src[1], name); }
function poll(rec) { if (!rec.program) rec.program = gl.compiled(rec.token); return rec.program !== 0; }
function drop(e) { [e.warp, e.comp].forEach(function (x) { if (x.program > 0) gl.deleteProgram(x.program); }); }
function prepare(name) {
  if (ready.has(name) || job) return;
  var p = presets[name];
  job = { name: name, warp: record(r.warpShader, p.warp.trim()), comp: record(r.compShader, p.comp.trim()) };
  build(job.warp, name + ' warp'); build(job.comp, name + ' comp');
}
function work() {
  if (!job || !(poll(job.warp) & poll(job.comp))) return;
  [job.warp, job.comp].forEach(function (x) {
    if (x.program > 0) x.marks.forEach(function (m) {
      var k = m[0][m[1]];
      m[0][m[1]] = k.kind ? gl.getUniformLocation(x.program, k.name) : gl.getAttribLocation(x.program, k.name);
    });
  });
  job.bad = job.warp.program < 0 || job.comp.program < 0;
  ready.set(job.name, job); job = null;
  ready.forEach(function (e, n) { if (n !== hist[pos] && n !== nextName && n !== (hist[pos + 1] || '')) { drop(e); ready.delete(n); } });
}
var loading = null;
function adopt(shader, part) {
  shader.updateShader = function (text) {
    var e = loading, x = e && e[part];
    if (!x || x.program <= 0) { this.createShader(text); return; }
    if (this.shaderProgram) gl.deleteProgram(this.shaderProgram);
    var h = x.h, self = this;
    Object.keys(h).forEach(function (k) { self[k] = h[k]; });
    this.shaderProgram = x.program; x.program = 0;
  };
}

// ---- Presets ----
function pick() {
  var n, tries = 0;
  do { n = names[Math.floor(Math.random() * names.length)]; } while ((dull[n] || hist.indexOf(n) > hist.length - 60 && hist.indexOf(n) >= 0) && ++tries < 50);
  return n;
}
function show(blend) {
  var n = hist[pos], e = ready.get(n), t = native.now();
  wanted = null; lastSwitch = t;
  if (e && e.bad) { ready.delete(n); drop(e); names.splice(names.indexOf(n), 1); native.log('skipped a preset that does not compile: ' + n); hist[pos] = pick(); go(blend); return; }
  loading = e || null;
  // The old preset's shaders move to the "previous" slot, as Butterchurn does itself.
  MEGA = /megabuf/.test(JSON.stringify(presets[n], function (k, v) { return typeof v === 'function' ? undefined : v; })) ? 1048576 : 1;
  try { viz.loadPreset(presets[n], blend); } catch (x) { native.log('preset failed: ' + n + ' ' + x + ' ' + (x.stack || '')); }
  loading = null; ready.delete(n);
  native.log('preset ' + (e ? 'prepared' : 'cold') + ', load ' + (native.now() - t).toFixed(0) + ' ms | ' + n);
  nextName = pick(); sum = count = 0;
  if (width) fit(n);
}
// Switch as soon as the preset is prepared; stop waiting after 4 s.
function go(blend) { wanted = { blend: blend, until: native.now() + 4000 }; prepare(hist[pos]); }
function next(blend) {
  if (pos < hist.length - 1) pos++;
  else { hist.push(nextName || pick()); if (hist.length > 200) hist.shift(); pos = hist.length - 1; }
  go(blend === undefined ? 1.5 : blend);
}
function prev() { if (pos > 0) { pos--; go(1.5); } }
function only(n) { var k = names.filter(function (x) { return x.indexOf(n) >= 0; })[0]; if (k) { hist.push(k); pos = hist.length - 1; go(0); } }
function current() { return hist[pos] || ''; }

// ---- Detail: a visual that cannot keep up in 4K gets a smaller feedback texture, first
// 1440p and then 1080p. The final picture keeps the screen's resolution. ----
var STEPS = [1, 2 / 3, 1 / 2], step = {}, ratio = 1, width = 0, height = 0, lastT = 0, sum = 0, count = 0, settle = 0, heat = 0, calm = 0;
function setRatio(v) {
  if (v === ratio) return;
  ratio = v;
  var old = r.targetTexture;
  viz.setRendererSize(width, height, { pixelRatio: 1, textureRatio: v });
  if (r.targetTexture !== old) gl.deleteTexture(old);   // Butterchurn leaves it behind
  sum = count = 0; settle = 30;
}
// The size for a visual: its own step, or a smaller one while the Apple TV is hot.
function fit(n) { setRatio(STEPS[Math.max(step[n] || 0, heat, calm)]); }
function setDim(on) { calm = on ? 1 : 0; if (width) fit(hist[pos]); }   // dim mode saves power too
// Thermal state 2 is "serious", 3 is "critical". Applied at the next change, where a hitch is least visible.
function setHeat(state) { heat = Math.max(0, Math.min(2, state - 1)); }
function watch(t) {
  var dt = t - lastT; lastT = t;
  // Changing size costs a few frames, and a cross-fade draws two visuals: judge neither.
  if (width <= 1920 || wanted || r.blending) { sum = count = 0; settle = 30; return; }
  if (settle > 0) { settle--; return; }
  sum += dt;
  if (++count < 45) return;
  var n = hist[pos], avg = sum / count; sum = count = 0;
  var k = Math.max(step[n] || 0, heat, calm);
  if (avg <= 18.5 || k === STEPS.length - 1) return;
  step[n] = ++k; fit(n);
  native.log((1000 / avg).toFixed(0) + ' fps, feedback now ' + r.texsizeX + 'x' + r.texsizeY + ' | ' + n);
}

// ---- Some visuals stay black or freeze with certain music. While there is sound, look at
// the picture once a second and move on after five dull looks in a row. ----
var dull = {}, bored = 0, lookAt = 0, looked = 0, still = 0;
function loud() { for (var i = 0; i < 1024; i += 8) if (Math.abs(L[i] - 128) > 6) return true; return false; }
function inspect(t) {
  if (wanted || r.blending) { bored = still = looked = 0; lookAt = t + 1500; return; }
  if (looked) {
    if (++looked < 8) return;
    looked = 0;
    var v = native.seen();   // [average, brightest, change]
    if (!v || !loud()) return;
    still++;   // the first look has nothing to compare with
    bored = v[0] < 1.5 || still > 1 && v[2] < 0.2 ? bored + 1 : 0;
    if (bored < 5 || hold) return;
    var n = hist[pos]; dull[n] = true; bored = 0;
    native.log('moved on from a dull visual: average ' + v[0].toFixed(1) + ', change ' + v[2].toFixed(1) + ' | ' + n);
    next(1.5);
  } else if (t > lookAt) { lookAt = t + 1000; native.look(); looked = 1; }
}

function frame(t) {
  work(); watch(t);
  if (wanted) {
    prepare(hist[pos]);
    if (ready.has(hist[pos]) || t > wanted.until) show(wanted.blend);
  } else if (!hold && t - lastSwitch > (bench || 30000)) next(bench ? 1.5 : 3);
  else if (t - lastSwitch > 1000) prepare(pos < hist.length - 1 ? hist[pos + 1] : nextName);
  for (var i = 0; i < 1024; i++) M[i] = (L[i] + R[i]) >> 1;
  viz.render({ audioLevels: { timeByteArray: M, timeByteArrayL: L, timeByteArrayR: R } });
  inspect(t);
}
function start(w, h) {
  var bc = window.butterchurn.default || window.butterchurn;
  [window.butterchurnPresets, window.butterchurnPresetsExtra].forEach(function (p) { Object.assign(presets, (p.default || p).getPresets()); });
  names = Object.keys(presets);
  var t = native.now();
  viz = bc.createVisualizer(null, { width: w, height: h, getContext: function () { return gl; } }, { width: w, height: h, pixelRatio: 1, textureRatio: 1 });
  r = viz.renderer;
  native.log('engine objects in ' + (native.now() - t).toFixed(0) + ' ms, presets ' + names.length);
  installNative();
  ['warpShader', 'prevWarpShader'].forEach(function (k) { adopt(r[k], 'warp'); });
  ['compShader', 'prevCompShader'].forEach(function (k) { adopt(r[k], 'comp'); });
  width = w; height = h;
  hist.push(pick()); pos = 0; show(0);
}
