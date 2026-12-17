// exit and command-line (ledger R20, the programs group; batch M51).
//
// (exit) and (exit obj) run the outstanding dynamic-wind after thunks,
// innermost first, and end the program with a code: an exact integer
// modulo 256, 0 with no argument, 1 for anything else (#t included) --
// what Chez 10 does, measured (archive/goeteia-m51-design-2026-11-14.md).
// No guard, no exception handler and no call/cc sees an exit.  An after
// thunk that raises while an exit unwinds raises as it would anywhere
// else: a guard around its dynamic-wind catches it and the exit is
// abandoned, and with no handler the program ends as an uncaught raise
// ends it (amendment 1, measured on Chez).  Those rows are read against a
// control program on the same target, not a fixed answer: goeteia's
// uncaught raise does not end as Chez's does.  (command-line) is the
// program's path as the runner was given it, then the arguments after --.
//
// Two ways to run a program.
//
// As a user runs it: compiled for both targets and run with rt/run.mjs or
// rt/runjs.mjs (and once with bin/goeteia.mjs) in a child process; the
// cell reads the child's exit code and what it wrote.  The runner's own
// newline is not pinned: none of these programs writes a newline, so
// every newline is dropped from the output before it is compared.  A row
// read against a control compares the raw output with the control's.
//
// As a page runs it: in a child process that loads rt/web.mjs, the wasm
// module through runGoeteiaBytes and the JS one through runGoeteiaInline,
// with no exit hook (amendment 1, rulings 3-5).  The child reports what
// the program wrote, whether the entry point resolved, every report on
// console.error and every uncaught exception or unhandled rejection, and
// the code the page reads after the exit.  An exit there ends the program
// quietly: nothing is reported, the entry point resolves, a JavaScript
// caller below the exiting callback does not go on, a main suspended at
// js-await does not resume, and no callback runs Scheme afterwards.
//
// Not here, on purpose: rt/repl.mjs (interactive), rt/worker.mjs (it
// needs a Worker and an OffscreenCanvas) and rt/verify.mjs (its smoke
// stage); amendment 1, rule 8 says what each does.
//
// ON THE TREE BEFORE THE CHANGE no program here compiles: exit and
// command-line are unbound, except the two controls that do not exit and
// the control programs three rows are read against, which do not either.

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('..', import.meta.url));
const { compileSource } = await import('../rt/compile.mjs');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'goeteia-exit-'));
process.on('exit', () => fs.rmSync(tmp, { recursive: true, force: true }));

const env = { ...process.env };
delete env.NODE_TEST_CONTEXT;

let serial = 0;
async function build(target, source) {
    const out = path.join(tmp, `p${serial++}.${target === 'js' ? 'mjs' : 'wasm'}`);
    const bytes = await compileSource(source,
        target === 'js' ? { baseDir: root, target: 'js' } : { baseDir: root });
    fs.writeFileSync(out, bytes);
    return out;
}
const dropNewlines = s => (s || '').replace(/\n/g, '');
function run(target, file, args = []) {
    const runner = path.join(root, 'rt', target === 'js' ? 'runjs.mjs' : 'run.mjs');
    const r = spawnSync(process.execPath,
                        [runner, file, ...(args.length ? ['--', ...args] : [])],
                        { env, encoding: 'utf8', timeout: 60000 });
    return { code: r.status, out: dropNewlines(r.stdout), raw: r.stdout || '',
             err: r.stderr || '' };
}

const failures = [];
let cases = 0;
const matches = (want, got) =>
    want instanceof RegExp ? want.test(got) : got === want;
async function check(name, source, wantCode, wantOut, args = []) {
    for (const t of ['wasm', 'js']) {
        cases++;
        let got;
        try {
            const file = await build(t, source);
            const r = run(t, file, args);
            const want = typeof wantOut === 'function' ? wantOut(file) : wantOut;
            if (r.code !== wantCode || !matches(want, r.out)) {
                got = `code ${r.code}, out ${JSON.stringify(r.out)}` +
                      (r.err ? `, stderr ${JSON.stringify(r.err.slice(-300))}` : '') +
                      `; want code ${wantCode}, out ${want}`;
            }
        } catch (e) {
            // the compiler's own diagnostic travels in e.output; the
            // message alone ends with the trap's name
            const why = [e && e.output, e && e.message].filter(Boolean).join(' / ');
            got = `did not compile or run: ${String(why).slice(-300)}`;
        }
        if (got) failures.push(`${name} [${t}]: ${got}`);
    }
}

