A [Wraith](https://wraith.io) plugin that opens Cheat Engine tables (`.CT`) in the workbench. Cheat Engine isn't needed.

## What it adds

- **Import:** a table's scripts become tweaks, and its addresses go in the address list.
- **Assembly scripts:** they run as Wraith tweaks, so what they change is put back when they're off.
- **Lua:** a table's own Lua runs, forms and hotkeys included.

Most of Cheat Engine's Lua is covered, but not all. [COVERAGE.md](https://github.com/tailflare/wraith-plugins/blob/main/tools/cheat-engine/COVERAGE.md) lists what is.
