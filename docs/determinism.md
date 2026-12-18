# Numeric determinism

A golden test, a replayed reward, a fitted motion curve — each is an
equality between a value computed now and a value computed somewhere
else, earlier, possibly by a different build on a different engine.
This file says exactly which of those equalities the language
guarantees, which it does not, and what breaks the ones it does.

Everything here is checked, not asserted: `test/determinism-battery.ss`
is a fixed computation list that prints every result as an IEEE 754
bit pattern, and `test/determinism.mjs` runs it through six channels —
two compiler hosts by two targets, at both optimization levels — three
times each, and compares the whole output byte for byte. There is no
tolerance in that comparison and there is nothing to widen.

## What is guaranteed

**Every f64 operation is bit-identical on both targets.** `fl+ fl-
fl* fl/ flsqrt flfloor fltruncate fl<? fl=?` compile to wasm's
`f64.*` instructions and to JavaScript's `Number` operators. Both are
IEEE 754 binary64 with round-to-nearest-even, both are required to
return the correctly rounded result, and neither is permitted to
contract, reassociate or evaluate at a wider precision. A chain forty
matrix multiplies deep comes out the same on both — section
`m4scalar` runs exactly that.

**The optimizer does not change arithmetic.** `-O2` and `-O0` produce
the same bits, checked as two of the six channels. The passes move
boxing and allocation, not rounding.

**The transcendental functions are ours, not the host's.**
`flsin flcos fltan flasin flacos flatan flatan2` in `(gfx mat)` are
polynomial kernels written in Scheme over the guaranteed f64
operations. This is why they are deterministic: `Math.sin` is
implementation-defined in ECMAScript and differs between engines and
engine versions, so a library that called it would have no contract to
offer. Section `trig` sweeps all seven over 400 points and the two
inverse functions over their whole closed domain.

**`q-slerp`, `m4-inverse`, `m4-perspective`, `m4-look-at`,
`m4-frustum-planes` and the `(gfx gltf)` samplers inherit that
guarantee**, being compositions of the above. Sections `slerp` and
`gltf` pin them, the latter through a GLB assembled in staging memory
and sampled at 144 points across LINEAR rotation (shortest-path
nlerp), CUBICSPLINE translation and CUBICSPLINE rotation.

**The f32 lane kernels agree too.** `%f32x4-add! -sub! -mul! -scale!
-axpy! -dot` and therefore `m4-mul` with a scratch region, `m4s-mul!`,
`m4s-trs!` and `m4s-tqs!` are real SIMD on wasm and an emulation over
`Math.fround` and `Float32Array` stores on JS. They agree because f64
carries 53 bits and a correctly rounded f32 operation needs at most
2·24+2 = 50 of them: the emulation's f64 intermediate cannot
double-round on the way to the final f32 store. Section `m4simd`
covers it, including the aliasing case where the destination overlaps
a source.

**Integer arithmetic agrees at every width.** Fixnums are i31 on both
targets; past that, wasm runs its own base-2^14 limb representation
and JS rides the host's `BigInt`. Two entirely different mechanisms —
but every operation in the layer (`+ - * quotient remainder gcd` and
the comparisons) is *exact*, so agreement is forced rather than hoped
for. Section `intbits` sweeps both.

**Exact to inexact is one correctly rounded step.** `exact->inexact`
of a bignum or a ratio, `sqrt` of an exact integer, `string->number`
of a decimal, and the reader's decimal literals all round once, to
nearest, ties to even — the same answer an arbitrary-precision oracle
gives, on both targets and under both compiler hosts. This is a
guarantee the stack did *not* have before the battery existed; the two
defects that made it false are written up under *Where the rounding
lives*. Sections `bigfl` and `numlit` are the nails.

**`number->string` agrees.** The decimal printer is prelude code,
compiled to both targets from one source, so text goldens are as
stable as bit goldens — subject to the printer's own limits, below.
Section `fltext` pins it over ~1500 values.

**There is no parallelism to reorder.** The runtime is single
threaded; no reduction runs in an unspecified order, and no result
depends on how work was divided.

## What is NOT guaranteed