// A row whose answer is a control's.  Both programs are built and run on
// the same target, and the row must end as the control ends: the same
// status, the same raw stdout and the same stderr, each program's own
// path read as one name.  Its status must also not be the exit's code, so
// that a control that drifted could not make the row pass with it.
async function checkEndsLike(name, source, control, exitCode) {
    for (const t of ['wasm', 'js']) {
        cases++;
        let got;
        try {
            const file = await build(t, source);
            const ctl = await build(t, control);
            const r = run(t, file);
            const c = run(t, ctl);
            const named = (s, f) => s.split(f).join('<program>');
            if (r.code !== c.code || r.raw !== c.raw ||
                named(r.err, file) !== named(c.err, ctl) || r.code === exitCode) {
                got = `code ${r.code}, stdout ${JSON.stringify(r.raw)}, ` +
                      `stderr ${JSON.stringify(r.err.slice(-300))}; want the control's ` +
                      `code ${c.code}, stdout ${JSON.stringify(c.raw)}, ` +
                      `stderr ${JSON.stringify(c.err.slice(-300))}, ` +
                      `and a code other than the exit's ${exitCode}`;
            }
        } catch (e) {
            const why = [e && e.output, e && e.message].filter(Boolean).join(' / ');
            got = `did not compile or run: ${String(why).slice(-300)}`;
        }
        if (got) failures.push(`${name} [${t}]: ${got}`);
    }
}

// ---------------------------------------------------------------- runners

// the code for each value, after the after thunk has run (Chez 10)
const table = [['', 0], ['#t', 1], ['#f', 1], ['0', 0], ['3', 3], ['255', 255],
               ['256', 0], ['-1', 255], ['2.5', 1], ["'a", 1], ['"s"', 1]];
for (const [v, code] of table) {
    await check(`(exit ${v}) inside a dynamic-wind`,
        '(import (rnrs))\n' +
        `(dynamic-wind (lambda () #f) (lambda () (exit ${v})) (lambda () (display "after ")))\n` +
        '(display "not reached")\n',
        code, 'after ');
}

await check('nested dynamic-winds: after thunks innermost first',
    '(import (rnrs))\n' +
    '(dynamic-wind (lambda () (display "in1 "))\n' +
    '  (lambda () (dynamic-wind (lambda () (display "in2 ")) (lambda () (exit 6)) (lambda () (display "out2 "))))\n' +
    '  (lambda () (display "out1 ")))\n' +
    '(display "not reached")\n',
    6, 'in1 in2 out2 out1 ');

await check('a guard does not catch an exit',
    '(import (rnrs))\n(guard (e (#t (display "caught"))) (exit 3))\n(display "not reached")\n',
    3, '');
await check('a handler does not see an exit',
    '(import (rnrs))\n' +
    '(with-exception-handler (lambda (e) (display "handled") 0) (lambda () (exit 4)))\n' +
    '(display "not reached")\n',
    4, '');
await check('call/cc does not catch an exit',
    '(import (rnrs))\n(display (call/cc (lambda (k) (exit 5))))\n(display "not reached")\n',
    5, '');
await check('what was written before the exit is kept',
    '(import (rnrs))\n(display "before ")\n(exit 2)\n(display "not reached")\n',
    2, 'before ');
await check('an exit from a JS callback, after main returned, ends the process',
    '(import (rnrs) (web js))\n' +
    '(js-call (js-get (js-global) "setTimeout") (js-global)\n' +
    '         (lambda () (display "tick ") (exit 7)) 0)\n' +
    '(display "main ")\n',
    7, 'main tick ');
await check('a program that does not exit ends with 0, as before',
    '(import (rnrs))\n(display "done")\n', 0, 'done');

// an after thunk that raises while an exit unwinds (amendment 1, rule 1;
// Chez readings in archive/goeteia-m51-2026-11-14/chez-r3/READING.txt).
// With no handler the program ends as an uncaught raise ends it anywhere
// else, so the rows with no handler have no fixed answer: each is read
// against a control that writes the same output and raises the same way,
// with no exit anywhere.  Measured on 58112b9, before this batch, on both
// targets: an uncaught raise writes its report to stdout right after what
// the program wrote ("after unhandled exception: boom"), and the status is
// the runner's failure status, 1 (Chez says 255).  Cells r2 wanted "after "
// alone, which a raise ended in silence would also give.  Since M63 (ledger
// R107) the report starts a line of its own ("after \nunhandled exception:
// boom"); the control changes with it, so these rows do not.
await checkEndsLike('an after thunk that raises during an exit, no handler: the raise ends it',
    '(import (rnrs))\n' +
    '(dynamic-wind (lambda () #f) (lambda () (exit 3))\n' +
    '  (lambda () (display "after ") (raise \'boom)))\n' +
    '(display "not reached")\n',
    '(import (rnrs))\n(display "after ")\n(raise \'boom)\n(display "not reached")\n',
    3);
