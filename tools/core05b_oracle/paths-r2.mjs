// Round2 CORE05b c05b-06. Run with .parity-notes/oracle/node.
// --unicode reports Node's canonical-only ranges and the canonical scalars whose
// NFD differs from NFKD. It does NOT read or modify the existing NFKC binary.
// --oracle calls only installed Pi dist, using synthetic worktree fixtures.
import assert from "node:assert/strict";

if (process.argv.includes("--unicode")) {
  const ranges = [], overrides = [];
  let first, last;
  const flush = () => { if (first !== undefined) ranges.push([first, last]); first = last = undefined; };
  for (let cp = 0; cp <= 0x10ffff; cp++) {
    if (cp >= 0xac00 && cp < 0xd7a4) { flush(); continue; }
    const s = String.fromCodePoint(cp), nfd = s.normalize("NFD");
    if (nfd === s) { flush(); continue; }
    if (first !== undefined && cp === last + 1) last = cp;
    else { flush(); first = last = cp; }
    if (nfd !== s.normalize("NFKD")) overrides.push([cp, [...nfd].map(c => c.codePointAt(0))]);
  }
  flush();
  const hex = n => `0x${n.toString(16)}`;
  console.log(JSON.stringify({ node: process.version, unicode: process.versions.unicode, icu: process.versions.icu, ranges: ranges.length, canonicalScalars: ranges.reduce((n,[a,b]) => n+b-a+1,0), overrides: overrides.length }));
  console.log(ranges.map(([a,b]) => `.{ ${hex(a)}, ${hex(b)} },`).join("\n"));
  console.log(overrides.map(([cp,out]) => `${hex(cp)} => &.{ ${out.map(hex).join(", ")} },`).join("\n"));
} else if (process.argv.includes("--oracle")) {
  const { mkdirSync, mkdtempSync, rmSync, writeFileSync } = await import("node:fs");
  const { resolve, join } = await import("node:path");
  const { pathToFileURL } = await import("node:url");
  const fixture = mkdtempSync(resolve("tools/core05b_oracle/.paths-r2-"));
  const home = join(fixture, "home"), cwd = join(fixture, "workspace");
  mkdirSync(home); mkdirSync(cwd);
  const saved = { HOME: process.env.HOME, USERPROFILE: process.env.USERPROFILE };
  process.env.HOME = home; process.env.USERPROFILE = home;
  try {
    const installed = resolve('.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent/dist');
    const paths = await import(pathToFileURL(join(installed, 'utils/paths.js')).href);
    const read = await import(pathToFileURL(join(installed, 'core/tools/path-utils.js')).href);
    const norm = paths.normalizePath;
    assert.equal(norm("~//x"), join(home, "/x"));
    const file = join(cwd, "a b.txt");
    assert.equal(norm(`${pathToFileURL(file)}?query#fragment`), file);
    assert.equal(norm("FILE:///synthetic/a%20b"), "FILE:///synthetic/a%20b");
    assert.equal(norm("file:/synthetic/a%20b"), "file:/synthetic/a%20b");
    assert.equal(norm("@\u00a0x", {trim:true,normalizeUnicodeSpaces:true,stripAtPrefix:true}), " x");
    assert.equal(norm("@@x", {stripAtPrefix:true}), "@x");
    const shell = paths.normalizeWindowsShellPath;
    for (const [input,want] of [["/c","C:\\"],["/MNT/c/a/b","C:\\a\\b"],["/cygdrive/d/a","D:\\a"],["//c/a","//c/a"],["/c/a\\b","/c/a\\b"],["/c/a\nb","/c/a\nb"]]) assert.equal(shell(input),want);
    if (process.platform === "win32") {
      for (const [input,want] of [["file:///C:/synthetic/../a","C:\\a"],["file://server/share/a%20b","\\\\server\\share\\a b"],["file://localhost/C:/a","C:\\a"],["file:///c:/a%23b%3Fc","c:\\a#b?c"]]) assert.equal(norm(input),want);
      for (const input of ["file:///relative","file:///C:/a%2fb","file:///C:/a%5Cb","file:///C:/bad%","file:///C:/%ff","file://user@server/share/a","file://server:80/share/a"]) assert.throws(() => norm(input));
    }
    // Avoid relying on filesystem NFD/case behavior: fallback variants are tried
    // in isolated directories, with just one later candidate present at a time.
    const input = "Capture d'écran 9.01 PM.png";
    const variants = [input, "Capture d'écran 9.01\u202fPM.png", input.normalize("NFD"), "Capture d’écran 9.01 PM.png", "Capture d’e\u0301cran 9.01 PM.png"];
    for (let i=0;i<variants.length;i++) {
      const dir = join(cwd, String(i)); mkdirSync(dir);
      writeFileSync(join(dir, variants[i]), `variant-${i}`);
      const sync = read.resolveReadPath(input,dir), async = await read.resolveReadPathAsync(input,dir);
      assert.equal(sync,async);
      // On a normalization-insensitive macOS volume, existence of the NFD file
      // also satisfies F_OK(original). Record this rather than claim exact bytes.
      const exact = sync === join(dir,variants[i]);
      assert.ok(exact || (process.platform === "darwin" && (i===2 || i===4)));
      console.log(JSON.stringify({kind:"fallback", index:i, input, selected:sync.slice(dir.length+1), exact}));
    }
    const missing = "missing d'écran AM.png";
    assert.equal(read.resolveReadPath(missing,cwd),join(cwd,missing));
    assert.equal(await read.resolveReadPathAsync(missing,cwd),join(cwd,missing));
    console.log(JSON.stringify({kind:"oracle",node:process.version,unicode:process.versions.unicode,icu:process.versions.icu,platform:process.platform,windowsFileUrlExecuted:process.platform==="win32",result:"PASS"}));
  } finally {
    for (const [key,value] of Object.entries(saved)) value === undefined ? delete process.env[key] : process.env[key] = value;
    // Only the freshly created synthetic worktree fixture is removed.
    rmSync(fixture,{recursive:true,force:true});
  }
} else {
  throw new Error("choose --oracle or --unicode");
}