**NaN bit patterns.** The wasm specification lets an arithmetic NaN
carry any payload and either sign. Today both targets produce
`7ff8000000000000`, and section `edge` records that, but a future
engine may not. Never make a golden out of NaN *bits*; `number->string`
of any NaN is `+nan.0` on both, and that is stable.

**Anything computed by the host.** `js-eval` reaching `Math.sin`,
`Math.pow`, `Math.log`, `toFixed`, `toPrecision` or `Number.prototype
.toString` returns whatever that engine does. Those are outside the
contract by construction — that is the reason `(gfx mat)` implements
its own trigonometry.

**Time, entropy, and iteration over host objects.** `Date`,
`performance.now`, `Math.random`, and enumeration order of JS objects
crossing the bridge. A battery run with a single `Math.random()` in it
is caught by the three-runs-per-channel check, which is what that
check is for.

**Correct rounding below the subnormal floor — fixed.** This entry
used to describe a real accuracy limit. `$exact->fl` built a 53-bit
significand and scaled it by a power of two, which is exact until the
scale drives the value into the subnormal range: below
`2.2250738585072014e-308` the significand no longer fits, so each
further halving rounded *again*. The rounding decision was being made
at 53 bits for a result that had fewer, and the first rounding
absorbed the evidence the second one needed — "strictly above the
halfway point" arrived as "exactly at it", and ties-to-even sent it
the other way. Measured over 200 random decimals between `1e-323` and
`1e-305`, 26 were one ulp from the nearest double.

The bits are now dropped in one step, at the width the result
actually has, so the value is rounded once and the scaling afterwards
is exact. The same measurement is **0 of 200**, and re-running it
against a build of the previous commit still gives 28 — the check
distinguishes the two, which is the only reason the zero means
anything. `test/exact-to-flonum.ss` holds the boundary cases,
including the exact-halfway value whose carry crosses back into the
normal range.

It was never a determinism problem — both targets always agreed — and
that is exactly why it survived: every golden in the tree was stable,
and only a comparison against exact arithmetic could see it.

**Denormal flush.** Not a wasm or JS behaviour on any engine we
target, and section `edge` walks 80 values from 2^-1000 down past
the subnormal floor to zero to keep it that way — but it is an engine
property, not a language one.

**`eq?` on two numbers.** R6RS leaves it unspecified, and the two
targets use the answer differently: a large integer is a heap object on
wasm and a host `BigInt` on JS, so two separately computed copies of one
value are `eq?` on JS and not on wasm. An `eq`-keyed table whose keys
are computed numbers therefore behaves differently on the two targets.
Case D2a below has the reproduction and what to do instead.

**A few source literals compile to different constants under the two
compiler hosts.** stage0 reads a source file with Chez's reader, and
stage1 with goeteia's own; for these two kinds of literal the two
readers give different numbers, so the two builds of one file are not
the same program. Both are accepted and documented in
`docs/limits.md`, "Reading a number".

- **A mantissa width of 0 on a far exponent** (ledger R127). Chez's
  reader ignores the width once the exponent is past some point between
  2000 and 2999, so `1e3000|0` and `1e5000|0` are `+inf.0` in a stage0
  build and `0.0` in a stage1 build; `1e2000|0` is `0.0` in both. Only
  a width of 0 on such an exponent is affected.
- **A polar literal with a general angle** (ledger R131). Chez's reader
  takes the C library's `sin` and `cos`, and goeteia's reader its own
  (`docs/limits.md`, "Trigonometric accuracy"), so `1@2` has the
  imaginary part 0.9092974268256817 in a stage0 build and
  0.9092974268256551 in a stage1 build, and `1@0.0` has the real part
  1.0 and 0.9999999999939766. A polar literal with an exact zero angle
  (`1@0` is 1 in both), an exact zero magnitude, or an infinite or NaN
  angle gives the same constant in both.

## What breaks it

Ordered by how often it will actually happen.

1. **Calling the host for arithmetic.** `(js->number (js-eval
   "Math.sin(x)"))` is a golden that expires with the next browser
   release. Use `(gfx mat)`.
2. **Reading uninitialised or stale staging memory.** `fx-alloc!` is a
   bump allocator over the wasm linear memory and `fx-release!` hands
   the same bytes out again. A record that outlives the release reads
   whatever was written next. Nothing warns you; see the water-mark
   discipline in `lib/gfx/fx.ss`.
