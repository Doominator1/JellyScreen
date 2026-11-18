# JellyScreen — design notes

Turns the whole display into real-time jelly: ScreenCaptureKit streams the screen into Metal,
a spring-mass grid is simulated on the GPU, and the screen is redrawn through it in a
click-through overlay that covers everything (menu bar and Dock included).

## Layout

| Folder | What lives there |
|---|---|
| `Sources/App` | Entry point, `AppController` (wiring only), `Settings`/`Prefs`, `Tuning`, `SystemEvents`, `Log` |
| `Sources/Engine` | `JellyEngine` (per-frame orchestration), `FrameSource` (capture lifecycle), `MotionAnalyzer`, `JellySimulation`, `Compositor`, `ImpulseQueue`, `GPUContext`, `GPUTypes` |
| `Sources/Input` | `KeyboardInput` + `KeyboardLayout` + `KeyEffects`, `PointerInput`, `TrackpadPressure` (raw multitouch pressure, Force Touch), `CursorLayer` |
| `Sources/Sensors` | `MotionSensor` — receives the IMU stream from the helper |
| `Sources/Feedback` | `TrackpadActuator` + `HapticDirector` |
| `Sources/UI` | `OverlayWindow`, `SettingsPanel`, `MenuBarIcon` |
| `Sources/Shared` | Code compiled into more than one binary: `IMUWire` (helper ⇄ app), `JellyShape` (both icons) |
| `Sources/Helper` | `JellyScreenSensorHelper`, the root-only IMU reader |
| `Resources` | `Shaders.metal` (compiled at launch), `Info.plist` |
| `Tools/MakeIcon` | Draws the app icon at build time |

## Rules

1. **One direction of data.** Inputs → `SimParams` fields or `Impulse`s → GPU. Input classes never
   touch Metal; the engine never reads raw events.
2. **Every tunable number lives in `Tuning.swift`.** Strengths there are the values at slider = 1
   and Jellyness gain = 1. Shader constants that define the grid itself (`GRID_K`, radii) are the
   only exception and are commented in `Shaders.metal`.
3. **Every user setting is a `Pref` in `Settings.swift`**, with its default next to it and its name in
   `Prefs.resettable`. The panel binds rows straight to `Pref`s; adding a setting is one row.
4. **GPU structs are mirrored** in `GPUTypes.swift` and `Shaders.metal`, field for field.
   `GPUTypes.verifyLayouts()` traps at launch if the sizes drift.
5. **Threads.** Everything is main-thread except: capture callbacks (`FrameSource`, its own queue),
   sensor socket reads (`MotionSensor`, its own queue) and command-buffer completion (`GPUStats`).
   Each of those guards its shared state with its own lock.
6. **No status text in the UI.** Diagnostics go to `Log` (`JELLYSCREEN_DEBUG=1` for verbose).
7. **No permission prompts beyond Screen Recording.** Keys are polled with `CGEventSource.keyState`, clicks come from NSEvent
   global monitors, and pressure comes from the raw multitouch driver. Event taps are not used, because they need
   Input Monitoring or Accessibility. Root doesn't bypass these privacy rules, so elevating wouldn't help.
8. **Never black out the screen.** The overlay is transparent until a real frame arrives, the
   capture only accepts complete frames, and the overlay window is always excluded from capture.

## Conventions

- **uv space:** (0,0) top-left, (1,1) bottom-right of the display, y grows down. Positions below the
  screen (y > 1) are where the keyboard is.
- **Jelly field:** xy = displacement (uv), zw = velocity (uv/s). A pixel shows the screen at
  `uv − displacement`.
- **Impulses** are specified by the velocity kick `dv` they deliver at their centre, so strengths
  don't depend on how long they last.
- **Physics** runs at a fixed 120 Hz regardless of the display's refresh rate.

## Screen motion, in short

For each captured frame, luminance at two scales feeds Lucas-Kanade optical flow. The flow's
residual separates *motion* (change the flow explains — dragging, scrolling) from *fresh content*
(change it can't — a window opening, a scene cut). Motion becomes per-cell velocity and
acceleration; regions that are always busy (video) are habituated away. A wide blur turns all of
it into body-sized forces: the jelly trails moving things, is pushed back when they start, thrown
forward when they stop, and bulges where new content appears. When the screen holds still,
ScreenCaptureKit sends nothing, so "settle" passes feed zero motion — that's what makes stops land.

## New content popping in

A separate fine map, with cells of about 4 pt, compares full colour between frames. A change counts as an *appearance* only where the motion analysis on that same frame sees no movement, so drags, scrolling and the background revealed behind a moving window never pop. Each appearance gets two decaying envelopes, a fast one and a slow one. Their difference rises instantly, dips slightly negative, then settles. The negative gradient of that energy, smoothed with a gaussian, becomes a small displacement in the final render, so the content right around a new letter bulges out, overshoots a little and settles in about 0.3 s. This happens at render time, not in the physics grid: the grid's springs are far too stiff to localise anything the size of a letter.

## Performance

Per-process GPU time was measured from the system's accelerator statistics (`ioreg AGXDeviceUserClient`), at hands-off idle, with the Claude window animating the whole time:

| | WindowServer | JellyScreen |
|---|---|---|
| JellyScreen off | ~80 ms/s | — |
| Before this work | 582 ms/s | 144 ms/s |
| Now | ~225 ms/s | ~80 ms/s |
| Floor: capture and analysis only | ~224 ms/s | ~67 ms/s |

The biggest cost was a loop. Every overlay present made ScreenCaptureKit report the whole display as dirty, which caused a new capture, then a redraw, then another present, at 60 fps forever. It's broken by dropping capture frames whose pixels are byte-identical to the last one. What remains, with an animating screen, is ScreenCaptureKit itself. Its WindowServer cost is per frame and doesn't depend on resolution: half-resolution capture measured the same. Excluding no windows would save about 50 ms/s, but switching the filter at every wake risks a visible feedback flash, so it isn't done.

- **Passthrough.** When the jelly is flat (under `Tuning.restDisplacement`, about 0.4 px), still, and nothing is pending, the overlay would show exactly the real screen. So it's hidden, and WindowServer draws the screen as if JellyScreen weren't running. The cursor lens moves to a tiny `LensWindow` that renders the same shader over the same capture for just that square, so it's pixel-identical. When anything would visibly move, the overlay is rendered first and revealed only once that fresh frame has been presented. Cursor-in-jelly turns passthrough off, because the real cursor would have to come back.
- **Frames with no change are ignored.** A capture frame whose dirty-rect list is empty changed nothing. Treating it as new would trigger a redraw, which presents, which can trigger another capture frame: a self-sustaining loop.
- **Idle frames are skipped.** With no new frame, the jelly at rest and no input change, `draw` returns early.
- **Settle passes stop early.** They stop once the GPU reports no leftover motion or pop-in.
- **The motion sensor has a deadband.** Force changes too small to move anything visibly are held, so sensor noise can't keep everything busy.
- **The display shader does one filtered lookup per pixel** of pre-packed render data, and resting pixels take a single-read fast path.
- **Keyboard polling** reads every mapped key's state at 250 Hz on its own thread. A full scan costs about 11 µs, which is 0.3% of one core.

## The motion sensor

Apple Silicon MacBooks have an undocumented accelerometer + gyroscope behind
`AppleSPUHIDDevice`. Waking it needs root, so the app starts `JellyScreenSensorHelper` through the
standard admin prompt. The helper streams 16-byte `IMUWire.Packet`s over a Unix socket and exits
when the app does. Its log is `/tmp/jellyscreen-imu-helper.log`.
