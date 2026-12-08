# Packages

A package is a directory of skills, prompt templates and themes that pz can
install as a unit.

pz never runs anything from a package. A package is data: markdown files and
JSON files.

## Installing

```powershell
pz install ./my-skills
pz install https://example.com/pkg.tar
pz install ./my-skills -l
```

| Flag | Meaning |
|---|---|
| `-l`, `--local` | Install project-locally, into `.pz/settings.json`. Without it the install goes into `~/.pz/settings.json`. |
| `-a`, `--approve` | Trust the project-local files for this command. |
| `-na`, `--no-approve` | Ignore the project-local files for this command. |

The source is either a local directory or an https archive. An `npm:` or a
`git:` source is refused: pz has neither an npm client nor git.

## Removing

```powershell
pz remove ./my-skills
pz uninstall ./my-skills
```

`uninstall` is an alias of `remove`. The flags are the same as `install`.

## Listing

```powershell
pz list
```

The list has two sections, the user packages and the project packages. A
package that is configured but not installed on this machine is shown as
configured and not present.

## The store

| Scope | The store | The record |
|---|---|---|
| User | `~/.pz/packages/` | `~/.pz/packages/packages.json` |
| Project | `.pz/packages/` | `.pz/packages/packages.json` |

The record is the `resources.packages` list of the settings file:

```json
{
  "resources": {
    "packages": ["./my-skills"]
  }
}
```

`pz install` rewrites only that list. Every other key of the settings file is
kept, and the write is atomic: a temporary file next to the settings file is
renamed over it, so a failure leaves the old file whole.

The package reader is deliberately tolerant: a settings file with no
`resources` block, one whose `packages` sit at the top level, and keys pz
does not know are all read without an error. pz's own settings loader is
strict; that is a different matter. See [Settings](settings.md).

## The name of a package

The name in the store is the last segment of the source path. The characters
`@`, `/`, `\`, `:` and the space become `-`. A tarball name loses its
extension: `foo-1.2.3.tgz` becomes `foo-1.2.3`.

## The safety rules

A package is installed whole or not at all. A fetch that fails, times out, or
does not unpack leaves the store unchanged.

An archive that holds a path that would escape the store is refused. An
archive that is too big is refused. An archive that is not a tar pz can read
is refused.

Every network path honours `--offline` and carries a deadline. In offline
mode the package commands refuse to run rather than fail later.

## The configuration screen

```powershell
pz config
pz config -l
```

`pz config` opens the resource configuration screen, where the resources the
installed packages contribute are enabled or disabled. Without `-l` it edits
the user settings; with `-l` it edits the project settings.

This is not the `--config` flag. `--config` names a settings file; `pz config`
is the screen. Giving both is a usage error.

## Updating

```powershell
pz update              # update pz itself
pz update --all        # update pz and every package
pz update --models     # refresh the model catalogs only
pz update --extensions # update the installed packages only
pz update <source>     # update one package
```

| Flag | Meaning |
|---|---|
| `--self` | Update pz only. The default when no target is given. |
| `--extensions` | Update the installed packages only. |
| `--models` | Refresh the model catalogs only. |
| `--all` | Update pz and the installed packages. |
| `--extension <source>` | Update one package only. |
| `--force` | Force the update. |
| `-a`, `--approve` | Trust the project-local files for this command. |
| `-na`, `--no-approve` | Ignore the project-local files for this command. |

`pz update pi` is the same as `pz update self`: it updates pz only.

The self-update is verified against the public keys that are compiled into the
binary. An update whose signature does not verify is refused.

The self-update replaces the running executable, not a copy of it somewhere
else. On Windows that takes three steps, because a running image cannot be
renamed over; see [Windows](windows.md).

In the TUI, `/upgrade` does the same thing as `pz update`.