3. **Letting a value cross into f32 in one path and not the other.**
   `m4-mul` routes through the f32 SIMD kernels when `m4-scratch!`
   has been given a region — which `fx-init!` does automatically — and
   through boxed f64 when it has not. Same function, different
   results, decided by whether a canvas was attached. A headless
   golden and a rendered one are not comparable unless both set the
   same scratch state; the battery runs the two paths as separate
   sections for exactly this reason.
4. **Hashing or ordering by address.** Nothing in the language exposes
   an address as a number, but `fx-alloc!` returns one, and a
   computation seeded from an allocation offset is reproducible only
   while the allocation history is.
5. **Rebuilding the compiler.** A change to `src/prelude.ss` changes
   every program's arithmetic; a change to `src/compiler.ss` can
   change the constants it folds. `./build-self.sh` must reach its
   fixpoint and `./run-tests.sh` must stay green across all channels
   before any golden recorded with the old build is trusted.
6. **Comparing text instead of bits when the printer cannot tell them
   apart.** See the next section.

## The printer's limits, for golden TEXT authors

`display` and `number->string` on a flonum are not a
shortest-round-trip dtoa. The printer is `$display-flonum` in
`src/prelude.ss`, and it is the same code on both targets, so it is
*stable* — but it is lossy, and a text golden inherits the loss:

| value | prints as |
|---|---|
| `0.3` | `0.3` |
| `(fl+ 0.1 0.2)` | `0.300000000000` |
| `(fl/ 1.0 3.0)` | `0.333333333333` |
| `123456.78901234567` | `123456.789012345674` |
| `1000000000.0` | `1000000000.0` |
| `1700000000000.0` | `1700000000000.0` |
| `(fl/ 1.0 0.0)` | `<big-flonum>` |
| `(fl* -1.0 0.0)` | `-0.0` |
| `(fl/ 0.0 0.0)` | `+nan.0` |

Three consequences:

* **Infinities have no decimal expansion**, so they print as
  `<big-flonum>` and `-<big-flonum>` — a token, not a number, and
  `string->number` gives `#f` for it. A magnitude ceiling used to sit
  here too: the integer part went through an i31 fixnum and gave up
  above 536870911, so a text golden over world-space coordinates or
  timestamps compared two literal strings that said nothing. It is
  gone; the integer part is now exact at any magnitude a double holds.
* **Twelve fractional digits, then truncation.** Two doubles that
  agree to 12 decimals print identically, so a text golden cannot see
  a low-bit difference. Section `fltext` pins the printer; the bit
  sections are what pin the values.
* **Negative zero prints as `-0.0`.** It did print as `0.0` — the sign
  survived in the bits and in arithmetic but not in the text, and a
  text golden could not tell the two zeros apart. The printer now asks
  for the sign the only way a zero can be asked (`(fl/ 1.0 x)` is
  `-inf` for one and `+inf` for the other), so text, bits and
  arithmetic agree. `(json->string -0.0)` is `"-0.0"` accordingly,
  which is what `(igropyr json)` emits as well — measured on
  2026-08-28, on all three of its paths, and a fact about the two
  implementations rather than a convention negotiated between them.

Use bit patterns when the golden is about numbers. Reading them back
costs three lines:

```scheme
(define $buf (fx-alloc! 16))
(define (f64-bits x)                    ; 16 hex digits, big-endian
  (%mem-f64-set! $buf x)
  (let loop ((i 7) (acc ""))
    (if (< i 0) acc
        (loop (- i 1)
              (let ((b (%mem-u8-ref (+ $buf i))))
                (string-append
                 acc (string (string-ref "0123456789abcdef" (quotient b 16))
                             (string-ref "0123456789abcdef" (remainder b 16)))))))))
```

There is no `%f64-bits` primitive; the store-and-read-back above is
the whole technique, and it is exact because `%mem-f64-set!` stores
the double unchanged.

## Where the rounding lives

`exact->inexact` of a bignum, of a ratio, and the reader's decimal
literals all round in exactly one place: `$exact->fl` in
`src/prelude.ss`. That is deliberate. Two of the three used to round
separately, and each of the two was wrong in its own way — one across
the targets, one across the compiler hosts. Both defects are recorded
below because their witnesses are now regression nails in the battery,
and because the shape of the mistake is worth keeping.

