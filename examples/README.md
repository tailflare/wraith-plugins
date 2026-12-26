# Examples

The same plugin in each language Wraith runs: [Zig](zig), [C](c), [C++](cpp), [Rust](rust), C# built with
[NativeAOT](cs-aot) or run by [.NET](cs-clr), [Lua](lua), [JavaScript](js), [TypeScript](ts), and a [script](wrs) with nothing to build. Each folder is a whole
plugin, so compare them side by side or copy one to start your own. For a new one, `wraith new` asks what it needs.

It's for Trails beyond the Horizon (`kai.exe`), and adds four tweaks:

- **Free shopping** hooks the game's function that takes Mira away and has it take none.
- **Give Mira** runs the game's own function for getting Mira, with an amount you choose.
- **Tailing without being seen** patches two spots in the game's code while it's on.
- **Slower tailing gauge** lets the gauge fill at a pace you choose, with a mid hook that changes a register right in
  the game's code.

Between them they show what most plugins need: finding the game's code by signature, hooking a function and calling the
original, calling the game's functions on one of its objects, patching code, and tweaks that turn on and off or run once.

## What's where

- **`plugin.skry`** says what the plugin is and which game it's for. In your own, start its `id` with your name on wraith.io.
- **`src/horizon.skry`** says where the game's code is, each found by a byte signature, and the tweaks, as structs of
  what the player can change. It's the same in each folder, but for its namespace. Each language gets it as its own
  types: `@import("examplezig")` in Zig, `examplec.h` in C, `examplecpp.hpp` in C++, the `examplerust` crate in Rust,
  the `ExampleCsAot` namespace in C# and the `ExampleLua`, `ExampleJs` and `ExampleTs` globals in
  Lua, JavaScript and TypeScript.
- **`wrs/horizon.wrs`** has the same four tweaks with no code to build: two `Patch`es, an `Inject` of asm for each of
  the others, and a Lua action.

## Building and loading them

`wraith build <folder>` builds one into its `dist` folder, and `wraith dev add <folder>` has Wraith load it from there
next time the game starts. The script one needs no building, just `wraith dev add wrs`.

| Folder | Needs |
| --- | --- |
| [zig](zig) | Zig, the version Wraith's built with |
| [c](c), [cpp](cpp) | Zig, or CMake and Visual Studio's C++ tools. `wraith build` takes `build.zig` first, so take it out to use CMake |
| [rust](rust) | Rust, with `rustup target add i686-pc-windows-msvc` for 32-bit |
| [cs-aot](cs-aot) | .NET 10 and Visual Studio's C++ tools, which NativeAOT links with |
| [cs-clr](cs-clr) | .NET 10. It runs in the game's .NET, or one Wraith starts |
| [lua](lua) | nothing. With LuaLS, `wraith sdk` writes the types your editor shows |
| [js](js) | nothing. `wraith sdk` writes the types your editor shows |
| [ts](ts) | Node.js. `wraith build` installs TypeScript the first time |
| [wrs](wrs) | nothing |
