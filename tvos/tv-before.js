// The few browser features Butterchurn expects, provided before it loads.
var window = globalThis, self = globalThis, MEGA = 1048576;
var performance = { now: native.now };
var console = { log: function () { native.log([].join.call(arguments, ' ')); } };
console.warn = console.error = console.info = console.log;
gl.getExtension = function (n) {
  return /anisotropic/.test(n) ? { MAX_TEXTURE_MAX_ANISOTROPY_EXT: 0x84FF, TEXTURE_MAX_ANISOTROPY_EXT: 0x84FE } : null;
};
gl.getShaderPrecisionFormat = function () { return { precision: 23, rangeMin: 127, rangeMax: 127 }; };
(function () {
  var texImage2D = gl.texImage2D;   // accept the Image objects below
  gl.texImage2D = function (t, l, f, w, h, b, e, k, d) {
    texImage2D(t, l, f, w, h, b, e, k, d && d.pixels ? d.pixels : d);
  };
})();
function Image() {}
Object.defineProperty(Image.prototype, 'src', { set: function (u) { this.pixels = native.image(u); if (this.pixels) this.onload(); } });
var document = { createElement: function () {   // only used for song titles, which are drawn natively
  return { width: 0, height: 0, getContext: function () { return { measureText: function () { return { width: 0 }; }, fillText: function () {} }; } };
} };
