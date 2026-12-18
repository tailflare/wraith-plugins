#!/usr/bin/env node
// Uploads each plugin whose version isn't in wraith.io's catalog, other than 0.0.0, or the one --only names, each
// after what it depends on, with `wraith publish`, and tags each `<id>@<version>`.
//
//   node scripts/publish.mjs [--only <folder>] [--wraith <path>] [--dry-run]

import { findPlugins, folderOf, git, github, group, root, run, start, versionOf, withDependents, wraithAt } from "./plugins.mjs";

const catalog = "https://repo.wraith.io/catalog/plugins.json";
const unreleased = "0.0.0";

function parseArgs(argv) {
    const options = { only: null, wraith: "wraith", dryRun: false };
    for (let i = 0; i < argv.length; i++) {
        const a = argv[i];
        if (a === "--only") options.only = folderOf(argv[++i]);
        else if (a === "--wraith") options.wraith = wraithAt(argv[++i]);
        else if (a === "--dry-run") options.dryRun = true;
        else throw new Error(`Unknown argument ${a}`);
    }
    return options;
}

/** Each plugin's versions in the catalog, released or not, by id. */
async function catalogVersions() {
    const response = await fetch(catalog, { cache: "no-store" });
    if (!response.ok) throw new Error(`${catalog} answered ${response.status}`);
    const { plugins } = await response.json();
    return new Map(plugins.map((p) => [p.id, p.releases.map((r) => r.manifest.version)]));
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
async function main(argv) {
    const options = parseArgs(argv);
    const plugins = findPlugins();
    if (options.only && !plugins.has(options.only)) throw new Error(`No plugin in ${options.only}`);
    const versions = await catalogVersions();
    const picked = options.only ? [plugins.get(options.only)] : unpublished(plugins, versions);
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
            if (options.dryRun) continue;
            group(p.dir, () => {
                run(root, options.wraith, ["publish", p.dir]);
                tag(p);
            });
        } catch (e) {
            console.log(github ? `::error title=${p.dir}::${e.message}` : e.message);
            return 1;
        }
    }
    console.log(options.dryRun ? "That's all" : `All ${picked.length} published`);
    return 0;
}

await start(main);
