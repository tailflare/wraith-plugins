#!/usr/bin/env node
// Builds the plugins that changed, and those that depend on them. A plugin is a folder with a skry.json and a
// plugin.skry, under libraries/, games/ or engines/.
//
//   node scripts/ci.mjs [--base <git ref>] [--all] [--only <folder>] [--dry-run]
//   node scripts/ci.mjs --publish [--only <folder>] [--dry-run]
//
// Without --base, or if the ref isn't there, everything builds. So does a change outside the plugins, like to
// this script. With --publish, `wraith publish` uploads each plugin whose version isn't in wraith.io's catalog, other
// than 0.0.0, or the one --only names, each after what it depends on, and tags each `<id>@<version>`. `wraith` and
// `zig` come from PATH.

import { spawnSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const github = !!process.env.GITHUB_ACTIONS;
const groups = ["libraries", "games", "engines"];
const catalog = "https://repo.wraith.io/catalog/plugins.json";
const unreleased = "0.0.0";

function parseArgs(argv) {
    const options = { base: null, all: false, only: null, dryRun: false, publish: false };
    for (let i = 0; i < argv.length; i++) {
        const a = argv[i];
        if (a === "--base") options.base = argv[++i] || null;
        else if (a === "--all") options.all = true;
        else if (a === "--only") options.only = argv[++i]?.replaceAll("\\", "/").replace(/\/$/, "") || null;
        else if (a === "--dry-run") options.dryRun = true;
        else if (a === "--publish") options.publish = true;
        else throw new Error(`Unknown argument ${a}`);
    }
    return options;
}

function git(...args) {
    const r = spawnSync("git", args, { cwd: root, encoding: "utf8" });
    return r.status === 0 ? r.stdout : null;
}

function run(cwd, command, args) {
    console.log(`> ${command} ${args.join(" ")}`);
    const r = spawnSync(command, args, { cwd, stdio: "inherit" });
    if (r.error) throw new Error(`${command}: ${r.error.message}`);
    if (r.status !== 0) throw new Error(`${command} ${args.join(" ")} exited with ${r.status}`);
}

/** The ids in plugin.skry's `depends`. */
function dependsOf(text) {
    const at = text.search(/\bdepends\s*:\s*\{/);
    if (at < 0) return [];
    let depth = 0;
    let end = text.indexOf("{", at);
    for (; end < text.length; end++) {
        if (text[end] === "{") depth++;
        else if (text[end] === "}" && --depth === 0) break;
    }
    return [...text.slice(at, end).matchAll(/\bid\s*:\s*"([^"]+)"/g)].map((m) => m[1]);
}

/** Every plugin by folder, like `games/granblue-relink`. */
function findPlugins() {
    const plugins = new Map();
    const ids = new Map();
    const walk = (rel) => {
        const path = join(root, rel);
        if (existsSync(join(path, "skry.json")) && existsSync(join(path, "plugin.skry"))) {
            const id = JSON.parse(readFileSync(join(path, "skry.json"), "utf8")).name.toLowerCase();
            if (ids.has(id)) throw new Error(`${rel} and ${ids.get(id)} are both ${id}`);
            ids.set(id, rel);
            plugins.set(rel, { dir: rel, path, id, depends: dependsOf(readFileSync(join(path, "plugin.skry"), "utf8")) });
            return;
        }
        for (const name of readdirSync(path).sort()) {
            if (name.startsWith(".") || name === "src" || name === "dist" || name === "zig-out") continue;
            if (statSync(join(path, name)).isDirectory()) walk(`${rel}/${name}`);
        }
    };
    for (const g of groups) if (existsSync(join(root, g))) walk(g);
    return plugins;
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
        // Shared files like this script or the workflows can break any of them
        else if (file.startsWith("scripts/") || file.startsWith(".github/")) return null;
    }
    return changed;
}

/** `picked` and what depends on it, each after what it depends on. */
function withDependents(plugins, picked) {
    const byId = new Map([...plugins.values()].map((p) => [p.id, p]));
    const all = new Set(picked);
    for (let grew = true; grew; ) {
        grew = false;
        for (const p of plugins.values()) {
            if (all.has(p.dir) || !p.depends.some((id) => byId.has(id) && all.has(byId.get(id).dir))) continue;
            all.add(p.dir);
            grew = true;
        }
    }
    const ordered = [];
    const visit = (p) => {
        if (ordered.includes(p)) return;
        for (const id of p.depends) if (byId.has(id) && all.has(byId.get(id).dir)) visit(byId.get(id));
        ordered.push(p);
    };
    for (const p of plugins.values()) if (all.has(p.dir)) visit(p);
    return ordered;
}

/** Each plugin's versions in the catalog, released or not, by id. */
async function catalogVersions() {
    const response = await fetch(catalog, { cache: "no-store" });
    if (!response.ok) throw new Error(`${catalog} answered ${response.status}`);
    const { plugins } = await response.json();
    return new Map(plugins.map((p) => [p.id, p.releases.map((r) => r.manifest.version)]));
}

function versionOf(p) {
    return JSON.parse(readFileSync(join(p.path, "skry.json"), "utf8")).version;
}

/** Those whose version the catalog doesn't have, other than 0.0.0, each after what it depends on. */
function unpublished(plugins, versions) {
    const all = [...plugins.values()].filter((p) => versionOf(p) !== unreleased && !versions.get(p.id)?.includes(versionOf(p)));
    return withDependents(plugins, all.map((p) => p.dir)).filter((p) => all.includes(p));
}

/** Why `p` can't go out yet: a plugin here it depends on that isn't in the catalog or going out first. */
function missingDependency(p, plugins, versions, going) {
    const byId = new Map([...plugins.values()].map((q) => [q.id, q]));
    const missing = p.depends.find((id) => byId.has(id) && !versions.get(id)?.length && !going.has(id));
    return missing && `it depends on ${missing}, which isn't on wraith.io. Raise ${missing}'s version from ${unreleased} first`;
}

function tag(p) {
    const name = `${p.id}@${versionOf(p)}`;
    if (git("rev-parse", "--verify", "--quiet", `refs/tags/${name}`) !== null) return;
    run(root, "git", ["tag", name]);
    run(root, "git", ["push", "origin", `refs/tags/${name}`]);
}

/** Uploads each in order, then tags it, stopping at the first that fails, as what's after may need it. */
async function publish(plugins, only, dryRun) {
    const versions = await catalogVersions();
    const picked = only ? [plugins.get(only)] : unpublished(plugins, versions);
    if (picked.length === 0) {
        console.log("wraith.io has every version");
        return 0;
    }
    console.log(`Publishing ${picked.map((p) => `${p.id} ${versionOf(p)}`).join(", ")}`);
    const going = new Set();
    for (const p of picked) {
        try {
            const missing = missingDependency(p, plugins, versions, going);
            if (missing) throw new Error(`${p.id} ${versionOf(p)} can't go out: ${missing}`);
            going.add(p.id);
            if (dryRun) continue;
            group(p.dir, () => {
                run(root, "wraith", ["publish", p.dir]);
                tag(p);
            });
        } catch (e) {
            console.log(github ? `::error title=${p.dir}::${e.message}` : e.message);
            return 1;
        }
    }
    console.log(dryRun ? "That's all" : `All ${picked.length} published`);
    return 0;
}

function group(name, body) {
    if (github) console.log(`::group::${name}`);
    else console.log(`\n== ${name}`);
    try {
        body();
    } finally {
        if (github) console.log("::endgroup::");
    }
}

async function main(argv) {
    const options = parseArgs(argv);
    const plugins = findPlugins();
    if (options.only && !plugins.has(options.only)) throw new Error(`No plugin in ${options.only}`);
    if (options.publish) return publish(plugins, options.only, options.dryRun);
    const base = usableBase(options.base);
    const changed = options.only ? new Set([options.only]) : options.all || !base ? null : changedPlugins(base, plugins);
    const picked = changed ? withDependents(plugins, changed) : withDependents(plugins, plugins.keys());
    if (picked.length === 0) {
        console.log("No plugins changed");
        return 0;
    }
    console.log(`Building ${picked.map((p) => p.dir).join(", ")}`);
    if (options.dryRun) return 0;

    const failed = [];
    for (const p of picked) {
        group(p.dir, () => {
            try {
                run(p.path, "zig", ["fmt", "--check", "build.zig", "build.zig.zon", "src"]);
                run(root, "wraith", ["build", p.dir]);
            } catch (e) {
                failed.push(p.dir);
                console.log(github ? `::error title=${p.dir}::${e.message}` : e.message);
            }
        });
    }
    if (failed.length) {
        console.error(`Failed: ${failed.join(", ")}`);
        return 1;
    }
    console.log(`All ${picked.length} built`);
    return 0;
}

try {
    process.exitCode = await main(process.argv.slice(2));
} catch (e) {
    console.error(e.message);
    process.exitCode = 1;
}
