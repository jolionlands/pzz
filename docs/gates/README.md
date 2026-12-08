# Gate records

One JSON file per full run of the test suite on a gate host, written by
`tools/ci/full_gate.sh` (Linux) or `tools/ci/full_gate.ps1` (Windows). Do not
edit them by hand.

A record says which git tree was tested, on which platform and host, how many
tests passed, were skipped and failed, what it was compared with, and whether
the gate is green. It is red when the build did not exit with 0, a test
failed, crashed or leaked, the log has no usable summary, fewer tests ran
than in the baseline without a written reason, or there was no baseline.

File name: `<platform>-<finish time, UTC>-<first 12 digits of the tree>.json`.
The newest green record of a platform is the baseline of its next run.

`tools/install/install-laptop.ps1` installs a commit only when the newest
record of each of the two gate platforms (`linux-x86_64`, `windows-x86_64`)
for that commit's tree is green. A Windows record names the `git archive` it
tested by sha256; the install script makes the archive again and compares.

A record lands in a later commit than the one it is about: adding the file
changes the tree. That is expected. The record names the tree it tested.
