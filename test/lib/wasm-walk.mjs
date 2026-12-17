// A walker over the wasm this compiler emits: sections, the name section,
// function bodies, and every instruction with its immediates skipped.
// It exists so a product cell can ask a STRUCTURAL question of one named
// function -- how many raw f64 locals, how many times it boxes -- instead
// of searching bytes, where an immediate can look like an opcode and a
// boxed path still contains the arithmetic (design §5.2).
//
// Its own known answer is walkClean(): every body in the module must be
// consumed exactly and end on `end'.  A wrong immediate table desyncs on
// some function and fails that.  On the module the product cells use it
// is 145 of 145.
//
// That answer is only as wide as the module it is asked of.  Until M56
// step 2 the table gave array.new_fixed one immediate and array.get,
// array.get_u, array.set and array.len two, against the final binary
// format (two, one, one, one, none).  The C02 modules happened not to
// expose it, but the decoders do: on a program importing them (6c399c8),
// 472 of 477 bodies were clean, $br-drop! among the five that were not.
// With the table below the same program reads 477 of 477, and the five
// cells that use this walker read as before.
export function readModule(bytes) {
    const u8 = new Uint8Array(bytes);
    let p = 8;
const leb = () => { let r = 0, s = 0, x; do { x = u8[p++]; r |= (x & 127) << s; s += 7; } while (x & 128); return r >>> 0; };
    const sleb = () => { let r = 0, s = 0, x; do { x = u8[p++]; r |= (x & 127) << s; s += 7; } while (x & 128); return r; };
    const str = () => { const n = leb(); const t = new TextDecoder().decode(u8.subarray(p, p + n)); p += n; return t; };
    let names = new Map(), bodies = [], nImports = 0;
    while (p < u8.length) {
        const id = u8[p++], len = leb(), end = p + len;
        if (id === 2) { const n = leb(); for (let i = 0; i < n; i++) { str(); str(); const k = u8[p++]; if (k === 0) { leb(); nImports++; } else if (k === 1) { p++; const f = leb(); if (f & 1) leb(); } else if (k === 2) { const f = u8[p++]; leb(); if (f & 1) leb(); } else { p++; p++; } } p = end; }
        else if (id === 10) { const n = leb(); for (let i = 0; i < n; i++) { const sz = leb(); bodies.push([p, p + sz]); p += sz; } p = end; }
        else if (id === 0) { const nm = str(); if (nm === 'name') { while (p < end) { const sub = u8[p++], slen = leb(), send = p + slen; if (sub === 1) { const n = leb(); for (let i = 0; i < n; i++) { const idx = leb(); names.set(idx, str()); } } p = send; } } p = end; }
        else p = end;
    }
    // --- immediates ---
    function blocktype() { const b = u8[p]; if (b === 0x40 || (b >= 0x6a && b <= 0x7f)) { p++; return; } if (b === 0x63 || b === 0x64) { p++; leb(); return; } sleb(); }
    function heaptype() { const b = u8[p]; if (b >= 0x69 && b <= 0x7f) { p++; return; } sleb(); }
    function walk(start, end) {
        p = start; const ngroups = leb(); const locals = [];
        for (let i = 0; i < ngroups; i++) { const n = leb(); const t = u8[p++]; if (t === 0x63 || t === 0x64) heaptype(); locals.push([n, t]); }
        // ops counts opcodes as it always has (a prefixed one twice, its
        // prefix and its whole code); insns holds one entry per
        // instruction, [whole opcode, function index or -1], the index
        // being the target of a call, a return_call or a ref.func.
        const ops = [], insns = []; let last = -1;
        while (p < end) {
            const op = u8[p++]; last = op; ops.push(op);
            const ins = [op, -1]; insns.push(ins);
            if (op === 0x02 || op === 0x03 || op === 0x04) blocktype();
            else if (op === 0x0c || op === 0x0d) leb();
            else if (op === 0x0e) { const n = leb(); for (let i = 0; i <= n; i++) leb(); }
            else if (op === 0x10 || op === 0x12) ins[1] = leb();
            else if (op === 0x11 || op === 0x13) { leb(); leb(); }
            else if (op === 0x14 || op === 0x15) leb();
            else if (op === 0x1c) { const n = leb(); for (let i = 0; i < n; i++) p++; }
            else if (op >= 0x20 && op <= 0x24) leb();
            else if (op >= 0x28 && op <= 0x3e) { leb(); leb(); }
            else if (op === 0x3f || op === 0x40) p++;
            else if (op === 0x41) sleb();
            else if (op === 0x42) sleb();
            else if (op === 0x43) p += 4;
            else if (op === 0x44) p += 8;
            else if (op === 0xd0) heaptype();
            else if (op === 0xd2) ins[1] = leb();
            else if (op === 0xd5 || op === 0xd6) leb();
            else if (op === 0xfb) {
                // The GC instructions, numbered as in the final binary format:
                // struct.new and struct.new_default x (0-1); struct.get, get_s,
                // get_u and set x i (2-5); array.new and array.new_default x
                // (6-7); array.new_fixed x n, array.new_data x d and
                // array.new_elem x e (8-10); array.get, get_s, get_u and set x
                // (11-14); array.len (15); array.fill x (16); array.copy x y,
                // array.init_data x d and array.init_elem x e (17-19); ref.test
                // and ref.cast, each with and without null (20-23); br_on_cast
                // and br_on_cast_fail, flags l ht1 ht2 (24-25); and with no
                // immediate any.convert_extern, extern.convert_any, ref.i31,
                // i31.get_s and i31.get_u (26-30).  Any other number ends the
                // walk unclean.
                const sub = leb(); ops.push(0xfb00 | sub); ins[0] = 0xfb00 | sub;
                if (sub <= 1 || sub === 6 || sub === 7 || (sub >= 11 && sub <= 14) || sub === 16) leb();
                else if ((sub >= 2 && sub <= 5) || (sub >= 8 && sub <= 10) || (sub >= 17 && sub <= 19)) { leb(); leb(); }
                else if (sub >= 20 && sub <= 23) heaptype();
                else if (sub === 24 || sub === 25) { p++; leb(); heaptype(); heaptype(); }
                else if (sub !== 15 && (sub < 26 || sub > 30)) p = end + 1;
            }
            else if (op === 0xfc) {
                // The 0xfc instructions: the saturating truncations (0-7) take
                // no immediate; memory.init d m (8); data.drop d (9);
                // memory.copy m m (10); memory.fill m (11); table.init e t (12);
                // elem.drop e (13); table.copy t t (14); table.grow, table.size
                // and table.fill t (15-17).  Any other number ends the walk
                // unclean.
                const sub = leb(); ops.push(0xfc00 | sub); ins[0] = 0xfc00 | sub;
                if (sub === 8 || sub === 10 || sub === 12 || sub === 14) { leb(); leb(); }
                else if (sub === 9 || sub === 11 || sub === 13 || (sub >= 15 && sub <= 17)) leb();
                else if (sub > 7) p = end + 1;
            }
            else if (op === 0xfd) {
                // The SIMD instructions this compiler emits (src/compiler.ss,
                // compile-f32x4-dot and its kin): v128.load and v128.store take
                // a memarg (0, 11), f32x4.extract_lane a lane byte (31), and
                // f32x4.splat, f32x4.add and f32x4.mul nothing (19, 228, 230).
                // Any other number ends the walk unclean.  ops keeps only the
                // prefix, as it always has.
                const sub = leb(); ins[0] = 0xfd00 | sub;
                if (sub === 0 || sub === 11) { leb(); leb(); }
                else if (sub === 31) p++;
                else if (sub !== 19 && sub !== 228 && sub !== 230) p = end + 1;
            }
        }
        return { locals, ops, insns, clean: p === end && last === 0x0b };
    }

    const fnByName = (want) => { const e = [...names].find(([, n]) => n === want); return e ? bodies[e[0] - nImports] : null; };
    const inspect = (want) => {
        const b = fnByName(want); if (!b) return null;
        const r = walk(b[0], b[1]); const hist = {};
        for (const o of r.ops) hist[o] = (hist[o] || 0) + 1;
        return { clean: r.clean, ops: r.ops.length,
                 f64Locals: r.locals.filter(([, t]) => t === 0x7c).reduce((a, [n]) => a + n, 0),
                 i32Locals: r.locals.filter(([, t]) => t === 0x7f).reduce((a, [n]) => a + n, 0),
                 count: (op) => hist[op] || 0 };
    };
    const walkClean = () => { let c = 0; for (const [s, e] of bodies) if (walk(s, e).clean) c++; return [c, bodies.length]; };
    // Which functions refer to each function by call, return_call or
    // ref.func, read once over every body.
    let referrers = null;
    const referrersOf = () => {
        if (referrers) return referrers;
        referrers = new Map();
        bodies.forEach(([s, e], k) => {
            for (const [op, g] of walk(s, e).insns)
                if ((op === 0x10 || op === 0x12 || op === 0xd2) && g >= 0) {
                    if (!referrers.has(g)) referrers.set(g, new Set());
                    referrers.get(g).add(k + nImports);
                }
        });
        return referrers;
    };
    // The code of one named function: the function and the functions
    // without a name that only it refers to, directly or through others
    // of them.  A lambda the function returns has no name in the name
    // section, nor do that lambda's own lambdas.  A function something
    // else also refers to -- a closure adapter shared by every lambda of
    // one arity, say -- is not its code, and a named function is another
    // definition.  Answers the indices, or null for an unknown name.
    const codeOf = (want) => {
        const e = [...names].find(([, n]) => n === want); if (!e) return null;
        const refs = referrersOf(), code = new Set([e[0]]), todo = [e[0]];
        while (todo.length) {
            const f = todo.pop(), b = bodies[f - nImports];
            if (!b) continue;
            for (const [op, g] of walk(b[0], b[1]).insns)
                if ((op === 0x10 || op === 0x12 || op === 0xd2) && g >= nImports && !names.has(g) && !code.has(g)) {
                    code.add(g); todo.push(g);
                }
        }
        // Drop what something outside refers to, until nothing does: a
        // function reached only through a dropped one goes with it.
        for (let changed = true; changed; ) {
            changed = false;
            for (const g of code)
                if (g !== e[0] && [...refs.get(g)].some((r) => !code.has(r))) { code.delete(g); changed = true; }
        }
        return [...code];
    };
    // The bitwise2 sites left in one named function's code (codeOf), as
    // the sorted names of the procedures they call.  A site is a call of
    // one of the five generic bitwise procedures whose two preceding
    // instructions are local.get: bitwise2's slow path (src/compiler.ss)
    // passes its two operands that way.  A masked leaf of a typed tree
    // calls $band2 on its slow branch too, but passes a local and the
    // literal mask (local.get, i32.const, ref.i31), and is not a site.
    const BITWISE2 = new Set(['$band2', '$bior2', '$bxor2', '$shl2', '$shr2']);
    const sites = (want) => {
        const code = codeOf(want); if (!code) return null;
        let clean = true; const found = [];
        for (const f of code) {
            const b = bodies[f - nImports]; const r = walk(b[0], b[1]); clean = clean && r.clean;
            r.insns.forEach(([op, g], i) => {
                if (op === 0x10 && BITWISE2.has(names.get(g)) && i >= 2
                    && r.insns[i - 1][0] === 0x20 && r.insns[i - 2][0] === 0x20) found.push(names.get(g));
            });
        }
        return { clean, functions: code.length, sites: found.sort() };
    };
    // The mask-path tests left in one named function's code (codeOf): the
    // calls of $band2 whose three preceding instructions are local.get,
    // i32.const and ref.i31.  That is the slow branch compile-and-operand
    // (src/compiler.ss) emits for an operand of a typed bitwise-and with a
    // literal mask when the operand is not itself typed: the operand, the
    // mask as a fixnum, the call.  Each such call stands for a run-time
    // test of its operand, an i31 whose low bit is clear, which M59 found
    // to be the decoders' remaining cost on wasm.  A bitwise2 site passes
    // two locals instead and is counted by sites, not here.
    const maskTests = (want) => {
        const code = codeOf(want); if (!code) return null;
        let clean = true, count = 0;
        for (const f of code) {
            const b = bodies[f - nImports]; const r = walk(b[0], b[1]); clean = clean && r.clean;
            r.insns.forEach(([op, g], i) => {
                if (op === 0x10 && names.get(g) === '$band2' && i >= 3
                    && r.insns[i - 1][0] === 0xfb1c && r.insns[i - 2][0] === 0x41
                    && r.insns[i - 3][0] === 0x20) count++;
            });
        }
        return { clean, functions: code.length, count };
    };
    return { names, bodies, nImports, walk, inspect, walkClean, codeOf, sites, maskTests };
}
export const OP = { 'f64.add': 0xa0, 'f64.mul': 0xa2, 'call': 0x10, 'struct.new': 0xfb00, 'struct.get': 0xfb02, 'ref.cast': 0xfb16 };
