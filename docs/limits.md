# Known limits and sharp edges

Every entry here was hit in real use.  Each gives the symptom you
will actually see, the cause, and the workaround — in that order,
because the symptoms are usually far away from the causes.  Read
this file before debugging anything that "makes no sense"; both
humans and coding agents lose the most time to the first two
entries.

## Numbers across the JS boundary

**Symptom**: `RuntimeError: ref.cast failed to cast reference to
target heap type` the moment a value from JavaScript meets float
arithmetic — often only on SOME inputs, so the code appears to work
until a slider hits an integral position.

**Cause**: `js->number` returns a *fixnum* whenever the JS value is
integral (`0`, `1`, a slider at an exact stop), and a flonum
otherwise -- except a JavaScript `-0`, which comes back as the flonum
`-0.0` so that its sign is kept.  The `fl+ fl- fl* fl/` family traps on fixnum
operands — they do not coerce — and the `fl` comparisons raise `&assertion`
for one ("not a flonum", since 2026-11-15).

**Workaround**: normalize at the boundary, once:

```scheme
(define (num v) (exact->inexact (js->number v)))
```

Route every JS-sourced number through such a helper before it can
reach `fl` operators.  Do not sprinkle `exact->inexact` at use
sites; the call you forget is the one that traps.

## GLSL and WGSL reserved words are refused at generation time

**Symptom**: `glsl->string` raises `illegal local variable name: out
-- reserved in GLSL ES 1.00 (keyword)`, or `wgsl->string` raises
`illegal local variable name: let -- a WGSL keyword`, on a shader
that used to render.

**Cause**: the s-expression shader DSL passes identifiers through
verbatim, so naming a local `out`, `in`, `sample`, or `filter` used
to produce syntactically invalid GLSL — the shader failed to compile
inside the driver, the draw produced nothing, and nothing on the
Scheme side said a word.  Every position that introduces a name is
now checked against the GLSL ES 1.00 and 3.00 keyword and reserved
lists: `attribute` / `uniform` / `varying`, `(out loc T name)`,
uniform-block names and members, function names and parameters,
`local`, and a `for` index.  Identifiers beginning `gl_` and any
identifier containing `__` are refused too; both are reserved by
the specs.

**Workaround**: rename the identifier — the message gives the name
and which declaration introduced it.  Two things worth knowing
before you argue with it:

- Both dialects refuse the *union* of the two reserved lists, so
  `sample`, `filter`, `layout` and `smooth` are refused even when
  emitting ESSL 1.00, which does not reserve them.  The forms are
  dialect-neutral; accepting such a name would only move the blank
  frame to the day someone hands the same shader to
  `glsl300-vs->string`.
- *References* to built-ins (`gl_Position`, `gl_FragColor`,
  `gl_FrontFacing`) are untouched.  The check is about declarations,
  and only about names you introduce — the DSL's own structure words
  (the `out` heading an `(out 0 vec4 name)` form, `attribute`,
  `varying`, `uniform-block`) are not identifiers.

`glsl-check` runs the same check without rendering.

`(gfx wgsl)` closes the same hole on its side, with its own table:
`wgsl->string` (both form lists) and `wgsl-compute->string` refuse a
declared name that is a WGSL keyword or reserved word — the lists in
sections 16.1 and 16.2 of the W3C WGSL specification — at every
position that reaches the module as an identifier: `attribute` /
`uniform` / `varying`, `struct` names and members, `storage`
bindings, function names and parameters, `local`, and a `for` index.
`wgsl-check` runs it alone.  The two tables are deliberately *not*
translations of one another, and neither renderer is held to the
other's vocabulary:

- `in`, `out`, `inout` and `void` are GLSL keywords that WGSL leaves
  free, while `fn`, `let`, `var`, `loop`, `alias`, `override` and
  `mut` go the other way.
- WGSL reserves the two underscores as a *prefix* only (section 2.2),
  where GLSL reserves `__` anywhere — so `a__b` is a legal WGSL name
  and an illegal GLSL one.  A lone `_` is refused: in WGSL it is the
  phony-assignment token, not an identifier.
- `gl_` is a GLSL prefix rule and not a WGSL one.  `gl_Position`,
  `gl_FragColor` and `gl_FragCoord` are rewritten on the way into a
  WGSL module, so they never reach it as names at all.

A form list that renders for one backend can therefore be refused by
the other.  That is the honest answer — the two languages' reserved
sets simply differ — and it is better found at generation time than
as a blank canvas on whichever backend the page picks.

## Prelude gaps

**Since 2026-11-12** (ledger R20, first batch) `(rnrs)` also binds the
number predicates and rounding (`positive?` `negative?` `odd?` `even?`
`round` `ceiling` `finite?` `infinite?` `nan?` and the three `-valued?`
predicates, `exact-integer-sqrt`, `div-and-mod`, `div0-and-mod0`,
`boolean=?`, `symbol=?`, `greatest-fixnum`, `least-fixnum`,
`fixnum-width`); the list helpers (`exists` `for-all` `find` `memp`
`assp` `remp` `remove` `remv` `partition` `list-sort`) and every three-
and four-level `c[ad]r`; the case-insensitive character and string
comparisons with `char-foldcase`, `string-foldcase`, `char-upper-case?`
and `char-lower-case?`; `vector-sort` and `vector-sort!`; and the
bytevector copies, fills, list conversions, `s8` and 16-, 32- and
64-bit integer accessors (with an endianness argument and `-native-`),
`bytevector-uint-ref` and its three siblings, the four integer list
conversions, `endianness` and `native-endianness`.

**Since 2026-11-13** (second batch) it also binds the `fl` family but
for `flexp`, `fllog`, `flexpt`, `flasin`, `flacos` and `flatan`
(`fl<=?` `fl>=?` `fl>?` `flabs` `flmax` `flmin`, the `fl` predicates,
`flceiling` `flround`, the six `fldiv`/`flmod` procedures,
`flnumerator` `fldenominator`, `flsin` `flcos` `fltan` and
`real->flonum`); the whole `fx` family; the bitwise procedures on exact
integers of any size (`bitwise-not` `bitwise-arithmetic-shift`
`bitwise-bit-count` `bitwise-length` `bitwise-first-bit-set`
`bitwise-bit-set?` `bitwise-if` `bitwise-copy-bit` `bitwise-bit-field`
`bitwise-copy-bit-field` `bitwise-rotate-bit-field`
`bitwise-reverse-bit-field`); and `open-string-output-port`,
`call-with-string-output-port` and `open-string-input-port`.  The `fl`
and `fx` procedures are ordinary procedure calls, not the compiler's
unboxed flonum and fixnum paths: they answer as those would, slower.
`(gfx mat)` still exports `flsin`, `flcos` and `fltan`, now the
prelude's.

**Since 2026-11-13** (third batch) it also binds `case-lambda`; the
textual port procedures `get-char` `lookahead-char` `get-line`
`get-string-n` `get-string-n!` `get-string-all` `get-datum` `put-char`
`put-string` `put-datum` `flush-output-port` `port-eof?`
`textual-port?` `binary-port?` and `call-with-port`; and the hashtable
procedures `hashtable-copy` `hashtable-mutable?` `hashtable-clear!`
`hashtable-entries` `hashtable-equivalence-function`
`hashtable-hash-function` `symbol-hash` and `string-ci-hash`.

**Since 2026-11-13** (fourth batch) it also binds the enumerations
(`make-enumeration`, `define-enumeration` and the twelve `enum-set-`
procedures) and `rationalize`.

That is a breaking change for a program that defined one of these names
itself: a program may not define a name it imports, so such a program is
now refused and needs `(import (except (rnrs) finite?))` or the like, or
to drop its own definition.

Where these are narrower than R6RS:

- `finite?`, `infinite?` and `nan?` answer for flonums; every exact real
  is finite.  An exact number can be finite yet become `+inf.0`
  (`2^1024`) or `0.0` (`2^-1100`) once made inexact, which `+`, `-`, `*`
  and `/` do as soon as a flonum takes part and `sin` and `cos` always
  do; the `(gam ...)` libraries therefore check `(finite? (inexact x))`.
- Case folding covers `A` to `Z`, the range `char-upcase` and
  `char-downcase` cover.  Every other character folds to itself and is
  neither upper nor lower case, so `(char-upper-case? #\xC0;)` is `#f`
  where Chez answers `#t`, and `string-foldcase` does not expand a
  sharp s.  The `-ci` comparisons fold with `char-foldcase`.
- The comparisons (`=` `<` `>` `<=` `>=`, the `char` and `string`
  comparisons, `fl=?` and the other `fl` ones) take two or more
  arguments, and `not` is a procedure as well as a form (since
  2026-11-15).  Called with three or more arguments, or used as a value
  or through `apply`, a comparison checks every argument -- a number for
  `=`, a real for the others, a character, a string, a flonum -- and
  raises `&assertion` naming itself for one of the wrong type or for a
  single argument, also after a pair that is false.  A direct call with
  exactly two arguments is the binary primitive or procedure, as fast as
  before for two fixnums, and checked where it leaves them (since
  2026-11-15, ledger R93 and R102): `(< 2 'a)`, `(+ 1 'x)`, `(abs 'x)`,
  `(fl<? 1.0 'a)` and `(string<? "a" 1)` raise `&assertion` naming the
  operation, with "not a number", "not a real number", "not a flonum"
  or "not a string", the same answer as the n-ary path.  A character is
  the exception: it is an i31, as a fixnum is, and the fast path does
  not tell them apart, so `(+ #\a 1)` answers `#\b`, `(* #\a 2)` 194
  and `(char<? #\a 1)` an answer, on both targets (ledger R102b; telling
  them apart is a test on every arithmetic operation and comparison,
  which M50 priced at 3 to 5 points where it was added to the bitwise
  operators).  A comparison passed as a value --
  the equivalence of `(make-hashtable string-hash string=?)`, the order
  of a sort -- is the checking procedure, and each call of it pays for
  its argument list and its checks.
- `even?` and `odd?` answer `#f` for a flonum that is not a finite
  integer, where R6RS raises.
- `div-and-mod` and `div0-and-mod0` take exact integers only, as `div`
  and its siblings do (below).
