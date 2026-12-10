# cmxr

Semantic PipeWire control plane for local and network audio devices:
a D-Bus daemon (`cmxrd`) over `pw-dump`/`pw-link`/`wpctl` (`src/graph.rs`,
`src/fabric.rs`), a `ksni` tray (`cmxr-tray`), and an operator CLI
(`cmxrctl`), with an integration harness (`tests/daemon.rs`) that runs a
real daemon against a fake PipeWire and a fake JackTrip.

Formerly named `caudio` (crate `nixaudio` 0.2.0 before that). It was
extracted with full history from `corbet-nix/nixaudio-corbet-ch`. The
NixOS modules, JackTrip packaging, and host wiring stay in that
repository; this one owns the reusable mechanism.

## Renaming and wire compatibility

The crate, the binaries (`cmxrd`, `cmxrctl`, `cmxr-tray`) and the
`CMXR_*` environment variables follow the new name. These are kept
unchanged on purpose, so running systems and their consumers stay
compatible:

- the D-Bus well-known name `ch.corbet.NixAudio2`, its object path
  `/ch/corbet/NixAudio2` and its interface (API version 2);
- the PipeWire property `alsa.nixaudio.device` and the `nixaudio-jt-*`
  JackTrip node names;
- the default config path `/etc/nixaudio/config.json` and the state file
  `nixaudio/state.json`.

## Bar client

[contrib/bar](contrib/bar) holds the status-bar client of the control plane (`nixaudio-bar.sh`) and its test; see [contrib/README.md](contrib/README.md). the test is run by the CI check `contrib`.

## Licence

`LGPL-3.0-or-later WITH LGPL-3.0-linking-exception`: the LGPL with the
SPDX static-linking exception, since Rust links statically. See
`COPYING` (GPL-3.0), `COPYING.LESSER` (LGPL-3.0) and `LICENSE-EXCEPTION`;
`REUSE.toml` is authoritative for per-path identifiers.

Earlier versions were released under FSL-1.1-ALv2 and keep those terms.

## Contributing

Default instructions are in the organization health files. External
contributions must carry the CLA affirmation against
[`cla-v1.0`](https://git.corbet.ch/corbet-legal/cla/src/tag/cla-v1.0/CLA.md).
