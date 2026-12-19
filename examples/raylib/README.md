# Bouncing balls

`bounce.qu` draws three balls bouncing around a window with raylib. `gfx.qu` is how Quill sees raylib:

- **A window is owned.** `Window` is a `struct: own`, so `main` has to call `window.close()`.
- **Drawing happens in a frame.** `Frame` is `idle` or `open`. Only an open frame can be drawn on, and a
  frame has to be `idle` again, so ended, before it goes out of scope. Its field is private, so only
  `begin` and `end` change its state.
- **Drawing is an effect.** raylib's drawing calls are `draws`, which spreads to every caller, even one
  that calls raylib straight through `gfx.c`.

## Building

```sh
quill build bounce.qu \
  -I "$(pkg-config --variable=includedir raylib)" \
  -L "$(pkg-config --variable=libdir raylib)" \
  -l raylib
./bounce
```

`-I` is where `@cInclude` finds `raylib.h`, `-L` is where the linker and then the program find
`libraylib`, and `-l raylib` links it.
