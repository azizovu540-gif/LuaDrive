# LuaDrive

**A Sega Mega Drive / Genesis emulator written in pure Lua, running on [LÖVE](https://love2d.org) + LuaJIT.**

*Read this in other languages: [Русский](README.ru.md)*

LuaDrive emulates the whole console — Motorola 68000, Zilog Z80, the VDP, the YM2612 FM synthesizer and the SN76489 PSG —
in about 5,000 lines of plain Lua with no native code. All hot memory lives in `ffi` arrays, the pixel output is written
straight into an `ImageData` buffer, and the code is structured to stay JIT-friendly.

> **Status:** games boot and play, with sound and gamepad input. Performance is the main open issue — see
> [Performance](#performance).

## Features

- **Motorola 68000** — full instruction set, all addressing modes, exceptions, IRQ 4/6 (H-Blank / V-Blank), 65 536-entry dispatch table.
- **Zilog Z80** — all documented instructions (including CB / ED / DD / FD / DDCB), IM1/IM2, BUSREQ / RESET handling, banked access to the 68000 bus.
- **VDP (YM7101)** — scanline renderer: Plane A/B, Window, up to 80 sprites (20 per line), priorities, per-screen / per-cell / per-line scrolling,
  Shadow/Highlight, H32 and H40 modes, 32/64/128 plane sizes, DMA (68k→VRAM/CRAM/VSRAM, Fill, Copy).
- **YM2612** — 6 channels × 4 operators, all 8 algorithms, feedback, envelopes, detune, channel-3 special mode, timers A/B, DAC, panning.
- **SN76489 PSG** — 3 tone channels + noise.
- **Input** — keyboard for two players, hot-plug gamepads (SDL gamepad mapping), in-emulator key rebinding (F4).
- **Cartridges** — `.bin` / `.md` / `.gen` and interleaved `.smd`, region detection (NTSC/PAL), Sega mapper for ROMs larger than 4 MB, battery SRAM saved as `.srm`.
- **Built-in profiler** and tuning keys (audio quality, frameskip) for slower machines.

## Requirements

- [LÖVE](https://love2d.org) **11.3 or newer** (needs `ImageData:getFFIPointer`). LuaJIT with its JIT compiler enabled is strongly recommended.

## Quick start

```bash
git clone https://github.com/azizovu540-gif/LuaDrive
love LuaDrive path/to/game.bin      # or: cd LuaDrive && love . path/to/game.bin
```

You can also start `love LuaDrive` and **drag & drop a ROM** onto the window.

> LuaDrive does **not** include any games. Use ROM dumps of cartridges you own.

## Controls

| | Player 1 | Player 2 |
|---|---|---|
| D-pad | Arrow keys | I / K / J / L |
| A  B  C | Z  X  C | U  O  P |
| X  Y  Z | A  S  D | 7  8  9 |
| Mode / Start | Q / Enter | 0 / Right Shift |

**Gamepads** are detected automatically (first = player 1, second = player 2, hot-plug supported):
D-pad or left stick, `X→A`, `A→B`, `B→C`, `Y→X`, `LB→Y`, `RB→Z`, `Back→Mode`, `Start→Start`.
Controllers without an SDL mapping fall back to hat/axes 1-2 and buttons 1-8. The keyboard of player 1 works alongside a gamepad.

**Hotkeys**

| Key | Action |
|---|---|
| F1 | Toggle HUD |
| F2 | Toggle test pattern |
| F3 / Shift+F3 | Switch port 1 / port 2 between 3- and 6-button pad |
| F4 | Controls screen (rebind keys; saved to `controls.lua`) |
| F5 | Reset |
| F6 | Audio quality: full → 1/2 → 1/4 → synthesis off |
| F7 | Manual frameskip 0–3 |
| F8 | Profiler (ms per frame for 68k / Z80 / VDP / sound in the HUD) |
| Esc | Quit |

## Performance

LuaDrive depends heavily on LuaJIT's trace compiler. The second HUD line shows the JIT state (`ON` / `OFF!`):
with the JIT disabled (some LÖVE builds, e.g. certain Apple Silicon builds) the emulator runs many times slower.

If the frame rate is below 60:

1. Check the HUD for `OFF!` next to LuaJIT — that is the most likely culprit.
2. Press **F8** to see which subsystem takes the time.
3. Press **F6** (lower audio quality) and **F7** (frameskip).

Already in place: cached decoded tiles and a single-pass line buffer in the VDP, silent-operator skipping in the YM2612,
raised JIT cache limits (`jit.opt.start` at the top of `main.lua`), rendering only the last frame when behind.

## How it works

```
main.lua      LÖVE entry point, scanline-level main loop, ROM loading, SRAM, HUD, profiler
rom.lua       .bin/.md/.gen/.smd loading, header parsing, region and SRAM detection
bus.lua       68000 memory map, Big-Endian helpers (bit.bswap), I/O, Z80 bus window, Sega mapper
m68k.lua      Motorola 68000 core
z80.lua       Zilog Z80 core, BUSREQ / RESET / bank register
vdp.lua       VDP: memories, registers, ports, DMA, timing, scanline renderer
audio.lua     YM2612 + SN76489, resampling to 44.1 kHz, love.audio queue
ioports.lua   0xA10000 I/O: 3/6-button pads, version register
input.lua     keyboard, gamepads, key-binding screen
conf.lua      LÖVE window configuration
```

**Timing** (NTSC; everything derives from the 53.693175 MHz master clock):

| | Master clocks | M68K cycles | Z80 cycles |
|---|---|---|---|
| Scanline | 3420 | 488.57 | 228 |
| Active display / H-Blank | 2560 / 860 | 365.7 / 122.9 | 170.7 / 57.3 |
| Frame (262 lines) | 896,040 | 128,005.7 | 59,736 |

The main loop runs the CPUs per half-scanline, renders each line, then raises H-Blank / V-Blank; fractional cycle budgets are carried over so
there is no drift. The YM2612 produces ≈3.39 samples per scanline so its timers stay in step with the Z80.

## Known limitations

- 68000: no Address Error / Bus Error; instruction timings are approximate, not bit-exact.
- Z80: undocumented opcodes (IXH/IXL, etc.) are not implemented.
- VDP: no interlace modes, no sprite cache, no FIFO; DMA completes instantly; the H counter is coarse.
- YM2612: no LFO and no SSG-EG; output is not bit-exact with the real DAC.
- Not implemented: Sega CD / 32X, save states, Game Genie, netplay.

## Roadmap

- Performance (the biggest item), including more JIT-friendly CPU dispatch
- Accurate DMA / FIFO timing and H counter
- YM2612 LFO and SSG-EG
- Save states, screen filters / shaders, fullscreen toggle
- Automated tests (CPU instruction tests, VDP and audio unit tests)

Issues and pull requests are welcome — especially bug reports with the game name and a description of what goes wrong.

## Legal

LuaDrive is an independent project and is not affiliated with or endorsed by Sega. "Sega", "Mega Drive" and "Genesis" are trademarks of their respective owners.
No copyrighted ROMs or BIOS images are included or distributed.

## License

[MIT](LICENSE)