- The bytevector integer setters reduce a value out of range to its low
  8*size bits, as `bytevector-u8-set!` stores 256 as 0, where R6RS
  raises, and the `-native-` forms do not require an aligned index.  An
  endianness other than `big` or `little` is refused ("unrecognized
  endianness"), and so is a list conversion of a bytevector whose
  length is not a multiple of the size (since 2026-11-13; before, the
  first read as `little` and the second left the partial element out).
- The `fl` procedures take flonums.  Given another real, each does what
  the primitive under it does with one: the comparisons and the
  arithmetic ones go through `fl<?`, `fl=?`, `fl+` and friends, which
  take a flonum's representation, so an exact argument is not a
  supported input; `flceiling`, `flround`, `fleven?` and `flodd?` are
  `ceiling`, `round`, `even?` and `odd?`, which take any real.
  `real->flonum` takes any real.  `fleven?` and `flodd?` answer `#f`
  for a flonum that is not a finite integer, where R6RS raises.
- An `fx` operation whose exact result is outside the fixnum range
  raises (`result is not a fixnum`, naming the procedure and its
  arguments); it never answers a bignum and never wraps.
  `fx+/carry`, `fx-/carry` and `fx*/carry` answer R6RS's two fixnums
  for width 30.  The bit positions and shift counts of the `fx`
  bit-field procedures are not refused on their own: one past the
  width is refused only when the result leaves the fixnum range, where
  Chez refuses the index or count itself.
- The console, string and file ports are textual and read one byte per
  character, so `get-char`, `get-line` and the `get-string-` procedures
  answer what `read-char` would: input outside ASCII arrives as one
  character per UTF-8 byte, where Chez decodes it.  The binary ports are
  the bytevector ports (`open-bytevector-input-port` and
  `open-bytevector-output-port`): `binary-port?` is `#t` for them and
  `#f` for every other port, a binary read on a textual port and a
  textual read on a binary one raise `&assertion`, and passing a
  transcoder to their constructors raises `&implementation-restriction`,
  since transcoders are not implemented.  `flush-output-port` has nothing to do: a string port keeps its
  text until it is read, and the console and a file port write each
  byte through as it is put.  On a file port the new procedures do what
  `read-char`, `peek-char` and `write-char` do with one;
  `call-with-port` closes it.
- `hashtable-copy` makes an immutable copy unless asked otherwise, and
  `hashtable-set!`, `hashtable-delete!`, `hashtable-update!` and
  `hashtable-clear!` refuse an immutable table ("the hashtable is
  immutable").  `hashtable-hash-function` is `#f` for an `eq` or `eqv`
  table.
- A `case-lambda` call no clause accepts raises, naming `case-lambda`
  and the number of arguments.
- Each `make-enumeration` makes a new enumeration type, so two calls
  over the same symbols make two types, and `enum-set-union`,
  `enum-set-intersection` and `enum-set-difference` refuse sets of two
  types.  `define-enumeration` refuses a symbol outside the set when
  the use is expanded (`no matching syntax-case clause`), not when it
  runs; the constructor procedure from `enum-set-constructor` refuses
  one when it is called.  `define-enumeration` defines two macros, so
  like any `define-syntax` it is supported at the top level and in a
  library, not in a body.
- `rationalize` answers exactly when both arguments are exact and
  inexactly when either is; an inexact pair is searched with its exact
  values, so it finds the same simplest rational as the exact search.
- The `bitwise-` procedures above take exact integers of any size, and
  so do `bitwise-and`, `bitwise-ior`, `bitwise-xor` and the two
  arithmetic shifts (see "Bitwise operations and big operands").
- `greatest-fixnum` is 2^29-1, `least-fixnum` is -2^29 and
  `fixnum-width` is 30 on both back ends (Chez: 61 bits).
- None of these check the types of their arguments beyond what the
  procedures they are built on check.

Still missing from R6RS, by group, for later batches of R20:
`flexp`, `fllog`, `flexpt`, `flasin`, `flacos` and `flatan` with
`expt`, `exp`, `log`, `angle` and the inverse trigonometric functions
(`flasin`/`flacos`/`flatan`/`flatan2` live in `(gfx mat)`); binary file
ports;
`current-error-port` and the `standard-` ports; `open-file-input-port`
and its siblings, transcoders (and with them `bytevector->string` and
`string->bytevector`), codecs, buffer modes, port positions and
custom ports;
the procedural record layer (the syntactic one is complete: see
"Records: parents, protocols and what is not there" below), Unicode
normalisation and title case.

`div`, `mod`, `div0` and `mod0` are present but accept **exact
integers only** — deliberately narrower than R6RS, which defines them
over the reals (ledger R143).  A flonum, a ratio or a zero divisor
raises.  There is no `modulo` (ledger R142): a program that uses it
does not compile.  `mod` is the floored operation and answers in
`[0,|d|)`, so it differs from R5RS `modulo` whenever the divisor
is negative
(`(modulo 7 -2)` is `-1`; `(mod 7 -2)` is `1`).  There is no `expt`
either — write the literal, or build it by multiplication.

**Since 2026-08-21** the reader handles a string **line continuation**
as R6RS §4.2.5 requires: a backslash followed by intraline whitespace, a
line ending and more intraline whitespace produces *nothing*, so a long
literal can be broken across source lines. A backslash followed by
intraline whitespace and then no line ending is now an **error**; before
that date it silently produced that byte, and the continuation itself
became a newline — which meant the same source read as two different
strings under this reader and under Chez's. See `docs/determinism.md`
D3.

## The `(rnrs)` component libraries are refused

`(import (rnrs base))`, `(rnrs lists)` and any other `(rnrs ...)`
component answer, by name:

```
component libraries of (rnrs) are not supported; write (rnrs)
```

`(rnrs)` itself is accepted. The refusal replaced something worse: both
drivers used to accept **any** spec beginning with `rnrs` and behave as
if `(rnrs)` had been written, so a program that looked portable was not,
and nothing said so.

Implementing the components is deferred rather than difficult. Doing it
means assigning every prelude binding to its R6RS component, and an
assignment made without the report's table in hand is a guess baked into
an exported contract: a wrong one makes a program compile here and fail
on another R6RS implementation, silently. A refusal that names the
remedy is the safe side of that trade.

## A program cannot yet define its own core keyword

A name excluded from `(rnrs)` with `except` may be defined by the
program, and its uses then reach that definition.  For procedures that
works.  For the names the compiler recognises by **spelling** it does
not: a use of the spelling still means the form, whatever the program
defined.  So since 2026-11-12 (ledger R43) a top-level or library
definition of one of these names is **refused where it is written**,
when the import clause does not bring the name in (it was excluded, or
is not exported at all):

```
Exception in goeteia: this names a core form, which a program cannot yet define for itself; choose another name: when
```

The names: `quote` `quasiquote` `unquote` `unquote-splicing` `if` `let`
`let*` `letrec` `letrec*` `lambda` `begin` `set!` `define` `do` `case`
`cond` `and` `or` `not` `when` `unless` `else` `=>`
`define-record-type` `import` `library` `apply` `assert` `guard`
`let-values` `let*-values` `endianness` `case-lambda`
`define-enumeration` `record-type-descriptor` `define-condition-type`.
Before, some of these definitions were
refused by accident with a message naming the wrong keyword, some
crashed the compiler, and the rest compiled and were silently ignored.

A library's private definition of such a name is not refused: library
privates are given the library's namespace before expansion, so the
library's own uses reach it.  An exported one is refused like a
top-level one.

A *variable* cannot be imported under one of these spellings either,
`apply` excepted: `(rename (only (rnrs) list) (list begin))` is
refused where it is written, with the same advice, and so is any
other clause that produces such a name (a `prefix` that yields `if`,
say).  Wherever the compiler recognises one of these spellings -- a
head after expansion, a `cond` clause's `else` or `=>`, a quasiquote's
`unquote` -- it reads the form, not the variable.  Under `apply`,
`call/cc` and `call-with-current-continuation` the imported variable
is reached everywhere, and the import is accepted.  Importing a
keyword under another keyword's name (a swap) is not affected.
Making a variable usable under these names is ledger R43c.

While the import clause still brings the name in, defining it is the
import rule's refusal (`imported name may not be defined; exclude it
with except`), as for any imported name.

A top-level definition of `call/cc`, `call-with-current-continuation`,
`parameterize`, `export`, `syntax-rules`, `syntax-case`, `with-syntax`,
`syntax`, `list`, `cons` or `vector` does take effect, and a program that excludes `define-syntax` may
define its own; none of these is refused.

Choose another name.  A **local** binding of any of these spellings is
a different matter: it shadows the keyword (next section).

## A local binding shadows a keyword

Since 2026-11-12 (ledger R43) whether a head names a keyword or a
variable follows its binding, not its spelling.  A name bound by
`lambda` (fixed, rest or improper formals), `let`, named `let`, `do`,
`letrec`, a procedure definition's formals, or a definition written
directly in a body, is a variable in its scope, whatever form its
spelling names: `(let ((if f)) (if 1 2 3 4))` calls `f`.  The
expander's own forms (what `when`, `do`, `case`, a record type and the
rest expand to) are not taken by such a binding, nor by a program's
macro of the same name.  `else` and `=>` in `cond` and `case`, and
`unquote`, `unquote-splicing` and `quasiquote` in a quasiquote, are the
auxiliary keywords only where no local binding of that spelling is in
scope.  An import that renames one keyword to another's name is
resolved once, so a swap can be written.

What is not done yet (ledger R43d, and R43b where named):

- A definition a macro produces in a body, or one inside a `begin` in a
  body, binds from where it stands, not over the whole body.  If its
  name is a core form's (`if`, `let`, `quote`, `apply` ...), a later
  *call* of it is refused: `... names a core form and is defined in
  this body by a macro or inside a begin; calling it is not supported
  -- write the definition directly in the body`.  A use of the spelling
  as syntax earlier in the body keeps that reading even when it runs
  after the definition.  A definition inside a `begin` in a body is not
  visible after expansion at all (unbound variable), and a late binder
  spelled `quote` or `set!` used as a value is fragile.
- Local `define-record-type` and local `define-syntax` are not
  supported.
- A program's macro named like a core or derived form is taken by the
  prelude's own templates (R43b): with a user `let` macro, the
  prelude's uses of `let` expand through it.
- `datum->syntax` whose context another macro application introduced,
  or a generated temporary, returns the datum bare; with a local binder
  of that spelling in reach it can answer wrongly, and nothing detects
  it.  A context the same application introduced names that
  application's identifiers.
- `free-identifier=?` in a transformer compares spellings: under a
  local `else` it says two identifiers are the same keyword.
- Symbols a procedural transformer builds from quoted data carry no
  mark, so a local binding at the use site captures them
  (`lib/web/sx.ss` emits `lambda`, `quote` and `list` this way).
- A pass that runs before expansion over library bodies reads `quote`,
  `quasiquote`, `define-syntax`, `define-record-type` and `case` by
  spelling: a local binding of one of them around a library-private
  name does not compile.
- Hygiene of ordinary variables (a template's free `x` against a
  user's local `x`) is decided by the back end's exact-token rule, not
  by the expander.
- The clause keywords of `define-record-type` and the target tags of
  `%target-case` under a local binding.

## Trigonometric accuracy

`sin` and `cos` reduce the argument with one rounded subtraction of
`k*2pi` and then evaluate one odd polynomial.  Two consequences are
worth knowing before trusting a digit:

**The bound degrades with amplitude.** Error is under `1e-9` measured
up to `|x| ~ 1e6`.  Past that the reduction itself is what loses
precision, because `k*2pi` is rounded once: at `2^29` the measured
error is about `2.4e-8`.  Nothing warns you; the answer just gets
less right the further out you go.

**Far enough out, the result is not even a number in range.**  At
`1e20`, `(sin 1e20)` is `0.0`, which means nothing about the angle; at
`1.070931672115544e40` both `sin` and `cos` come out `-inf.0`.
`field-contains?` in `(gam fields)` takes its capsule's direction from
these two values: it answers exactly for whatever they computed, and a
yaw whose sine or cosine is not finite describes no shape, so every
point is outside it -- `#f`, with no error.

**`tan` carries no absolute bound at all.** It is `sin/cos`, and for
`t = s/c` the first-order error is

```
dt ~ ds/c - s*dc/c^2
```

so the numerator's error is amplified by `1/cos x` and the
denominator's by about `1/cos^2 x`.  `tan` can therefore degrade far
faster than the two functions it is built from — measured `1.2e-9` at
`x = 942508`, where `cos x ~ 0.35`, nowhere near a pole and well
inside the `1e6` domain that holds for `sin`/`cos`.

At the poles it diverges outright, and **the sign of the divergence is
not a libm's**:

| x | goeteia | a host libm |
|---|---|---|
| `1.5707` | error ~`5.6e-8` | — |
| `1.5707963267948966` (pi/2) | `+inf` | ~`1.63e16` |
| `4.71238898038469` (3pi/2) | `-inf` | ~`+5.4e15` |

The mechanism is the reduction: it lands `cos` on **exactly** zero
where a libm's cosine is a tiny non-zero of a particular sign, so the
quotient overflows and takes its sign from the numerator alone.  A
caller that branches on `(fl<? (tan x) 0.0)` near a pole will disagree
with a host libm about which side it is on.  Away from the poles and
at small `|x|`, `tan` is as good as `sin`/`cos`.

`(gfx mat)`'s `flsin`, `flcos` and `fltan` are the same implementation
under other names — one polynomial for the whole system — so all of
the above applies to them unchanged.

**Polar literals carry this difference into source** (ledger R131).
`1@2` in a source file is read by Chez's reader at stage0, which uses
the C library's `sin` and `cos`, and by goeteia's own reader at stage1,
which uses these. They differ from about the 10th digit, and even at 0:
`(cos 0.0)` is 0.9999999999939766 here, so `1@0.0` differs between the
hosts as well. "Reading a number" lists the polar literals that give
the same constant on both. Making them all agree would need `sin` and
`cos` equal to the build machine's C library bit for bit; the host's
own `Math.sin` is not either.

## `magnitude`

`magnitude` answers as Chez does (since ledger R129), with one
difference in the last bit.

- **A real** gives its absolute value with its exactness:
  `(magnitude -5)` is 5, `(magnitude -7/3)` is 7/3, and an exact
  `-2^1100` gives the exact `2^1100`. A flonum gives its `flabs`, so
  `(magnitude -0.0)` is 0.0.
- **An exact non-real** gives the exact root when the sum of the
  squares of its parts is the square of a rational: `(magnitude 3+4i)`
  is 5 and `(magnitude 3/5+4/5i)` is 1. Otherwise it gives the inexact
  root, taken after an exact scaling by a power of four, so it does not
  overflow or underflow before the answer does: `1+i` gives
  1.4142135623730951, and the exact `2^600+2^600i` gives
  5.8683011947898095e180.
- **An inexact complex** is scaled by a power of two when its larger
  part is past 2^500 or below 2^-500, so `1e200+1e200i` gives
  1.414213562373095e200 and `1e-200+1e-200i` gives
  1.414213562373095e-200. An infinite part gives `+inf.0`, even beside
  a NaN; otherwise a NaN part gives `+nan.0`.
- **The last bit can differ from Chez's.** Chez's answer for an inexact
  complex is the C library's `hypot`, and this one is computed in IEEE
  operations, so it is the same on both targets. On 8008 sampled pairs
  the two differ by one unit in the last place on 17; on 7 of those it
  is this answer that is correctly rounded, and on 10 Chez's.
- An argument that is not a number is refused with `&assertion`, who
  `magnitude`, the argument as the irritant.

## `sqrt` and `abs`

`sqrt` of an exact rational gives the exact root when there is one, as
Chez does (since ledger R132): `(sqrt 25)` is 5, `(sqrt 4/9)` is 2/3,
`(sqrt 2^1200)` is the exact 2^600, and `(sqrt -4)` is the exact
`+2i`. R6RS allows an inexact answer for an exact argument; Chez gives
the exact one, and so does this.

- **Otherwise the root is inexact**, taken after an exact scaling by a
  power of four, as `magnitude` takes it, so an exact argument
  overflows or underflows only when its root does: 2^1201 gives
  5.8683011947898095e180 and -2^1201 gives
  0.0+5.8683011947898095e180i, where both gave an infinity before.
- **The last bit can differ from Chez's.** Chez converts a small
  argument to a double and takes its root, as this does after the
  scaling, but rounds the root of a big integer correctly. On 500
  sampled integers below 2^1500 the two differ by one unit in the last
  place on 68, and over 3400 sampled exact values they agree on 3106.
- **A flonum** is as before: `(sqrt 2.0)` is 1.4142135623730951 and
  `(sqrt -4.0)` is 0.0+2.0i.
- **A non-real argument gives the principal root** (since ledger R135;
  it was refused before): `(sqrt 3+4i)` is 2+i.

The root of a non-real, in detail. A unit of a flonum is the distance
between the doubles of its binade, and 2^-1074 for a subnormal or a
zero.

- **An exact argument** that is the square of an exact complex has that
  root, exact, at any size. Any other has an inexact root, each part
  within 0.86 of a unit of the true part, or 0.93 for a part at or below
  2^-1022. The argument is never converted to flonums first, so a part
  is `+inf.0` or `-inf.0` only when its true value is past the largest
  double or within a unit of it, and a small part beside a huge one is
  kept: -10^400+i gives 5e-201+1e200i.
- **An inexact argument** is answered in IEEE operations only, so wasm
  and js agree, and no finite argument overflows. The real part is
  within 3 units of the true part and the imaginary part within 4; when
  the argument's real part is below 0.0 it is the other way round. These
  are bounds for every argument; on 12,000,000 sampled ones the largest
  errors were 1.46 and 2.34 units.
- **Signs.** For an argument with no NaN part, the real part of the root
  never has its sign bit set, and the imaginary part has the sign bit of
  the argument's imaginary part, a negative zero included:
  `(sqrt -4.0+0.0i)` is 0.0+2.0i and `(sqrt -4.0-0.0i)` is 0.0-2.0i.
- **Zeros, infinities and NaNs** follow C99 (G.6.4.2). An infinite
  imaginary part answers an infinite real part even beside a NaN, and no
  sign or payload of a NaN in an answer is promised.
- **On the real axis** the two arms agree: for a flonum x other than a
  zero and a NaN, `(sqrt (make-rectangular x 0.0))` has the parts
  `(flsqrt (flabs x))` and 0.0, in the order the sign of x gives.
- **Against Chez.** The exactness of the answer is the same wherever
  Chez answers. The last digits of an inexact answer can differ:
  `(sqrt +2.0i)` is 1.0+1.0i here and
  1.0000000000000002+0.9999999999999998i in Chez, and 3,752,142 of the
  12,000,000 sampled inexact arguments differ. Of 540,000 sampled exact
  arguments Chez raises an error on 30, and it can lose the small part
  of a root: for -10^400+i it gives 0.0+1e200i.
- **Cost.** Exact arithmetic on big operands is slow on wasm (ledger
  R146), and the root of an exact non-real inherits it, as `magnitude`
  does: with integer parts of 1500 bits a call took about 2 s, and with
  rational parts whose numerators and denominators have 1500 bits, the
  worst case measured, one call took 32 s.

`(abs -0.0)` is 0.0 (since ledger R133), as in Chez, and so is
`(gcd -0.0 -0.0)`; every other answer of `abs` is as before.

## `exact` of a complex number and of a non-number

`exact` and `inexact->exact` are one procedure under two names.

- **An inexact complex** is converted part by part (since ledger R144;
  it came back unchanged before): `(exact 2.5+0.5i)` is 5/2+1/2i. An
  imaginary part that is zero, of either sign, leaves a real:
  `(exact 2.0+0.0i)` is 2.
- **A part that is an infinity or a NaN** is refused as a real one is,
  with `&assertion` and the message "no exact equivalent". The irritant
  is the part, and the imaginary one when neither part can be converted.
- **An argument that is not a number** is refused with `&assertion`, the
  argument as the irritant (since ledger R147; `(exact 'a)` was `a`
  before).
- **The refusal names `inexact->exact`** whichever of the two was
  called. Chez names `exact` for a value with no exact equivalent, and
  the procedure that was called for a non-number.

## `quotient` and `remainder` of flonums

`remainder` with a flonum argument is computed on the arguments' exact
values and made inexact (since ledger R139), so it is exact however
large the quotient: `(remainder 1e20 3.0)` is 1.0, `(remainder 1e22
7.0)` is 4.0 and `(remainder 1e300 1e200)` is 8.009687761905915e199,
as in Chez. A zero remainder is 0.0 whatever the signs.

`quotient` of a flonum is the truncation of the rounded division, as
Chez's: `(quotient 1e20 3.0)` is 3.333333333333333e19, which is not the
exact quotient, so past 2^53 q b + r need not equal the dividend.

Both take integers only (since ledger R140). An argument that is not
an integer, such as `7.5`, an infinity, a NaN, `1/2`, a complex number
or a non-number, is refused with `&assertion`, who `quotient` or
`remainder`, that argument as the irritant, the dividend checked first.
A zero divisor, exact or inexact, is refused with the zero as the
irritant.

The flonum division family, `fldiv`, `flmod`, `fldiv0`, `flmod0`,
`fldiv-and-mod` and `fldiv0-and-mod0`, takes flonums only (since ledger
R141). An exact argument is refused with `&assertion`, who the
procedure, the first argument that is not a flonum as the irritant;
it used to end the program.

`gcd` and `lcm` compute on the exact values of their arguments, so
`(gcd 1e300 1e200)` is 2^613 as a double, as in Chez.

## Exponent syntax: fixed, and the hint that named it is gone

This entry described a real limitation and no longer does. The
self-hosted reader had no `1e-9` / `1.5e3` syntax, so such a literal
was read as a *symbol* and surfaced as `unbound variable` — a message
so misleading that the compiler appended `exponent literals are not
supported by this reader -- write the constant out`.

The reader takes exponents now (`e` and `E`, with an optional sign),
along with `+1.5`, `.5`, `5.` and the `+inf.0` / `-inf.0` / `+nan.0`
spellings. The hint said something untrue once that was so, and was
removed from both backends; `test/reader-decimal.ss` holds the
acceptance face against Chez, and `test/reader-diagnostics.mjs` holds
what the messages say now.

The entry is kept rather than deleted because the message it quotes
was public: anyone who met that text and searched for it should land
here and be told it is obsolete, not find nothing.

## Character literals stop at U+007F

`#\a` and `#\space` work; `#\λ` is refused, by name, on both hosts:

```
a character literal above U+007F has no self-hosted spelling: #\λ
```

A character in this runtime is a byte, and a string is a sequence of
bytes, so there is no room in a character for a code point that needs
more than one. Non-ASCII text in a **string** is fine — write it
directly or as `\x3bb;`, both of which mean the same UTF-8 bytes.

The refusal is deliberate rather than incidental. The Chez-hosted
driver decodes source as UTF-8, so it *could* read `#\λ` as one
character; the self-hosted reader takes source as bytes and cannot.
Accepting it on one host would mean the two compilers disagreed about
which programs exist, which is worse than the limitation.

## `integer->char` takes a Unicode scalar value, and a character is not its `\x...;` spelling

`integer->char` accepts an exact integer in `0`..`#x10FFFF`, excluding
the surrogate block `#xD800`..`#xDFFF`, and refuses everything else by
name. That is R6RS's domain, and it is **wider than the character
literal limit above** on purpose: the literal limit exists because the
two hosts' readers must agree about which programs exist, and that
argument does not reach a value computed at run time.

It is also wider than the byte model, and the gap is worth stating
because it is a real deviation from R6RS rather than an oversight:

```
(char->integer (integer->char 256))                  => 256
(char->integer (string-ref (string (integer->char 256)) 0))  => 0

(string-length (string (integer->char 233)))         => 1
(string-length "\xE9;")                              => 2
(string=? (string (integer->char 233)) "\xE9;")       => #f
```

A character **holds** its value; the truncation to a byte happens when
the character is **stored in a string**. A string here is a sequence of
bytes, so a string literal's `\xE9;` names a code point and stores its
two UTF-8 bytes, while `(integer->char 233)` stored in a string is the
one byte `#xE9`. R6RS says a character and its hex spelling denote the
same thing; in this implementation they do not, above U+007F.

Narrowing `integer->char` to `0`..`255` would **not** close that gap --
the two spellings still differ, because the difference is about storage
and not about this procedure's range -- and it would start refusing
calls that work today. So the range is R6RS's and the storage question
is recorded here rather than answered by a side effect.

The conversions that name an encoding take the string's bytes as
UTF-8, which is what a string literal stores.  `string->utf16` and
`string->utf32` decode them, a byte that starts no UTF-8 sequence
becoming U+FFFD, and encode the code points; `utf16->string` and
`utf32->string` decode and write the code points into the string as
UTF-8, a lone surrogate, a code unit past U+10FFFF or a trailing odd
byte becoming U+FFFD.  A high surrogate followed by a unit that is not
a low one gives U+FFFD and that unit is then read on its own, as WHATWG
decodes; Chez drops the unit.  `string->utf8` and `utf8->string` copy
the bytes as they are: `utf8->string` keeps bytes that are not UTF-8,
where Chez replaces them (ledger R89).

## Comments

`;` to end of line, `#| ... |#` which **nests**, and `#;` which
comments out the next **datum** — not the next token, so `#;(1 2) 3`
reads as `3` and `(1 #;2 . 3)` reads as `(1 . 3)`. Two datum comments
in a row apply to two data: `#; #; 1 2 3` reads as `3`.

A `#|` with no `|#` and a `#;` with no datum after it are both refused
by name rather than treated as end of input.

## Number syntax beyond R6RS

The reader accepts two things R6RS does not define, deliberately and
for the same reason: refusing them would be more code than accepting
them.

**Fractions and exponents at any radix.** R6RS defines `<decimal R>`
for radix ten only, so `#o1.5e2` and `#x.8` are not standard. This
reader takes them, using one rule for every base: an exponent marker
is a letter of `e s f d l` (either case) that is **not a digit in the
current radix**, its digits are read in that radix, and it scales by a
power of that radix. So `#x1e3` is 483 — `e` is a hex digit there, so
there is no exponent to find — while `#o1e3` is 8³ = 512 and `#o1e8`
is refused, because `8` is not an octal digit. Restricting markers to
base ten would mean adding a guard whose only purpose is to reject
input the general rule already handles.

**What is still refused**: a numeral whose denominator is zero. Chez
reads `#i1/0` as `+inf.0`; this reader refuses it and says so, naming
`+inf.0`, `-inf.0` and `+nan.0` as the spellings that work. Accepting
it would mean deferring the division past the exactness prefix and
adding a separate `0/0`-is-NaN case — a second shape in the parser for
a spelling nobody writes. `test/number-face.tsv` records those rows as
a deliberate divergence from its oracle, and the list of them lives in
the generator so that regenerating the fixture cannot quietly restore
Chez's answer.

## Reading a number

`read` and `string->number` take the same numbers: one recognizer reads
a token for both (since ledgers R115, R117 and R119), so a numeral one of
them takes the other takes too. It reads R6RS's `<number>` in its
rectangular and polar forms, with the extension in the section above.

- **Prefixes.** At most one radix prefix (`#b`, `#o`, `#d`, `#x`) and at
  most one exactness prefix (`#e`, `#i`), in either order and either
  case: `#x10` and `#X10` are 16, `#e#x10` and `#x#e10` are 16, and
  `#i#x10` is 16.0. A second prefix of either kind is not a number.
- **Complex numbers** are `a+bi`, `a-bi`, `+bi` and `-bi`, and an
  imaginary part of one may be its sign alone: `+i`, `1-i`. The parts
  split at a sign that is not the first character and does not follow
  an exponent marker, so `1+2e-3i` is 1.0+0.002i. The marker is judged in
  the number's radix, so in hex, where `e` is a digit, `#x1e+2i` is
  30+2i.
- **Infinities and NaN** (`+inf.0`, `-inf.0`, `+nan.0`, and `-nan.0`,
  which reads as `+nan.0`) are taken in every radix and in either part
  of a complex number: `#b+inf.0`, `1.0+inf.0i`, `+inf.0+nan.0i`, and
  `+inf.0i`, which is 0.0+inf.0i. Texts such as `1.0+inf.0i` and
  `+inf.0i` used to read as symbols; they are numbers now, as R6RS
  says.
- **Exactness** applies to the whole number. `#e` gives the exact value
  (`#e1.5` is 3/2, `#e1.5+2.5i` is 3/2+5/2i) and `#i` the inexact one
  (`#i1/2` is 0.5). An infinity or a NaN has no exact value:
  `string->number` answers `#f` for `#e+inf.0`, as Chez does, and `read`
  refuses it with `&implementation-restriction`, who `read`.
- **`(string->number text radix)`** takes a radix of 2, 8, 10 or 16, an
  exact integer. Anything else, an inexact `16.0` among them, is refused
  with `&assertion`, who `string->number`, the radix as the irritant; a
  `text` that is not a string is refused first. Chez takes any radix
  from 2 to 36. R6RS names these four and has a prefix for each of them,
  so a text this reader takes can always say its radix itself. A radix
  prefix in the text replaces the argument: `(string->number "#b101" 16)`
  is 5. A third argument is refused with `&assertion`.
- **What is not a number.** `string->number` answers `#f`. `read` makes
  an unprefixed token a symbol, refuses a prefixed one with a lexical
  error that names the offending character and the radix, and refuses a
  zero denominator (`1/0`, `1/0+2i`) with a lexical error, as before.
  `string->number` answers `#f` for a zero denominator.
- **The mantissa width** (since ledger R121). A decimal may carry a
  width, `|p` in decimal digits: `1.5|53`, `1|53`, `1e3|53`, `#x1.8|11`,
  and in either part of a complex number, `1+1.5|53i` and `1.5|53+2|53i`.
  It may follow any decimal this reader takes, in any radix, but not a
  ratio (`1/2|53`), and it may not be empty (`1.5|`); those are not
  numbers. A width makes the number inexact unless `#e` says otherwise.
  - **The value is Chez's.** The exact value is rounded to p significant
    bits, ties to even, and that value is then converted to a double as
    any exact number is: `0.1|24` is 0.10000000149011612, `1.5|1` is
    2.0, and `1.5|0` is 0.0. R6RS asks for a p-bit significand where
    practical. Where the p-bit value is not itself a double, that makes
    two roundings, as in Chez: `7.36e-324|2` is 1e-323, and for p above
    53 the result can differ from the nearest double (only p = 53 is
    the nearest double). Chez is followed because stage0 reads source
    with Chez's reader, and a literal must compile to the same program
    on both hosts.
  - **`#e` keeps the width**, as in Chez: `#e0.1|24` is
    13421773/134217728, `#e1.5|0` is 0, and `#e1.5|53` is 3/2.
  - **A width above 10000 is refused**, as the exponent limit is and
    for the same reason (the rounding scales by 2^p): a lexical error
    from `read`, and `&implementation-restriction` from
    `string->number`, the text as the irritant. Chez has no bound, so
    `0.1|10001` is 0.1 there.
  - **The reader** reads a width wherever the whole token is a number:
    on a `|` in a token that began like a number, it reads on to a
    delimiter, and keeps the `|...|` meaning for every token that is not
    a number. `1.5|53|53` stays the symbol `1.55353`, `1|x|` the symbol
    `1x`, and `1.5|5x` a lexical error. R6RS has no `|...|` symbols, so
    a token its grammar makes a number is a number. That changes what
    a few tokens read as: `1.5|53 foo|` was the symbol `1.553 foo`, and
    is now 1.5 followed by an unclosed bar.
  - The printer writes no width. Chez writes one for a subnormal
    (`5e-324|1`).
- **The exponent limit.** A numeral whose exponent would scale it past
  10^10000, either way, is not built: the exact arithmetic it needs
  grows with the exponent the text chooses. Since ledger R122:
  - **An inexact text past the limit whose magnitude is surely outside
    a double's range** is answered from the place of its leading
    nonzero digit, without that arithmetic: `1e99999` is +inf.0,
    `-1e-99999` is -0.0, and `0e99999` is 0.0, as in Chez. In radix ten
    that is a leading digit at 10^309 or above (+inf.0), or at
    10^-325 or below (0.0); radix 2, 8 and 16 have their own bounds.
    Within the limit the exact path answers, and gives the same values.
  - **`#e` on all-zero digits** is exact 0 at any exponent: `#e0e99999`
    is 0.
  - **What stays refused:** `#e` on a nonzero text past the limit
    (`#e1e99999`; Chez builds the integer), and an inexact text past the
    limit whose magnitude is inside the double range, which takes a
    mantissa thousands of digits long. `read` refuses them with a
    lexical error, and `string->number` with
    `&implementation-restriction`, who `string->number`, the text as
    the irritant.
  - **One divergence from Chez is accepted** (ledger R127). Chez's own
    shortcut for huge exponents ignores the width from somewhere
    between 1e2000 and 1e2999, so `1e2999|0` is +inf.0 there; here a
    width of 0 gives 0.0 up to the limit. Only a width of 0 is
    affected, and only for exponents from about 2999 to 10000.
- **Polar notation** (since ledger R120) is `m@a`, a magnitude and an
  angle in radians. Each side is a real as this reader reads one, in
  any radix and under any prefix: a ratio, an exponent, a width, an
  infinity or a NaN. So `1@2`, `#x10@0`, `1.5|53@2` and `1e99999@2` are
  numbers. The value is `(make-polar m a)`.
  - **Exactness applies to each part first**, as in Chez: `#i1@0` is
    `(make-polar 1.0 0.0)`, `#e1@0.0` is 1 and `#e1.5@0` is 3/2. `#e`
    on a text whose value is not exact, a nonzero magnitude at a
    nonzero angle such as `#e1@2`, gets `#f` from `string->number` and
    `&implementation-restriction` from `read`, as `#e+inf.0` does.
  - **What is not a number:** any other text with an `@`. That is an
    empty side (`1@`, `@1`), a second `@` (`1@2@3`), and the two forms
    nested in each other (`1@2+3i`, `1+2i@3`, `1@2i`), which R6RS's
    grammar does not have. Such a token reads as before: a symbol when
    unprefixed, a lexical error when prefixed. A part's own refusal
    refuses the whole: `1/0@1` is a lexical error from `read` and `#f`
    from `string->number`.
  - **The value uses goeteia's own `cos` and `sin`**, which are not the
    C library's (see "Trigonometric accuracy"). stage0 reads source
    with Chez's reader, so a polar literal can compile to a different
    constant on the two hosts (ledger R131): `1@2` has the imaginary
    part 0.9092974268256817 at stage0 and 0.9092974268256551 at stage1,
    and `1@0.0` has the real part 1.0 at stage0 and 0.9999999999939766
    at stage1. A literal gives the same constant on both hosts when its
    angle is an exact 0 (`1@0`, `+inf.0@0`), when its magnitude is an
    exact 0 (`0@2`, `0@2.0`), or when its angle is infinite or a NaN
    and its magnitude is not an exact 0 (`1@+inf.0` is +nan.0+nan.0i on
    both). `string->number` at run time uses goeteia's `cos` and `sin`
    on both targets, so it gives the stage1 value.
- **`make-polar`** (since ledger R124) is bound: `(make-polar m a)` is
  m cos a + m sin a i, with goeteia's `cos` and `sin`. As in Chez, an
  exact 0 angle answers the magnitude itself (`(make-polar 1 0)` is 1),
  and an exact 0 magnitude answers exact 0 at any angle, `+inf.0` and
  `+nan.0` included (`(make-polar 0 2.0)` is 0). An argument that is
  not a real number is refused with `&assertion`, who `make-polar`, the
  argument as the irritant. A program that defines `make-polar` itself
  now collides with the `(rnrs)` export, as with any other; importing
  `(except (rnrs) make-polar)` leaves the name free.
- **`angle` is not bound yet.** It needs a two-argument `atan` that
  tells -0.0 from 0.0, and goes with the inverse trigonometric
  functions R20 still lists as missing.

A call of `string->number` with one argument compiles to exactly the
code it did before: the compiler sends a call written with two
arguments, and `string->number` used as a value, to separate prelude
procedures.

## Writing a number in a radix

`(number->string z radix)` takes a radix of 2, 8, 10 or 16, an exact
integer (since ledger R113). Anything else, an inexact `16.0` among
them, is refused with `&assertion`, who `number->string`, the radix as
the irritant; a `z` that is not a number is refused first, as with one
argument. Digits ten to fifteen are written in upper case, `A` to `F`,
on both targets.

- **Exact numbers** are their digits in the radix, with `-` for a
  negative and `n/d` in lowest terms, so 255 in radix 16 is `FF` and -255/16 is
  `-FF/10`.
- **Inexact reals in radix 10** are written as with one argument.
- **Inexact reals in radix 2, 8 or 16** are `#i` followed by the digits
  of the exact value: 1.5 in radix 2 is `#i11/10`, 0.1 in radix 16 is
  `#iCCCCCCCCCCCCD/80000000000000`, and -0.0 is `#i-0`. R6RS has a
  decimal point and an exponent in radix ten only, so there is no
  `1.1` for 1.5 in radix 2; and every finite double is a dyadic
  rational, so this text always reads back as the same double.
  `+inf.0`, `-inf.0` and `+nan.0` are spelled as in radix ten.
- **This differs from Chez on purpose.** Chez writes its own extension,
  `1.1` for 1.5 in radix 2. The reader here takes that spelling too
  (the section above), but the writer stays within R6RS.
- **Complex numbers** are the real part, the imaginary part and `i`,
  with a `+` before the imaginary part only when its own text has no
  sign. An inexact one written in radix 2, 8 or 16 gets one `#i` in
  front, and none on its parts, when some part is written in digits:
  `#i11/10-0i`, while `+inf.0+nan.0i` has no digits and no prefix. The
  sign rule holds in radix ten as well, for `display` and `write` too:
  `1.5-0.0i` and `+inf.0+nan.0i`, where `1.5+-0.0i` and
  `+inf.0++nan.0i` were printed before (ledger R116).
- **A third argument, the precision, is refused** with
  `&implementation-restriction`, who `number->string`, the precision as
  the irritant, once the number and the radix have been checked. What
  R6RS's least precision is depends on how a reader treats a mantissa
  width, a question not taken up yet.
- **Reading back.** `read` and `string->number` read every text written
  here back as the same number, prefixed infinities and complex numbers
  included: `#b#i11/10` is 1.5, `#b+inf.0` is +inf.0 and `#b#i11/10-0i`
  is 1.5-0.0i (ledgers R115 and R117; the section above).

A call with one argument compiles to exactly the code it did before:
the compiler sends a call written with two or three arguments, and
`number->string` used as a value, to separate prelude procedures.

## Bitwise operations and big operands

`bitwise-and`, `bitwise-ior`, `bitwise-xor`,
`bitwise-arithmetic-shift-left` and `bitwise-arithmetic-shift-right`
take exact integers of any size (since 2026-11-15, ledger R76).

- The first three take any number of arguments: `(bitwise-and)` is -1,
  and `(bitwise-ior)` and `(bitwise-xor)` are 0.
- A left shift whose result leaves the fixnum range answers the exact
  integer: `(bitwise-arithmetic-shift-left 1 40)` is 1099511627776.
- A right shift by 31 or more answers what the exact shift does: for a
  fixnum, 0 or -1 by the sign.
- An argument that is not an exact integer, or a negative count,
  raises `&assertion` naming the procedure.

**Where the machine operation stops.** A bitwise form compiles to the
bare machine operation only when every operand is known to be a fixnum:
a literal, a variable the compiler keeps as a machine integer, a byte
load from staging memory (`%mem-u8-ref`; a `bytevector-u8-ref` is not
one), or another such operation.  A left shift qualifies only when its
count is a literal and its operand has a bound the compiler can see --
a literal, a mask with a non-negative literal, a byte load, a remainder
by a literal -- whose bit length plus the count is at most 29, so the
result cannot leave the range.  A `bitwise-and` with a literal mask from
0 to 2^29 - 1 qualifies whatever its other operand is, because its
answer lies within the mask's bits: that operand is tested once at run
time; a bignum is masked by the general procedure first, and anything
that is not an exact integer, a character included, is refused by it.
Every other call tests both operands at run time: two fixnums are
answered inline, and anything else calls the general procedure, which
answers a bignum and refuses what is not an exact integer.

That run-time test is the cost of operands of any size, and a literal
mask does not remove it.  A value the compiler has not typed may be any
object, and a character is a small immediate value just as a fixnum is,
so only the test tells the two apart.  `(bitwise-and x #x1FFFFFFF)` or
`(bitwise-and (vector-ref masks n) 255)` still tests `x` or the vector
element on every call.  The cost falls on code that shifts and masks
bytes in its inner loops, the bundled decoders above all.  Such code
avoids it by keeping its values where the compiler can see them:
- **Keep operands typed.** Read bytes with `%mem-u8-ref`.  Keep a
  working value in a variable bound by `let` or a named `let` whose
  initial value and every update are typed operations.  A procedure's
  arguments are not typed, and neither is a variable a closure captures.
  The body of a `let-values` is a closure, so bind such values with
  plain `let` or `let*`.
- **Compute rather than look up.** A value read from a vector is not
  typed, even under a mask.  A right shift or an xor of typed values is.
  A small table of 2-bit entries, for instance, can be packed into one
  integer and read with a right shift and a mask.
- **Store a byte without a mask.** `%mem-u8-set!` keeps the low eight
  bits of a fixnum on both targets.  So a value known to be a byte, such
  as one read by `%mem-u8-ref`, is stored as it is.  Wrapping it in
  `(bitwise-and v 255)` only adds the test when `v` is not typed.
- **Check a range once per copy.** A copy that calls a checking
  procedure for every byte pays the call and its tests per byte.  Check
  the whole destination range once before the loop, then copy with
  `%mem-u8-ref` and `%mem-u8-set!` inside it.

**What it used to do.**
- An operand of 2^29 or more trapped: an uncatchable `illegal cast` on
  wasm, a host `TypeError` on JS.
- From 2026-10-22 a left shift past the fixnum range was refused with a
  condition naming `bitwise-arithmetic-shift-left`.
- Before that, both shifts took the count modulo 32, and the left shift
  wrapped its result.

**Malformed assets.** The decoders used to rely on that refusal to stop
a stream that drove a shift past the fixnum range.  Each now checks the
values that matter itself, and a malformed asset still ends in a
condition naming the decoder:
- meshopt refuses a varint past the fixnum range, and
  `meshopt-filter-oct!` a stride other than 4 or 8;
- KTX's Basis reader refuses a variable-length count whose shift reaches
  32 bits, where the reference transcoder stops too, and one past the
  fixnum range, and Huffman code lengths that are over-subscribed;
- zstd refuses a Huffman code longer than 11 bits.  An offset past the
  fixnum range ends in "match offset precedes output", as any offset
  outside the output does.

## `%mem-i32-ref` wraps at 2^29 instead of widening or trapping

**Symptom**: a 32-bit value read out of linear memory comes back
negative, or as a small number with no relation to what was written,
and nothing raises.  A pointer read this way addresses the wrong
place; a count read this way is a different count.

**Cause**: the read narrows to a fixnum, which is signed 30-bit, and
the narrowing is a wrap rather than a widening.  Measured, writing the
value and reading it back:

| written | `%mem-i32-ref` |
|---|---|
| 536870911 (2^29 - 1) | 536870911 |
| 536870912 (2^29) | **-536870912** |
| 1073741823 (2^30 - 1) | **-1** |
| 2147483647 (2^31 - 1) | **-1** |

This is worse than the bignum it is easy to assume: a bignum would at
least carry the right value.  Note also that there is no unsigned read
-- `%mem-i32-ref` and `%mem-i32-set!` are the only 32-bit integer
accessors, and they are signed -- so even below the wrap, a u32 with
its top bit set reads as a negative number.

**Workaround**: assemble the value from `%mem-u8-ref`, which returns
the byte and cannot wrap:

```scheme
(define (mem-u32-ref a)
  (+ (%mem-u8-ref a)
     (* 256 (%mem-u8-ref (+ a 1)))
     (* 65536 (%mem-u8-ref (+ a 2)))
     (* 16777216 (%mem-u8-ref (+ a 3)))))
```

The result is exact and correct for the whole u32 range; it is a
bignum above 2^29 - 1, which costs arithmetic but is the true number.
A consumer reading instance addresses out of a shared wasm memory
arrived at the same four-byte reassembly independently.

## About a thousand constants per procedure

**Symptom**: the module compiles, then refuses to load —
`WebAssembly.instantiate(): param count of 1001 exceeds internal
limit of 1000`.  Nothing in the source names a function with a
thousand parameters.

**Cause**: constants are hoisted per emitted function, and the
module's top level is one function.  A body carrying more than ~1000
of them — a big table of float literals, a long list of strings —
pushes that function's type past the 1000-parameter ceiling every
wasm engine imposes.  The prelude's own constants count toward a
top-level body's share, so the ceiling arrives sooner there than in
a procedure you write.

**Workaround**: split the body across procedures.
`test/determinism-battery.ss` carries 600 float literals as fifteen
procedures of forty and loads fine; the same 600 at top level do
not.  Grouping does not help if one procedure still holds them all —
it is a per-function limit, not a per-module one.

## Calls and procedures of 1000 or more arguments

A WebAssembly function type takes at most 1000 parameters, and the
engines enforce it when a module is loaded.  On the wasm target a
procedure of at most **999 fixed parameters**, and a call of at most
999 arguments, compile as they always did.  From 1000 on (since
2026-11-12, ledger R50b) the arguments travel as **one list** into the
procedure's generic entry, the way they do for `apply` and for a
procedure with a rest parameter:

- a call of 1000 or more arguments conses them into a list, one pair
  per argument, and calls the callee's generic entry;
- a `lambda` of 1000 or more fixed parameters unpacks them from that
  list;
- a top-level procedure of 1000 or more fixed parameters, with or
  without a rest, is compiled as a variadic procedure that applies an
  inner `lambda`, so each call also allocates that closure.  A direct
  call with the wrong number of arguments is still the compile-time
  error it is for a small procedure.

Such a procedure has no positional signature, so **exporting** one from
a wasm module is refused when the module is compiled, naming the
procedure and its parameter count; the export limit is 999 fixed
parameters (with or without a rest).  The JavaScript target has no such
limit and exports it as before.

As for every procedure entered through its generic entry, the number of
arguments is checked there (since 2026-11-15, ledger R65, for every
arity and both targets): too few, or more than a procedure without a
rest takes, raise `&assertion` with the message "wrong number of
arguments" and the procedure, the arguments and what it takes (n, or
`(at-least n)`) as irritants.  A procedure that JavaScript calls -- an
event handler, a timer, a `forEach` callback -- is the exception: it
takes the arguments it accepts and the rest are dropped, as a
JavaScript function drops them; too few go to `js-callback-error!`.

What is bounded:

- `+`, `-` and `*` take two locals per operand, and the engine's memory
  to compile such a function grows about quadratically with the number
  of operands: measured, 2,000 operands 0.7 GB, 5,000 4.2 GB, 10,000
  7.3 GB, 20,000 out of memory (ledger R67).  Sum a long list with
  `fold-left` instead.  A call of these, or of `bitwise-and`, `-ior` or
  `-xor`, where an argument after the second is anything but a literal,
  a quoted datum or a variable takes one more local per argument, so
  that every argument is evaluated before any is combined (ledger R99).
- The self-hosted compiler, at node's default stack, compiles a call of
  `list` with 20,000 arguments and an `apply` with 20,000 leading
  arguments.  Procedures of many thousands of *parameters* are not
  claimed: several compiler passes recur once per parameter.
- Below 1000, a tail call of **518 or more** arguments through a
  closure, or directly to a top-level procedure with a rest parameter,
  crashes V8 on arm64 while it compiles the module (the process dies;
  ledger R68).  A direct tail call of a top-level procedure with only
  fixed parameters does not, up to 999.  That is an engine fault in
  today's convention, not a limit of the program: keep such calls out
  of tail position, or pass a list.

## Every hash this implementation computes is a fixnum

`string-hash`, `equal-hash` and the hash an `eq`/`eqv` table uses all
return a value in `0 .. 2^29-1`.  That is NARROWER than the standard
requires: R6RS asks a hash function only for an exact non-negative
integer, and a bignum is one.  The narrowing is deliberate, and it is
part of what this implementation promises rather than an accident of
how the hashes happen to be written.

The reason is that the arithmetic and the result are one question, not
two.  The hash step holds `(31*h + c) mod 2^29-1` without ever
promoting an intermediate product out of the fixnum range -- but
bounding the arithmetic and then handing back a value one past the
maximum gives the cost straight back, because `$ht-index` recomputes
the hash on every lookup and would pay bignum `abs` and `remainder`
there instead.  A bound the result escapes is not a bound.

**This is a performance contract, not a correctness one.**  A table
whose keys hash outside the range behaves correctly: lookups hit,
counts are right, and nothing observable is wrong.  What it costs is
speed -- about 2.1x per lookup for a key whose hash escapes against
one whose hash does not, and paid on every lookup for as long as the
key lives in the table, not once at insertion.

The places where a hash could previously escape were of two shapes.
Most were a small tag added to a value already near the top of the
range, or a length multiplied before anything reduced it.  One was
not: `(abs k)` on the most negative fixnum is one past the maximum,
which is an overflow in the fold itself rather than in a tag.  It is
also the most reachable of them, because it is the branch every
FIXNUM key takes -- an integer too large to be a fixnum is a bignum
and takes a different branch.  And hashing a vector,
string or bytevector by length multiplies by 7 first, so the multiply
leaves the range BEFORE the addition does: `7 * 76695845` is already
past the modulus, which is why wrapping only the sum would not have
been enough.

`test/defect-hash-value-escapes-fixnum-range.ss` states the rule as an
invariant over a corpus rather than as a list of the branches someone
thought of, so a branch nobody enumerated is covered by the same line.
Its control rows pin the other half: ordinary keys stay inside the
range, and two neighbouring keys do not hash alike, so a repair that
clamped every hash to a constant would fail there.

## `eq`/`eqv` hashtables are linear for most object keys

`make-eq-hashtable` and `make-eqv-hashtable` hash a key by identity, and
this runtime has no identity to hash. The compiler exposes no address,
no serial and no object hash — `eq?` compiles to a reference comparison
and nothing can read the reference — there are no weak references, and a
heap object cannot be handed to the host either: the JS bridge refuses a
WasmGC struct (`->js: cannot convert to a JS value (1 . 2)`), so the
usual trick of keeping a `WeakMap` of serial numbers is not available.

What the hash can use instead is whatever each type has that is both
**stable for the life of the object** (a hash that moved would strand
the entry in a table that still holds it) and **varying between
objects**:

| key | hashed by | effect |
|---|---|---|
| fixnum, char, symbol, boolean, `()` | its value | spreads |
| bignum, ratio, complex | its value — these are immutable | spreads |
| vector, string, bytevector | its **length** | see below |
| record | its **type** | see below |
| **pair, procedure** | nothing — a constant | one bucket |

**Length and type are sound but nearly useless.** A vector's length
cannot change, so hashing by it is correct; the trouble is that objects
of one size are the normal case — coordinates, colours, fixed-field
records — and twenty thousand one-element vectors still land in one
bucket. The same holds for records of one type. Measured: 20 000 keys
inserted into an `eq` table take 0.68 s when they are all
`(make-vector 1 i)`, and 0.04 s when the lengths are spread over 200
values. Adding more type cases would not change this; the missing thing
is identity, not more types.

So an `eq`/`eqv` table keyed by pairs, procedures, or same-shaped
vectors, strings or records **degrades to a linear scan per operation
and a quadratic fill**. It is fine for the hundreds of keys a cycle
check or a small memo uses, and it is the wrong structure for a hundred
thousand.

**What would change it**: giving heap objects a lazily-assigned identity
slot — an extra mutable field on the WasmGC structs, filled from a
counter the first time a hash is asked for. That is a compiler change
and it costs memory on every object of the types that get it, most of
all pairs. The size of that cost has not been measured, and measuring it
is the first step of that work rather than an argument to be had without
it.

**If you need a large table now**, key it by something that spreads — an
integer id you already have, a symbol, a string through
`make-hashtable` with `string-hash` — rather than by the object.

## A record accessor checks the record's type, and that costs something

`define-record-type` gives every accessor and every mutator an identity
check: the field is read only if the value really is a record of that
type. Without it an accessor compiled for a one-field record happily
reads field 0 of *any* one-field record, because the generated code
carries a field count and an index and not the type they belong to — so
`(a-x (make-b 7))` answered `7` instead of raising. Two records with the
same shape are exactly where a caller most needs the check (a position
and a velocity; a health and a mana), and there the wrong answer is a
plausible number rather than a crash.

**What it costs, with its range.** On a path that does nothing but touch
record fields, measured over three million iterations: reads **+33%**,
writes **+50%**. That is the cost of the check against an operation that
was otherwise a single struct access, and it is the worst case by
construction.

On real work the cost appears **only where records are used, and only in
proportion**. Measured with `bench/perf.ss`, three runs each side:

| benchmark | record types in its library | change |
|---|---|---|
| `typeset layout` | 4 | **+15%** (13 → 15 µs per ~1 KB paragraph) |
| `typeset prepare` | 4 | **+9%** (55 → 60 µs) |
| `v3-normalize`, `m4-mul` | 0 | none measurable |
| `js-get` | 0 | none measurable |

⚠️ **Read the +15% with its range: it is 15% of typeset, not 15% of
anything else.** In absolute terms one prepared and laid-out paragraph
costs about **7 µs more** — 0.04% of a 16.7 ms frame, and typeset runs
per message rather than per frame (`bench/perf.ss` says so where it
measures it). A burst of twenty paragraphs reflowed in one frame pays
about 0.14 ms.

There is no unchecked variant, deliberately: an accessor that skips the
check would be a second public spelling of the same operation, and the
default has to be the safe one. Removing the cost where the type is
already known is a compiler question — eliding the check when the value
provably came from the matching constructor — and it is written up
separately rather than solved by handing callers a sharp edge.

## Records: parents, protocols and what is not there

**Since 2026-11-14** (ledger R74, R20e) `define-record-type` reads every
clause R6RS gives it but `parent-rtd`: `fields`, `parent`, `protocol`,
`sealed`, `opaque` and `nongenerative`, each at most once.  Until then it
read `fields` and dropped the rest without a word, so a type with a
parent compiled as a parentless one.  The record name is bound, to the
type's descriptor, and `(rnrs)` binds `record-type-descriptor`,
`record?`, `record-rtd`, `record-type-name`, `record-type-parent`,
`record-type-uid`, `record-type-generative?`, `record-type-sealed?`,
`record-type-opaque?`, `record-type-descriptor?` and
`record-predicate`.

**Refused when the program is compiled**, by name, where each used to be
dropped: a clause the compiler does not know; a clause given twice;
`parent-rtd`; a `sealed` or `opaque` value other than a literal `#t` or
`#f`; two fields of one name; a sealed parent; a parent that is not a
record type defined with `define-record-type`, or is defined further
down; a definition with a parent and no protocol whose parent has a
protocol (R6RS 6.2); and two definitions with one uid that differ in
their parent, their sealed or opaque flag, or their fields (names, order
and mutability -- not the protocol).  A literal `(protocol #f)` is no
protocol clause.  A protocol expression that is not a procedure is
found when the definition runs.

**The record name is a binding now.**  A program that defines a record
type and a variable of the same name in one scope defines the name
twice, and a record type named like an import is refused until the
import is excluded -- both as R6RS says:

```
(import (except (rnrs) list))
(define-record-type (list make-my-list my-list?) (fields a))
```

The name is a variable whose value is the descriptor; a program that
never names it carries nothing for it.

**Not there.**

- The procedural layer: `make-record-type-descriptor`,
  `make-record-constructor-descriptor`, `record-constructor`,
  `record-constructor-descriptor`, `record-accessor`, `record-mutator`,
  `record-type-field-names` and `record-field-mutable?` are unbound, and
  the `parent-rtd` clause is refused.
- A local `define-record-type` (inside a body), as before.
- The clause keywords (`fields` `mutable` `immutable` `parent`
  `protocol` `sealed` `opaque` `nongenerative` `parent-rtd`) are
  recognised by spelling inside the form and are not `(rnrs)` bindings:
  binding them would refuse every program with a variable named
  `parent`, `fields` or `protocol`.
- The arguments a program hands to a protocol's own procedure are
  counted as any closure call's are (since 2026-11-15, ledger R65): too
  many or too few raise `&assertion`, "wrong number of arguments".  What
  the protocol hands on is counted too: the field values given to `new`,
  to a parent's procedure and to what it returns raise when there are
  too many or too few.
- A record operation that refuses its argument -- an accessor or a
  mutator handed something that is not a record of its type, a protocol
  that is not a procedure, a wrong count of field values -- raises an
  `&assertion` violation, as every argument the prelude refuses does
  (see "Conditions and exceptions" below).

**goeteia's own answers**, where R6RS leaves the matter open and Chez
differs: every record type the prelude defines and `(rnrs)` does not
export -- hashtables, ports, enumeration types and sets, error objects
-- is sealed and opaque, so `record?` answers `#f` for them and
`record-rtd` refuses them; Chez answers `#t` for a hashtable.  A
descriptor is a record of an opaque type, so `(record? rtd)` is `#f`;
Chez answers `#t`.  A descriptor prints as `#<record type NAME>`.

**Two definitions with one uid are one type**, wherever they stand: each
has its own descriptor variable, and both receive the one descriptor at
run time, so each name's predicate and accessors take the other's
instances.  A bare `(nongenerative)` gets a uid the compiler makes from
a counter, so a build is reproducible.

**The wasm target's limit.**  An instance is one flat struct, its
ancestors' fields first, and an ancestor's accessor reads a
descendant's instance; for that the struct type of each field count
used by a type with a parent or a child is declared a subtype of the
next smaller such count.  A type with no fields takes no place in the
chain: its instances are the base struct itself, the one descriptor
slot every record starts with.  The engine allows 63 supertypes, so a
program whose live record types with a parent or a child have more than
63 distinct non-zero field counts is refused:

```
Exception in goeteia: more than 63 distinct field counts among the record types that have a parent or a child; the engine allows 63 supertypes (wasm): 64
```

The JS target's records are arrays and have no such limit.

The prelude's own record types count like a program's.  The condition
types, live in a program that installs a handler or uses a condition
procedure, use the counts 0, which takes no place, and 1; `&syntax`
uses 2 when it is live.  So such a program, when it also defines
related types of 2 fields or more, has 62 non-zero counts left for
them, 61 when `&syntax` is live.

**What a parent costs.**  A predicate, accessor or mutator of a type
that no definition names as a parent compiles to the code it always
had.  One of a type that has descendants tests the instance's own type
first, as before, and when that fails walks the parent fields.
Measured over three million iterations of construct, test and read one
field (wasm on Node, nine runs, medians; JS five runs):

| loop | wasm | JS |
|---|---|---|
| a type without relatives, before the change | 213 ms | 156 ms |
| the same type after it | 211 ms | 145 ms |
| the same type when an unrelated family shares its field count (its struct type is no longer final) | 210 ms | 154 ms |
| an ancestor's predicate and accessor on a descendant's instance | 230 ms (+8%) | 172 ms (+10%) |

The first three are within the noise of one another: the non-final
struct type costs nothing measurable.

## Conditions and exceptions

`with-exception-handler`, `raise`, `raise-continuable` and `guard`
follow R6RS, over continuations that can only escape.  A `guard` whose
clauses do not match enters the body's dynamic environment again --
the before thunks of its `dynamic-wind`s run, and the handlers it had
are in force -- and passes the condition to the next handler, which is
what R6RS's re-entry of the body's continuation amounts to.  The
conditions are R6RS's: `&condition` and the standard types of
`(rnrs conditions)`, `&no-infinities` and `&no-nans`, the `&i/o`
types, compound conditions, `define-condition-type`,
`condition-predicate` and `condition-accessor`.  A simple condition is
a record (`record?` is `#t`, its type's parents go up to `&condition`);
a compound condition is of an opaque type of the prelude's own, so
`record?` is `#f` for it, where Chez answers `#t`.

**Breaking, as R6RS says.**  A failed `assert` is an `&assertion`
violation: `error?` is `#f` for it.  A handler that returns from `raise`
raises `&non-continuable`; `raise-continuable` returns what its handler
returns.  Around a `guard` whose clauses do not match, the after and
before thunks now run in R6RS's order: left before the clauses are
tested, entered again when none matched.  The names of the family --
100 of them, `&condition` to `with-exception-handler`, and also
`hashtable?` and `port?`, which were bound but not exported -- are
exports of `(rnrs)`: a program that defines one must exclude it, and
`define-condition-type` is among the names a program cannot define at
top level (see above).

**With no handler** (R6RS 7.1).  A condition that is not `&serious` --
a `&warning`, say -- prints one line, `warning: ` and its report, and
the call returns: `raise-continuable` with no value to see, `raise` by
raising `&non-continuable`.  Chez returns only for a `&warning` and
stops for any other condition that is not serious (a bare `&message`);
goeteia takes R6RS's sentence as written.  Anything else prints
`unhandled exception: ` and its report and stops the program at once,
without running the after thunks of the `dynamic-wind`s it is inside
(Chez runs them).  The report is `who: message irritant ...` for a
condition with a message, the who printed as `#f` when there is none;
anything else is written, a record as `#<NAME>` and a compound
condition as `#<condition NAME ...>` -- which is also how `display` and
`write` show one (Chez: `#<compound condition>`).  There is no error
port yet, so both lines go to the console output.

**The prelude's own errors** raise the type R6RS names, with the who,
the message and the irritants they always had, so the uncaught line
does not change:
- a wrong argument or a wrong call -- type, domain, range, count, the
  state of the object, an accessor handed another type's record,
  division by zero (`quotient` and `remainder` by an exact or an
  inexact zero, whatever the operands, on both targets): `&assertion`;
- text the reader cannot read: `&lexical` and `&i/o-read` together (R6RS
  8.2.9 names `&lexical`; Chez raises both);
- a result that is defined and that goeteia cannot represent -- a left
  shift whose result is not a fixnum, `div` and its family on a real
  that is not an exact integer: `&implementation-restriction`;
- a file `open-input-file` or `open-output-file` cannot open:
  `&i/o-filename`, the path in its filename field.  Chez says
  `&i/o-file-does-not-exist`; the host gives no reason, and the file may
  be there and protected, so goeteia names the type both cases share.

This is a break: an `&assertion` or an `&implementation-restriction` is
a `&violation`, not an `&error`, so a handler written as
`(guard (e ((error? e) ...)) ...)` no longer catches a refused argument;
`assertion-violation?`, `violation?`, `serious-condition?` or an `else`
clause do.  The reader's condition and the file one are still `&error`s
(through `&i/o`).

**A program that installs no handler does not carry the machinery.**
`error`, `assertion-violation` and a failed `assert` make and raise
their condition through one procedure that only the entries installing
a handler (`with-exception-handler`, `guard`) name.  Until one of them
has run, nothing can see the condition, so they print the uncaught line
themselves and stop: the same text, the same stop.  A program that
names no `guard`, no `with-exception-handler`, no `raise` and no
condition procedure loses all of it to dead-code removal.  Measured
against the tree before conditions (wasm on Node, bytes):

| program | wasm | JS |
|---|---|---|
| prints `hi` | +464 | +929 |
| raises an error and catches it with `guard` | +5722 | +8702 |

**What it costs to run.**  A frame carries the handler stack, so a
`dynamic-wind` and a `guard` do a little more than before.  One million
iterations each, medians of nine runs (wasm) and five (JS), in
milliseconds:

| loop | wasm before | wasm now | JS before | JS now |
|---|---|---|---|---|
| a `guard` entered, nothing raised | 81 | 117 | 85 | 144 |
| `call/cc` as a loop exit, no `dynamic-wind` | 141 | 139 | 576 | 577 |
| `call/cc` as a loop exit through three `dynamic-wind`s | 251 | 314 | 2374 | 1096 |

And the depth: guards nested inside one another, a `dynamic-wind` in
each, with a raise at the bottom that only the outermost one catches,
run to about 1770 levels on wasm (1890 before) and about 650 on JS (as
before).  While a guard tests its clauses, the body's own stack frames
are still allocated.

**What is not there.**
- A continuation invoked after its `call/cc` returned -- for instance
  one a clause's test took, invoked later by a handler -- is not
  re-entered: Chez re-enters it, goeteia dies with a host exception, as
  before.
- A trap is not a condition: an illegal cast, an unreachable, a stack
  overflow, a host error on JS stop the program and no handler sees
  them.
- Besides opening a file and reading, no port operation raises an `&i/o`
  condition yet: a write to a file the host cannot write fails in the
  host (ledger R84).
- Under JSPI a callback can run while another computation is suspended
  in `js-await`, and the two share the dynamic environment (ledger
  R78).

## A Content-Security-Policy

A page that sets a Content-Security-Policy decides whether code may be
made from strings (`eval`, `new Function`).  What goeteia needs:

- The wasm module needs `'wasm-unsafe-eval'` in `script-src`, as any
  page that instantiates WebAssembly does.
- The `(web ...)` libraries and the JS fallback given as a URL need no
  `'unsafe-eval'`: the libraries make the JS values they need through
  the bridge, and `loadGoeteiaAuto` imports the fallback file as a
  module.  Each launch of one fallback URL after the first imports it
  with a `goeteia-launch` query of its own, so each launch gets a
  runtime of its own, as it did when the file was run with `new
  Function`.  When the import fails (a server that sends the file with
  a type a module may not have), the loader fetches the file and runs
  its text, which does need `'unsafe-eval'`; when that fails too, the
  error names both causes.
- Still needing `'unsafe-eval'`: `js-eval` itself (it evaluates a
  string, which is what it is for); the libraries that install helper
  code with it -- `(gfx gltf)`, `(gfx ktx)`, `(gfx gl)`, `(gfx gpu)`,
  `(gfx sdf)`, `(gfx xr)`, `(gam save)`; and the fallback kept inline in
  the page (a selector for an inert script tag), whose text can only be
  run by evaluating it.

A program that needs a plain JS value under such a policy makes it with
the bridge, as the libraries do:

```scheme
;; {}
(js-new (js-get (js-global) "Object"))
;; null
(js-method (js-get (js-global) "JSON") "parse" "null")
;; {a: 1, b: true}
(let ((o (js-new (js-get (js-global) "Object"))))
  (js-set! o "a" 1)
  (js-set! o "b" #t)
  o)
;; true
(js-call (js-get (js-global) "Boolean") (js-global) 1)
```

## Capacity limits in the graphics stack

- **Index width is per-geometry, and follows the vertex count.** A u16
  index names vertices 0..65535, so a mesh of 65536 vertices still fits
  and one of 65537 does not. `(gfx scene)` picks the width when it
  builds a geometry and again when it welds a group, from the total that
  weld will contain; welded groups may mix u16 and u32 sources, each
  read at the width it was written and all written out at the group's.
  A u32 index buffer is **twice the memory** of a u16 one for the same
  triangle count, which is why the choice is per-geometry rather than a
  setting. The u32 path is WebGL 2 (`UNSIGNED_INT` indices), the same
  baseline the 256-joint skin path already needs.

  **Since 2026-08-21.** Before that the scene graph was u16 throughout:
  a mesh past 65536 vertices was accepted in silence and drawn with
  `UNSIGNED_SHORT`, so every index above the boundary named some other
  vertex — a wrong picture, with nothing said. The mesh layer
  (`mesh-index-u32?`, `mesh-index-bytes`) and the command layer
  (`cmd-index-data32!`, `cmd-draw-elements32!`) had both carried u32
  all along; only the wiring between them was missing. Welding a group
  past the boundary was skipped rather than truncated, so the parts drew
  separately and correctly; they weld now.
- **256 joints per skin, and 32 on the ESSL 1.00 path.** There are
  two palette carriers, and which one applies is a property of the
  *program*, not of the asset.  `gltf-skin-shader` declares
  `uniform mat4 u_joints[32]` and works on any WebGL 1 context;
  `gltf-skin-shader3` declares `layout(std140) uniform Skin { mat4
  u_joints[256]; }` and needs WebGL 2 (build it with
  `gltf-skin-program3!`, or `fx-program3!` plus a
  `gl-uniform-block!` to `gltf-skin-binding`).  `gltf-parse` refuses
  a skin past 256 — that is what a conforming WebGL 2 context
  guarantees, since `MAX_UNIFORM_BLOCK_SIZE` is at least 16384 bytes
  and std140 gives a `mat4` array a 64-byte stride.  A skin between
  33 and 256 joints loads, but drawing it with a 32-slot program is
  refused by `gltf-draw!` rather than silently truncated.  A small
  skin is legal on either.
- **The WebGPU command region.** `(gfx gpu)` writes a frame's command
  words into a region of the staging memory (`gpu-region!`, as
  `cmd-region!` for `(gfx gl)`). `sgpu-init!` sets it to `[0, 64 KiB)`,
  16384 words, the bytes below everything `fx-alloc!` hands out. A
  `(gfx sgpu)` frame takes 11 + 25 words per group when every group
  moved (11 + 21 when none did; a group is one geometry and texture
  pair, whatever its node count), so a scene of about 650 groups fills
  it. A command that does not fit raises `command region overflow` and
  leaves the cursor at the end of the last whole command; nothing is
  written past the limit.

  Raw `(gfx gpu)` sets no limit: without `gpu-region!` the words start
  at 0 and nothing stops them, so a frame longer than the gap below
  your own staging data writes its words over that data (an upload
  encoded before the overrun still reads the overwritten bytes, since
  uploads read staging when the frame is replayed), and one longer than
  the memory traps. Place staging data above the longest frame, or set
  `gpu-region!` below it.

  **Since 2026-11-11.** Before that the WebGPU encoder had no region at
  all, `(gfx sgpu)` included: a scene past about 655 groups overwrote
  its own uniform block and instance data, or trapped.
- **Staging memory is a bump heap with one water mark, no `free`.**
  `fx-alloc!` only ever moves a pointer up.  The one way back is
  the water-mark pair: `(fx-mark)` reads the current level,
  `(fx-release! m)` drops it back to `m`, and the next `fx-alloc!`
  hands those same bytes out again.  So a loader loop that rebuilds
  a scene is bounded — mark before the build, release when tearing
  it down:

  ```scheme
  (define m (fx-mark))
  (define asset (gltf-fetch! url))   ; …and everything it allocates
  ;; …later, tearing the whole asset down:
  (fx-release! m)                    ; asset and its handles are now dead
  ```

  The discipline is entirely the caller's, and it is absolute:
  **everything** allocated after the mark dies at the release, at
  once and with no diagnostic.  Pose arenas, joint palettes,
  resident mesh bases, readback buffers, any staging address a
  record still carries — after the release each one points at
  whatever the next allocation writes there.  Release only whole
  build phases, and drop the handles in the same breath; a mark
  taken before something that must outlive the release is a
  use-after-free that nothing will report.  `fx-release!` does
  check its argument (below the 64 KiB command region, or above the
  current level, is an error naming both numbers), but it cannot
  see who still holds a pointer.

  Wasm memory itself never shrinks — only the pointer moves.  Peak
  occupancy is the highest water level ever reached, not the sum of
  everything ever allocated.  Without marks that sum grows without
  bound: every `gltf-fetch!` of a new asset leaks the previous
  one's staging bytes, which is fine for dozens of reloads in an
  editing session and unsuitable for a loop.  GL objects are a
  separate question: re-uploading into the same slot already
  replaces, and the browser reclaims what nothing references.

## Pixel readback stalls the frame

`cmd-read-pixels!` / `fx-read-target!` are synchronous by
construction: the whole point is that the bytes are in staging
memory the instant `cmd-flush!` returns, and that requires the
driver to finish everything already queued before it can answer.
So a readback drains the pipeline — the CPU waits for the GPU, and
the GPU then starts the next frame with nothing buffered ahead of
it.  One small read per frame (picking under the cursor) is
usually affordable; a full-canvas read every frame is not, and
neither is reading a target the same frame that drew it.

There is no asynchronous escape hatch here.  WebGL 2's
`PIXEL_PACK_BUFFER` + fence path (read this frame, collect two
frames later) would need a command that *returns* on a later
flush, which the buffer protocol has no shape for.  Where latency
matters more than freshness, read a target that was drawn a frame
or two ago and accept the lag.

Two sharp edges besides the cost:

- **Rows come back bottom-up.**  Row 0 of the result is the bottom
  row of the rectangle, GL's own convention — flip it yourself
  when handing the bytes to anything that expects top-down images.
- **A multisampled target cannot be read.**  `cmd-resolve!` it and
  read the resolve framebuffer; `fx-read-target!` picks the
  resolve framebuffer for you, but it can only show what
  `fx-resolve!` has already blitted there.

## Animation semantics

- **`gltf-animate!` wraps its clock, so `t = duration` is the
  clip's FIRST keyframe, not its last.**  The phase is
  `t - dur*floor(t/dur)`, a half-open `[0, dur)`, which is right
  for a clip that loops and wrong for every question of the form
  "what does this clip end on".  Asking `gltf-animate!` for the
  end pose silently returns the start pose: no error, no NaN, just
  a joint at the wrong angle — and on a clip that turns a joint
  most of the way round, wrong by most of a turn.  Negative `t`
  wraps too, by floor rather than truncation, so `-0.25` of a
  one-second clip reads `0.75`.  Use **`gltf-pose-at!`** where the
  clock should be held at both ends instead — scrubbing, seeking,
  reading a final pose, sampling `N+1` times inclusive of both
  ends, holding the last frame of a one-shot.  Inside `[0, dur)`
  the two are the same function, which is exactly why the
  difference goes unnoticed until an endpoint is asked for.
- **A clip's duration is its largest timestamp**, not the span of
  its timestamps, and both entry points clamp or wrap into
  `[0, duration]`.  Keyframes at negative times are therefore
  unreachable through either.

The deliberate deviations from the glTF ideal — nlerp instead of
slerp between rotation keys, wholesale node reset when a clip
poses, the one-transition animation machine, skinned normals
normalized where the static path leaves them unnormalized,
loop-phase precision on sub-microsecond clips — are documented
where they live, in the header of `lib/gfx/gltf.ss`.  That header is the contract; this
file only points at it.

## `(gam ...)` holds its sums as flonums

The quantities the `(gam ...)` libraries accumulate -- experience, a
timeline's clock and the deadlines in its queue, a field's settling
accumulator -- are held within flonum range: a value may be exact, but
it must stay finite once made inexact.  A call whose sum would leave that
range is refused, and the refused call leaves the state as it was:
two gains of `1e308` are one gain accepted and one refused.  Counts are
exact integers and are not held to it: an item count, a level, a
`once` or quest count can be as large as memory allows.

`stats-gain-xp!` buys levels one at a time, in the call, asking the
curve for each level's cost and calling the level hook after each one.
There is no cap on how many levels one call buys and no bound on how
long it runs: the work is the number of levels bought times what the
curve and the hook cost.  Two shapes make that number unbounded, and
the library cannot tell either from a legitimate one.  A curve whose
costs shrink faster than the total is spent, in exact arithmetic, never
runs out: a total of 1 against a cost of `1/2^level` buys a level every
time.  A hook that grants experience is asking for more levels in the
same call, and if it always grants enough for the next one the call
never returns.

A level whose cost is below the total's flonum resolution is refused,
because buying it would leave the stored total unchanged -- measured
2026-09-25, `1e308` less `1000` is `1e308` -- and a curve that kept
answering such a cost would keep the loop going for ever.  This refuses
some calls that used to end: a curve that answers `1000` for one level
and `+inf.0` after it used to buy that one level with a total of `1e308`
and stop, and it is now refused at that level.  The test is whether the
difference compares equal to the total.  An exact total minus an exact
cost never does; an exact total against a flonum cost is compared as
flonums, so an exact `2^54 + 1` against a cost of `1.0` is refused,
though subtracting would store the smaller `2^54`.  When a
level is refused, the gain and every level bought before it in the same
call are already committed; calling again with the same amount adds it
again.  An exact total against exact costs is never rounded, so an
exact `2^1023` against a cost of `1000` is accepted and runs
`2^1023 / 1000` steps -- the accepted consequence of charging level by
level.

The answers these libraries work out when asked and do not store --
`inventory-weight`, `modifier-ref` -- may be infinite, which is an
answer, and are never NaN: a NaN is refused, naming the item or the
attribute that produced it.

## Maps `gltf-draw!` loads but does not draw

`gltf-load-textures!` reads all five of a material's maps and uploads
them, but `gltf-draw!` does not bind them all.

- `metallicRoughnessTexture` is loaded and uploaded and never bound by
  `gltf-draw!`, so declaring a sampler for it is not enough.
- `normalTexture`, `emissiveTexture` and `occlusionTexture` are bound
  only when the program declares the matching sampler -- `u_nmap`,
  `u_emap` and `u_omap` -- on units 1, 2 and 3.  Of the shaders that
  ship with this library only `mesh-normal-fs` declares `u_nmap`; none
  declares `u_emap` or `u_omap`.  So a model drawn with the library's
  shaders shows neither its emissive map nor its occlusion map, and
  nothing reports that they were left out.

The base colour map is bound as `u_tex`, and the emissive factor sent
as `u_emissive`, when the program declares them -- `mesh-normal-fs`
declares neither.  For the normal, emissive and occlusion maps a caller
writes a program that declares their samplers and samples them.  The
metallic-roughness map cannot be had that way, because `gltf-draw!`
never binds it.  The uploaded texture is `gprim-mrtex`: `gltf-draw!`
binds units 0 to 3 only, so a caller can bind it on unit 4 or above
with its own sampler and still draw through `gltf-draw!`.

## The grade pass's tone curves at half precision

The grade pass declares `precision mediump float`.  On a GPU that
carries mediump as 16-bit floats, a high enough exposure -- from about a
grey of 300 -- takes the intermediate values of both ACES curves,
Narkowicz's and Hill's, past the largest 16-bit value.  What follows is
the hardware's: simulated on the CPU with IEEE binary16 arithmetic, the
values become infinities and the result NaN, which the final clamp does
not repair; GLSL ES 1.00 also allows an overflow to saturate at the
largest value instead, which would give a finite answer.  Both GL
implementations measured here carry mediump at full precision, so
neither shows either outcome.

## Uniforms the replayer fills in from the viewport

`fx-uniform-viewport-height!` and `fx-uniform-viewport-size!` (and
through them `particles-draw!`, `fx-fullscreen-use!`'s `u_resolution`
and the sprite batches) leave the value to the replayer, which reads
the viewport in force as it replays.  Two things follow.

While a replay is running, host code must not change the viewport --
for instance from a hook wrapped around a GL call, or by starting
another replay on the same context.  The replayer keeps what it read
until its own next viewport command, and it has no guard against being
re-entered.

Reading the viewport costs a query of the context.  Within one replay
it is made at the first such uniform after the replay starts and after
each viewport command -- even one that sets the same viewport again --
and again after a query answers nothing, as on a lost context.
Measured 2026-09-25 in headless Chrome on an Apple M4 Pro, one
`getParameter(VIEWPORT)` took a median of 37 us on both GL
implementations tried (ANGLE on Metal, and ANGLE on SwiftShader), and
about the same right after a viewport change or with a clear queued
before it, over seven runs of ten thousand to a hundred thousand
calls.  A frame that flushes several times pays it again in each
replay that uses such a uniform.  Not measured: whole frames and their distribution, whether
the cost is a synchronous call to the GPU process (no trace was taken),
and any implementation other than ANGLE.  The library sets no budget
for it; whether it matters is the application's frame time to decide.

## Cached GPU state and dropped commands

The graphics stack keeps records about what the GPU holds, so that it
does not send the same thing twice: the last value of each scalar and
vector uniform `fx-uniform!` set, the attribute setup of each vertex
array `fx-use!` made, and whether the buffers of a mesh
(`fx-mesh-use!`), a scene geometry, an instance group, a glTF primitive
(and its morphed vertices) and a particle pool hold their data.  Each
record is written when the command that makes it true is ENCODED, but
the command takes effect only when `cmd-flush!` REPLAYS it.  So each
record carries a stamp from `(gfx gl)`, `(cmd-stamp)`, taken right after
its words, and is believed only while the stamp says those words run
before what relies on them: they are earlier in the current segment, and
so run first at every replay of it, or a completed flush ran them.  A
stamp that holds does not say a flush has happened.

What drops or cuts off words, and what it costs.  `cmd-begin!` drops
every word not yet flushed -- including setup encoded before the loop's
first frame, and whatever `ibl-prefilter!` and `ibl-brdf-lut!` find
unflushed, since each opens with its own `cmd-begin!`.  `cmd-region!`,
a command that does not fit the region, and `gl-attach!` cut the stream
off until the next `cmd-begin!`; a replay that raises stops part way.
After any of these, each subject whose last write was among the words
that never ran is established again where it is next used, once -- one
extra setup or upload each -- and nothing else is.  A record covers its
site's whole sequence (a mesh's vertex and index uploads, every
attribute of a vertex array), so a stop inside the sequence establishes
all of it again.  The one exception: a `cmd-flush!` after `cmd-region!`
moved the command base without a `cmd-begin!` can start inside a
command, and after it every subject is established again.  Switching
regions the usual way -- `cmd-region!`, then `cmd-begin!` -- costs
nothing.

Uniforms are deduplicated within a stream only.  A set of the value the
same stream already set for that program is skipped; the first set of
each uniform in each stream is sent, even when it has not changed since
the last frame, because a stream can be replayed again and its replay
must set it again.  A set is remembered only after the stream has used
the program (`fx-use!` or `cmd-use-program!`): GL applies a uniform call
only while its program is current, and before that the current program
is whatever the last replay or the host left.  A value set ONLY before
the loop, and never again, is lost, as it always was: the loop's first
`cmd-begin!` drops it.  Flush such setup between its own `cmd-begin!`
and `cmd-flush!`.

The viewport is a value of the stream in the same way.  `sgl-draw!`
builds its projection, at encode time, with the aspect of the last
`cmd-viewport!` of the current stream (`cmd-stream-viewport`), and that
record is believed only within the stream that set it: a viewport set
in a stream that `cmd-begin!` dropped is not the next stream's.  After a
`cmd-region!` inside a stream (the encoder is stale until the next
`cmd-begin!`), and in a frame of your own that sets no viewport, there is
none, and `sgl-draw!` uses the canvas's aspect unless you give it one,
`(sgl-draw! sc aspect)`.

Capacity.  The frame after a drop carries its own commands plus, once
each, the setup or upload commands of the subjects it uses whose last
write was dropped -- the same commands the dropped words carried for
them.  That is not bounded by any frame the program encoded before:
when the dropped words were the first use of many subjects, the next
frame carries those first uses on top of its own.  Flush rather than
drop.

A full region.  A command that does not fit raises, and the stream is
left at the end of its last whole command: `(cmd-pos)` after the error
is where that command began, and a flush after it replays the whole
commands before it and none of it.  The records those commands
completed are not established again.  A frame that does not fit, caught
and flushed every frame, progresses only if its own commands and each
outstanding establishment fit where they are encoded; a region smaller
than one record's sequence makes no progress.  There is no general
guarantee.  `fx-loop!` and `fx-loop-fixed!` add one word of their own
to every frame, after the caller's commands (the unbind of the vertex
array, below), so a frame whose own commands fill the region to its
last word raises `command region overflow` in the loop.