await check('a guard around the dynamic-wind catches that raise and the exit is abandoned',
    '(import (rnrs))\n' +
    '(guard (e (#t (display "caught ") (display e) (display " ")))\n' +
    '  (dynamic-wind (lambda () #f) (lambda () (exit 3))\n' +
    '    (lambda () (display "after ") (raise \'boom))))\n' +
    '(display "continued ")\n',
    0, 'after caught boom continued ');
await checkEndsLike('a guard inside the body does not catch it: the after thunk runs outside the body',
    '(import (rnrs))\n' +
    '(dynamic-wind (lambda () #f)\n' +
    '  (lambda () (guard (e (#t (display "inner-caught "))) (exit 3)))\n' +
    '  (lambda () (display "after ") (raise \'boom)))\n' +
    '(display "continued ")\n',
    '(import (rnrs))\n(display "after ")\n(raise \'boom)\n(display "continued ")\n',
    3);
await check('a handler answering a raise-continuable lets the exit complete',
    '(import (rnrs))\n' +
    '(with-exception-handler\n' +
    '  (lambda (e) (display "handler ") (display e) (display " ") 42)\n' +
    '  (lambda ()\n' +
    '    (dynamic-wind (lambda () #f) (lambda () (exit 3))\n' +
    '      (lambda () (display "after ") (raise-continuable \'boom) (display "resumed ")))))\n' +
    '(display "continued ")\n',
    3, 'after handler boom resumed ');
await check('an exit inside an after thunk during an exit: its code, the thunk once',
    '(import (rnrs))\n' +
    '(dynamic-wind (lambda () #f) (lambda () (exit 3))\n' +
    '  (lambda () (display "after ") (exit 5)))\n' +
    '(display "not reached")\n',
    5, 'after ');
// Chez also runs the outer after thunk before it ends.  Whether an
// uncaught raise runs the after thunks still outstanding is not this
// batch's question, so the control raises inside a dynamic-wind body whose
// after thunk is outstanding: the row asks only that the exit's case end
// as goeteia's general case does.  On 58112b9 that after thunk does not
// run.
await checkEndsLike('nested: the inner after thunk raises with no handler',
    '(import (rnrs))\n' +
    '(dynamic-wind (lambda () #f)\n' +
    '  (lambda () (dynamic-wind (lambda () #f) (lambda () (exit 3))\n' +
    '               (lambda () (display "in-after ") (raise \'boom))))\n' +
    '  (lambda () (display "out-after ")))\n' +
    '(display "not reached")\n',
    '(import (rnrs))\n' +
    '(dynamic-wind (lambda () #f)\n' +
    '  (lambda () (display "in-after ") (raise \'boom))\n' +
    '  (lambda () (display "out-after ")))\n' +
    '(display "not reached")\n',
    3);

await check('command-line: the program and its arguments',
    '(import (rnrs))\n(write (command-line))\n',
    0, file => `(${JSON.stringify(file)} "a" "b c")`, ['a', 'b c']);
await check('command-line: no arguments',
    '(import (rnrs))\n(write (command-line))\n',
    0, file => `(${JSON.stringify(file)})`);

// the CLI's one-step run is a node runner too (amendment 1, rule 7)
{
    cases++;
    const src = path.join(tmp, 'cli.ss');
    fs.writeFileSync(src,
        '(import (rnrs))\n' +
        '(dynamic-wind (lambda () #f) (lambda () (exit 3)) (lambda () (display "after ")))\n' +
        '(display "not reached")\n');
    const r = spawnSync(process.execPath, [path.join(root, 'bin', 'goeteia.mjs'), src],
                        { env, encoding: 'utf8', timeout: 60000 });
    const out = dropNewlines(r.stdout);
    if (r.status !== 3 || out !== 'after ')
        failures.push(`goeteia <file.ss> with an exit [wasm]: code ${r.status}, out ` +
                      `${JSON.stringify(out)}, stderr ${JSON.stringify((r.stderr || '').slice(-300))}` +
                      '; want code 3, out "after "');
}

// ------------------------------------------------------------------ pages

