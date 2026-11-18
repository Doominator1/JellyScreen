# JellyScreen

Your whole Mac screen, as real-time jelly. Live GPU physics on the actual screen image. Nothing is pre-baked.

## Build & run

```bash
./build.sh --open
```

This produces `build/JellyScreen.app`, a universal app (Apple Silicon + Intel) with its sensor helper inside. Copy it to /Applications if you like.

On first launch, macOS asks for permissions:

- **Screen Recording** (required): System Settings › Privacy & Security › Screen Recording › JellyScreen. Relaunch after allowing it.
- **Input Monitoring** (optional): lets each key hit from where it sits on the keyboard, and enables ⌃⌥J. Without it, typing gives a centre thump.

With ad-hoc signing, macOS may ask again after each rebuild. Set `SIGN_IDENTITY` to a signing certificate to avoid that.

## Using it

Click the jelly in the menu bar, or press ⌃⌥J, for settings:

- **Jellyness:** from stiff to floppy.
- **Mouse & trackpad:** drag, click, press harder for a deeper dent, Force Touch for a big wobble.
- **Screen motion:** moving things drag the jelly along, starts and stops throw it, and new content bulges out.
- **Typing:** keys punch up from their place on the keyboard. Return slams, delete sucks, arrows slide, space bounces.
- **Motion sensor:** tilt, shake and turn the MacBook. This asks for an admin password, because the sensor is root-only.
- **Haptics:** feel the hits on the trackpad. Off by default.
- **Shine, Colour fringe, Cursor in the jelly:** controls for how it looks.

Debug output: `JELLYSCREEN_DEBUG=1 build/JellyScreen.app/Contents/MacOS/JellyScreen`

See [DESIGN.md](DESIGN.md) for how it works and the code rules.
