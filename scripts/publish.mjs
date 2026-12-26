#!/usr/bin/env node
// Publishes and tags each new version, after what it depends on. Never 0.0.0 or examples.
//
//   node scripts/publish.mjs [--only <folder>] [--wraith <path>] [--dry-run]

import { findPlugins, folderOf, git, github, group, isExample, root, run, start, versionOf, withDependents, wraithAt } from "./plugins.mjs";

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

/** Those other than 0.0.0 and examples, each after what it depends on. */
function releasable(plugins) {
    const all = [...plugins.values()].filter((p) => !isExample(p) && versionOf(p) !== unreleased);
    return withDependents(plugins, all.map((p) => p.dir)).filter((p) => all.includes(p));
}

/** Why `p` can't go out: a plugin here it depends on that's 0.0.0. */
function unreleasedDependency(p, plugins) {
    const byId = new Map([...plugins.values()].map((q) => [q.id, q]));
    const missing = p.depends.find((id) => byId.has(id) && versionOf(byId.get(id)) === unreleased);
    return missing && `it depends on ${missing}, which is ${unreleased}. Raise its version first`;
}

async function tag(p) {
    const name = `${p.id}@${versionOf(p)}`;
    if (git("rev-parse", "--verify", "--quiet", `refs/tags/${name}`) !== null) return;
    await run(root, "git", ["tag", name]);
    await run(root, "git", ["push", "origin", `refs/tags/${name}`]);
}

/** Publishes each in order, then tags it, stopping at the first that fails, as what's after may need it. */
async function main(argv) {
    const options = parseArgs(argv);
    const plugins = findPlugins();
    if (options.only && !plugins.has(options.only)) throw new Error(`No plugin in ${options.only}`);
    if (options.only && isExample(plugins.get(options.only))) throw new Error(`${options.only} is an example, which isn't published`);
    const picked = options.only ? [plugins.get(options.only)] : releasable(plugins);
    console.log(`Publishing ${picked.map((p) => `${p.id} ${versionOf(p)}`).join(", ")}`);
    for (const p of picked) {
        try {
            const missing = unreleasedDependency(p, plugins);
            if (missing) throw new Error(`${p.id} ${versionOf(p)} can't go out: ${missing}`);
            if (options.dryRun) continue;
            await group(p.dir, async () => {
                await run(root, options.wraith, ["publish", "--oidc", p.dir]);
                await tag(p);
            });
        } catch (e) {
            console.log(github ? `::error title=${p.dir}::${e.message}` : e.message);
            return 1;
        }
    }
    console.log(options.dryRun ? "That's all" : "All done");
    return 0;
}

await start(main);