Staging and replay.  Uniform values are set again by every replay of a
stream.  An upload reads its staging bytes when it is REPLAYED, not when
it is encoded.  Change an instance group, a morph's weights or a
particle pool only while no draw of it waits for a replay -- after the
flush that replays its draws, and not between two flushes of one stream
-- or a draw encoded before the change can show the later bytes, as the
library always has.  A subject established again reads its staging
again, so a handle whose staging was released (`fx-release!`) is dead,
and after a drop that touched it that shows.

What the records assume.  Only the library writes the uniforms,
vertex arrays and buffers it keeps records about: host code, another
replayer or a raw `(gfx gl)` call must not set a library-owned uniform,
configure a library-owned vertex array or write a library-owned buffer.
Host code may change bindings and the current program between replays.
A frame of `fx-loop!` or `fx-loop-fixed!` ends with no vertex array
bound, so attribute calls made between those frames go to the default
vertex array, not to the library's last one.  After a frame of your
own (`cmd-begin!` ... `cmd-flush!`) the library's last vertex array is
still bound: bind a vertex array of your own (or `cmd-unbind-vao!`)
before setting attributes.
A flush replays its words in order, and nothing outside the replayer
changes GL state while it runs.  Within one attachment no slot is
reassigned and no object deleted; handles made before a `gl-attach!`
(or an `fx-init!`, which calls it) are dead.  After a context loss and
restore, call `fx-init!` again: every object is gone, and a restored
context is not covered.

