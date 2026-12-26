// What build.mjs and publish.mjs share: finding plugins, ordering them and running commands.

import { spawn, spawnSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const root = join(dirname(fileURLToPath(import.meta.url)), "..");
export const github = !!process.env.GITHUB_ACTIONS;
const groups = ["libraries", "games", "engines", "tools", "examples"];

/** The wraith.exe `path` names: a Wraith checkout's dev build, or an exe. */
export function wraithAt(path) {
    if (!path) throw new Error("--wraith needs a Wraith checkout or an exe");
    const full = resolve(path);
    const exe = statSync(full, { throwIfNoEntry: false })?.isDirectory() ? join(full, "zig-out", "bin", "wraith.exe") : full;
    if (!existsSync(exe)) throw new Error(`${exe} isn't there. Build Wraith first`);
    return exe;
}

/** A plugin's folder as typed, like `games\granblue-relink\`, as `findPlugins` keys it. */
export function folderOf(text) {
    return text?.replaceAll("\\", "/").replace(/\/$/, "") || null;
}

export function git(...args) {
    const r = spawnSync("git", args, { cwd: root, encoding: "utf8" });
    return r.status === 0 ? r.stdout : null;
}

/** Its output goes in `out`, a list, or is shown as it comes. */
export function run(cwd, command, args, out = null) {
    const line = `> ${command} ${args.join(" ")}\n`;
    if (out) out.push(line);
    else process.stdout.write(line);
    return new Promise((done, fail) => {
        const child = spawn(command, args, { cwd, stdio: out ? ["ignore", "pipe", "pipe"] : "inherit" });
        if (out) for (const s of [child.stdout, child.stderr]) s.on("data", (d) => out.push(d));
        child.on("error", (e) => fail(new Error(`${command}: ${e.message}`)));
        child.on("close", (code) => (code === 0 ? done() : fail(new Error(`${command} ${args.join(" ")} exited with ${code}`))));
    });
}

/** The ids in plugin.skry's `depends`, and in its games' `Depends`. */
function dependsOf(text) {
    const byGame = [...text.matchAll(/\bDepends\(([^)]*)\)/g)].flatMap((m) => [...m[1].matchAll(/"([^"@]+)/g)].map((x) => x[1]));
    return [...new Set([...always(text), ...byGame])];
}

function always(text) {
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

/** What `plugin.skry` says: its namespace, its id and its version. */
function manifestOf(text) {
    const name = text.match(/^\s*namespace\s+([\w.]+)\s*;/m)?.[1];
    if (!name) throw new Error("plugin.skry has no namespace");
    const own = text.replace(/\bdepends\s*:\s*\{[\s\S]*?\}\s*\}/, "");
    const id = own.match(/\bid\s*:\s*"([^"]+)"/)?.[1];
    if (!id) throw new Error("plugin.skry has no id");
    const version = own.match(/\bversion\s*:\s*"([^"]+)"/)?.[1];
    if (!version) throw new Error("plugin.skry has no version");
    return { name, id, version };
}

/** Every plugin by folder, like `games/granblue-relink`. */
export function findPlugins() {
    const plugins = new Map();
    const ids = new Map();
    const walk = (rel) => {
        const path = join(root, rel);
        if (existsSync(join(path, "plugin.skry"))) {
            const text = readFileSync(join(path, "plugin.skry"), "utf8");
            const { id, version } = manifestOf(text);
            if (ids.has(id)) throw new Error(`${rel} and ${ids.get(id)} are both ${id}`);
            ids.set(id, rel);
            plugins.set(rel, { dir: rel, path, id, version, depends: dependsOf(text) });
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

/** `picked` and what depends on it, each after what it depends on. */
export function withDependents(plugins, picked) {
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

/** One of examples/, built and packed but never published. */
export function isExample(p) {
    return p.dir.startsWith("examples/");
}

export function versionOf(p) {
    return p.version;
}

/** Runs `body` with its output under `name`, folded on GitHub. */
export async function group(name, body) {
    if (github) console.log(`::group::${name}`);
    else console.log(`\n== ${name}`);
    try {
        await body();
    } finally {
        if (github) console.log("::endgroup::");
    }
}

/** Runs `main` with the command line, exiting with what it returns. */
export async function start(main) {
    try {
        process.exitCode = await main(process.argv.slice(2));
    } catch (e) {
        console.error(e.message);
        process.exitCode = 1;
    }
}
