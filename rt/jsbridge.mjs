// Copyright 2026 guenchi
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// The js.* import bridge shared by every Goeteia host.

export function makeJsBridge(getExports) {
    let nameBuf = [];
    let argStack = [];
    let staged = [];
    const cbStack = [];
    // The calls from Scheme into JavaScript still open: every import
    // that can run JavaScript the program did not write (a function, a
    // constructor, a getter, a setter or a Proxy trap, valueOf and
    // toString) counts itself here while it runs.  A callback entered
    // while one is open has Scheme frames below it, so an exit reaching
    // `fn` there goes on to them (see `fn`).  Open calls, not entries:
    // a main suspended at js-await has none open.
    let depth = 0;
    // The exit `fn` let through to the Scheme frames below it.  If
    // JavaScript between them catches it, the import under that
    // JavaScript returns normally, and then throws it again: after an
    // exit nothing of the program runs.
    let exitThrow;
    const utf8Decoder = new TextDecoder();
    const utf8Encoder = new TextEncoder();
    const localGlobals = new Map();
    const isLocalGlobal = key => typeof key === 'string' &&
        key.startsWith('__goeteia_');
    let instanceGlobal;
    // eval'd code sees `globalThis` bound to this instance's proxy, so
    // `globalThis.__goeteia_*` resolves to per-instance state. Only the
    // `globalThis` identifier is shadowed -- a bare unqualified
    // `__goeteia_*` inside eval would still reach the real global, but
    // Scheme codegen always accesses globals qualified (js-get), so it
    // never emits that form.
    const scopedEval = code => Function(
        'globalThis', 'code', 'return eval(code);'
    )(instanceGlobal, String(code));
    instanceGlobal = new Proxy(globalThis, {
        get(target, key) {
            if (key === 'eval') return scopedEval;
            if (key === '__goeteia_mem') return getExports()?.memory;
            if (localGlobals.has(key)) return localGlobals.get(key);
            return Reflect.get(target, key, target);
        },
        set(target, key, value) {
            if (isLocalGlobal(key)) { localGlobals.set(key, value); return true; }
            // propagate a real failure (e.g. a non-writable global) so a
            // strict-mode assignment throws instead of silently no-op'ing
            return Reflect.set(target, key, value, target);
        },
    });
    const takeName = () => {
        // Goeteia strings are UTF-8 byte arrays; decode to a real JS
        // string so non-ASCII (Γ, —, →) crosses correctly
        const s = utf8Decoder.decode(new Uint8Array(nameBuf));
        nameBuf = [];
        return s;
    };
    const takeArgs = () => {
        const a = argStack;
        argStack = [];
        return a;
    };
    // the program has exited: its code is published
    const exited = () => localGlobals.get('__goeteia_exit') !== undefined;
    // what a counted import answers once its call has closed
    const settle = v => {
        if (exitThrow !== undefined) throw exitThrow;
        return v;
    };
    return {
        arg_byte: b => nameBuf.push(b),
        global: () => instanceGlobal,
        get: obj => {
            const key = takeName();
            let v;
            depth++;
            try {
                v = obj[key];
            } finally {
                depth--;
            }
            return settle(v);
        },
        set: (obj, v) => {
            const key = takeName();
            depth++;
            try {
                obj[key] = v;
            } finally {
                depth--;
            }
            settle();
        },
        push: v => argStack.push(v),
        call: (f, thisv) => {
            const args = takeArgs();
            let v;
            depth++;
            try {
                v = f.apply(
                    thisv === instanceGlobal ? globalThis : thisv, args);
            } finally {
                depth--;
            }
            return settle(v);
        },
        new: ctor => {
            const args = takeArgs();
            let v;
            depth++;
            try {
                v = new ctor(...args);
            } finally {
                depth--;
            }
            return settle(v);
        },
        string: () => takeName(),
        str_len: s => {
            depth++;
            try {
                staged = [...utf8Encoder.encode(String(s))];
            } finally {
                depth--;
            }
            return settle(staged.length);
        },
        str_byte: i => staged[i],
        number: x => x,
        to_number: v => {
            let n;
            depth++;
            try {
                n = Number(v);
            } finally {
                depth--;
            }
            return settle(n);
        },
        eq: (a, b) => (a === b ? 1 : 0),
        bool: v => (v ? 1 : 0),
        undefined: () => undefined,
        fn: closure => (...args) => {
            // after an exit the program runs no more: the listeners it
            // registered stay registered and answer undefined
            if (exited()) return undefined;
            const frame = { args, ret: undefined };
            cbStack.push(frame);
            try {
                getExports()['$jscb'](closure);
            } catch (e) {
                // entered with no call from Scheme open below, what
                // reaches here once the code is published is the
                // program's exit, which ends this callback quietly.
                // Inside a call from Scheme it goes on to the Scheme
                // frames below, and is kept for `settle`.
                if (exited()) {
                    if (depth === 0) return undefined;
                    exitThrow = e;
                }
                throw e;
            } finally {
                cbStack.pop();
            }
            return frame.ret;
        },
        cb_argc: () => cbStack[cbStack.length - 1].args.length,
        cb_arg: i => cbStack[cbStack.length - 1].args[i],
        cb_ret: v => { cbStack[cbStack.length - 1].ret = v; },
        // suspend the whole wasm stack on a promise (JSPI); without
        // engine support this is the identity and js-await is a no-op
        await: (typeof WebAssembly.Suspending === 'function')
            ? new WebAssembly.Suspending(p => Promise.resolve(p))
            : p => p,
    };
}

// call an exported main through JSPI when available, so js-await can
// suspend; falls back to a plain call (and a plain value) without it
export function callMain(ex) {
    return (typeof WebAssembly.promising === 'function')
        ? WebAssembly.promising(ex.main)()
        : ex.main();
}

export const jsBridgeStubs = {
    arg_byte: () => {}, global: () => undefined, get: () => undefined,
    set: () => {}, push: () => {}, call: () => undefined,
    new: () => undefined, string: () => '', str_len: () => 0,
    str_byte: () => 0, number: () => 0, to_number: () => 0,
    eq: () => 0, bool: () => 0, undefined: () => undefined,
    fn: () => undefined, cb_argc: () => 0, cb_arg: () => undefined,
    cb_ret: () => {}, await: p => p,
};
