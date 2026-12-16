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

// goeteia host runner: instantiate a compiled module, call main,
// print whatever the program wrote followed by its decoded result.
//
// A program that dies takes its output with it: an unhandled Scheme
// error reaches the host as a rejection carrying BOTH the text the
// program wrote before dying (`output`) and the program's own
// exception line (the message), not the bare trap.  That line is
// recognized in the program's own output and the LAST match wins, so
// the prelude's line always beats one the program printed itself.
// The rule lives in ./failure.mjs, shared with the JS runner.

import fs from 'fs';
import path from 'path';
import { pathToFileURL } from 'url';
import { makeJsBridge, callMain } from './jsbridge.mjs';
import { programFailure } from './failure.mjs';

// `args` is the program's own argv, which (web args) reads back at
// __goeteia_argv.  The bridge resolves __goeteia_* per instance, but
// only for names published THROUGH the instance proxy: the proxy's
// set trap is what files a name under this instance.  A write to the
// real globalThis lands in one process-wide slot instead, and two
// modules started together in one process then share it -- the one
// started first reads the other's arguments, which sequential starts
// never show.  So the bridge is built before anything is published
// and the list goes in through js.global().  Still no new wasm
// import, and a module that never imports (web args) is unaffected.
//
// `program` is published at __goeteia_program, the first element of
// (command-line).  `onExit`, when given, is published at
// __goeteia_exit_hook: (exit) calls it, after the after thunks ran,
// with the code and the bytes the program wrote that no answer of this
// function has handed over yet.  Without it an exit ends main quietly,
// and the answer carries the code as `exit`.
export async function runModule(bytes, input = [], args = [],
                                { program, onExit } = {}) {
    let exportsRef = null;
    const js = makeJsBridge(() => exportsRef);
    const g = js.global();
    g.__goeteia_argv = args.map(String);
    if (program !== undefined) g.__goeteia_program = String(program);
    const out = [];
    // how much of `out` an answer has handed over
    let taken = 0;
    if (onExit)
        g.__goeteia_exit_hook = code =>
            onExit(code, Buffer.from(out.slice(taken)));
    let pos = 0;

    // file ports: path pushed byte by byte, then opened
    let pathBuf = [];
    const files = new Map();
    let nextFd = 1;
    const fileIO = {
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

    const { instance } = await WebAssembly.instantiate(bytes, {
        io: {
            write_byte: b => out.push(b),
            read_byte: () => (pos < input.length ? input[pos++] : -1),
            ...fileIO,
        },
        js,
    });
    exportsRef = instance.exports;
    const ex = instance.exports;
    let raw;
    try {
        raw = await callMain(ex);
    } catch (e) {
        if (g.__goeteia_exit !== undefined) {
            taken = out.length;
            return answer(out, '', g.__goeteia_exit);
        }
        throw programFailure(e, Buffer.from(out).toString('utf8'));
    }
    const result = decode(raw, ex);
    // drain microtasks so promise callbacks into wasm (fetch .then
    // chains from (web rpc)) run before we report the output
    await new Promise(r => setImmediate(r));
    taken = out.length;
    return answer(out, result, g.__goeteia_exit);
}

// what runModule and runJsModule answer: the text written so far, the
// decoded result, and `exit` only when the program exited
export function answer(out, result, exit) {
    const a = { text: Buffer.from(out).toString('utf8'), result };
    if (exit !== undefined) a.exit = exit;
    return a;
}

// The CLI's exit hook: what the program wrote and the runner has not
// printed, then the process ends with the code.  The bytes go out
// synchronously when nothing is queued on stdout, so process.exit
// cannot drop them; behind queued output they wait their turn, and
// the process ends once they are out.
export function exitProcess(code, rest) {
    if (process.stdout.writableLength === 0) {
        let off = 0;
        while (off < rest.length) {
            try {
                off += fs.writeSync(1, rest, off);
            } catch (e) {
                if (e.code !== 'EAGAIN') throw e;
            }
        }
        process.exit(code);
    }
    process.stdout.write(rest, () => process.exit(code));
}

// What the CLI prints of an answer.  After an exit nothing: the hook
// wrote the program's output and ends the process.
export function printAnswer({ text, result, exit }) {
    if (exit !== undefined) return;
    if (text) process.stdout.write(text);
    if (text && !text.endsWith('\n') && result) process.stdout.write('\n');
    if (result) console.log(result);
    if (text && !result && !text.endsWith('\n')) process.stdout.write('\n');
}

export function decode(v, ex) {
    // i31ref surfaces in JS as a number; fixnums and characters share
    // it with a one-bit tag
    if (typeof v === 'number') {
        return (v & 1) ? `#\\${String.fromCharCode(v >> 1)}` : String(v >> 1);
    }
    if (v === ex.false.value) return '#f';
    if (v === ex.true.value) return '#t';
    if (v === ex.null.value) return '()';
    if (v === ex.void.value) return '';
    return '#<object>';
}

if (process.argv[1] &&
    import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
    // everything after a bare `--` is the program's argv, not ours;
    // an invocation without one is exactly what it was before
    const cut = process.argv.indexOf('--');
    const mine = cut < 0 ? process.argv : process.argv.slice(0, cut);
    const theirs = cut < 0 ? [] : process.argv.slice(cut + 1);
    const file = mine[2];
    if (!file) {
        console.error(
            'usage: node run.mjs <module.wasm> [input-file] [-- args...]');
        process.exit(1);
    }
    const input = mine[3] ? fs.readFileSync(mine[3]) : [];
    runModule(fs.readFileSync(file), input, theirs,
              { program: file, onExit: exitProcess })
        .then(printAnswer)
        .catch(e => {
            if (e.output) process.stdout.write(e.output);
            console.error(e.message);
            process.exit(1);
        });
}
