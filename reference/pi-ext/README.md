# Pi extension sources (reference only)

These are the published npm sources of Pi extensions that pz ports to native Zig.
They are here so a port can read the behaviour it reproduces. Nothing in this folder
is built, imported, or shipped with pz.

| Package | Version | License | Author | Source |
|---|---|---|---|---|
| pi-apply-patch | 0.1.1 | MIT (LICENSE file) | Kenn Costales | https://github.com/kennyfrc/pi-apply-patch |
| pi-plan | 0.2.0 | MIT (LICENSE file) | not stated | https://github.com/zx06/pi-packages |
| pi-simplify | 0.2.3 | MIT (package.json) | Matt Devy | https://github.com/MattDevy/pi-extensions |
| pi-undo | 0.1.0 | MIT (package.json) | Richard Anaya | not stated |
| pi-worktree | 1.3.3 | MIT (package.json) | not stated | not stated |

Each folder is the package tarball from `https://registry.npmjs.org/<name>/-/<name>-<version>.tgz`,
unpacked, with images and source maps removed. The versions are the ones the owner's Pi
profile pins. Where a package ships no LICENSE file, its `package.json` declares MIT; that
declaration and the author above are the notice.

How a port uses these is in `docs/ext-ports.md`.