Keeping a record of your own over `(gfx gl)`.  Store `(cmd-stamp)` with
it, taken right after the words it describes, whatever it is (#f while
the encoder is stale).  Believe it while `(cmd-stamp-holds? s)` for an
object's contents or setup, or while `(cmd-stamp-in-stream? s)` for a
value a later replay of the stream must set again; re-stamp it, or
store #f, on every write.  A site that changes its record, or the state
its check reads, before its words are encoded stores #f first, so that
a full region in between cannot leave the new record under an old stamp.

The WebGPU encoder.  `(gfx gpu)` keeps the same history: streams from
one `gpu-begin!` to the next, segments ended by a completed flush, and an
encoder that is stale after `gpu-region!`, a full region, `gpu-attach!`
or a replay that raises, until the next `gpu-begin!`.  `(gpu-stamp)`,
`gpu-stamp-holds?` and `gpu-stamp-replayed?` are its stamp and its
predicates.  Two things differ from `(gfx gl)`.  `gpu-attach!` starts a
new era -- the new device holds nothing a record was made for, and a
scene is moved to it by calling `sgpu-init!` again on the same scene --
and `gpu-bundle!` is a drop: the bundled words are never replayed by a
flush.  And one replay is not one ordered sequence: every queue write of
a flush (`gpu-buffer-data!`) lands before every pass of it, which is why
there are two predicates.  `gpu-stamp-holds?` vouches for what a queue
write put in a buffer, and only when one staging range, written only by
the record's own site, fills that buffer; `gpu-stamp-replayed?` vouches
that a completed flush ran a pass.  Neither predicate gives a pass its own
snapshot of a buffer; where different passes need different contents, use
distinct GPU resources (or bindings), or flush the earlier consuming work
before encoding the later conflicting upload.