The routine scales the exact numerator against the exact denominator
until the quotient lands in [2^53, 2^54), which puts 53 surviving bits
plus a guard bit in the quotient and the sticky bit in the division
remainder; it rounds to nearest with ties to even; and only then does a
53-bit significand and a power of two cross into f64, both of which f64
represents exactly. Every step before that happens in the exact integer
layer, which the two targets are already forced to agree on — every
operation in that layer being exact.

**If you touch it, these are the nails.** Reverting the ratio branch of
`$->fl` to two conversions and a division puts 62 of section
`numlit`'s 600 literals back into disagreement between the compiler
hosts; reverting `$bn->fl` to its limb accumulation puts 8 of section
`bigfl`'s conversions back into disagreement between the targets. Both
were re-run in that state to confirm the battery still catches them.

### D1 — the self-hosted compiler rounded decimal literals differently
*(fixed; witnesses kept as section `numlit`)*

**Symptom**: the same source compiled by `bin/goeteiac` (Chez-hosted)
and by `rt/compile.mjs goeteia.wasm` (self-hosted) emitted different
f64 constants, so the two builds were not the same program. **62 of
600 random 17-significant-digit literals** differed, always by one ulp,
with the Chez-hosted side correct in all 62.

Witness — `0.42451918914251396`:

| build | before | after |
|---|---|---|
| `bin/goeteiac` | `3fdb2b5288790eec` | `3fdb2b5288790eec` |
| `rt/compile.mjs goeteia.wasm` | `3fdb2b5288790eeb` | `3fdb2b5288790eec` |
| correctly rounded | `3fdb2b5288790eec` | |

**Cause**: the Chez host parses the literal with Chez's reader, which
is correctly rounded. The self-hosted compiler parses it with
`%parse-decimal`, whose comment said "exact digits over a power of ten,
converted to a flonum in one rounding — deterministic across hosts,
unlike floating-point accumulation". The intent was right and the code
did not implement it: it built the exact ratio and handed it to
`$->fl`, which converted numerator and denominator to f64 *separately*
and divided. Past 17 significant digits the numerator no longer fits 53
bits, so that was three roundings, not one.

**Now**: the decimal reader (`%decimal->flonum`, through
`%apply-exactness`; `%parse-decimal` until ledger R115 merged the
number recognizers) and the ratio branch of `$->fl` both call
`$exact->fl`, so the comment describes the code. All 600 literals agree
between the hosts and all 600 match an arbitrary-precision oracle.
Runtime `string->number` shares the path: over 500 17-digit decimals it
was one ulp off on 52 and is now off on none.

### D2 — the wasm target rounded wide integers differently from JS
*(fixed; witnesses kept as section `bigfl`)*