// The page's side, run in a child: what a page holds after the program
// ran.  A page reads the code through the loaders' onExit option (the
// code line's answer, 12-16 13:0x); a loader that does not know the
// option ignores it, so the controls read the same on the old tree.
const driver = path.join(tmp, 'page-driver.mjs');
fs.writeFileSync(driver, `
import fs from 'node:fs';
import { pathToFileURL } from 'node:url';
const [root, target, file, program, via] = process.argv.slice(2);
const errors = [];
console.error = (...a) => { errors.push(a.map(x => String(x && x.stack || x)).join(' ')); };
process.on('uncaughtException', e => errors.push('uncaught: ' + String(e && e.stack || e)));
process.on('unhandledRejection', e => errors.push('unhandled: ' + String(e && e.stack || e)));
const web = await import(pathToFileURL(root + '/rt/web.mjs'));
// every code the page is handed, in order: an exit calls onExit once
const codes = [];
const onExit = c => { codes.push(c); };
const o = program === '' ? { onExit } : { program, onExit };
let settled = 'pending';
try {
    await (target === 'js'
        ? web.runGoeteiaInline(fs.readFileSync(file, 'utf8'), o)
        : via === 'data-url'
        ? web.loadGoeteia('data:application/wasm;base64,' +
                          fs.readFileSync(file).toString('base64'), { onExit })
        : web.runGoeteiaBytes(fs.readFileSync(file), o));
    settled = 'resolved';
} catch (e) {
    settled = 'rejected: ' + String(e && e.message || e);
}
// the timers the programs set fire within 200 ms
setTimeout(() => {
    const out = Buffer.from(web.loadGoeteia._out).toString('utf8');
    process.stdout.write(JSON.stringify({ settled, out, errors, codes }));
    process.exit(0);
}, 400);
`);

// wantCode: the one code onExit is handed, or undefined for a program
// that does not exit (then onExit is never called).  program: the name
// the page passes ('' for none); via: 'data-url' loads the wasm module
// the way a packed page does, through loadGoeteia on a data: URL.
async function page(name, source, wantCode, wantOut,
                    { targets = ['wasm', 'js'], flags = [], program = '', via = '' } = {}) {
    for (const t of targets) {
        cases++;
        let got;
        try {
            const file = await build(t, source);
            const r = spawnSync(process.execPath,
                                [...flags, driver, root, t, file, program, via],
                                { env, encoding: 'utf8', timeout: 60000 });
            let rep;
            try { rep = JSON.parse(r.stdout); } catch {
                rep = null;
            }
            if (!rep) {
                got = `the page driver did not report: status ${r.status}, ` +
                      `stdout ${JSON.stringify((r.stdout || '').slice(-200))}, ` +
                      `stderr ${JSON.stringify((r.stderr || '').slice(-300))}`;
            } else {
                const out = dropNewlines(rep.out);
                const want = wantCode === undefined ? [] : [wantCode];
                if (rep.settled !== 'resolved' || rep.errors.length ||
                    JSON.stringify(rep.codes) !== JSON.stringify(want) || out !== wantOut) {
                    got = `settled ${rep.settled}, onExit ${JSON.stringify(rep.codes)}, ` +
                          `out ${JSON.stringify(out)}, ` +
                          `reports ${JSON.stringify(rep.errors).slice(0, 400)}` +
                          `; want resolved, onExit ${JSON.stringify(want)}, ` +
                          `out ${JSON.stringify(wantOut)}, no reports`;
                }
            }
        } catch (e) {
            const why = [e && e.output, e && e.message].filter(Boolean).join(' / ');
            got = `did not compile or run: ${String(why).slice(-300)}`;
        }
        if (got) failures.push(`page: ${name} [${t}]: ${got}`);
    }
}

await page('an exit from main inside a dynamic-wind',
    '(import (rnrs))\n' +
    '(dynamic-wind (lambda () #f) (lambda () (exit 3)) (lambda () (display "after ")))\n' +
    '(display "not reached")\n',
    3, 'after ');
await page('an exit from a callback after main returned',
    '(import (rnrs) (web js))\n' +
    '(js-call (js-get (js-global) "setTimeout") (js-global)\n' +
    '         (lambda () (display "tick ") (exit 7)) 0)\n' +
    '(display "main ")\n',
    7, 'main tick ');
// forEach calls the callback synchronously from inside main: the exit
// must end main, not just the callback -- forEach does not go on, the
// guard does not catch, the after thunk runs once
await page('an exit from a callback that main calls through forEach, in a guard',
    '(import (rnrs) (web js))\n' +
    '(define arr (js-eval "[1, 2, 3]"))\n' +
    '(guard (e (#t (display "caught ")))\n' +
    '  (dynamic-wind (lambda () #f)\n' +
    '    (lambda ()\n' +
    '      (js-call (js-get arr "forEach") arr (lambda (x) (display "cb ") (exit 6)))\n' +
    '      (display "after-forEach "))\n' +
    '    (lambda () (display "out "))))\n' +
    '(display "not reached")\n',
    6, 'cb out ');