`(gfx sgpu)` keeps three records this way.  Each group's instance upload
is skipped while the group's generation is unchanged AND its stamp holds,
so a scene whose frame was dropped (an overflow caught, a frame
restarted), or that `sgpu-init!` set up again, uploads its instances once
more in the next frame, and a steady scene still uploads nothing.  The
occlusion test is on only once a flush has run a reduction into the
pyramid since the scene's `sgpu-init!`: a first frame, frames encoded
before the first flush, and frames after an `sgpu-init!` or a
`gpu-attach!` cull without it, and a dropped frame does not turn it off
when an earlier reduction ran.  A scene is ready to draw only after an
`sgpu-init!` of it completes: one that raises part way leaves it drawing
nothing.  `sgpu-init!` opens a frame of its own for the geometry, so call
it outside a frame: words encoded before it and not flushed are dropped.

## Compiler diagnostics are terse

Runtime traps surface as `unreachable` or `illegal cast` with no
Scheme-level context.  Keep test expressions one-per-define so the
failing definition identifies itself.  Very large quoted literals
traversed with `for-each` can overflow the expander — build big
tables programmatically instead.

### `define` inside a `begin` in expression position

A `begin` that carries definitions is a top-level (or body) form, not
an expression.  Written where a value is expected it is refused, and
the message names `define` because that is what the compiler was asked
to call:

```scheme
(display (begin (define (h) 42) (h)))   ; Exception in goeteia: cannot call: define
```

R6RS says the same, so this is not a gap to be filled.  The shape most
often arrives through a macro whose template is
`(begin (define …) (use …))` and which is then used as an argument.
Use it as a top-level form, or make the definition internal:

```scheme
(display (let () (define (h) 42) (h)))  ; 42
```

A macro of that shape used at the top level is fine, including more
than once: two expansions introduce two distinct top-level bindings.

### One definition per top-level name

Libraries are spliced into one flat top level, so a program that
defines a name a library exports, two libraries exporting one name,
and one file defining a name twice are all the same situation.  Each
is refused by name, with both origins:

```
top-level name defined twice: root "(web reactive) …/lib/web/reactive.ss:3" "app.ss:33"
```

Rename your own definition.  A
library's *private* helpers cannot collide this way: they are given
their library's namespace before anything else sees them, so two
libraries may both call a helper `$u8` without meeting.

### Reader errors say where the construct *opened*

An unbalanced file used to be reported at its end, which is never
where the mistake is.  The reader now names the opening position of
whatever was left open:

```
read: list opened at src/scene.ss line 41 column 3 never closed
read: string opened at src/scene.ss line 7 column 12 never closed
read: unexpected ) at src/scene.ss line 88 column 20
```

