// What the import rule refuses, one program per row, read from the
// compiler's own message: a program that imports (rnrs) may not define
// or assign a name the import brings in, in any spelling, and a
// component library is refused by name.  Each row expects the refusal
// to name the import and the except spelling, since a refusal that
// names the prelude's definition -- "defined twice" -- points at
// something the author did not write.  The .ss runner has no way to
// expect a compile error, which is why these live here.
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const chez = (() => { try { execFileSync('chez', ['--version'], { stdio: 'ignore' }); return 'chez'; } catch { return null; } })();

function compileError(src) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'goeteia-refuse-'));
    const ss = path.join(dir, 'p.ss');
    const wasm = path.join(dir, 'p.wasm');
    fs.writeFileSync(ss, src + '\n');
    const c = spawnSync(path.join(root, 'bin/goeteiac'), [ss, wasm], { encoding: 'utf8', timeout: 120000 });
    const produced = fs.existsSync(wasm);
    fs.rmSync(dir, { recursive: true, force: true });
    return produced ? null : ((c.stdout || '') + (c.stderr || '')).trim().split('\n').pop();
}

const rows = [
    ['define, function form',        '(import (rnrs))\n(define (car x) 99)',                     /imported name may not be defined; exclude it with except: car/],
    ['define, value form',           '(import (rnrs))\n(define car (lambda (x) 99))',            /imported name may not be defined; exclude it with except: car/],
    // make-polar is an (rnrs) export (ledger R124): without the export a prelude definition is still visible
    // (bound-in-scope?), so this row and test/make-polar-can-be-left-out-of-rnrs.ss are what pin it (M68 mutant j)
    ['define of make-polar, an (rnrs) export', '(import (rnrs))\n(define (make-polar m a) 1)', /imported name may not be defined; exclude it with except: make-polar/],
    ['define-syntax of a keyword',   '(import (rnrs))\n(define-syntax case (syntax-rules () ((_ x) x)))', /imported name may not be defined; exclude it with except: case/],
    ['record whose name collides',   '(import (rnrs))\n(define-record-type vector (fields ref))', /imported name may not be defined; exclude it with except:/],
    ['set! of an imported variable', '(import (rnrs))\n(set! car 5)',                            /imported name may not be assigned; exclude it with except: car/],
    ['two bindings under one name',  '(import (rnrs) (rename (rnrs) (cdr car)))\n(display 1)',   /two different bindings imported under one name/],
    ['a component library',          '(import (rnrs base))\n(display 1)',                        /component libraries of \(rnrs\) are not supported/,
     'the (rnrs) component libraries were implemented; retire this row and update docs/limits.md, which records the refusal as deferred'],
    // a library body is judged against its own clause
    // renaming a procedure ONTO a keyword's spelling brings two bindings
    // under one name (rnrs's if, and list renamed to if), which R6RS 7.2
    // makes an error; the collision check is authoritative and must stay
    // so when the expander becomes scope-aware.  Chez is permissive here.
    ['a rename onto a keyword spelling collides', '(import (rename (rnrs) (list if)))\n(display (if 1 2))', /two different bindings imported under one name/],
    ['a library defining a name it imports',  '(import (rnrs))\n(begin (library (o l) (export f) (import (rnrs)) (define (car x) 9) (define (f) 1)) (import (o l)))\n(display (f))', /imported name may not be defined; exclude it with except: car/],
    // a library the program does not define is still looked for on disk
    ['an import of a library that exists nowhere', '(import (rnrs) (no such lib))\n(display 1)',                                  /library not found: \(no such lib\)/],
    // an embed unit does not contain the host's inline libraries, so a
    // body importing one is refused the same way on both hosts
    ['an embed body importing the host\'s inline library', '(import (rnrs))\n(begin (library (t one) (export mk1) (import (rnrs)) (define (mk1) 1)) (import (t one)))\n(define s (conjure js (import (rnrs) (t one)) (display (mk1))))\n(display 1)', /library not found: \(t one\)/],
    ['a library assigning a name it imports', '(import (rnrs))\n(begin (library (o l) (export f) (import (rnrs)) (define (f) (set! car 5) 1)) (import (o l)))\n(display (f))',    /imported name may not be assigned; exclude it with except: car/],
];

// WHAT A RED HERE MEANS IS NOT ALWAYS THE SAME, and the default
// message assumes it is.  Most rows guard a check that must keep
// working, so "it compiled" means the check broke.  One row guards a
// DEFERRAL -- the (rnrs) component libraries are refused rather than
// implemented -- and if that one ever compiles, nothing broke: someone
// implemented the components, and this row is what has to go.
//
// A failing assertion does not distinguish "something broke" from "the
// thing you deferred is now done", and those demand opposite actions.
// So a row may carry its own note, and the note is what gets printed.
function acceptedMessage(title, note) {
    return note
        ? `NOT A REGRESSION -- ${note} (row: ${title})`
        : `the program compiled; it must be refused (row: ${title})`;
}

for (const [title, src, want, note] of rows) {
    test(`refused: ${title}`, () => {
        if (!chez) { console.log('NOT EXERCISED HERE (no chez on PATH; bin/goeteiac is Chez-hosted and this reading was NOT taken)'); return; }
        const err = compileError(src);
        assert.ok(err !== null, acceptedMessage(title, note));
        assert.match(err, want);
    });
}

// THE DIAGNOSTIC IS AN OUTPUT AND GETS ITS OWN TEST.  Verifying a
// message by rereading the code that builds it is the mode that fails:
// the author sees the intended meaning because they know which one they
// meant.  Forcing the branch and reading the string is a procedure; and
// doing it HERE rather than by hand means it is checked on every run
// instead of once, at the moment it was written.
test('a deferral row says its red is not a regression', () => {
    const deferral = rows.find(r => /component librar/.test(r[0]));
    assert.ok(deferral && deferral[3], 'the component-library row carries no note');
    const said = acceptedMessage(deferral[0], deferral[3]);
    assert.match(said, /^NOT A REGRESSION --/);
    assert.match(said, /retire this row/);
    assert.match(said, /docs\/limits\.md/);
    assert.doesNotMatch(said, /must be refused/,
        'a deferral red must not read as "the check broke"');
    // and an ordinary row keeps the message that IS about a break
    const plain = rows.find(r => r[3] === undefined);
    assert.match(acceptedMessage(plain[0], plain[3]), /must be refused/);
});

test('control: the same shapes compile once the name is excluded or fresh', () => {
    if (!chez) { console.log('NOT EXERCISED HERE (no chez on PATH; bin/goeteiac is Chez-hosted and this reading was NOT taken)'); return; }
    assert.equal(compileError('(import (except (rnrs) car))\n(define (car x) 99)\n(display (car (list 1)))'), null);
    assert.equal(compileError('(import (rnrs))\n(define (fresh x) 99)\n(display (fresh 1))'), null);
    assert.equal(compileError('(import (rename (rnrs) (display show)))\n(show 7)'), null);
});