await page('an exit from a callback nested in a callback',
    '(import (rnrs) (web js))\n' +
    '(define arr (js-eval "[1, 2, 3]"))\n' +
    '(js-call (js-get (js-global) "setTimeout") (js-global)\n' +
    '  (lambda ()\n' +
    '    (display "outer ")\n' +
    '    (js-call (js-get arr "forEach") arr (lambda (x) (display "inner ") (exit 8)))\n' +
    '    (display "outer-after "))\n' +
    '  0)\n' +
    '(display "main ")\n',
    8, 'main outer inner ');
// a getter runs JavaScript the program did not write, as a call does
await page('an exit from a callback that a getter calls',
    '(import (rnrs) (web js))\n' +
    '(define mk (js-eval "(f) => { const o = {}; Object.defineProperty(o, \'x\', ' +
    '{ get() { return f(); } }); return o; }"))\n' +
    '(define o (js-call mk (js-global) (lambda () (display "getter ") (exit 4))))\n' +
    '(dynamic-wind (lambda () #f)\n' +
    '  (lambda () (js-get o "x") (display "after-get "))\n' +
    '  (lambda () (display "out ")))\n' +
    '(display "not reached")\n',
    4, 'getter out ');
await page('after an exit, a callback runs no Scheme',
    '(import (rnrs) (web js))\n' +
    '(js-call (js-get (js-global) "setTimeout") (js-global)\n' +
    '         (lambda () (display "first ") (exit 9)) 0)\n' +
    '(js-call (js-get (js-global) "setTimeout") (js-global)\n' +
    '         (lambda () (display "second ")) 50)\n' +
    '(display "main ")\n',
    9, 'main first ');
await page('an exit inside an after thunk during an exit',
    '(import (rnrs))\n' +
    '(dynamic-wind (lambda () #f) (lambda () (exit 3))\n' +
    '  (lambda () (display "after ") (exit 5)))\n' +
    '(display "not reached")\n',
    5, 'after ');
// JSPI: main is suspended at js-await while a callback exits.  The exit
// runs main's outstanding after thunk; main does not resume when its
// promise settles.  Only the wasm target can suspend.
await page('a main suspended at js-await does not resume after an exit',
    '(import (rnrs) (web js))\n' +
    '(define p (js-eval "new Promise(r => setTimeout(() => r(1), 100))"))\n' +
    '(js-call (js-get (js-global) "setTimeout") (js-global)\n' +
    '         (lambda () (display "tick ") (exit 7)) 10)\n' +
    '(dynamic-wind (lambda () (display "in "))\n' +
    '  (lambda () (js-await p) (display "resumed "))\n' +
    '  (lambda () (display "out ")))\n' +
    '(display "not reached")\n',
    7, 'in tick out ',
    { targets: ['wasm'], flags: ['--experimental-wasm-jspi'] });
await page('a program that does not exit: no code, nothing reported',
    '(import (rnrs))\n(display "done")\n',
    undefined, 'done');
// JavaScript that catches everything around a call to a Scheme procedure
// that exits returns normally: the Scheme that called it must not go on
// (amendment 2, rule 1)
await page('an exit from a callback that JavaScript calls inside a catch-all',
    '(import (rnrs) (web js))\n' +
    '(define catcher (js-eval "(f) => { try { f(); } catch (e) {} return 1; }"))\n' +
    '(dynamic-wind (lambda () #f)\n' +
    '  (lambda ()\n' +
    '    (js-call catcher (js-global) (lambda () (display "cb ") (exit 3)))\n' +
    '    (display "after-call "))\n' +
    '  (lambda () (display "out ")))\n' +
    '(display "not reached")\n',
    3, 'cb out ');
// a page given no program name: R6RS wants a non-empty list (ruling 1)
await page('command-line on a page that names no program',
    '(import (rnrs))\n(write (command-line))\n',
    undefined, '("goeteia")');
await page('command-line on a page that names the program',
    '(import (rnrs))\n(write (command-line))\n',
    undefined, '("p.wasm")', { program: 'p.wasm' });
// a data: URL is the program's bytes, not a name (amendment 2, rule 2)
await page('command-line on a page loaded from a data: URL',
    '(import (rnrs))\n(write (command-line))\n',
    undefined, '("goeteia")', { targets: ['wasm'], via: 'data-url' });

if (failures.length) {
    console.error(`FAIL ${failures.length} of ${cases}:`);
    for (const f of failures) console.error('  ' + f);
    process.exit(1);
}
console.log(`ok ${cases} cases`);
assert.ok(cases > 0);
