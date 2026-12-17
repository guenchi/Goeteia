// M56 step 2 (it recovers the cost M50 accepted in its amendment 5): the
// decoders' hot loops are back on the machine path.  This cell reads the
// wasm of a program that imports the five decoder libraries, through
// test/lib/wasm-walk.mjs, and pins, for each function step 2 rewrites,
// the generic bitwise calls left in its code.
//
// A bitwise form that is not a typed tree compiles to bitwise2's inline
// test, whose slow path passes its two operands as `local.get ta;
// local.get tb' to $band2, $bior2, $bxor2, $shl2 or $shr2: the walker
// counts those calls, here called sites.  A masked leaf of a typed tree
// calls $band2 on its slow branch too, but with a literal mask
// (`local.get; i32.const; ref.i31'), and is not counted.  A function's
// code is the function and the functions without a name that only it
// refers to: the lambda a $blk- writer returns, and that lambda's own.
// $unzig is inlined into $mo-deltas, so its sites are counted there.
//
// The expected lists are the sites read on the dispatch base, 6c399c8,
// less the ones the approved proposal types
// (archive/goeteia-m56-2026-11-15/step1/PROPOSAL.md with amendments 1
// and 2; site numbers are step 0's):
//   $crc         5 -> 0  sites 6-8, and the two final xors, which become
//                        typed once hi and lo are slots
//   $hb          1 -> 0  site 1
//   $rble        4 -> 1  sites 2-4; 5, a shift by a variable count, stays
//   $rd          6 -> 2  sites 75-78; 79 and 80 stay
//   $unq        12 -> 7  sites 63-65, and 60-61 with the masked pb
//   $interp      6 -> 2  sites 69-72; 73 and 74 stay
//   $br-peek     2 -> 0  sites 8-9
//   $br-drop!    1 -> 0  site 10
//   $blk-rgba!   8 -> 7  site 34; $x5's sites stay
//   $blk-etc1!   6 -> 0  sites 38-43
//   $blk-bc1!   12 -> 10 sites 54-55; $x5's and p565's stay
//   $mo-deltas  10 -> 6  $unzig's two copies, sites 13-16
//   $mo-group    3 -> 0  sites 3-5
// What stays is for M59 (shifts by a variable count, arithmetic, the let
// around an inlined helper) or cold.  A red that names only MISSING sites
// means a function lost more than the ruling expects: if the change is
// meant, re-pin it.  A red that names an EXTRA site means a site the
// ruling types is still there, or a new one appeared.
//
// ON THE TREE BEFORE THE CHANGE (6c399c8) every row but the walker's
// reads red, each function holding its base count above.  The walker's
// row reads red with the walker before its array instructions were
// corrected: 472 of 477 bodies.
//
// M61 (archive/goeteia-m61-2026-12-17.md) adds a second list: the
// mask-path tests left in each function's code (wasm-walk's maskTests).
// A masked leaf of a typed tree whose operand is not typed tests that
// operand at run time -- an i31 with its low bit clear -- before it
// unwraps it, and M59 measured those tests as the decoders' remaining
// cost on wasm.  The counts are the approved proposal's
// (archive/goeteia-m61-2026-12-17/step1/PROPOSAL.md with amendments 1
// and 2), the base 26ed724 in brackets:
//   $out-copy!, $out-fill!  0  new; $out-u8! [1] is gone
//   $rd             2 [3]   the cursor read once
//   $unq            3 [4]   b's update written in the self-call
//   $interp         4 [4]   not edited (amendment 1)
//   uastc-decode!   0 [4]   bytes stored unmasked
//   $blk-rgba!      3 [4]   the row's selectors carried in a slot
//   $blk-etc1!      4 [8]   a row at a time, its two tables gone
//   $blk-bc1!       3 [7]   the map read without a test (amendment 2)
//   $mo-group       2 [3]   each fixed byte read once into a register
// and at their base counts $crc 3, $hb 1, $rble 3, $br-peek 2,
// $br-drop! 2 and $mo-deltas 11.  A count above the list's is EXTRA: a
// test the ruling removes is back, or a new one appeared.  A count below
// it is MISSING: a test the ruling leaves is gone, as a compiler change
// that types more operands would do; if that is meant, re-pin it.
//
// ON THE BASE (26ed724's libraries) every edited row reads EXTRA, and
// $out-copy! and $out-fill! are not in the product.  UNDER THE MUTANT
// that drops compile-and-operand's test (M59 step 1b's mutB), every row
// with a count above 0 reads MISSING: the walker counts that test and
// nothing else.
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { readModule } from './lib/wasm-walk.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'goeteia-hot-'));
let m;
try {
    const src = path.join(dir, 'decoders.ss'), out = path.join(dir, 'decoders.wasm');
    // Every exported decoder is referred to, so that the functions below
    // are in the product under their library names (gfx/zstd:$rble ...).
    fs.writeFileSync(src, [
        '(import (rnrs) (gfx zstd) (gfx ktx) (gfx uastc) (gfx image) (gfx meshopt))',
        '(define decoders',
        '  (list zstd-decode! zstd-frame-size',
        '        ktx-parse ktx-transcode! ktx-transcode-bytes ktx-uastc-level!',
        '        uastc-block! uastc-decode!',
        '        png-decode! inflate! zlib-inflate! crc32',
        '        meshopt-vertex! meshopt-index! meshopt-index-sequence!))',
        '(display (length decoders))',
        ''].join('\n'));
    execFileSync(path.join(root, 'bin/goeteiac'), [src, out], { cwd: root, stdio: 'ignore' });
    m = readModule(fs.readFileSync(out));
} finally {
    fs.rmSync(dir, { recursive: true, force: true });
}

