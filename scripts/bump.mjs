#!/usr/bin/env node
// Bumps every plugin's patch version, like 0.0.16 to 0.0.17. Those at 0.0.0 aren't published, so they stay.
//
//   node scripts/bump.mjs [--dry-run]

import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { findPlugins, start } from "./plugins.mjs";

await start((argv) => {
    const unknown = argv.find((a) => a !== "--dry-run");
    if (unknown) throw new Error(`Unknown argument ${unknown}`);
    const dryRun = argv.length > 0;

    const changes = [...findPlugins().values()].filter((p) => p.version !== "0.0.0").map((p) => {
        const path = join(p.path, "plugin.skry");
        const text = readFileSync(path, "utf8");
        const [, major, minor, patch] = p.version.match(/^(\d+)\.(\d+)\.(\d+)$/) ?? [];
        const next = `${major}.${minor}.${Number(patch) + 1}`;
        // The plugin's own, at the start of a line
        const bumped = text.replace(/^(\s*version\s*:\s*")([^"]+)(")/m, (line, a, was, b) => (was === p.version ? a + next + b : line));
        if (patch === undefined || bumped === text) throw new Error(`${p.dir}'s version, ${p.version}, isn't like 1.2.3 on a line of its own`);
        return { p, path, next, bumped };
    });
    // Only once all of them can be
    for (const { p, path, next, bumped } of changes) {
        console.log(`${p.dir}: ${p.version} -> ${next}`);
        if (!dryRun) writeFileSync(path, bumped);
    }
    console.log(`${changes.length} plugins ${dryRun ? "would be" : "were"} bumped`);
    return 0;
});
