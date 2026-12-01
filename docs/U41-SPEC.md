# U41: a confined seat reaches the selected Xcode wherever it lives

## Problem (observed 2026-12-01)

The seat profile grants `/Applications/Xcode.app` by name (`Confinement.systemReadable`). `/usr/bin/git` and the other
developer tools in `/usr/bin` are shims that run `xcrun`, which finds its developer directory in `DEVELOPER_DIR`, or
else through `/var/db/xcode_select_link` (set by `xcode-select -s`, owned by root). When that directory is in any
other bundle (`/Applications/Xcode-26.2.0.app` from `xcodes`, `Xcode-beta.app`, `~/Applications/Xcode.app`), the
sandbox denies it and every developer tool in a confined seat fails with
`xcrun: error: missing DEVELOPER_DIR path: ...`. Measured: with `DEVELOPER_DIR` set to
`/Applications/Xcode-26.2.0.app/Contents/Developer`, the confined broker acceptance tests failed on every `git` call.

## Changes

- `Confinement.developerBundles(environment:selectLink:)` returns the `.app` bundles the seat's tools will use, in
  the kernel's spelling (`realpath`). The candidates are `environment["DEVELOPER_DIR"]` and the target of `selectLink`
  (default `/var/db/xcode_select_link`). A candidate is judged by its resolved path, in either form `xcrun` accepts:
  `<name>.app/Contents/Developer`, or the bundle `<name>.app` itself when it holds a `Contents/Developer` directory.
  It yields the bundle only when the bundle is a directory whose name ends in `.app` and is not too broad
  (`tooBroad`: not the home or above it, not the Agencil home or above it, not in or above a credential folder) and is
  not inside the Agencil home. Anything else yields nothing. A missing link or variable yields nothing.
- `Confinement.developerDirectory(environment:)` is the absolute `<bundle>/Contents/Developer` for a
  `DEVELOPER_DIR` that yields a bundle, else nil. When it is set, the broker gives the seat that value as its
  `DEVELOPER_DIR`: the seat starts in the repo copy, so a relative or aliased value would resolve elsewhere than the
  path the profile grants. A `DEVELOPER_DIR` that yields nothing is passed on unchanged, and its tools fail as before.
- `Confinement.profile` takes `developerBundles: [String] = []` and grants each one read-only, as `(subpath ...)` in
  the existing read rule. `/Applications/Xcode.app` stays granted. Nothing is ever granted for writing.
- `Confinement.wrap` passes `developerBundles(environment:)` from the broker's own environment, the same environment
  the seat inherits, so the profile grants what the seat's `xcrun` will look for.
- The Command Line Tools (`/Library/Developer/CommandLineTools`) are already readable under `/Library`; unchanged.

## Threat model

- **Who sets the inputs:** `DEVELOPER_DIR` comes from the broker's own environment, which the owner's session set
  when the app or `agencil serve` started. `/var/db/xcode_select_link` is written only by root. No socket op, ask,
  question, repo file or seat can set either: the seat's environment is built by the broker, and the test-only
  `launch` op's `env` is used only under `AGENCIL_TEST_SEAMS`, never for the profile.
- **Hostile party:** the seat, steered by repo text or the question, wants to read the owner's files. It cannot change
  the broker's environment or the link, so it cannot widen its own grant.
- **A forged value:** a process that already runs as the owner and sets `DEVELOPER_DIR` before the broker starts has
  the owner's rights already; even so, the grant is limited to a resolved `.app` bundle that holds
  `Contents/Developer`, outside the home's top, the Agencil home and every credential folder, and read-only. A value
  such as `~`, `/`, `~/.ssh/x.app/Contents/Developer` or a link into the home grants nothing.
- **Fail closed:** a candidate that does not fit is dropped, never widened to its parent. With no bundle found the
  seat runs as before, and its developer tools fail as before; the seat is never run unconfined.
- **Enforced at:** the broker writes the profile; the kernel sandbox applies it.

## Acceptance

- With `DEVELOPER_DIR` set to `<T>/Other.app/Contents/Developer` (a real directory), `developerBundles` returns
  `[realpath(<T>/Other.app)]`, and the profile built with it grants `(subpath "<that path>")` for reading and grants no
  write under it.
- `selectLink` pointing at `<T>/Linked.app/Contents/Developer` yields that bundle; with both inputs set to different
  bundles, both are returned, each once; with both naming the same bundle, it is returned once.
- Each of these yields nothing: `DEVELOPER_DIR` empty, missing, `/`, the home, a path not ending in
  `/Contents/Developer`, a folder not ending in `.app`, a path that does not exist, `<home>/.ssh/X.app/Contents/Developer`,
  `<home>/.agencil/X.app/Contents/Developer` (Agencil home), and a `selectLink` that is missing or dangling.
- A `DEVELOPER_DIR` that is a symbolic link to a `.app/Contents/Developer` is judged by its resolved path: allowed when
  the target fits, refused when the target is in a credential folder.
- `DEVELOPER_DIR` set to the bundle `<T>/Other.app` (holding `Contents/Developer`) yields `realpath(<T>/Other.app)`;
  a bundle without `Contents/Developer` yields nothing.
- A bundle inside a custom Agencil home (`AGENCIL_HOME=<T>/broker`, bundle `<T>/broker/runs/x/Fake.app`) yields
  nothing.
- `developerDirectory` returns `realpath(<T>/Other.app) + "/Contents/Developer"` for `DEVELOPER_DIR` given as the
  bundle, as `Contents/Developer`, as a link to either, and as a relative path resolved from the broker's working
  directory; it returns nil for a value that yields nothing and for no `DEVELOPER_DIR`.
- The profile for any inputs still grants `/Applications/Xcode.app`, and its other rules are unchanged by an empty
  `developerBundles`.
- Under the real sandbox (skipped where `sandbox-exec` cannot apply a profile), with a bundle `<T>/Fake.app` holding
  `Contents/Developer/marker`: a confined process can read the marker when the profile is built with that bundle, and
  cannot when it is built without it.
