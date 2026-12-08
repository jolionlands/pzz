// WebP fixtures from Pi's own Photon: the encoded bytes and the pixels Photon decodes from them.
// usage: node webp-golden.js <photon-node dir> <lossy test.webp>
const fs = require("fs");
const photon = require(process.argv[2]);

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
function decoded(bytes) {
  const img = photon.PhotonImage.new_from_byteslice(bytes);
  const r = { w: img.get_width(), h: img.get_height(), rgba: hex(img.get_raw_pixels()) };
  img.free();
  return r;
}

const cases = [];
for (const [w, h, seed] of [[7, 5, 1], [16, 16, 2], [40, 10, 3]]) {
  const img = new photon.PhotonImage(picture(w, h, seed), w, h);
  const bytes = img.get_bytes_webp();
  img.free();
  cases.push({ name: `photon-${w}x${h}`, made_by: "PhotonImage.get_bytes_webp", webp: hex(bytes), photon: decoded(bytes) });
}
const lossy = fs.readFileSync(process.argv[3]);
cases.push({ name: "libwebp-examples-test", made_by: "libwebp v1.6.0 examples/test.webp (lossy)", webp: hex(lossy), photon: decoded(lossy) });

const pkg = require(process.argv[2] + "/package.json");
console.log(JSON.stringify({ photon_node: pkg.version, cases }, null, 1));
