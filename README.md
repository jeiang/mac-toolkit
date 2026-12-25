<p align="center"><img src="macos/icon.png" alt="mac-toolkit's icon" width="128" height="128"></p>

# mac-toolkit

Three small macOS utilities behind one menu bar icon, in Zig on
[nanoui](https://github.com/justrach/nanoui). No window, no Dock icon.

The icon's menu has:

- **Keep Awake**: starts or stops `/usr/bin/caffeinate`. The icon is a cup
  while it runs.
  **Keep Awake Options** holds the assertion flags (`-d` display sleep, `-i`
  idle sleep, `-m` disk idle sleep, `-s` system sleep on AC power, `-u` user
  active; with none checked caffeinate prevents idle sleep, as `-i` does) and
  the duration (`-t`: indefinitely, or 15 minutes to 8 hours). Only `-i` starts
  checked: the Mac stays awake and the screen still sleeps. A change while
  caffeinate runs restarts it. caffeinate always gets `-w <pid>`, so it ends
  with the app. The flags and the duration are kept between launches;
  caffeinate starts only from the menu.
- **Keep Media Loud**: holds media at the volume you set while macOS ducks it
  for a call. The duck turns down every app on the call's output device but the
  call itself, and an app can lift it only for itself. So while a call runs and
  something else plays, this takes the other apps' audio from before the duck
  (a Core Audio process tap, which mutes them there) and plays it to the same
  device, exempt. The call's own audio is left alone. Without a call nothing is
  tapped, and nothing polls: Core Audio says when a device starts. A call is an
  app that cancels echo, since that is what ducks: a game or a recorder with the
  microphone open is not one, unless the microphone is a Bluetooth one.
- **Natural Scrolling**: a mouse wheel scrolls the classic way while the
  trackpad keeps macOS's natural direction, at the same time. It is an event
  tap that reverses discrete wheel events and leaves the trackpad's continuous
  ones alone, so System Settings' one direction still applies to each.

The **photo alarm** has no switch. In a long FaceTime call the Live Photos you
take can stop arriving: the other phone takes the photo and says so, the file
never comes, and only a new call brings them back. When a file is 30 seconds
late, a notification says to hang up and call again, and the alarm rests until
the next call (a call that changes its audio device can count as one). It runs
while Keep Media Loud is on, which is what notices a call.

The tooltip says what all three are doing: `awake · media loud · mouse
reversed`, or `asleep · media ducks · mouse needs Accessibility`. It ends with
`photos not arriving` after the alarm, and `photos unwatched` when macOS's log
cannot be read in a call.

## Permissions

Natural Scrolling needs **Accessibility** (System Settings → Privacy & Security
→ Accessibility): a tap that changes input events is not allowed without it.
Grant it once per build; an unsigned rebuild is a new app to macOS. When the
grant is missing the tap is never created, so nothing is left reversed, and the
menu says so.

Keep Media Loud needs **System Audio Recording** (System Settings → Privacy &
Security → Screen & System Audio Recording), also once per build: taking other
apps' audio counts as recording it. Nothing is saved or sent. macOS shows its
recording indicator while audio is routed. Without the grant nothing is tapped
or muted, media ducks, and the tooltip says so. Keep Awake needs no permissions.

The photo alarm needs **Notifications**, which macOS asks for at the first
launch. The tooltip says when they are off, as of the launch or the last call's
start. In a call the alarm reads from macOS's log what FaceTime writes when a
photo is taken and when its file comes. No name and no picture is in it.

## Limits

- Natural Scrolling assumes System Settings keeps **Natural Scrolling** on for
  the trackpad: it turns the wheel around. With the setting off, a wheel
  already arrives classic and would come out natural.
- A mouse that scrolls smoothly (Apple's Magic Mouse, Logitech's with Logi
  Options) sends pixel-based events, the same as a trackpad, so it keeps the
  trackpad's direction. A wheel mouse's line-based events are what this
  reverses.
- Media dips for about a second when a call starts, or when it starts playing
  during one, and plays about 25 ms late while it is routed.
- Media still ducks on an output device that is a microphone too, as some USB
  headsets and audio interfaces are: macOS would ask for the microphone before
  it let the app play there. The tooltip then says `media ducks on this device`.
  A Bluetooth headset's microphone is a device of its own to macOS.
- The photo alarm covers the photos you take, not the ones taken of you.
- The duck exemption (`'nodk'`), the calls that read and ask for the System
  Audio Recording grant, and the words FaceTime logs are undocumented. If a macOS
  update changes those words, the photo alarm stays silent.
- macOS 14.2 or newer, as process taps are. No microphone access, no kernel
  extension, no virtual audio device.

## Install

Download the zip for your Mac (Apple silicon: `aarch64`, Intel: `x86_64`) from
Releases, unzip it, and move `mac-toolkit.app` to `/Applications`.

With Nix: `nix build`, then `result/Applications/mac-toolkit.app`.

## Build

```sh
nix develop -c zig build run    # from the menu bar, until you quit it
nix develop -c zig build app    # zig-out/mac-toolkit.app
nix develop -c zig build test   # the caffeinate command line, the kept settings,
                                # the audio copy, the photo log, and a reversed
                                # wheel event
nix develop -c zig build icon   # redraws macos/icon.png and macos/AppIcon.icns
nix build                       # result/Applications/mac-toolkit.app
```

## License

MIT, in [`LICENSE`](LICENSE). The app is built on nanoui (MIT); its notices, and
those of the code nanoui takes from others, ship in the bundle under
`Contents/Resources/licenses`.
