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

// Where the report of a condition no handler took is written (ledger
// R107 and R112).
//
// Every reader of that report looks for it at the start of a line: the
// runners' error message (rt/failure.mjs, programFailure), the page
// verifier (rt/verify.mjs) and the compile driver (rt/compile.mjs).  The
// prelude wrote the report to the current output port, right after
// whatever was written last, so:
//   - after output that did not end its line, the report joined that
//     line and the runner's message said only "unreachable" (R107);
//   - inside with-output-to-string the report went into the string port
//     and was lost with it, so the runner's message again said only
//     "unreachable"; a warning raised there went into the string the
//     program was building (R112).
// The rule: the report goes to the console and starts a line of its own.
// Where the console's line had already ended, or nothing was written
// before, the output is byte for byte what it was.  The line is the
// console's alone: what a string port holds does not move it.
//
// Each row runs on wasm and on the JS target.  A row that stops checks
// everything the program wrote and the runner's message, which leads
// with the report; the trap's name after it is each target's own.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { compileSource } from '../rt/compile.mjs';
import { runModule } from '../rt/run.mjs';
import { runJsModule } from '../rt/runjs.mjs';

const P = '(import (rnrs))\n';
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'report-line-'));
let serial = 0;
// -> { stopped, text, message }: everything the program wrote, whether it
// stopped, and the runner's message when it did
async function run(body, target) {
    const made = await compileSource(P + body, { name: 'uncaught-report-on-its-own-line', ...(target === 'js' ? { target: 'js' } : {}) });
    try {
        if (target === 'js') {
            const file = path.join(dir, `p${serial++}.mjs`);
            fs.writeFileSync(file, made);
            return { stopped: false, text: (await runJsModule(file)).text };
        }
        return { stopped: false, text: (await runModule(made)).text };
    } catch (e) {
        return { stopped: true, text: e.output ?? '', message: e.message };
    }
}

// [name, body, everything written, the report the message leads with]
const stops = [
    // R107
    ['a raise after output that did not end its line',
     `(display "after ")(raise 'boom)`,
     'after \nunhandled exception: boom\n', 'boom'],
    ['error after such output, in a program that installs no handler (the direct report)',
     `(display "x")(error 'f "bad" 1)`,
     'x\nunhandled exception: f: bad 1\n', 'f: bad 1'],
    ['the same, in a program that installed a handler and left it',
     `(with-exception-handler (lambda (e) 0) (lambda () 1))(display "x")(error 'f "bad" 1)`,
     'x\nunhandled exception: f: bad 1\n', 'f: bad 1'],
    // R112
    ['a raise inside with-output-to-string: the report reaches the console',
     `(display (with-output-to-string (lambda () (display "inside ")(raise 'boom))))`,
     'unhandled exception: boom\n', 'boom'],
    ['the same after console output that did not end its line',
     `(display "a ")(display (with-output-to-string (lambda () (raise 'boom))))`,
     'a \nunhandled exception: boom\n', 'boom'],
    ['error inside with-output-to-string, in a program that installs no handler',
     `(display (with-output-to-string (lambda () (error 'f "bad"))))`,
     'unhandled exception: f: bad\n', 'f: bad'],
    // the line is the console's: a string port written after the console's
    // last byte does not move it, either way
    ['a string port left mid-line does not start a new console line',
     `(display "a")(newline)(let ((s (call-with-string-output-port (lambda (p) (display "unterminated" p))))) (raise 'boom))`,
     'a\nunhandled exception: boom\n', 'boom'],
    ['a string port that ended its line does not end the console line',
     `(display "a")(let ((s (call-with-string-output-port (lambda (p) (display "x" p)(newline p))))) (raise 'boom))`,
     'a\nunhandled exception: boom\n', 'boom'],
    // controls: these bytes do not change
    ['CONTROL a raise after a line that ended adds no blank line',
     `(display "after")(newline)(raise 'boom)`,
     'after\nunhandled exception: boom\n', 'boom'],
    ['CONTROL a raise with nothing written before',
     `(raise 'boom)`,
     'unhandled exception: boom\n', 'boom'],
    ['CONTROL error after a line that ended, no handler installed',
     `(display "x")(newline)(error 'f "bad" 1)`,
     'x\nunhandled exception: f: bad 1\n', 'f: bad 1'],
];

// [name, body, everything written]: a warning is reported and the program
// goes on
const goes = [
    ['a warning after output that did not end its line',
     `(display "x")(raise-continuable (make-warning))(display "y")(newline)`,
     'x\nwarning: #<&warning>\ny\n'],
    ['a warning inside with-output-to-string goes to the console, not into the string',
     `(display (string-length (with-output-to-string (lambda () (display "in")(raise-continuable (make-warning))(display "side")))))(newline)`,
     'warning: #<&warning>\n6\n'],
    ['CONTROL a warning after a line that ended',
     `(display "x")(newline)(raise-continuable (make-warning))(display "y")(newline)`,
     'x\nwarning: #<&warning>\ny\n'],
];

for (const target of ['wasm', 'js']) {
    for (const [name, body, text, report] of stops) {
        test(`${name} (${target})`, async () => {
            const r = await run(body, target);
            assert.equal(r.stopped, true, `${target}: the program did not stop`);
            assert.equal(r.text, text, `${target}: what the program wrote`);
            assert.ok(r.message.startsWith(`${report} (trap: `),
                      `${target}: the runner's message is ${JSON.stringify(r.message)}`);
        });
    }
    for (const [name, body, text] of goes) {
        test(`${name} (${target})`, async () => {
            const r = await run(body, target);
            assert.equal(r.stopped, false, `${target}: the program stopped: ${r.message}`);
            assert.equal(r.text, text, `${target}: what the program wrote`);
        });
    }
}
