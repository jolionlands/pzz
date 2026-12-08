// Golden Lanczos3 vectors from Pi's own Photon (the same call image-resize-core.js makes).
// usage: node lanczos-golden.js <photon-node dir>
const photon = require(process.argv[2]);

// A deterministic picture: every channel is a different function of x and y,
// so a wrong tap order, a swapped axis or a lost alpha all show up.
function picture(w, h, seed) {
  const px = new Uint8Array(w * h * 4);
  let s = seed >>> 0;
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      s = (Math.imul(s, 1103515245) + 12345) >>> 0;
      const i = (y * w + x) * 4;
      px[i] = (x * 255 / Math.max(1, w - 1)) | 0;
      px[i + 1] = (y * 255 / Math.max(1, h - 1)) | 0;
      px[i + 2] = (s >>> 16) & 0xff;
      px[i + 3] = 255 - (((x + y) * 17) & 0x7f);
    }
  }
  return px;
}

const hex = (a) => Buffer.from(a).toString("hex");
const cases = [
  [16, 16, 6, 6, 1],
  [7, 5, 3, 2, 2],
  [40, 10, 13, 4, 3],
  [9, 31, 4, 11, 4],
  [64, 48, 20, 15, 5],
  [5, 5, 4, 4, 6],
];
const out = [];
for (const [w, h, nw, nh, seed] of cases) {
  const src = picture(w, h, seed);
  const img = new photon.PhotonImage(src, w, h);
  const r = photon.resize(img, nw, nh, photon.SamplingFilter.Lanczos3);
  const got = r.get_raw_pixels();
  if (r.get_width() !== nw || r.get_height() !== nh) throw new Error("size");
  out.push({ w, h, nw, nh, seed, src: hex(src), out: hex(got) });
  img.free();
  r.free();
}
const pkg = require(process.argv[2] + "/package.json");
console.log(JSON.stringify({ photon_node: pkg.version, cases: out }, null, 1));
