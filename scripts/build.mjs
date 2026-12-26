#!/usr/bin/env node
// Builds every plugin, several at once and each after what it depends on, as debug builds unless told otherwise.
//
//   node scripts/build.mjs [--optimize debug|fast] [--since <git ref>] [--only <folder>] [--wraith <path>] [--simulate]
//                          [--dry-run]
//
// --simulate then runs `wraith publish --simulate` on each example, as CI does, which packs it and uploads nothing.
// --since builds only the plugins changed since that ref, and those that depend on them. Everything builds if the ref
// isn't there, or a change is outside the plugins, like to these scripts. `wraith` and `zig` come from PATH, or `wraith`
// from --wraith: a Wraith checkout, whose zig-out/bin/wraith.exe and its SDK are used, or an exe.

import { existsSync, readdirSync } from "node:fs";
import { availableParallelism } from "node:os";
import { join } from "node:path";
import { findPlugins, folderOf, git, github, group, isExample, root, run, start, withDependents, wraithAt } from "./plugins.mjs";

function parseArgs(argv) {
    const options = { optimize: "debug", since: null, only: null, wraith: "wraith", simulate: false, dryRun: false };
    for (let i = 0; i < argv.length; i++) {
        const a = argv[i];
        if (a === "--optimize") options.optimize = argv[++i];
        else if (a === "--since") options.since = argv[++i] || null;
        else if (a === "--only") options.only = folderOf(argv[++i]);
        else if (a === "--wraith") options.wraith = wraithAt(argv[++i]);
        else if (a === "--simulate") options.simulate = true;
        else if (a === "--dry-run") options.dryRun = true;
        else throw new Error(`Unknown argument ${a}`);
    }
    if (options.optimize !== "debug" && options.optimize !== "fast") throw new Error(`--optimize is debug or fast, not ${options.optimize}`);
    return options;
}

/** Null if there's nothing to diff against. */
function usableBase(base) {
    // A new branch's push has no before
    if (!base || /^0+$/.test(base)) return null;
    if (git("rev-parse", "--verify", "--quiet", `${base}^{commit}`) === null) {
        console.log(`Can't find ${base}, so building everything`);
        return null;
    }
    return base;
}

/** Changed plugin folders, or null for all of them. */
function changedPlugins(base, plugins) {
    const diff = git("diff", "--name-only", `${base}...HEAD`);
    if (diff === null) return null;
    const changed = new Set();
    for (const file of diff.split("\n").filter(Boolean)) {
        const dir = [...plugins.keys()].find((d) => file.startsWith(`${d}/`));
        if (dir) changed.add(dir);
        // Shared files like these scripts or the workflows can break any of them
        else if (file.startsWith("scripts/") || file.startsWith(".github/")) return null;
    }
    return changed;
}

async function main(argv) {
    const options = parseArgs(argv);
    const plugins = findPlugins();
    if (options.only && !plugins.has(options.only)) throw new Error(`No plugin in ${options.only}`);
    const base = usableBase(options.since);
    const changed = options.only ? new Set([options.only]) : base ? changedPlugins(base, plugins) : null;
    const picked = withDependents(plugins, changed ?? plugins.keys());
    if (picked.length === 0) {
        console.log("No plugins changed");
        return 0;
    }
    console.log(`Building ${picked.map((p) => p.dir).join(", ")}${options.optimize === "debug" ? ", for debugging" : ""}`);
    if (options.dryRun) return 0;

    const failed = [];
    const buildAndShow = async (p) => {
        const began = Date.now();
        const out = [];
        const error = await build(p, options, out).then(() => null, (e) => e);
        if (error) failed.push(p.dir);
        await group(`${p.dir}, ${Math.round((Date.now() - began) / 1000)}s`, () => {
            for (const part of out) process.stdout.write(part);
            if (error) console.log(github ? `::error title=${p.dir}::${error.message}` : error.message);
        });
    };
    await inOrder(picked, buildAndShow);
    if (failed.length) {
        console.error(`Failed: ${failed.join(", ")}`);
        return 1;
    }
    console.log(`All ${picked.length} built`);
    return 0;
}

async function build(p, options, out) {
    // One with only scripts has no Zig
    if (existsSync(join(p.path, "build.zig"))) await run(p.path, "zig", ["fmt", "--check", "build.zig", "build.zig.zon", "src"], out);
    if (existsSync(join(p.path, "Cargo.toml"))) await run(p.path, "rustfmt", ["--check", "--edition", "2024", "src/lib.rs"], out);
    for (const crate of cratesIn(p.path)) {
        await run(crate, "cargo", ["fmt", "--check"], out);
        await run(crate, "cargo", ["test"], out);
    }
    await run(root, options.wraith, ["build", p.dir, ...(options.optimize === "debug" ? ["--debug"] : [])], out);
    if (options.simulate && isExample(p)) await run(root, options.wraith, ["publish", "--simulate", p.dir], out);
}

/** Does `body` for each plugin once it's done for those it depends on. Few at once, as each build uses several cores. */
async function inOrder(plugins, body) {
    const waiting = new Set(plugins);
    const active = new Map();
    const most = Math.max(2, Math.floor(availableParallelism() / 4));
    while (waiting.size || active.size) {
        const unfinished = new Set([...waiting, ...active.keys()].map((p) => p.id));
        for (const p of waiting) {
            if (active.size >= most) break;
            if (p.depends.some((id) => id !== p.id && unfinished.has(id))) continue;
            waiting.delete(p);
            active.set(p, body(p).then(() => active.delete(p)));
        }
        if (!active.size) throw new Error(`These depend on each other: ${[...waiting].map((p) => p.dir).join(", ")}`);
        await Promise.race(active.values());
    }
}

/** Crates of its own in a plugin's folder, which are tested apart from it. */
function cratesIn(path) {
    const folders = readdirSync(path, { withFileTypes: true }).filter((f) => f.isDirectory() && !f.name.startsWith("."));
    return folders.map((f) => join(path, f.name)).filter((f) => existsSync(join(f, "Cargo.toml")));
}

await start(main);
