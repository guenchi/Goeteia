// A malformed glTF or GLB is refused in gltf's name, never a trap, and the
// two targets agree on it (ledger R98, batch M55b): the sample of
// test/mutation-sample-gltf.tsv, decoded by tools/mutate.mjs --sample,
// each mutation alone in its own process.
//
// The sample (main's): the first and the last mutation of every stack
// signature a trap had on 57868e4, per target (the code line's table of
// signatures: 26 of them, 14 on wasm and 12 on JS), and the first and the
// last refusal that named no decoder -- the vector string->json raises,
// read as #f -- or named quotient on JS.  35 mutations.
//
// Asserted, per target: the whole sample decoded, none trapped or timed
// out, every refusal naming gltf.  Then mutation by mutation: wasm and JS
// both decode it or both refuse it (on 57868e4, 224 mutations trapped on
// wasm that JS refused).
//
// ON THE TREE BEFORE THE CHANGE every trap mutation of the sample traps
// on its target, and the refusals name #f or quotient.

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('..', import.meta.url));
const sampleFile = path.join(root, 'test', 'mutation-sample-gltf.tsv');
const out = fs.mkdtempSync(path.join(os.tmpdir(), 'goeteia-gltf-sample-'));
process.on('exit', () => fs.rmSync(out, { recursive: true, force: true }));

const sample = fs.readFileSync(sampleFile, 'utf8').split('\n')
    .filter(l => l && !l.startsWith('#')).map(l => l.split('\t'));

const env = { ...process.env };
delete env.NODE_TEST_CONTEXT;
const r = spawnSync(process.execPath,
                    [path.join(root, 'tools', 'mutate.mjs'), '--sample', sampleFile,
                     '--out', out, '--timeout', '30', '--jobs', '4'],
                    { env, encoding: 'utf8', timeout: 1800000 });
assert.equal(r.status, 0, `the harness itself failed: ${(r.stderr || '').slice(-600)}`);
const summary = JSON.parse(fs.readFileSync(path.join(out, 'summary.json'), 'utf8'));

const failures = [];
for (const t of ['wasm', 'js']) {
    const e = summary.find(x => x.driver === 'gltf' && x.target === t);
    const v = e && e.fixtures['glb-quad'];
    if (!v) { failures.push(`gltf ${t}: not in the harness's summary`); continue; }
    if (v.mutations !== sample.length)
        failures.push(`gltf ${t}: decoded ${v.mutations} of the sample's ${sample.length}`);
    if (v.trapped !== 0)
        failures.push(`gltf ${t}: ${v.trapped} trapped -- ${JSON.stringify(v.traps)}`);
    for (const who of Object.keys(v.refusedBy || {}))
        if (who !== 'gltf') failures.push(`gltf ${t}: ${v.refusedBy[who]} refusals name ${who}`);
}

// mutation by mutation: the same outcome on both targets
const outcome = {};
for (const t of ['wasm', 'js']) {
    const f = path.join(out, `gltf-${t}.tsv`);
    if (!fs.existsSync(f)) { failures.push(`gltf ${t}: no per-mutation table`); continue; }
    for (const l of fs.readFileSync(f, 'utf8').split('\n')) {
        const c = l.split('\t');
        if (c.length < 6) continue;
        const k = c.slice(1, 5).join(' ');
        (outcome[k] ||= {})[t] = c[5];
    }
}
for (const [k, o] of Object.entries(outcome))
    if (o.wasm !== o.js) failures.push(`[${k}]: ${o.wasm} on wasm, ${o.js} on JS`);

if (failures.length) {
    console.error(`FAIL ${failures.length}:`);
    for (const f of failures) console.error('  ' + f);
    process.exit(1);
}
console.log(`ok ${sample.length} gltf mutations on both targets, none trapped, the targets agree`);
