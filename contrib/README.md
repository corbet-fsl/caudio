# contrib

Programs that accompany the audio control plane without being part of it.

## `bar/`

| File | Use |
|---|---|
| `nixaudio-bar.sh` | The audio readout, volume sliders and mute buttons of a status bar, as one script. It keeps one cached read of `nixaudioctl inspect` per runtime directory, taken under a lock so that several widgets arriving together cost a single D-Bus round trip, and its `watch` mode subscribes to the daemon's published `Changed` signal and takes one inspect per revision instead of polling. |
| `nixaudio-bar.test.sh` | Regression test of that contract: concurrent readers cause one inspect call, both while the control plane is healthy and while its D-Bus name is unavailable, and the watch takes one inspect per published revision. `nixaudio-bar.test.sh SOURCE_SCRIPT` renders the script's placeholders with fakes and runs it. |

Three placeholders are replaced when the script is installed: `@NIXAUDIOCTL@` (absolute path of
the control binary), `@FLOCK@` and `@DBUSMONITOR@` (absolute paths of those tools). A bar is
usually started by the session, whose `PATH` need not contain a user profile, which is why the
paths are absolute rather than looked up.

The test needs `bash`, `jq` and `flock` and is run by hand or by the repository's CI:

```sh
bash contrib/bar/nixaudio-bar.test.sh contrib/bar/nixaudio-bar.sh
```

It is deliberately not a `cargo test`: the package build takes only `src/`, `tests/` and the Cargo
files, so a Rust test that reads `contrib/` would fail there.
