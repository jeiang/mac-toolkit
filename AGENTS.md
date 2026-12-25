# mac-toolkit agent guide

mac-toolkit is a macOS menu bar app in Zig 0.17.1 with three utilities behind
one icon: Keep Awake starts and stops `/usr/bin/caffeinate`, Keep Media Loud
plays other apps' audio around the duck a call puts on it, and Natural
Scrolling reverses a mouse wheel while the trackpad keeps the system's
direction. In a call it also notices that FaceTime's Live Photos have stopped
arriving. It draws nothing itself: the menu is
[nanoui](https://github.com/justrach/nanoui)'s tray, pinned in `build.zig.zon`.
macOS is the only target: all three utilities are macOS's.

## Environment

Every command needs the flake devshell: pi's `run` is already inside it;
elsewhere `nix develop -c <command>`. The shell hook unsets
`NIX_CFLAGS_COMPILE` and `NIX_LDFLAGS`; with them set, Zig searches only Nix
paths. `build.zig` adds the SDK's framework and library paths
itself for the same reason. The `.envrc` loads the shell with nix-direnv.

| Task | Command |
|---|---|
| Unit tests | `zig build test --summary all` |
| Format check | `zig fmt --check build.zig src tools` |
| Run | `zig build run` |
| macOS bundle | `zig build app` (gives `zig-out/mac-toolkit.app`) |
| Release archives | `./tools/package.sh dist` (signs and notarizes with the variables below) |
| Redraw the icon | `zig build icon` (macOS host; writes `macos/icon.png`, `macos/AppIcon.icns`) |
| Nix package and checks | `nix build`, `nix flake check -L` |

A change to `macos/icon.png` or `macos/AppIcon.icns` must be `git add`ed before
`nix build`: flakes read the git tree, and the bundle step installs both.

## Layout

| File | Role |
|---|---|
| `src/main.zig` | Startup: the accessory app, the menu, the run loop |
| `src/menu.zig` | The one tray icon and its menu |
| `src/caffeinate.zig` | Flags, durations, the argument vector and the kept settings, with tests |
| `src/keeper.zig` | The caffeinate process: spawn, stop, and reap when it ends on its own |
| `src/duck.zig` | The router: finds a call, taps what else plays on its device, and plays that back unducked |
| `src/photos.zig` | The photo alarm: reads macOS's log in a call, and matches photos taken to files arrived |
| `src/notify.zig` | Notification Center: the permission and the post |
| `src/scroll.zig` | The mouse's scroll table: macOS's distances turned around, which mice get it, and when macOS reads it |
| `macos/Info.plist` | The bundle's plist; `LSUIElement` keeps it out of the Dock |
| `tools/icon.zig` | Draws the app icon from signed distances; `sips` and `iconutil` make the `.icns` |

Nothing polls: caffeinate's end, a mouse that connects, a line in the log and an
audio device's start or stop are all events. Nothing on the main thread may
block, because the menu is there. So the router works on a serial queue of its
own, since a Core Audio call can take tens of milliseconds or hang with
coreaudiod: only its `turn`, `state` and `calling` are the main thread's, and
`copy` is the audio thread's.

`src/duck.zig`, `src/photos.zig` and `src/scroll.zig` open with what each
undocumented macOS interface does and why. Read the header before changing the
file, and keep it true in the same commit.

Never write Core Audio's `duck` property: on macOS 27 any write, zeros included,
silences every app while the writer lives.

## Code rules (Tiger Style)

These apply to `src/`, `tools/` and `build.zig`:

- No allocation in `src/`; buffers are fixed-size fields or on the stack.
  `tools/` may use its arena.
- Every limit is a named constant with the qualifier last (`pass_ms`,
  `tooltip_bytes_max`).
- Every loop has a fixed upper bound. No recursion.
- Assert arguments, results and invariants. Do not add assertions that check
  nothing.
- Explicitly sized integers; `usize` only to index slices.
- Functions at most 70 lines, lines at most 100 columns, `zig fmt` clean.
- `snake_case` for functions and variables; nanoui's camelCase names are
  called as they are.
- Handle every error with a visible state change: the tooltip shows what a
  failed pass found. Comments explain why, not what.

## Nix package

`packages.default` builds with Zig from `zig-overlay` against a fixed-output
derivation of the Zig package tree (`zig build --fetch=all`). When
`build.zig.zon` changes its dependencies, set that derivation's `outputHash` to
`lib.fakeHash`, run `nix build`, and copy the reported hash.

## Licenses

mac-toolkit is MIT (`LICENSE`). `nanoui_notices` in `build.zig` lists the nanoui
files every binary copy carries; check it against nanoui's
`THIRD_PARTY_NOTICES.md` when the pin moves.

## Releases

1. Set `.version` in `build.zig.zon` and `CFBundleShortVersionString` in
   `macos/Info.plist`.
2. Move the `Unreleased` entries in `CHANGELOG.md` to a new
   `## [X.Y.Z] - YYYY-MM-DD` section and update the links at the bottom.
3. Merge to `main`, then tag and push: `git tag vX.Y.Z && git push origin vX.Y.Z`.
4. Run `./tools/package.sh` with `CODESIGN_IDENTITY` and `NOTARY_KEY_PATH`,
   `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`, and attach the zips to a GitHub
   Release whose notes are that changelog section. There is no release
   workflow: the signing secrets are not in this repository.

## Git

Use Conventional Commits. Do not commit `zig-out/`, `.zig-cache/`, `zig-pkg/`,
`dist/` or `result`.