const EXPECT = {
    'gfx/image:$crc': [],
    'gfx/zstd:$hb': [],
    'gfx/zstd:$rble': ['$shl2'],
    'gfx/uastc:$rd': ['$bior2', '$shl2'],
    'gfx/uastc:$unq': ['$bior2', '$bior2', '$bxor2', '$shl2', '$shr2', '$shr2', '$shr2'],
    'gfx/uastc:$interp': ['$shr2', '$shr2'],
    'gfx/ktx:$br-peek': [],
    'gfx/ktx:$br-drop!': [],
    'gfx/ktx:$blk-rgba!': ['$bior2', '$bior2', '$bior2', '$shl2', '$shl2', '$shl2', '$shr2'],
    'gfx/ktx:$blk-etc1!': [],
    'gfx/ktx:$blk-bc1!': ['$bior2', '$bior2', '$bior2', '$shl2', '$shl2', '$shl2',
                          '$shr2', '$shr2', '$shr2', '$shr2'],
    'gfx/meshopt:$mo-deltas': ['$bxor2', '$bxor2', '$bxor2', '$bxor2', '$shr2', '$shr2'],
    'gfx/meshopt:$mo-group': [],
};

// The multiset difference a - b, sorted.
const less = (a, b) => {
    const left = [...b], out = [];
    for (const x of a) { const k = left.indexOf(x); if (k < 0) out.push(x); else left.splice(k, 1); }
    return out.sort();
};

test('the walker consumes every function body exactly', () => {
    const [clean, total] = m.walkClean();
    assert.equal(clean, total, `walker desynced on ${total - clean} of ${total} bodies`);
});

for (const [name, want] of Object.entries(EXPECT)) {
    test(`${name} keeps only the sites the ruling leaves`, () => {
        const r = m.sites(name);
        assert.ok(r, `${name} is not in the product`);
        assert.ok(r.clean, `${name}: the walker desynced in its code`);
        const got = r.sites, extra = less(got, want), missing = less(want, got);
        assert.ok(extra.length === 0 && missing.length === 0,
                  `${name}: ${got.length} sites ${JSON.stringify(got)}, want ${want.length}`
                  + (extra.length ? `; EXTRA ${JSON.stringify(extra)}` : '')
                  + (missing.length ? `; MISSING ${JSON.stringify(missing)}` : ''));
    });
}

const MASK = {
    'gfx/image:$crc': 3,
    'gfx/zstd:$hb': 1,
    'gfx/zstd:$rble': 3,
    'gfx/zstd:$out-copy!': 0,
    'gfx/zstd:$out-fill!': 0,
    'gfx/uastc:$rd': 2,
    'gfx/uastc:$unq': 3,
    'gfx/uastc:$interp': 4,
    'uastc-decode!': 0,
    'gfx/ktx:$br-peek': 2,
    'gfx/ktx:$br-drop!': 2,
    'gfx/ktx:$blk-rgba!': 3,
    'gfx/ktx:$blk-etc1!': 4,
    'gfx/ktx:$blk-bc1!': 3,
    'gfx/meshopt:$mo-deltas': 11,
    'gfx/meshopt:$mo-group': 2,
};

for (const [name, want] of Object.entries(MASK)) {
    test(`${name} keeps only the mask-path tests the ruling leaves`, () => {
        const r = m.maskTests(name);
        assert.ok(r, `${name} is not in the product`);
        assert.ok(r.clean, `${name}: the walker desynced in its code`);
        assert.ok(r.count === want,
                  `${name}: ${r.count} mask-path tests, want ${want}`
                  + (r.count > want ? '; EXTRA' : r.count < want ? '; MISSING' : ''));
    });
}
