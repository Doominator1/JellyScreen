# JellyScreen

Your whole Mac screen, as real-time jelly. Live GPU physics on the actual screen image. Nothing is pre-baked.

## Build & run

```bash
./build.sh --open
```

This produces `build/JellyScreen.app`, a universal app (Apple Silicon + Intel) with its sensor helper inside. Copy it to /Applications if you like.

The only permission JellyScreen needs is **Screen Recording**, under System Settings › Privacy & Security › Screen Recording › JellyScreen. Relaunch after allowing it. Keys, clicks and trackpad pressure all work without any permission. The motion sensor asks for an admin password each time it starts, because the sensor is root-only.

`build.sh` signs the app with a stable local identity, so the permission survives rebuilds.

## Using it

Click the jelly in the menu bar, or press ⌃⌥J, for settings:

- **Jellyness:** from stiff to floppy.
- **Mouse & trackpad:** drag, click, press harder for a deeper dent, Force Touch for a big wobble.
- **Screen motion:** moving things drag the jelly along, starts and stops throw it, and new content bulges out.
- **Typing:** every key punches up from its real spot. Q lands far left, Delete far right, and keys nearer the screen hit harder.
- **Motion sensor:** tilt, shake and turn the MacBook. This asks for an admin password, because the sensor is root-only.
- **Haptics:** feel the hits on the trackpad. Off by default.
- **Shine, Colour fringe, Cursor in the jelly:** controls for how it looks.

Debug output: `JELLYSCREEN_DEBUG=1 build/JellyScreen.app/Contents/MacOS/JellyScreen`

See [DESIGN.md](DESIGN.md) for how it works and the code rules.
