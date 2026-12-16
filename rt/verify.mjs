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

// verify.mjs -- one .ss in, a structured verdict out.
//
//   goeteia verify <file.ss> [options]
//   node rt/verify.mjs <file.ss> [options]
//
// The pipeline is four stages, each a gate on the next:
//
//   compile   the self-hosted compiler turns the source into wasm.
//             Diagnostics are parsed into {file,line,col,hint,excerpt}
//             rather than dumped: the compiler already reports a real
//             file:line:column and appends advisory clauses, so the
//             caller gets fields, not a wall of text.
//   smoke     the module instantiates and runs against a mock DOM and
//             a RECORDING mock WebGL, and survives a few frames.
//   draw      (only when the spec asks) the frames actually issue
//             draw calls.
//   interact  (only when the spec asks) synthesizing user input
//             CHANGES what the next frames do.  This is decided
//             differentially: two runs with identical frame timing,
//             one with the input, one without.  A program whose
//             picture merely animates is not interactive, and a
//             same-vs-same comparison would call it one.
//   custom    per-page assertions from the check spec (see CUSTOM).
//
// Nothing about the mock world depends on the page under test: what a
// page needs is declared by its check spec, which is data, and every
// check kind is a separate entry in one table -- a new kind is a new
// entry, not an edit to the pipeline.  The spec format is documented
// in docs/verify.md.
//

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));

// The package root: rt/ always sits directly under it, so neither the
// caller's cwd nor a symlinked bin/ can move where the compiler, the
// bundled lib/ and the loader sources are found.
export const ROOT = path.resolve(HERE, '..');

// ---------------------------------------------------------------- //
// 1. compile
// ---------------------------------------------------------------- //

// "at /path/to/file.ss:12 (fn-name)" -- the loc context the compiler
// prints from $with-loc before re-raising
const RE_AT = /^at (.+?):(\d+)(?: \((.*)\))?\s*$/;
// "unhandled exception: who: message"
const RE_EXN = /^unhandled exception:\s*(.*)$/;
// the reader's own position, which carries a column:
// "list opened at FILE line 2 column 1 never closed"
const RE_READER = /\bat (.+?) line (\d+) column (\d+)/;
// how many arguments the format string wants
const RE_FMT = /~[sad]/g;

// An argument may be a whole expanded s-expression; keep the message
// a message
const clip = (s, n = 160) =>
    String(s).length > n ? String(s).slice(0, n) + ' …' : String(s);

function excerptOf(file, line, col) {
    if (!file || !line) return null;
    let text;
    try { text = fs.readFileSync(file, 'utf8'); } catch { return null; }
    const lines = text.split('\n');
    const src = lines[line - 1];
    if (src === undefined) return null;
    const shown = src.length > 200 ? src.slice(0, 200) + '...' : src;
    if (!col || col < 1) return `${line} | ${shown}`;
    // the reader's column counts bytes consumed, so it is 1-based on
    // the byte that ended the datum
    const pad = ' '.repeat(String(line).length) + ' | '
        + shown.slice(0, col - 1).replace(/[^\t]/g, ' ');
    return `${line} | ${shown}\n${pad}^`;
}

// Turn one compiler diagnostic into a structured error.
//
// This used to reconstruct the message: every compiler error carried
// an unsubstituted `~s`, errorf appended the arguments after the text,
// and this function pulled the trailing tokens back into the holes so
// a reader would not be shown a format directive.  The messages carry
// no directives now -- they end where the irritant begins -- so the
// text arrives already correct and there is nothing to rebuild.  What
// is still worth extracting is the irritant itself, because a line
// number can be guessed from it.
export function parseDiagnostic(output, sourceFile) {
    const lines = String(output || '').split('\n');
    const at = lines.map(l => l.match(RE_AT)).find(Boolean);
    const exn = lines.map(l => l.match(RE_EXN)).find(Boolean);
    const failed = lines.find(l => /^compile failed:/.test(l));

    let file = at ? at[1] : null;
    let line = at ? Number(at[2]) : null;
    let col = null;
    let hint = null;
    let message = exn ? exn[1] : (failed || 'compile failed').trim();

    // who: body
    let who = null;
    const wm = message.match(/^([a-z0-9$%!?*<>=+-]+):\s+([\s\S]*)$/i);
    if (wm) { who = wm[1]; message = wm[2]; }

    // The irritant, when there is one: errorf writes it after the
    // message text, and a message that takes one ends with a colon.
    // Split at the FIRST ": " -- the message texts do not contain one
    // internally, and taking the last would cut inside an irritant
    // that happens to have a colon in it.
    let args = [];
    let tail = message;
    const im = message.match(/^([^:]*:)\s+(\S[\s\S]*)$/);
    if (im) args = [im[2].trim()];

    message = tail;
    if (who && who !== 'goeteia') message = `${who}: ${message}`;

    // a reader diagnostic names its own file/line/column, and it is
    // the precise one: the loc context only knows which form was
    // being read
    const rd = (hint || '') + ' ' + message;
    const rm = rd.match(RE_READER);
    let located = at ? 'form' : null;
    if (rm) {
        file = rm[1]; line = Number(rm[2]); col = Number(rm[3]);
        located = 'exact';
    }
    if (!file && sourceFile) file = sourceFile;

    // Several compiler errors ("cannot call ~s", "unbound variable
    // ~s") name the offending identifier but no position, because
    // the loc context only covers definitions.  Point at the first
    // place that identifier occurs and SAY it is a guess -- a wrong
    // guess the caller can see is worth more than no line at all.
    if (!line && args.length && file) {
        const hit = findIdent(file, args[args.length - 1]);
        if (hit) { line = hit.line; col = hit.col; located = 'guess'; }
    }

    return {
        stage: 'compile', message: message.trim(),
        file, line, col, located,
        hint: hint ? hint.trim() : null,
        excerpt: excerptOf(file, line, col),
        fn: at && at[3] ? at[3] : null,
    };
}