Two things to know about those numbers:

- **Columns count bytes, from 1.**  Source is read as latin-1 (see
  *Source encoding* below), so a three-byte UTF-8 character occupies
  three columns.  A tab is one column.
- **The file and line are the ones you wrote**, even though the
  compiler is fed a single stream with the prelude, the runtime glue
  and every resolved import spliced in ahead of your source.  The
  `(%loc …)` markers that `rt/compile.mjs` plants at each file
  boundary set a reader-side origin, so the reader maps its stream
  line back before printing.  An error inside a library names that
  library.

The same positions come out of `read` at runtime: a program reading
from a string or file port gets the real line and column of its own
input (no file name — nothing told it one), and a port that is read
from more than once keeps counting where it left off.

## Inside a transformer

The expander runs transformer bodies in a small interpreter of its own,
and two of its properties are worth knowing before writing a macro that
computes anything.

### A fixed-arity primitive discards surplus arguments, having evaluated them

`car`, `cdr` and their fixed-arity siblings take the arguments they
expect and drop the rest.  Nothing is reported:

```scheme
(define-syntax m
  (lambda (x) (datum->syntax x (car '(1) 'extra))))
(m)                                   ; 1
```

The surplus argument is not merely ignored — it is evaluated first, and
its value is thrown away.  An expression that fails still fails:

