# Wraith Plugins

Plugins for [Wraith](https://wraith.io) in any language it runs: TypeScript, JavaScript, Lua, C#, C++, Rust, Zig and C.

## Want to download?

Get the Wraith app from [wraith.io](https://wraith.io). It installs Wraith, finds your games, and installs plugins from the [Hub](https://wraith.io). New to it? [Start here](https://wraith.io/docs/).

## Examples

[examples](examples) has the same plugin in each language, to compare or start from. They're built, never published.
With this repo as a dev folder they don't load, as `.wraithignore` lists them. `wraith dev add examples/rust` loads one.

## Building

`node scripts/build.mjs` builds every plugin for debugging, several at once and each after what it depends on, with the installed Wraith.
`--optimize fast` builds them as they're released, and `--wraith ..\wraith` builds against a Wraith checkout's own
build and SDK.

`node scripts/bump.mjs` bumps the patch version of every plugin that's published, so not those at 0.0.0. `--dry-run` only lists them.

## License

AGPL-3.0, see [LICENSE](LICENSE), unless a package has a license of its own.

## AI Policy

Read the [AI policy](https://wraith.io/ai-policy) before you contribute.