// Where in the source that argument most likely came from.  Three
// tries, most specific first: the whole form verbatim, the form's
// head symbol, a bare identifier as a whole word.  Comment lines are
// skipped -- a name usually appears in the prose above the code that
// uses it.
function findIdent(file, ident) {
    let text;
    try { text = fs.readFileSync(file, 'utf8'); } catch { return null; }
    const lines = text.split('\n').map(l => /^\s*;/.test(l) ? '' : l);
    const plain = s => {
        for (let i = 0; i < lines.length; i++) {
            const k = lines[i].indexOf(s);
            if (k >= 0) return { line: i + 1, col: k + 1 };
        }
        return null;
    };
    const arg = String(ident).trim();
    if (arg.startsWith('(')) {
        const whole = plain(arg);
        if (whole) return whole;
        const head = arg.slice(1).match(/^[^\s()]+/);
        return head ? plain('(' + head[0]) : null;
    }
    if (!/^[^\s()"']+$/.test(arg)) return null;
    for (let i = 0; i < lines.length; i++) {
        let from = 0;
        for (;;) {
            const k = lines[i].indexOf(arg, from);
            if (k < 0) break;
            const before = k === 0 ? '(' : lines[i][k - 1];
            const after = lines[i][k + arg.length] ?? ')';
            if (/[\s()'`,]/.test(before) && /[\s()'`,]/.test(after))
                return { line: i + 1, col: k + 1 };
            from = k + 1;
        }
    }
    return null;
}

function run(cmd, args, opts) {
    return new Promise(resolve => {
        const p = spawn(cmd, args, { ...opts, stdio: ['ignore', 'pipe', 'pipe'] });
        let out = '', err = '';
        p.stdout.on('data', d => { out += d; });
        p.stderr.on('data', d => { err += d; });
        p.on('error', e => resolve({ code: -1, out, err: err + e.message }));
        p.on('close', code => resolve({ code, out, err }));
    });
}

// Compile with the bundled self-hosted compiler, in a child process:
// the module under test is about to be instantiated in a mock world
// that replaces globals, and the compiler must not be running in it.
export async function compile(sourceFile, { script = false, outFile = null } = {}) {
    const src = path.resolve(sourceFile);
    // no outFile: the caller wants the bytes, not a file.  Compile
    // into a throwaway directory and take it back down, so a run over
    // many sources does not leave a copy of every module behind.
    const tmpDir = outFile ? null
        : fs.mkdtempSync(path.join(os.tmpdir(), 'goeteia-verify-'));
    const out = outFile || path.join(tmpDir, 'out.wasm');
    const drop = () => {
        if (tmpDir) try { fs.rmSync(tmpDir, { recursive: true, force: true }); } catch {}
    };
    const t0 = Date.now();
    const r = await run(process.execPath, [
        path.join(ROOT, 'rt/compile.mjs'),
        ...(script ? ['--script'] : []),
        src, out,
    ], { cwd: ROOT });
    const ms = Date.now() - t0;
    if (r.code !== 0 || !fs.existsSync(out)) {
        drop();
        return { ok: false, ms, errors: [parseDiagnostic(r.out + '\n' + r.err, src)] };
    }
    const wasm = fs.readFileSync(out);
    drop();
    return { ok: true, ms, wasmFile: outFile || null, wasm };
}

// ---------------------------------------------------------------- //
// 2. the mock browser
// ---------------------------------------------------------------- //
// Deliberately wider than any one page needs (a check spec decides
// what is looked at, not what exists): a page may build DOM, paint
// through WebGL, listen for input, or all three.

const TEXT_NODE = 3;

function stripTags(html) {
    return String(html).replace(/<[^>]*>/g, ' ');
}
function tagsIn(html) {
    const out = [];
    const re = /<\s*([a-zA-Z][a-zA-Z0-9-]*)\b/g;
    let m;
    while ((m = re.exec(String(html)))) out.push(m[1].toLowerCase());
    return out;
}

export function makeWorld({ width = 800, height = 600 } = {}) {
    const gl = [];                 // every recorded GL call, in order
    const c2d = [];                // every recorded 2d-context call
    // every linked (vertex, fragment) pair
    const programs = [];
    const nodes = [];              // every element ever created
    const listeners = [];          // {el, type, fn}
    const byId = new Map();
    const console_ = [];
    let seq = 0;
    let rafs = [];
    let timers = [];
    let now = 0;
    let rand = 0x2545f491;         // a seeded PRNG: two runs must agree

    const nextRand = () => {
        rand ^= rand << 13; rand >>>= 0;
        rand ^= rand >>> 17;
        rand ^= rand << 5; rand >>>= 0;
        return rand / 4294967296;
    };

    // ---- recording 2d ---------------------------------------------
    // The glyph-atlas path needs a 2d context that MEASURES
    // deterministically: 8 px per code point (code points, not UTF-16
    // units, so an astral glyph counts once), making layout in the
    // mock world a pure function of the string.  Drawing records into
    // its own log; nothing rasterizes.
    function make2D() {
        return {
            font: '', textBaseline: '', fillStyle: '',
            measureText(s) { return { width: 8 * [...String(s)].length }; },
            fillText(s, x, y) { c2d.push({ op: 'fillText', text: String(s), x, y }); },
            fillRect(x, y, w, h) { c2d.push({ op: 'fillRect', x, y, w, h }); },
            drawImage(src, x, y) { c2d.push({ op: 'drawImage', x, y }); },
            clearRect() {}, save() {}, restore() {},
            getImageData: (x, y, w, h) =>
                ({ width: w, height: h, data: new Uint8ClampedArray(w * h * 4) }),
            putImageData() {},
        };
    }

    // ---- recording WebGL ------------------------------------------
    const rec = (op, extra) => { gl.push({ op, ...extra }); };
    function makeGL(canvas) {
        // The viewport is state, as in GL: set by viewport() and read back
        // by getParameter(VIEWPORT), which the replayer asks when a
        // uniform takes the viewport's size.  It starts as the canvas.
        // The operands are GLint, so each is converted to a signed 32-bit
        // integer first, as WebIDL does -- the replayer passes unsigned
        // words, and 4294967295 arrives as -1.  A negative size is then
        // refused and leaves the viewport as it was; there is no
        // MAX_VIEWPORT_DIMS clamp here.
        let vp = [0, 0, canvas ? canvas.width : 300, canvas ? canvas.height : 150];
        const base = {
            getExtension: () => null,
            getParameter: (p) => (p === 'VIEWPORT' ? Int32Array.from(vp) : 0),
            // The type comes through as its own name, because the
            // Proxy below answers an unknown ALL-CAPS member with the
            // string of that member.  It is kept because a pair of
            // sources is only checkable if which half is which is
            // known.
            createShader: (type) => ({ kind: 'shader', id: ++seq,
                                       shaderType: String(type), src: null }),
            shaderSource(s, src) {
                if (s) s.src = String(src);
                rec('shaderSource', { len: String(src).length });
            },
            compileShader() {},
            // THIS ANSWER IS NOT A VERDICT, and nothing downstream may
            // read it as one.  Replay is synchronous and a real GLSL
            // compiler is not reachable from inside it, so this can
            // only be the answer that lets the page get as far as
            // drawing -- a `false` here stops every page at its first
            // shader and produces no trace at all.
            //
            // What changed is where the claim lives.  The sources are
            // now kept, paired at link time, and put in front of a real
            // compiler AFTER the replay, and the verdict this run
            // reports comes from that and from nothing else.  When no
            // compiler can be reached the run says so in as many words
            // rather than inheriting the `true` below.
            getShaderParameter: () => true,
            getShaderInfoLog: () => '',
            createProgram: () => ({ kind: 'program', id: ++seq, attached: [] }),
            attachShader(p, sh) { if (p && p.attached && sh) p.attached.push(sh); },
            // A pair is recorded at link time rather than at attach:
            // linking is the point at which the page has said which
            // two halves belong together.
            linkProgram(p) {
                if (!p || !p.attached) return;
                const half = (want) => {
                    const sh = p.attached.find(x => x && x.shaderType === want);
                    return sh && typeof sh.src === 'string' ? sh.src : null;
                };
                const vertex = half('VERTEX_SHADER');
                const fragment = half('FRAGMENT_SHADER');
                if (vertex !== null || fragment !== null) {
                    programs.push({ id: p.id, vertex, fragment });
                }
            },
            getProgramParameter: () => true,
            getProgramInfoLog: () => '',
            bindAttribLocation(p, i, n) { rec('attribLoc', { i, n }); },
            getUniformLocation: (p, n) => ({ kind: 'uniform', n }),
            getUniformBlockIndex: () => 0,
            uniformBlockBinding() {},
            createBuffer: () => ({ kind: 'buffer', id: ++seq }),
            createTexture: () => ({ kind: 'texture', id: ++seq }),
            createFramebuffer: () => ({ kind: 'fb', id: ++seq }),
            createRenderbuffer: () => ({ kind: 'rb', id: ++seq }),
            createVertexArray: () => ({ kind: 'vao', id: ++seq }),
            createQuery: () => ({ kind: 'query', id: ++seq }),
            createTransformFeedback: () => ({ kind: 'tf', id: ++seq }),
            checkFramebufferStatus: () => 'FRAMEBUFFER_COMPLETE',
            bindVertexArray() {}, bindFramebuffer() {}, bindRenderbuffer() {},
            renderbufferStorage() {}, framebufferTexture2D() {},
            framebufferRenderbuffer() {}, drawBuffers() {},
            texParameteri() {}, generateMipmap() {},
            activeTexture() {}, bindTexture() {},
            texImage2D(...a) { rec('texImage2D', { n: a.length }); },
            texSubImage2D() {}, texStorage2D() {}, compressedTexImage2D() {},
            pixelStorei() {}, readPixels() {},
            bindBuffer(t, b) { rec('bindBuffer', { t, b: b && b.id }); },
            bufferData(t, d) {
                rec('bufferData', {
                    t, bytes: (d && d.byteLength !== undefined) ? d.byteLength : Number(d) | 0,
                });
            },
            bufferSubData() {}, bindBufferBase() {},
            enableVertexAttribArray() {},
            vertexAttribPointer(loc, n, ty, norm, stride, off) {
                rec('attrib', { loc, n, stride, off });
            },
            vertexAttribDivisor() {},
            useProgram(p) { rec('useProgram', { p: p && p.id }); },
            uniform1f(l, a) { rec('uniform1f', { n: l && l.n, v: [a] }); },
            uniform1i(l, a) { rec('uniform1i', { n: l && l.n, v: [a] }); },
            uniform2f(l, a, b) { rec('uniform2f', { n: l && l.n, v: [a, b] }); },
            uniform3f(l, a, b, c) { rec('uniform3f', { n: l && l.n, v: [a, b, c] }); },
            uniform4f(l, a, b, c, d) { rec('uniform4f', { n: l && l.n, v: [a, b, c, d] }); },
            uniformMatrix4fv(l, tr, v) {
                rec('uniformMatrix4fv', { n: l && l.n, v: Array.from(v || []) });
            },
            drawElements(mode, count, ty, off) { rec('drawElements', { mode, count }); },
            drawElementsInstanced(mode, count, ty, off, inst) {
                rec('drawElementsInstanced', { mode, count, inst });
            },
            drawArrays(mode, first, count) { rec('drawArrays', { mode, count }); },
            drawArraysInstanced(mode, first, count, inst) {
                rec('drawArraysInstanced', { mode, count, inst });
            },
            clearColor(r, g, b, a) { rec('clearColor', { v: [r, g, b, a] }); },
            clear(mask) { rec('clear', { mask: String(mask) }); },
            enable(c) { rec('enable', { c: String(c) }); },
            disable(c) { rec('disable', { c: String(c) }); },
            depthMask() {}, depthFunc() {}, blendFunc() {}, blendFuncSeparate() {},
            cullFace() {}, frontFace() {}, colorMask() {}, scissor() {},
            viewport(x, y, w, h) {
                rec('viewport', { w, h });
                x |= 0; y |= 0; w |= 0; h |= 0;
                if (w >= 0 && h >= 0) vp = [x, y, w, h];
            },
            blitFramebuffer() {}, beginQuery() {}, endQuery() {},
            getQueryParameter: () => 0,
            beginTransformFeedback() {}, endTransformFeedback() {},
            bindTransformFeedback() {}, transformFeedbackVaryings() {},
            deleteBuffer() {}, deleteTexture() {}, deleteProgram() {},
            deleteShader() {}, deleteFramebuffer() {}, deleteRenderbuffer() {},
        };
        // Unknown members: an ALL-CAPS name is a GL enum (the recorder
        // only ever uses them as distinguishable constants), anything
        // else is a call we do not model -- return a fresh object so
        // "create"-shaped calls still hand back something usable.
        return new Proxy(base, {
            get(t, p) {
                if (p in t) return t[p];
                if (typeof p !== 'string') return undefined;
                if (/^[A-Z][A-Z0-9_]*$/.test(p)) return p;
                return () => ({});
            },
            has: () => true,
        });
    }

    // ---- DOM -------------------------------------------------------
    function makeEl(tag) {
        const lower = String(tag).toLowerCase();
        const el = {
            nodeType: 1,
            tagName: String(tag).toUpperCase(),
            localName: lower,
            children: [],
            attrs: {},
            listeners: {},
            style: new Proxy({}, { set(t, k, v) { t[k] = String(v); return true; } }),
            dataset: {},
            classList: {
                _s: new Set(),
                add(...c) { c.forEach(x => this._s.add(x)); },
                remove(...c) { c.forEach(x => this._s.delete(x)); },
                toggle(c) { this._s.has(c) ? this._s.delete(c) : this._s.add(c); },
                contains(c) { return this._s.has(c); },
            },
            _html: '',
            value: '',
            checked: false,
            width, height,
            clientWidth: width, clientHeight: height,
            offsetWidth: width, offsetHeight: height,
            getBoundingClientRect: () => ({
                x: 0, y: 0, left: 0, top: 0, right: width, bottom: height, width, height,
            }),
            setAttribute(n, v) {
                this.attrs[n] = String(v);
                if (n === 'id') byId.set(String(v), this);
                if (n === 'width' || n === 'height') this[n] = Number(v);
                if (n === 'value') this.value = String(v);
            },
            getAttribute(n) { return n in this.attrs ? this.attrs[n] : null; },
            hasAttribute(n) { return n in this.attrs; },
            removeAttribute(n) { delete this.attrs[n]; },
            appendChild(c) {
                if (c && c.parent && c.parent !== this)
                    c.parent.children = c.parent.children.filter(k => k !== c);
                this.children.push(c); c.parent = this; return c;
            },
            removeChild(c) {
                this.children = this.children.filter(k => k !== c);
                // And the child stops pointing at us.  Leaving the
                // parent link behind made a removed node still look
                // mounted to anything that walks upward: a button
                // created, appended and removed still counted as one
                // button on the page, so an assertion resting on live
                // DOM counts could pass about an element that is gone.
                if (c && c.parent === this) c.parent = null;
                return c;
            },
            insertBefore(c, ref) {
                // a move is a removal too: without this the old parent
                // keeps a child it no longer has, and the node is
                // counted twice
                if (c && c.parent && c.parent !== this)
                    c.parent.children = c.parent.children.filter(k => k !== c);
                const i = this.children.indexOf(ref);
                this.children.splice(i < 0 ? this.children.length : i, 0, c);
                c.parent = this;
                return c;
            },
            replaceChild(nw, old) {
                const i = this.children.indexOf(old);
                if (i < 0) this.children.push(nw); else this.children[i] = nw;
                nw.parent = this;
                return old;
            },
            addEventListener(k, f) {
                (this.listeners[k] ||= []).push(f);
                listeners.push({ el: this, type: k, fn: f });
            },
            removeEventListener(k, f) {
                this.listeners[k] = (this.listeners[k] || []).filter(g => g !== f);
            },
            dispatchEvent(ev) {
                (this.listeners[ev.type] || []).forEach(f => f(ev));
                return true;
            },
            click() { this.dispatchEvent({ type: 'click', target: this }); },
            focus() {}, blur() {},
            querySelector: () => null,
            querySelectorAll: () => [],
            // One context object PER KIND, stable across repeat calls.
            // This is a harness contract, not an imitation of a real
            // canvas: a real one binds to the first mode it hands out
            // and answers null for an incompatible second request.
            // Here every kind gets its own object, so a page that asks
            // for two never receives the same one twice and the mock
            // cannot silently conflate them.  Every non-2d kind still
            // records into the same world.gl log.
            getContext(kind) {
                const k = String(kind);
                // a null-prototype map: a plain {} would answer
                // getContext("constructor") or "__proto__" with an
                // inherited prototype member instead of a mock
                this._ctx ||= Object.create(null);
                return this._ctx[k] ||= (k === '2d' ? make2D() : makeGL(this));
            },
            transferControlToOffscreen() { return this; },
            toDataURL: () => 'data:,',
            requestPointerLock() {}, requestFullscreen() {},
            appendData() {},
        };
        Object.defineProperty(el, 'textContent', {
            get() { return textOf(this); },
            set(v) {
                this.children = [];
                this._html = '';
                if (String(v).length) this.appendChild(makeText(v));
            },
            enumerable: true, configurable: true,
        });
        Object.defineProperty(el, 'innerText', {
            get() { return textOf(this); },
            set(v) { this.textContent = v; },
            enumerable: true, configurable: true,
        });
        Object.defineProperty(el, 'innerHTML', {
            get() { return this._html || this.children.map(htmlOf).join(''); },
            set(v) { this.children = []; this._html = String(v); },
            enumerable: true, configurable: true,
        });
        nodes.push(el);
        return el;
    }
    function makeText(s) {
        return { nodeType: TEXT_NODE, tagName: '#text', data: String(s),
                 textContent: String(s), children: [] };
    }
    function textOf(el) {
        if (!el) return '';
        if (el.nodeType === TEXT_NODE) return el.data;
        const own = el._html ? stripTags(el._html) : '';
        return own + (el.children || []).map(textOf).join(' ');
    }
    function htmlOf(el) {
        if (!el) return '';
        if (el.nodeType === TEXT_NODE) return el.data;
        const inner = el._html || (el.children || []).map(htmlOf).join('');
        return `<${el.localName}>${inner}</${el.localName}>`;
    }

    const root = makeEl('body');
    const head = makeEl('head');
    // The harness page, and the ONLY thing a program may assume is
    // already on it: a <div id="app"> to build DOM into and a
    // <canvas id="c"> to draw on.  rt/pack.mjs emits exactly these
    // two, so a program that verifies here finds the same hosts in
    // the packaged single-file page.
    const app = makeEl('div');
    app.setAttribute('id', 'app');
    root.appendChild(app);
    const canvas = makeEl('canvas');
    canvas.setAttribute('id', 'c');
    canvas.setAttribute('width', String(width));
    canvas.setAttribute('height', String(height));
    root.appendChild(canvas);

    const saved = new Map();
    const setG = (k, v) => {
        if (!saved.has(k)) saved.set(k, [k in globalThis, globalThis[k]]);
        globalThis[k] = v;
    };

    const driven = new Set();

    const world = {
        gl, c2d, programs, nodes, listeners, byId, console: console_, root, driven,
        get now() { return now; },
        // Which controls the harness is ABLE to drive.  Frozen before
        // the act and used by every snapshot, so the set is identical
        // in the run that got input and the run that did not: were it
        // computed per run, the omission itself would differ and
        // every page with a wired-up control would look interactive.
        freezeDrivable() {
            this._drivable = new Set(nodes.filter(
                n => /^(input|select|textarea)$/.test(n.localName)
                     && ['input', 'change', 'click']
                         .some(t => (n.listeners[t] || []).length)));
        },
        // Everything a viewer could tell apart: structure, attributes,
        // resolved inline style, class list, text.  Text alone would
        // miss "the square turns blue".  The `value` of a drivable
        // control is left out: that field is the harness's input, not
        // the program's output.
        domSnapshot() {
            const walk = n => {
                if (!n) return null;
                if (n.nodeType === TEXT_NODE) return n.data;
                const o = { t: n.localName, a: { ...n.attrs }, s: { ...n.style } };
                if (n._html) o.h = n._html;
                if (n.classList._s.size) o.cl = [...n.classList._s].sort();
                const skip = this._drivable ? this._drivable.has(n) : driven.has(n);
                if (!skip) {
                    if (n.value !== '') o.v = n.value;
                    if (n.checked) o.k = 1;
                }
                o.c = (n.children || []).map(walk);
                return o;
            };
            return walk(root);
        },
        // every element with at least one listener of these types
        inputs: () => nodes.filter(n => n.localName === 'input'
                                        || n.localName === 'select'
                                        || n.localName === 'textarea'),
        buttons: () => nodes.filter(n => n.localName === 'button'),
        text: () => textOf(root),
        // elements carrying text of their own (a direct text child or
        // an innerHTML block), which is what "a paragraph" means
        // regardless of the tag the author chose
        textBlocks() {
            const out = [];
            const walk = n => {
                if (!n || n.nodeType === TEXT_NODE) return;
                const own = n._html
                    ? stripTags(n._html)
                    : (n.children || []).filter(c => c.nodeType === TEXT_NODE)
                        .map(c => c.data).join('');
                if (own.trim().length) out.push({ tag: n.localName, text: own.trim() });
                (n.children || []).forEach(walk);
            };
            walk(root);
            return out;
        },
        tagCounts() {
            const c = Object.create(null);
            const bump = t => { c[t] = (c[t] || 0) + 1; };
            for (const n of nodes) {
                if (n.parent || n === root) bump(n.localName);
                if (n._html) tagsIn(n._html).forEach(bump);
            }
            return c;
        },
        install() {
            setG('document', {
                createElement: makeEl,
                createElementNS: (ns, t) => makeEl(t),
                createTextNode: makeText,
                createDocumentFragment: () => makeEl('#fragment'),
                getElementById: id => byId.get(id) || null,
                querySelector: sel => {
                    const m = String(sel).match(/^#(.+)$/);
                    if (m) return byId.get(m[1]) || null;
                    return nodes.find(n => n.localName === String(sel).toLowerCase()) || null;
                },
                querySelectorAll: sel =>
                    nodes.filter(n => n.localName === String(sel).toLowerCase()),
                body: root, head, documentElement: root,
                addEventListener: (k, f) => { listeners.push({ el: 'document', type: k, fn: f }); },
                removeEventListener: () => {},
                title: '',
                readyState: 'complete',
            });
            setG('requestAnimationFrame', cb => { rafs.push(cb); return rafs.length; });
            setG('cancelAnimationFrame', () => {});
            setG('setTimeout', (cb, ms) => { timers.push({ cb, at: now + (ms || 0) }); return timers.length; });
            setG('clearTimeout', () => {});
            setG('setInterval', () => 0);
            setG('clearInterval', () => {});
            setG('performance', { now: () => now });
            setG('devicePixelRatio', 1);
            setG('innerWidth', width);
            setG('innerHeight', height);
            setG('addEventListener', (k, f) => { listeners.push({ el: 'window', type: k, fn: f }); });
            setG('removeEventListener', () => {});
            setG('matchMedia', q => ({ matches: false, media: String(q),
                                       addEventListener() {}, addListener() {} }));
            setG('getComputedStyle', el => new Proxy({}, {
                get: (t, p) => (el && el.style && p in el.style) ? el.style[p] : '',
            }));
            setG('console', {
                log: (...a) => console_.push(a.map(String).join(' ')),
                warn: (...a) => console_.push(a.map(String).join(' ')),
                error: (...a) => console_.push(a.map(String).join(' ')),
            });
            setG('alert', s => console_.push(`alert: ${s}`));
            setG('location', { href: 'http://localhost/', search: '', hash: '' });
            setG('fetch', () => Promise.reject(new Error('no network in the mock world')));
            setG('Image', class { constructor() { this.width = 1; this.height = 1; } });
            // deterministic clocks: two scenarios must be comparable
            setG('Date', new Proxy(Date, {
                get: (t, p) => (p === 'now' ? () => 1700000000000 : Reflect.get(t, p)),
                construct: (t, a) => new t(...(a.length ? a : [1700000000000])),
            }));
            this._mathRandom = Math.random;
            Math.random = nextRand;
        },
        uninstall() {
            for (const [k, [had, v]] of saved)
                if (had) globalThis[k] = v; else delete globalThis[k];
            saved.clear();
            if (this._mathRandom) Math.random = this._mathRandom;
        },
        // Errors raised inside callbacks the page scheduled.  They are
        // collected rather than thrown, because throwing out of pump()
        // would stop the frame and lose whatever the other callbacks
        // had to say; the run is failed by them afterwards.
        asyncErrors: [],
        // one animation frame at a fixed 60 Hz step
        pump() {
            now += 1000 / 60;
            const due = timers.filter(t => t.at <= now);
            timers = timers.filter(t => t.at > now);
            // Not discarded.  A timer callback that throws used to
            // vanish into an empty catch, so a page whose asynchronous
            // initialisation failed went on to pass every static
            // assertion about it -- the program was broken in the one
            // place nothing else looks, and the verifier's answer was
            // yes.  The error is recorded and the run is failed by it;
            // the loop still finishes so that one bad timer does not
            // hide what the others would have said.
            due.forEach(t => {
                try { t.cb(); }
                catch (e) { world.asyncErrors.push({ where: 'setTimeout', error: e }); }
            });
            const cbs = rafs;
            rafs = [];
            cbs.forEach(cb => {
                try { cb(now); }
                catch (e) { world.asyncErrors.push({ where: 'requestAnimationFrame', error: e }); }
            });
        },
        // fire one event at every listener registered for `type` on el
        fire(el, type, ev) {
            const fns = el === 'window' || el === 'document'
                ? listeners.filter(l => l.el === el && l.type === type).map(l => l.fn)
                : (el.listeners[type] || []);
            let n = 0;
            for (const f of fns) {
                try { f({ type, target: el, ...ev }); }
                catch (e) { world.asyncErrors.push({ where: `on${type}`, error: e }); }
                n++;
            }
            return n;
        },
    };
    return world;
}

// ---------------------------------------------------------------- //
// 3. scenarios
// ---------------------------------------------------------------- //

const IO_STUB = {
    write_byte() {}, read_byte: () => -1, path_byte() {},
    open_read: () => -1, open_write: () => -1,
    fread: () => -1, fwrite() {}, fclose() {},
};

async function jsbridge() {
    return import(pathToFileURL(path.join(ROOT, 'rt/jsbridge.mjs')).href);
}

// Run the module once: warm frames, then `act`, then more frames.
// The trace is everything a check can look at, and it is a pure
// function of (bytes, act) -- the clocks and the PRNG are stubbed, so
// two scenarios differ only where the acts differ.
export async function scenario(bytes, {
    warmFrames = 3, postFrames = 3, act = null, width = 800, height = 600,
} = {}) {
    const { makeJsBridge, callMain } = await jsbridge();
    const w = makeWorld({ width, height });
    w.install();
    const stdout = [];
    let ex = null;
    const js = makeJsBridge(() => ex);
    const trace = { frames: [], preText: '', postText: '', tags: {}, console: [] };
    try {
        const io = { ...IO_STUB, write_byte: b => stdout.push(b) };
        const { instance } = await WebAssembly.instantiate(
            bytes, { io, js });
        ex = instance.exports;
        try {
            await callMain(ex);
        } catch (e) {
            // an exit ends main quietly here, as on a page; the
            // trace reports it below
            if (js.global().__goeteia_exit === undefined) throw e;
        }
        await new Promise(r => setImmediate(r));

        const frame = () => {
            const from = w.gl.length;
            w.pump();
            return w.gl.slice(from);
        };
        for (let i = 0; i < warmFrames; i++) trace.frames.push(frame());
        trace.preText = w.text();
        w.freezeDrivable();
        trace.preDom = w.domSnapshot();
        trace.actions = act ? act(w) : [];
        await new Promise(r => setImmediate(r));
        trace.warm = warmFrames;
        for (let i = 0; i < postFrames; i++) trace.frames.push(frame());
        trace.postText = w.text();
        trace.postDom = w.domSnapshot();
        trace.tags = w.tagCounts();
        trace.console = w.console.slice();
        trace.gl = w.gl;
        trace.programs = w.programs;
        trace.world = w;
        trace.stdout = Buffer.from(stdout).toString('utf8');
        // An error inside a callback the page scheduled is the
        // program failing, not an incident: it happens after the module
        // has returned, so nothing in the synchronous path sees it.
        // The first one becomes the trace's error, and it says where it
        // came from, because "the module threw as soon as it ran" would
        // be the wrong story about a timer that fired later.
        if (w.asyncErrors && w.asyncErrors.length) {
            const first = w.asyncErrors[0];
            const e = first.error instanceof Error ? first.error : new Error(String(first.error));
            e.message = `inside ${first.where}: ${e.message}`
                + (w.asyncErrors.length > 1 ? ` (and ${w.asyncErrors.length - 1} more)` : '');
            trace.ok = false;
            trace.error = e;
            trace.asyncErrors = w.asyncErrors;
        } else {
            trace.ok = true;
        }
    } catch (e) {
        trace.ok = false;
        trace.error = e;
        trace.gl = w.gl;
        trace.world = w;
        trace.stdout = Buffer.from(stdout).toString('utf8');
    } finally {
        w.uninstall();
    }
    // A program that exits has stopped, and this stage checks a page
    // that keeps running: the exit is the failure, by name, whether it
    // came from main or from a callback during the frames.
    const code = js.global().__goeteia_exit;
    if (code !== undefined) {
        trace.ok = false;
        trace.exited = code;
        trace.error = new Error(`the program exited with code ${code}`);
    }
    return trace;
}

// The comparable part of a trace, in three projections.  Two
// scenarios that differ under a projection differ in what the user
// would have seen through it.
//   page  -- everything: the frames issued AFTER the act plus the DOM
//   draws -- only the frames: "did the picture change"
//   text  -- only the readable text
export const PROJECT = {
    page: t => JSON.stringify({ frames: t.frames.slice(t.warm ?? 0), dom: t.postDom }),
    draws: t => JSON.stringify(t.frames.slice(t.warm ?? 0)),
    text: t => String(t.postText),
};
export const signature = PROJECT.page;

const DRAW_OPS = new Set(['drawElements', 'drawElementsInstanced',
                          'drawArrays', 'drawArraysInstanced']);
export function drawStats(trace) {
    const gl = trace.gl || [];
    const draws = gl.filter(e => DRAW_OPS.has(e.op) && (e.count | 0) > 0);
    return {
        draws: draws.length,
        draw_elements: draws.filter(e => e.op.startsWith('drawElements')).length,
        draw_arrays: draws.filter(e => e.op.startsWith('drawArrays')).length,
        vertices: draws.reduce((n, e) => n + (e.count | 0), 0),
        gl_ops: gl.length,
    };
}

// ---- the acts ---------------------------------------------------- //
// An act reports what it did, so a check can say the input it needed
// was not there at all rather than "nothing changed".

// A value the control is not already at: half a range away, clamped.
function otherValue(el) {
    const num = (v, d) => (v === undefined || v === null || v === '' || isNaN(Number(v))
        ? d : Number(v));
    const min = num(el.attrs.min, 0);
    const max = num(el.attrs.max, 100);
    const cur = num(el.value !== '' ? el.value : el.attrs.value, min);
    const lo = Math.min(min, max), hi = Math.max(min, max);
    const pick = (cur - lo) < (hi - lo) / 2 ? hi : lo;
    return String(pick === cur ? (lo + hi) / 2 : pick);
}

function driveControl(w, el) {
    const acts = [];
    for (const type of ['input', 'change']) {
        if (!(el.listeners[type] || []).length) continue;
        w.driven.add(el);
        el.value = otherValue(el);
        w.fire(el, type, { value: el.value });
        acts.push(`${el.localName}#${el.attrs.id || '?'} ${type}=${el.value}`);
    }
    if ((el.listeners.click || []).length) {
        w.fire(el, 'click', {});
        acts.push(`${el.localName}#${el.attrs.id || '?'} click`);
    }
    return acts;
}

// A drag across the middle of the canvas: down, three moves, up --
// on the canvas and, for programs that track the pointer on the
// window, there too.
function actPointerDrag(w) {
    const acts = [];
    const targets = [w.byId.get('c'), 'window', 'document'].filter(Boolean);
    const path = [[200, 300], [340, 280], [480, 260], [600, 240]];
    for (const t of targets) {
        const at = (x, y) => ({ offsetX: x, offsetY: y, clientX: x, clientY: y,
                                movementX: 60, movementY: -10, buttons: 1, button: 0 });
        let n = 0;
        n += w.fire(t, 'pointerdown', at(...path[0]));
        n += w.fire(t, 'mousedown', at(...path[0]));
        for (const [x, y] of path.slice(1)) {
            n += w.fire(t, 'pointermove', at(x, y));
            n += w.fire(t, 'mousemove', at(x, y));
        }
        n += w.fire(t, 'pointerup', at(...path[path.length - 1]));
        n += w.fire(t, 'mouseup', at(...path[path.length - 1]));
        if (n) acts.push(`drag on ${t === 'window' || t === 'document' ? t : 'canvas'}`
                         + ` reached ${n} listeners`);
    }
    return acts;
}

function actKeys(w) {
    const acts = [];
    for (const key of ['ArrowRight', 'ArrowUp', 'w', 'a', ' ']) {
        const n = w.fire('window', 'keydown', { key, code: key })
            + w.fire('document', 'keydown', { key, code: key });
        if (n) acts.push(`key ${key}`);
    }
    return acts;
}

// every control, every button, plus keyboard and pointer -- the whole
// vocabulary of "the user did something"
function actAll(w) {
    const acts = [];
    for (const el of w.inputs()) acts.push(...driveControl(w, el));
    for (const el of w.buttons()) {
        if ((el.listeners.click || []).length) {
            w.fire(el, 'click', {});
            acts.push(`button#${el.attrs.id || '?'} click`);
        }
    }
    for (const el of w.nodes) {
        if (el.localName === 'input' || el.localName === 'button') continue;
        for (const type of ['click', 'pointerdown', 'pointermove', 'change'])
            if ((el.listeners[type] || []).length) {
                w.fire(el, type, { offsetX: 400, offsetY: 300,
                                   clientX: 400, clientY: 300, buttons: 1 });
                acts.push(`${el.localName} ${type}`);
            }
    }
    acts.push(...actKeys(w));
    acts.push(...actPointerDrag(w));
    return acts;
}

function actNothing() { return []; }

function actInput(i) {
    return w => {
        const els = w.inputs();
        if (!els[i]) return [];
        return driveControl(w, els[i]);
    };
}

// ---------------------------------------------------------------- //
// 4. checks
// ---------------------------------------------------------------- //
// One entry per kind.  A handler gets (spec, ctx) and returns
// {ok, detail} or {manual, detail}.  ctx.run(key, act) memoizes a
// scenario so several checks can share one run.

const PROJ_NAME = {
    page: 'frame command stream and page state',
    draws: 'frame command stream',
    text: 'page text',
};

// The one judgement every interaction check is made of: does doing
// this change what the user sees, THROUGH this projection.  Decided
// differentially -- an animating picture changes by itself, and a
// same-vs-same comparison would call that interactivity.
async function differs(ctx, key, act, label, by = 'page') {
    const project = PROJECT[by];
    const base = await ctx.run('base', actNothing);
    const base2 = await ctx.run('base2', actNothing);
    if (project(base) !== project(base2))
        return { ok: false, nondet: true,
                 detail: `two identical runs with no input already disagree, so `
                         + `${label} cannot be judged (an unfrozen clock or random `
                         + `source sits on the render path)` };
    const with_ = await ctx.run(key, act);
    if (!with_.ok)
        return { ok: false,
                 detail: `${label}: the run threw once input was injected: `
                         + `${with_.error && with_.error.message}` };
    const acted = (with_.actions || []).length;
    if (!acted)
        return { ok: false,
                 detail: `${label}: nothing on the page has a listener registered, `
                         + `so the input has nowhere to go` };
    if (project(with_) === project(base))
        return { ok: false,
                 detail: `${label}: ${acted} input(s) synthesized `
                         + `(${with_.actions.join('; ')}), after which the `
                         + `${PROJ_NAME[by]} is byte for byte what it was with no input` };
    return { ok: true,
             detail: `${label}: after ${acted} synthesized input(s) `
                     + `(${with_.actions.join('; ')}), the ${PROJ_NAME[by]} changed` };
}

export const CUSTOM = {
    // -- static structure --
    dom_text_matches: (s, ctx) => {
        const re = new RegExp(s.pattern, s.flags || '');
        const t = ctx.base.postText;
        // ONE evaluation, reused.  A RegExp with the g or y flag
        // carries lastIndex between calls, so testing twice gave the
        // verdict and the explanation different answers: pattern
        // `hello` with flag g against the text `hello` returned
        // {ok: true, detail: 'page text does not match /hello/'}.  A
        // result that contradicts its own explanation is worse than
        // either half alone -- whichever one the reader believes, the
        // other was there to be believed instead.
        const hit = re.test(t);
        return { ok: hit,
                 detail: `page text ${hit ? 'matches' : 'does not match'} /${s.pattern}/` };
    },
    dom_text_min_length: (s, ctx) => {
        const n = ctx.base.postText.replace(/\s+/g, ' ').trim().length;
        return { ok: n >= s.n, detail: `${n} characters of readable text (want >= ${s.n})` };
    },
    dom_text_count: (s, ctx) => {
        const re = new RegExp(s.pattern, (s.flags || '').includes('g')
            ? s.flags : (s.flags || '') + 'g');
        const n = (ctx.base.postText.match(re) || []).length;
        return { ok: n >= s.min,
                 detail: `/${s.pattern}/ occurs ${n} times in the page text (want >= ${s.min})` };
    },
    element_count: (s, ctx) => {
        const c = ctx.base.tags[s.tag] || 0;
        const ok = c >= (s.min ?? 0) && (s.max === undefined || c <= s.max);
        return { ok, detail: `${c} <${s.tag}> element(s) (want >= ${s.min ?? 0}`
                             + `${s.max !== undefined ? `, <= ${s.max}` : ''})` };
    },
    // How many separate blocks of text the page has, whatever tags the
    // author reached for.  "three paragraphs" must not become "three
    // <p> elements": <div>, <li> and <section> are all legitimate.
    text_blocks_min: (s, ctx) => {
        const n = ctx.base.world.textBlocks().length;
        return { ok: n >= s.n, detail: `${n} separate block(s) of text (want >= ${s.n})` };
    },
    console_matches: (s, ctx) => {
        const re = new RegExp(s.pattern, s.flags || '');
        const hit = ctx.base.console.some(l => re.test(l));
        return { ok: hit,
                 detail: `/${s.pattern}/ ${hit ? 'appears' : 'never appears'} in console output` };
    },

    // -- drawing --
    draws_min: (s, ctx) => {
        const d = drawStats(ctx.base).draws;
        return { ok: d >= s.n, detail: `${d} draw call(s) inside frames (want >= ${s.n})` };
    },
    gl_op_present: (s, ctx) => {
        const hit = (ctx.base.gl || []).some(e => e.op === s.op);
        return { ok: hit, detail: `GL call ${s.op} ${hit ? 'occurred' : 'never occurred'}` };
    },
    uniform_present: (s, ctx) => {
        const hit = (ctx.base.gl || []).some(e => /^uniform/.test(e.op) && e.n === s.name);
        return { ok: hit,
                 detail: `uniform "${s.name}" was ${hit ? 'set' : 'never set'}` };
    },

    // -- animation: the picture changes with no input at all --
    animates: (s, ctx) => {
        const f = ctx.base.frames.filter(x => x.length);
        if (f.length < 2)
            return { ok: false,
                     detail: `only ${f.length} frame(s) with content were recorded, `
                             + `so animation cannot be judged` };
        const a = JSON.stringify(f[f.length - 2]), b = JSON.stringify(f[f.length - 1]);
        return { ok: a !== b,
                 detail: a !== b ? 'consecutive frames issue different commands (the picture moves)'
                                 : 'consecutive frames issue identical commands (the picture is still)' };
    },
    uniform_varies_over_time: (s, ctx) => {
        const vals = ctx.base.frames.map(fr => {
            const u = fr.filter(e => /^uniform/.test(e.op) && e.n === s.name);
            return u.length ? JSON.stringify(u.map(e => e.v)) : null;
        }).filter(Boolean);
        if (vals.length < 2)
            return { ok: false,
                     detail: `uniform "${s.name}" is set in fewer than two frames, `
                             + `so it cannot be judged to vary` };
        const ok = new Set(vals).size > 1;
        return { ok, detail: `uniform "${s.name}" took ${new Set(vals).size} distinct `
                             + `value(s) across ${vals.length} frames` };
    },

    max_vertices_per_frame: (s, ctx) => {
        const frames = ctx.base.frames.filter(f => f.some(e => DRAW_OPS.has(e.op)));
        if (!frames.length) return { ok: false, detail: 'no frame issued a draw command' };
        const worst = Math.max(...frames.map(f => f.filter(e => DRAW_OPS.has(e.op))
            .reduce((n, e) => n + (e.count | 0), 0)));
        return { ok: worst <= s.n,
                 detail: `at most ${worst} vertices in one frame (want <= ${s.n}, `
                         + `i.e. the picture comes from a shader rather than geometry)` };
    },
    some_uniform_varies_over_time: (s, ctx) => {
        // any uniform at all whose value differs between frames: the
        // spec cannot dictate what the author names it
        const seen = new Map();
        ctx.base.frames.forEach((fr, i) => {
            for (const e of fr) {
                if (!/^uniform/.test(e.op)) continue;
                const k = `${e.op}:${e.n}`;
                (seen.get(k) || seen.set(k, new Set()).get(k)).add(JSON.stringify(e.v));
            }
        });
        const varying = [...seen.entries()].filter(([, v]) => v.size > 1).map(([k]) => k);
        return { ok: varying.length > 0,
                 detail: varying.length
                     ? `uniforms varying over time: ${varying.join(', ')}`
                     : `${seen.size} uniform(s) recorded, none of which took a `
                       + `different value between frames` };
    },

    // -- interaction --
    input_count_min: (s, ctx) => {
        const n = ctx.base.world.inputs().length;
        return { ok: n >= s.n, detail: `${n} input control(s) on the page (want >= ${s.n})` };
    },
    // `by` picks the projection: "page" (default), "draws", "text"
    input_changes: (s, ctx) =>
        differs(ctx, `input${s.index}`, actInput(s.index),
                `control ${s.index + 1}`, s.by || 'page'),
    pointer_changes: (s, ctx) =>
        differs(ctx, 'pointer', actPointerDrag, 'dragging on the canvas', s.by || 'page'),
    keys_change: (s, ctx) =>
        differs(ctx, 'keys', actKeys, 'pressing the arrow keys', s.by || 'page'),
    // Every listed control must move the page, AND no two of them the
    // same way: one slider wired to both joints would otherwise pass
    // the per-control test twice over.
    inputs_change_independently: async (s, ctx) => {
        const by = s.by || 'page';
        const sigs = [];
        for (const i of s.indices) {
            const r = await differs(ctx, `input${i}`, actInput(i),
                                    `control ${i + 1}`, by);
            if (!r.ok) return r;
            sigs.push(PROJECT[by](await ctx.run(`input${i}`, actInput(i))));
        }
        const uniq = new Set(sigs).size;
        return { ok: uniq === sigs.length,
                 detail: `${sigs.length} control(s) each changed the ${PROJ_NAME[by]}, `
                         + `producing ${uniq} distinct outcome(s)`
                         + (uniq === sigs.length ? ''
                            : ' (two controls had exactly the same effect -- they are '
                              + 'not each driving a degree of freedom)') };
    },

    manual: s => ({ manual: true, ok: null, detail: s.note || 'needs human judgement' }),
};

// The fields each kind reads, declared beside the handlers so the two
// move together.  A misspelt field is the same failure as a misspelt
// spec key one level up: `by` mistyped silently selects the default
// projection and the check quietly asks a different question, `note`
// mistyped silently becomes the default manual text.  `kind` and
// `hint` belong to every entry.
export const CUSTOM_FIELDS = {
    dom_text_matches: ['pattern', 'flags'],
    dom_text_min_length: ['n'],
    dom_text_count: ['pattern', 'flags', 'min'],
    element_count: ['tag', 'min', 'max'],
    text_blocks_min: ['n'],
    console_matches: ['pattern', 'flags'],
    draws_min: ['n'],
    gl_op_present: ['op'],
    uniform_present: ['name'],
    animates: [],
    uniform_varies_over_time: ['name'],
    max_vertices_per_frame: ['n'],
    some_uniform_varies_over_time: [],
    input_count_min: ['n'],
    input_changes: ['index', 'by'],
    pointer_changes: ['by'],
    keys_change: ['by'],
    inputs_change_independently: ['indices', 'by'],
    manual: ['note'],
};
const ENTRY_FIELDS = ['kind', 'hint'];

// -> an error string, or null when the entry's fields are all known
export function checkEntryFields(entry) {
    // own-property lookup: a kind named "toString" or "__proto__"
    // would otherwise pick up an inherited member and throw here,
    // turning an unknown kind into a crash instead of a verdict
    const legal = Object.hasOwn(CUSTOM_FIELDS, entry.kind)
        ? CUSTOM_FIELDS[entry.kind] : undefined;
    // An unknown KIND is deliberately not gated here: it is reported
    // per entry, with the list of kinds, and it can never silently
    // pass -- so it stays a check failure.  A field is the opposite
    // case and needs this gate precisely because a misspelt one WOULD
    // pass, quietly asking a different question.
    if (!legal) return null;
    const bad = Object.keys(entry).filter(
        k => !legal.includes(k) && !ENTRY_FIELDS.includes(k));
    if (!bad.length) {
        // `by` names a projection, and that name indexes a table:
        // an unknown one must be refused rather than looked up, or
        // "toString" would select an inherited member instead of a
        // projection.  Own-property, for the same reason.
        // typeof first: a property key coerces, so ["page"] would
        // otherwise pass hasOwn and then select that projection
        if (legal.includes('by') && entry.by !== undefined
            && !(typeof entry.by === 'string'
                 && Object.hasOwn(PROJECT, entry.by))) {
            const kinds = Object.keys(PROJECT).map(k => `"${k}"`).join(', ');
            // JSON.stringify, not interpolation: ["page"] would
            // otherwise print as page and the message would name a
            // bad value that appears in the legal list
            return `unknown projection ${JSON.stringify(entry.by)} for check `
                   + `kind "${entry.kind}": "by" takes ${kinds}`;
        }
        return null;
    }
    const allowed = [...legal, ...ENTRY_FIELDS].map(f => `"${f}"`).join(', ');
    return `unknown field${bad.length > 1 ? 's' : ''} `
           + bad.map(k => `"${k}"`).join(', ')
           + ` for check kind "${entry.kind}": it takes ${allowed}`;
}

// ---------------------------------------------------------------- //
// 5. the pipeline
// ---------------------------------------------------------------- //

export const DEFAULT_CHECKS = { needs_draw: false, needs_interact: false, custom: [] };

// The whole top-level vocabulary of a check spec.  A key outside it
// is a typo or somebody else's schema, and a misspelt requirement
// silently NOT enforced is the worst outcome a verifier has -- so
// refuse it by name, from the CLI and the library entries alike.
export function assertCheckKeys(checks) {
    const legal = Object.keys(DEFAULT_CHECKS);
    const bad = Object.keys(checks || {}).filter(k => !legal.includes(k));
    if (bad.length)
        throw new Error(
            `unknown check spec key${bad.length > 1 ? 's' : ''} `
            + bad.map(k => `"${k}"`).join(', ')
            + `: a check spec takes ${legal.map(k => `"${k}"`).join(', ')}`);
    // one level down, same rule: an entry's fields must be ones its
    // kind reads.  (An unknown KIND stays a per-entry check failure --
    // it cannot silently pass, so it needs no gate here.)
    for (const entry of (checks && checks.custom) || []) {
        if (!entry || typeof entry !== 'object' || Array.isArray(entry))
            throw new Error('every entry in "custom" must be an object with a "kind"');
        const err = checkEntryFields(entry);
        if (err) throw new Error(err);
    }
}

// A wasm trap says four words and names no line.  These are the ones
// this toolchain actually produces, each with the Scheme-level cause;
// a new trap is a new row, not a change to the pipeline.
const TRAP_HINTS = [
    [/illegal cast/i,
     'a wasm type assertion failed: a value of one kind reached an operation '
     + 'that takes another -- car or cdr of something that is not a pair, '
     + 'vector-ref of something that is not a vector, or a number past the i31 '
     + 'fixnum range (|x| >= 2^29) used as an index, a %mem-* address or a '
     + 'character.  The bitwise operators take exact integers of any size, so '
     + 'a big number reaches such a path only through code that uses it as one'],
    [/array element access out of bounds|out of bounds/i,
     'a vector or string index went out of bounds.  Check whether the loop bound '
     + 'is the length or the last index'],
    [/null|dereferenc/i,
     'a null reference was dereferenced: most often get-element-by-id returned '
     + 'null (the page hosts only #app and #c), or an object that exists only in '
     + 'a real browser is absent from the mock world'],
    [/divide by zero|division/i, 'division by zero'],
    [/unreachable/i,
     'a wasm trap (out of bounds, a failed type assertion, division by zero, or '
     + 'the program calling error itself).  Whatever the program wrote to stdout '
     + 'is in the stdout field, and the Scheme-level error text is usually there'],
    [/memory access out of bounds/i,
     'linear memory out of bounds: a %mem-* write landed on an address fx-alloc! '
     + 'never handed out, or the allocation was sized too small'],
];
export function trapHint(msg) {
    const row = TRAP_HINTS.find(([re]) => re.test(msg));
    return row ? row[1] : null;
}

// ---------------------------------------------------------------- //
// Shaders: the one thing replay cannot judge for itself
// ---------------------------------------------------------------- //
//
// A recording context can say what a page asked for.  It cannot say
// whether a shader compiles, because deciding that is a compiler's job
// and the only compiler within reach is a real driver inside a browser.
// For as long as this file has existed the recorder answered
// COMPILE_STATUS with `true`, which meant every shader defect the tree
// can produce passed page verification, and looked like a check while
// doing it.
//
// The compiler lives in tools/cdp.mjs, which drives a browser over the
// devtools protocol.  Two things make that a soft dependency rather
// than an import:
//
//   * tools/ is not among the published `files`, and rt/ is, so a
//     static import would break the package for everyone installing it;
//   * a browser is not always present, and must not have to be.
//
// So it is loaded dynamically and every way of not getting there ends
// in a NAMED reason rather than in a pass.  A reason is not a failure:
// a machine with no browser cannot verify shaders and saying so is the
// honest report.  What is a failure is a shader a compiler refused.
//
// THE DIFFERENCE BETWEEN THOSE TWO IS LOAD-BEARING.  A browser that
// will not start is `unverified`, so a gate does not go red because a
// download failed; a shader that will not compile is `failed`, so a
// gate does go red for the thing this exists to catch.  Collapsing
// them either way undoes the point -- one direction restores the silent
// pass, the other makes the check flaky enough that someone turns it
// off.
export async function defaultShaderChecker() {
    let cdp;
    try {
        cdp = await import('../tools/cdp.mjs');
    } catch (e) {
        return { reason: 'the shader compiler harness (tools/cdp.mjs) is not '
                 + 'beside this copy of the runtime, as it is not part of the '
                 + 'published package' };
    }
    if (!cdp.findChrome || !cdp.findChrome()) {
        return { reason: 'no Chrome beside this tree, so no real GLSL compiler '
                 + 'could be reached' };
    }
    return {
        async check(pairs) {
            return cdp.withBrowser(async page => {
                const out = [];
                for (const p of pairs) {
                    out.push({ pair: p, result: await cdp.checkShader(page, p.vertex, p.fragment) });
                }
                return out;
            }, { timeoutMs: 120000 });
        },
    };
}

// Identical pairs are compiled once.  A page that builds the same
// program on several frames, or two programs from one shared vertex
// half, would otherwise pay a browser round trip per repeat, and the
// answer cannot differ between two identical strings.
function distinctPairs(programs) {
    const seen = new Map();
    for (const p of programs || []) {
        if (typeof p.vertex !== 'string' || typeof p.fragment !== 'string') continue;
        const key = `${p.vertex}\u0000${p.fragment}`;
        if (!seen.has(key)) seen.set(key, { vertex: p.vertex, fragment: p.fragment, ids: [] });
        seen.get(key).ids.push(p.id);
    }
    return [...seen.values()];
}

// One line per rejected half, naming the half and quoting the driver's
// own first line: a compiler's message carries a line number into the
// shader, and paraphrasing it would throw away the only part that says
// where to look.
function shaderFailureDetail(entry) {
    const { result } = entry;
    const parts = [];
    for (const half of ['vertex', 'fragment']) {
        const r = result && result[half];
        if (r && !r.ok) {
            parts.push(`${half}: ${String(r.log || '(no log)').split('\n')[0]}`);
        }
    }
    if (!parts.length && result && result.linked === false) {
        parts.push(`link: ${String(result.linkLog || '(no log)').split('\n')[0]}`);
    }
    return parts.join('; ') || 'refused, with no message';
}

export async function verifyBytes(bytes, checks = DEFAULT_CHECKS, opts = {}) {
    assertCheckKeys(checks);
    const spec = { ...DEFAULT_CHECKS, ...checks };
    const errors = [];
    const results = [];
    const cache = new Map();
    const runs = { n: 0 };
    const ctx = {
        run: async (key, act) => {
            if (cache.has(key)) return cache.get(key);
            const p = scenario(bytes, { ...opts, act }).then(t => { runs.n++; return t; });
            cache.set(key, p);
            return p;
        },
    };

    const base = await ctx.run('base', actNothing);
    ctx.base = base;
    if (!base.ok) {
        const e = base.error;
        errors.push({
            stage: 'smoke',
            // Two different stories, and the wrong one is worse than
            // none: an error inside a callback the page scheduled did
            // NOT happen as soon as the module ran, and telling someone
            // it did sends them to read the wrong part of their
            // program.  The message already carries `inside setTimeout`
            // or the like; the frame around it has to agree.
            message: base.exited !== undefined
                ? e.message
                : base.asyncErrors && base.asyncErrors.length
                ? `the module ran, and then a callback it scheduled threw: ${e && e.message}`
                : `the module threw as soon as it ran: ${e && e.message}`,
            file: null, line: null, col: null,
            hint: trapHint(String(e && e.message)),
            excerpt: base.stdout ? base.stdout.trim().split('\n').slice(-3).join('\n') : null,
        });
        return { ok: false, stage: 'smoke', errors, checks: results,
                 stats: { bytes: bytes.length, ...drawStats(base) }, stdout: base.stdout };
    }

    const stats = {
        bytes: bytes.length,
        frames: base.frames.length,
        ...drawStats(base),
        dom_text_len: base.postText.replace(/\s+/g, ' ').trim().length,
        elements: base.world.nodes.length,
        inputs: base.world.inputs().length,
        buttons: base.world.buttons().length,
    };

    let stage = 'done';

    // Shaders, before the stage checks, because a page whose shaders a
    // compiler refuses is broken in a way that outranks whether it drew
    // or reacted -- and because the answer is about the page rather
    // than about anything the caller asked for.
    // A page that links no shader program gets no row at all.  "Not
    // exercised" has to mean "there was something to check and it was
    // not checked", or every static page carries a line about a thing
    // it does not have and the line stops being read.
    const shaderPairs = distinctPairs(base.programs);
    if (shaderPairs.length) {
        if (opts.shaders === false) {
            // Even a deliberate skip is announced.  A run that quietly
            // omits the one check standing between a shader defect and
            // a pass is indistinguishable, in its output, from a run
            // where the shaders were fine -- which is the shape of the
            // hole this whole section exists to close, in miniature.
            results.push({ kind: 'shaders', manual: true,
                           detail: `NOT EXERCISED HERE (shader compilation was turned `
                                   + `off; the ${shaderPairs.length} shader program(s) `
                                   + `this page links were NOT compiled)` });
        } else {
            const checker = opts.shaderCheck !== undefined
                ? opts.shaderCheck : await defaultShaderChecker();
            if (!checker || !checker.check) {
                const why = (checker && checker.reason) || 'no shader compiler was supplied';
                results.push({ kind: 'shaders', manual: true,
                               detail: `NOT EXERCISED HERE (${why}; the ${shaderPairs.length} `
                                       + `shader program(s) this page links were NOT compiled, `
                                       + `and the recording context accepts every one of them)` });
            } else {
                let checked = null;
                let broke = null;
                try { checked = await checker.check(shaderPairs); }
                catch (e) { broke = e; }
                if (broke) {
                    // The compiler could not be RUN.  That is not the
                    // page's fault and must not be reported as if it
                    // were, or a gate goes red for a failed download.
                    results.push({ kind: 'shaders', manual: true,
                                   detail: 'NOT EXERCISED HERE (the shader compiler could '
                                           + `not be run: ${broke.message}; the `
                                           + `${shaderPairs.length} shader program(s) this `
                                           + 'page links were NOT compiled)' });
                } else if (checked.every(e => !e.result || !e.result.context)) {
                    results.push({ kind: 'shaders', manual: true,
                                   detail: 'NOT EXERCISED HERE (the browser gave no WebGL '
                                           + 'context, so nothing was compiled)' });
                } else {
                    const bad = checked.filter(e => {
                        const r = e.result;
                        if (!r || !r.context) return false;
                        return !(r.vertex && r.vertex.ok) || !(r.fragment && r.fragment.ok)
                               || r.linked === false;
                    });
                    const ok = bad.length === 0;
                    results.push({
                        kind: 'shaders', ok,
                        detail: ok
                            ? `${checked.length} shader program(s) compiled by a real GLSL compiler`
                            : `${bad.length} of ${checked.length} shader program(s) refused by a real GLSL compiler`,
                    });
                    if (!ok) {
                        if (stage === 'done') stage = 'shaders';
                        for (const e of bad) {
                            errors.push({
                                stage: 'shaders',
                                message: `a shader this page links does not compile -- ${shaderFailureDetail(e)}`,
                                file: null, line: null, col: null,
                                hint: 'the recording context used for page replay accepts '
                                      + 'any shader text, so this defect is invisible to '
                                      + 'every check except this one; the line number in '
                                      + "the message is the compiler's, into the shader "
                                      + 'source as emitted',
                                excerpt: null,
                            });
                        }
                    }
                }
            }
        }
    }

    if (spec.needs_draw) {
        const d = stats.draws;
        const ok = d > 0;
        results.push({ kind: 'needs_draw', ok, detail: `${d} draw call(s) inside frames` });
        if (!ok) {
            stage = 'draw';
            errors.push({
                stage: 'draw',
                message: `drawing was required, but ${base.frames.length} frames issued `
                         + `no drawElements/drawArrays at all`,
                file: null, line: null, col: null,
                hint: stats.gl_ops === 0
                    ? 'not one WebGL call happened: the program never did '
                      + '(fx-init! (get-element-by-id "c")), so this looks like a static '
                      + 'page rather than a rendering program'
                    : 'a context was obtained and resources were uploaded, but no frame '
                      + 'issued a draw command: check that the drawing happens inside the '
                      + 'fx-loop! callback, and that the vertex count is not zero',
                excerpt: null,
            });
        }
    }

    if (spec.needs_interact && stage === 'done') {
        const r = await differs(ctx, 'all', actAll, 'synthesized input', 'page');
        results.push({ kind: 'needs_interact', ...r });
        if (!r.ok) {
            stage = 'interact';
            errors.push({
                stage: 'interact', message: r.detail,
                file: null, line: null, col: null,
                hint: r.nondet
                    ? 'take Math.random / Date.now and friends off the render path, or no '
                      + 'judgement of "did the input do anything" can stand'
                    : 'interaction has to connect the input to rendering or to the DOM: read '
                      + "the event target's value, write it into a signal or a state variable, "
                      + 'and let that drive the next frame',
                excerpt: null,
            });
        }
    }

    for (const c of (spec.custom || [])) {
        const h = Object.hasOwn(CUSTOM, c.kind) ? CUSTOM[c.kind] : undefined;
        if (!h) {
            results.push({ kind: c.kind, ok: false, detail: `unknown check kind "${c.kind}"` });
            if (stage === 'done') stage = 'custom';
            errors.push({ stage: 'custom', message: `unknown check kind "${c.kind}"`,
                          file: null, line: null, col: null,
                          hint: `implemented kinds: ${Object.keys(CUSTOM).join(', ')}`,
                          excerpt: null });
            continue;
        }
        let r;
        try { r = await h(c, ctx); }
        catch (e) { r = { ok: false, detail: `the check itself threw: ${e.message}` }; }
        results.push({ kind: c.kind, spec: c, ...r });
        if (r.manual) continue;
        if (!r.ok) {
            if (stage === 'done') stage = 'custom';
            errors.push({ stage: 'custom', message: `${c.kind}: ${r.detail}`,
                          file: null, line: null, col: null,
                          hint: c.hint || null, excerpt: null });
        }
    }

    stats.scenarios = runs.n;
    const scored = results.filter(r => !r.manual);
    return {
        ok: stage === 'done',
        stage,
        errors,
        checks: results,
        stats,
        stdout: base.stdout,
        summary: `${scored.filter(r => r.ok).length}/${scored.length} checks passed`
                 + (results.length > scored.length
                    ? `, ${results.length - scored.length} need human judgement` : ''),
    };
}

export async function verifyFile(sourceFile, checks = DEFAULT_CHECKS, opts = {}) {
    assertCheckKeys(checks);           // before any compile work
    const t0 = Date.now();
    const c = await compile(sourceFile, opts);
    if (!c.ok) {
        return {
            ok: false, stage: 'compile', errors: c.errors, checks: [],
            stats: { bytes: 0, compile_ms: c.ms, total_ms: Date.now() - t0 },
            summary: 'did not compile',
        };
    }
    const r = await verifyBytes(c.wasm, checks, opts);
    r.stats.compile_ms = c.ms;
    r.stats.total_ms = Date.now() - t0;
    r.wasmFile = c.wasmFile;
    return r;
}

// ---------------------------------------------------------------- //
// CLI
// ---------------------------------------------------------------- //

export const VERIFY_USAGE = `Usage: goeteia verify <file.ss> [options]
  --needs draw,interact  require the draw and/or interact stage
  --checks <file.json>   a check spec (a literal JSON object also works)
  --json                 print the verdict as JSON and nothing else
  --out <report.json>    also write the JSON verdict to a file
  --wasm <out.wasm>      keep the compiled module (default: discarded)
  --script               compile with -O0 (faster, for quick feedback)
  --no-shaders           skip putting the page's shaders through a real
                         GLSL compiler (they are checked by default when
                         a browser is present; the report says which)
Exit status: 0 passed, 1 failed, 2 bad usage.  See docs/verify.md.`;

// The spec may be given as a path or written out on the command line.
// Reading the wider of the two costs one existsSync.
export function readChecks(arg) {
    const text = fs.existsSync(arg) ? fs.readFileSync(arg, 'utf8') : String(arg);
    let spec;
    try { spec = JSON.parse(text); }
    catch (e) {
        throw new Error(`--checks is neither a readable JSON file nor a JSON object: ${e.message}`);
    }
    if (!spec || typeof spec !== 'object' || Array.isArray(spec))
        throw new Error('--checks must be a JSON object');
    assertCheckKeys(spec);
    return spec;
}

// "draw,interact" -> {needs_draw: true, needs_interact: true}
export function parseNeeds(arg) {
    const out = {};
    for (const raw of String(arg).split(/[,\s]+/)) {
        const name = raw.trim();
        if (!name) continue;
        if (name === 'draw') out.needs_draw = true;
        else if (name === 'interact') out.needs_interact = true;
        else throw new Error(`--needs takes "draw" and/or "interact", not "${name}"`);
    }
    return out;
}

function report(r, source) {
    const lines = [];
    const said = new Set();
    for (const c of r.checks || []) {
        if (c.manual) { lines.push(`  --   ${c.kind}: ${c.detail}`); continue; }
        lines.push(`  ${c.ok ? 'ok  ' : 'FAIL'} ${c.kind}: ${c.detail}`);
        said.add(c.detail);
        said.add(`${c.kind}: ${c.detail}`);
    }
    for (const e of r.errors || []) {
        // an error that only restates a check adds nothing but its hint
        if (said.has(e.message)) {
            if (e.hint) lines.push(`       hint: ${e.hint}`);
            continue;
        }
        const where = e.file
            ? `${e.file}${e.line ? ':' + e.line : ''}${e.col ? ':' + e.col : ''}: ` : '';
        lines.push(`  FAIL ${e.stage}: ${where}${e.message}`);
        if (e.excerpt) lines.push(e.excerpt.replace(/^/gm, '       '));
        if (e.hint) lines.push(`       hint: ${e.hint}`);
    }
    lines.push(r.ok ? `ok   ${source}: ${r.summary}`
                    : `FAIL ${source} (stage ${r.stage})`);
    return lines.join('\n');
}

// The flags this CLI understands: the boolean ones, and the ones
// that take a value.  A misspelt option name has to be refused for
// the same reason a misspelt spec key is -- `--neds draw` would
// otherwise run with nothing required and report a pass.
export const VERIFY_BOOL_FLAGS = ['json', 'script', 'no-shaders'];
export const VERIFY_VALUE_FLAGS = ['needs', 'checks', 'out', 'wasm'];

export async function runVerify(argv) {
    const args = {};
    const pos = [];
    const badFlag = a => {
        const all = [...VERIFY_BOOL_FLAGS, ...VERIFY_VALUE_FLAGS]
            .map(f => `--${f}`).sort().join(', ');
        console.error(`goeteia verify: unknown option ${a}; this command takes `
                      + `${all}, --help\n${VERIFY_USAGE}`);
        return 2;
    };
    for (let i = 0; i < argv.length; i++) {
        const a = argv[i];
        if (a === '--json' || a === '--script' || a === '--no-shaders')
            args[a.slice(2)] = true;
        else if (a === '--help' || a === '-h') { console.log(VERIFY_USAGE); return 0; }
        else if (a.startsWith('--')) {
            const name = a.slice(2);
            if (!VERIFY_VALUE_FLAGS.includes(name)) return badFlag(a);
            // a value-taking flag left dangling is a typo, not a
            // request to run with nothing required
            const v = argv[++i];
            if (v === undefined) {
                console.error(`goeteia verify: ${a} needs a value\n${VERIFY_USAGE}`);
                return 2;
            }
            args[name] = v;
        }
        else pos.push(a);
    }
    if (!pos[0]) { console.error(VERIFY_USAGE); return 2; }

    let checks = { ...DEFAULT_CHECKS };
    try {
        if (args.checks) checks = { ...checks, ...readChecks(args.checks) };
        if (args.needs) checks = { ...checks, ...parseNeeds(args.needs) };
    } catch (e) { console.error(`goeteia verify: ${e.message}`); return 2; }

    const r = await verifyFile(pos[0], checks,
        { script: !!args.script,
          ...(args['no-shaders'] ? { shaders: false } : {}),
          ...(args.wasm ? { outFile: path.resolve(args.wasm) } : {}) });
    r.source = path.resolve(pos[0]);
    const json = JSON.stringify(r, (k, v) =>
        (k === 'world' || k === 'spec' ? undefined : v), 2);
    if (args.out) fs.writeFileSync(args.out, json);
    if (args.json) console.log(json);
    else console.log(report(r, pos[0]));
    return r.ok ? 0 : 1;
}

if (process.argv[1] &&
    import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href)
    runVerify(process.argv.slice(2)).then(c => process.exit(c));
