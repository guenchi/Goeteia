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

// goeteia JS-target runner: import an emitted ES module, call main
// with the same io hooks run.mjs gives the wasm target, print the
// output and the decoded result.
//
// A program that dies takes its output with it, on this target as on
// the wasm one: an unhandled Scheme error reaches the host as a
// rejection carrying BOTH the text the program wrote before dying
// (`output`) and the program's own exception line (the message), not
// the bare trap.  The rule itself lives once, in ./failure.mjs.

import fs from 'fs';
import path from 'path';
import { pathToFileURL } from 'url';
import { programFailure } from './failure.mjs';
import { answer, exitProcess, printAnswer } from './run.mjs';

// `args` is published the way run.mjs publishes it, and for the same
// reason: __goeteia_* resolves per instance only for names published
// THROUGH that instance's proxy, so the list goes in through the
// emitted module's own proxy (`rt.global`) and never through the real
// globalThis -- which is one slot for the whole process and hands the
// earlier-started module the later one's arguments.
//
// The proxy exists once the module has been imported, so this
// publishes after the import and before main -- every time, an empty
// list included.  ES modules are cached per file, so a second start
// of the same file inherits the first one's proxy: skip the write and
// the first start's arguments are still standing there to be read.
//
// A module emitted before rt.global existed has no seam to publish
// through; rather than fall back to the real global and leave the
// race in place, this refuses -- but only when there is an argument
// to publish, so an argv-less run of an older artifact behaves
// exactly as it did.  See docs/limits.md.
//
// `program` and `onExit` are what runModule takes, published through
// the same proxy; a module without one never reaches exit or
// command-line, which read the names through it.
export async function runJsModule(file, input = [], args = [],
                                  { program, onExit } = {}) {
    const m = await import(pathToFileURL(path.resolve(file)).href);
    const argv = args.map(String);
    const g = m.rt && m.rt.global;
    const out = [];
    // how much of `out` an answer has handed over
    let taken = 0;
    if (g) {
        // every name is written on every start, unset ones included: a
        // second start of a cached module would otherwise read the
        // first one's program, hook and exit code
        g.__goeteia_argv = argv;
        g.__goeteia_program =
            program === undefined ? undefined : String(program);
        g.__goeteia_exit = undefined;
        g.__goeteia_exit_hook = onExit
            ? code => onExit(code, Buffer.from(out.slice(taken)))
            : undefined;
    } else if (argv.length) {
        throw new Error(
            `${file} was emitted before the module exported rt.global, ` +
            'so its arguments cannot be published to that instance ' +
            'alone; recompile it to pass arguments');
    }
    let pos = 0;

    let pathBuf = [];
    const files = new Map();
    let nextFd = 1;
    const io = {
        write_byte: b => out.push(b),
        read_byte: () => (pos < input.length ? input[pos++] : -1),
        path_byte: b => pathBuf.push(b),
        open_read: () => {
            const p = Buffer.from(pathBuf).toString(); pathBuf = [];
            try {
                const data = fs.readFileSync(p);
                const fd = nextFd++;
                files.set(fd, { data, pos: 0 });
                return fd;
            } catch { return -1; }
        },
        open_write: () => {
            const p = Buffer.from(pathBuf).toString(); pathBuf = [];
            const fd = nextFd++;
            files.set(fd, { path: p, out: [] });
            return fd;
        },
        fread: fd => {
            const f = files.get(fd);
            return f && f.pos < f.data.length ? f.data[f.pos++] : -1;
        },
        fwrite: (fd, b) => { files.get(fd).out.push(b); },
        fclose: fd => {
            const f = files.get(fd);
            if (f && f.out) fs.writeFileSync(f.path, Buffer.from(f.out));
            files.delete(fd);
        },
    };

    let raw;
    try {
        raw = m.main(io);
    } catch (e) {
        if (g && g.__goeteia_exit !== undefined) {
            taken = out.length;
            return answer(out, '', g.__goeteia_exit);
        }
        throw programFailure(e, Buffer.from(out).toString('utf8'));
    }
    const result = decode(raw, m.rt);
    // drain microtasks, mirroring the wasm runner
    await new Promise(r => setImmediate(r));
    taken = out.length;
    return answer(out, result, g ? g.__goeteia_exit : undefined);
}

export function decode(v, rt) {
    if (typeof v === 'number') {
        return (v & 1) ? `#\\${String.fromCharCode(v >> 1)}` : String(v >> 1);
    }
    if (v === rt.false) return '#f';
    if (v === rt.true) return '#t';
    if (v === rt.null) return '()';
    if (v === rt.void) return '';
    return '#<object>';
}

if (process.argv[1] &&
    import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
    const cut = process.argv.indexOf('--');
    const mine = cut < 0 ? process.argv : process.argv.slice(0, cut);
    const theirs = cut < 0 ? [] : process.argv.slice(cut + 1);
    const file = mine[2];
    if (!file) {
        console.error(
            'usage: node runjs.mjs <module.js> [input-file] [-- args...]');
        process.exit(1);
    }
    const input = mine[3] ? fs.readFileSync(mine[3]) : [];
    runJsModule(file, input, theirs, { program: file, onExit: exitProcess })
        .then(printAnswer)
        .catch(e => {
            if (e.output) process.stdout.write(e.output);
            console.error(e.message);
            process.exit(1);
        });
}