```scheme
(define-syntax m
  (lambda (x) (datum->syntax x (car '(1) (car '())))))
(m)              ; Exception in car: () is not a pair
```

So a call with too many arguments can raise from an argument whose
result no one wanted, and a call with too many *harmless* arguments
raises nothing at all and quietly means something narrower than it
says.

This is a sibling of the wrong-value case rather than the same defect:
there, an over-applied primitive answers the wrong number; here it
answers the right one while ignoring part of what it was given.  The
failure shapes differ, so a test written for one does not see the
other.

It is unfixed as of this writing, and the reason is worth stating: a
correct check needs to know how many arguments each meta-primitive
takes, and a hand-written table of that is exactly the kind of
by-name list that never announces its own omissions.  One wrong row
refuses a call that works today, at expansion time.  The table has to
be derived from the dispatch itself, which is a change of
representation rather than an added check.

### Argument evaluation order is unspecified, and is not left to right

R6RS does not fix the order in which a procedure's argument
expressions are evaluated, and the expander's interpreter takes
advantage of it.  With three failing arguments, the third reports:

```scheme
(define-syntax m
  (lambda (x) (datum->syntax x (list 'quote (list (car 11) (car 22) (car 33))))))
(m)              ; Exception in car: 33 is not a pair
```

Pairwise the measured order is third, first, second.  This is not a
defect and no test pins it: doing so would promote an unspecified
implementation detail into a contract and stand in the way of any
later reordering.  It is written down because "unspecified" is read by
most people as "left to right in practice", and a transformer whose
argument expressions have side effects on each other will behave in a
way its author did not predict.

## Source encoding

Source files are read bytewise as latin-1: each byte of a UTF-8
sequence becomes its own character.  Literal UTF-8 text in strings
survives to the output byte-for-byte, so writing it is fine — but
`string-length` counts bytes, and any per-character operation
(`string-ref`, `substring` at an arbitrary index) can split a
multibyte sequence.  Treat non-ASCII literals as opaque; never
index into them.

## Program arguments when one process starts several programs

**Symptom**: two Goeteia programs started together in one process —
by a build script, a test harness, a server embedding `runModule` or
`runJsModule` — both read the *same* argv, and it is the one belonging
to whichever started last.  Starting them one after another, the way
the CLI does, never shows it.

**Cause**: `__goeteia_*` names resolve per module instance, but only
when they are published *through* that instance's proxy — the proxy's
`set` trap is what files a name under the instance.  A host that
assigns to the real `globalThis` writes one slot shared by the whole
process, and the last write wins for everyone.

**Workaround**: none needed in the shipped runners — `rt/run.mjs`
publishes through the bridge's `global()` and `rt/runjs.mjs` through
the emitted module's `rt.global`.  A host of your own must do the
same; assigning `globalThis.__goeteia_argv` directly reintroduces
exactly this bug.

Two edges remain, both narrower than the bug above:

- **The same JS file twice in one process still shares one argv.**  ES
  modules are cached per file, so two starts of one path get one module
  instance and therefore one proxy.  The second start's list wins and
  the first program reads it too.  Two *different* files are fine, and
  so are two processes.  The wasm target has no such cache: each
  `runModule` instantiates its own module.
- **A JS module emitted before `rt.global` existed cannot be given
  arguments.**  `runjs.mjs` throws (`… was emitted before the module
  exported rt.global …`) rather than fall back to the real global,
  because that fallback is the bug.  It throws only when there is an
  argument to publish, so argv-less runs of old artifacts are
  unaffected; recompile the module to pass arguments.

## `exit` and `command-line` depend on the host

`(exit)` and `(command-line)` talk to whatever runs the program, so
what they do is the host's.

**The program's name**, the first element of `(command-line)`:

- `rt/run.mjs`, `rt/runjs.mjs`, `goeteia run` and `goeteia <file.ss>`:
  the path as it was given.  The arguments are the words after `--`.
- `loadGoeteia` and `loadGoeteiaAuto`: the URL they were given, except
  a `data:` URL, which is the program's bytes and not its name;
  `runGoeteiaBytes` and `runGoeteiaInline`: their `program` option.  A
  browser passes no arguments.
- Anywhere nothing was published (`runModule` called without
  `program`, a `data:` URL, a packed page, the REPL): `"goeteia"`.

**What an exit ends.**  Everywhere the after thunks run first,
innermost first, and the code is the argument modulo 256 when it is an
exact integer, 0 with no argument and 1 otherwise.  An after thunk
that raises with no handler outside ends the program as an uncaught
raise does, and the exit's code is not reported.

- **Node** (`rt/run.mjs`, `rt/runjs.mjs`, `goeteia run`, `goeteia
  <file.ss>`, the REPL): what the program wrote is written out and the
  process ends with the code -- from main or from a callback after
  main returned.
- **`runModule` and `runJsModule` given no `onExit`**: main ends
  quietly, and the answer carries the code as `exit`.
- **A page**: there is no process to end.  The code is handed to the
  `onExit` option of the loader, when the page gave one, and main (or
  the callback the exit ran in) ends quietly.  From then on a callback
  runs no Scheme and answers `undefined`, but the listeners the
  program registered stay registered: the page itself cannot be
  stopped.  A main suspended at `js-await` does not resume.
- **A worker** (`loadGoeteiaWorker`): an exit ends as it does on a
  page, since the worker runs the program through `loadGoeteia`, but
  its code is not reported: `loadGoeteiaWorker` takes no `onExit`.
- **`goeteia verify`**: an exit fails the smoke stage, as "the program
  exited with code N", since that stage checks a program that keeps
  running.

**Edge**: the exit unwinds through any JavaScript between it and the
host as a thrown exception.  JavaScript that catches everything around
a call into Scheme (a `try` with a bare `catch`) stops it there, and
the JavaScript after that `catch` runs on until it returns to Scheme,
where the exit is thrown again and the program still ends.  The common
case is a Promise executor: the promise is rejected with the exit, and
the engine reports that rejection as unhandled -- the report is the
engine's and is not suppressed.