**Symptom**: `exact->inexact` of an integer wider than 53 bits, and
everything downstream of it (`sqrt` of an exact integer, an exact
division reaching float, a parsed asset's fixed-point accumulator),
differed by an ulp between the two targets.

Witness — `3^54 + 7` = 58149737003040059690390176:

| target | before | after |
|---|---|---|
| wasm | `45480cd7c79aad10` | `45480cd7c79aad11` |
| JS | `45480cd7c79aad11` | `45480cd7c79aad11` |
| correctly rounded | `45480cd7c79aad11` | |

**Cause**: `$bn->fl`. The whole bignum layer is split by target — limbs
on wasm, host `BigInt` on JS — and every other operation in it is
exact, so agreement is forced. `$bn->fl` was the one operation in the
layer that has to *round*, and it was the one that diverged: the wasm
branch accumulated base-16384 limbs in f64, rounding once per limb,
against the JS branch's single correctly rounded `Number(bigint)`.

**Now**: the wasm branch defers to `$exact->fl`; the JS branch keeps
`Number(bigint)`, which is already one correct rounding and is faster.
Two mechanisms, one answer, pinned against each other by section
`bigfl` — degeneracy rather than a shared implementation, which is
worth more: a defect would have to occur twice, identically, to pass.

Verified over 833 conversions (bignums, ratios, `sqrt` of exact
integers, and `1/n` for large `n`): both targets identical, none off
the oracle.

### D2a — `eq?` on two large integers answers differently on the two targets

Not a rounding, and not fixed: a divergence that D2's reasoning did not
cover, found by a consumer of `(sim random)` and reproduced here.

```scheme
(define k1 (* 999999 1000003))
(define k2 (* 999999 1000003))
(eq? k1 k2)                     ; wasm => #f     JS => #t

(define h (make-eq-hashtable))
(hashtable-set! h k1 'stored)
(hashtable-ref h k2 'missing)   ; wasm => missing   JS => stored
```

**Cause**: the same split D2 names, reaching a place D2 did not look.
On wasm a large integer is a heap object, so `eq?` compares identity
and two separately computed copies are distinct; on JS it is a host
`BigInt`, a primitive, so `eq?` compares by value. D2 argued that the
bignum layer agrees because every operation in it except one is exact —
which is true of the *arithmetic*, and `eq?` is not arithmetic. The
premise quietly excluded the identity predicates, and nothing pointed
that out until an `eq`-keyed table full of computed bignums behaved
differently on the two targets.

**Standing**: R6RS leaves `eq?` on numbers unspecified, so neither
answer is wrong and no correction is available. It is written down
because this project's promise is that the two targets agree, and an
unspecified corner where they do not is exactly what a reader of that
promise needs to know.

**What it means in practice**: an `eq`-keyed table whose keys are
computed numbers is not portable between the targets. Key such a table
on a fixnum (the range ends at 2^29), on a symbol, or use `equal?`
hashing. `test/sim-random.ss` carries the scar: its long-run check
first used `(prev * 1000003 + v)` as a key, which is a bignum, so on
wasm almost every lookup missed for a reason unrelated to what the cell
was asking, and a generator with a period of 65536 passed it.

### D3 — the two hosts disagreed about a string line continuation
*(fixed; witness kept as `test/string-continuation.ss`)*

**Symptom**: a source file whose only unusual feature was a string
literal broken across lines compiled to *different bytes* on the two
hosts — 182515 against 182521 for `test/sexpr-anchors.ss`, and a
different `--js` text as well. Both binaries ran and both printed `#t`,
so nothing but the cross-host comparison could see it.

Witness — `"a\<newline>  b"`:

| host | before | after |
|---|---|---|
| stage0 (Chez's reader) | length 2 | length 2 |
| stage1 (self-hosted) | length 5 | length 2 |
| R6RS §4.2.5 | length 2 | |

**Cause**: `%read-string` in `src/prelude.ss` had no case for a line
continuation. R6RS says a backslash followed by intraline whitespace, a
line ending and more intraline whitespace stands for **nothing** — it is
how a long literal is broken across source lines, and it is not an
escape. The pair fell through to `%read-escape`'s `else`, which returns
the byte itself, so it became a newline and the following indentation
survived with it. Chez elides the continuation correctly, so the two
readers built different strings from the same bytes.

**Why it surfaced now**: nothing in the tree had ever used the escape.
The first file to use it was a test, and the cross-host check turned
red the same day. That is the shape this document exists for — the
defect was three years' worth of latent and cost nothing until a source
file exercised it, and no amount of running the programs would have
found it, because both hosts' programs *worked*.

**Family**: D1 was decimal literals read differently, this is a string
escape read differently. Both are the reader disagreeing with Chez about
what a literal denotes, and both were invisible to every test that only
checked what a program does.

### What the D1 and D2 fixes cost

`goeteia.wasm` grows from 439602 to 448085 bytes. The whole delta is
the new prelude code: rebuilding from the pre-fix prelude reproduces
the committed `goeteia.wasm` byte for byte, and the compiler sources
contain no decimal literals at all, so nothing the compiler reads
changed its reading. `./build-self.sh` reaches its fixpoint, and three
consecutive rebuilds are byte-identical.

## Running it

```sh
node test/determinism.mjs          # all six channels, three runs each
./run-tests.sh                     # includes the above and the oracle line
```

The battery alone, with its full value list, for locating a
divergence:

```sh
printf v > /tmp/verbose.input
./bin/goeteiac test/determinism-battery.ss /tmp/b.wasm
node rt/run.mjs /tmp/b.wasm /tmp/verbose.input
```

Without an input byte it prints one line of per-section digests, which
is what `run-tests.sh` compares against the `;; expect:` header.
