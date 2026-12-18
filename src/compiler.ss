;; Copyright 2026 guenchi
;;
;; Licensed under the Apache License, Version 2.0 (the "License");
;; you may not use this file except in compliance with the License.
;; You may obtain a copy of the License at
;;
;;     http://www.apache.org/licenses/LICENSE-2.0
;;
;; Unless required by applicable law or agreed to in writing, software
;; distributed under the License is distributed on an "AS IS" BASIS,
;; WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
;; See the License for the specific language governing permissions and
;; limitations under the License.

;; goeteia — a Scheme to WebAssembly-GC compiler.
;;
;; Milestone 3: strings (GC byte arrays), interned symbols,
;; characters, type predicates, and I/O through a single host import
;; (io.write_byte).  The runtime library (display, string=?, ...) is
;; written in goeteia's own Scheme (src/prelude.ss) and compiled into
;; every module.
;;
;; A program is a sequence of top-level defines and expressions; the
;; expressions run in order and the last one's value is the result,
;; exported as `main`.

;; The compiler is written in the subset of Scheme that goeteia
;; itself compiles, so it can compile itself.  Under the Chez host,
;; src/chez-driver.ss loads this file; under the self-hosted build,
;; src/wasm-driver.ss is appended and the whole thing is compiled to
;; wasm.

;;;; ------------------------------------------------------------------
;;;; portable helpers (goeteia has these in the prelude; the names
;;;; below avoid clashing with Chez builtins)

(define (nums-below n)
  (let loop ((i 0))
    (if (= i n) '() (cons i (loop (+ i 1))))))
(define (repeat-n n x)
  (if (zero? n) '() (cons x (repeat-n (- n 1) x))))
;; a loop: an apply with tens of thousands of leading arguments takes
;; all but the last of them through here
(define (first-n ls n)
  (let loop ((ls ls) (n n) (acc '()))
    (if (zero? n) (reverse acc) (loop (cdr ls) (- n 1) (cons (car ls) acc)))))
(define (all-true? f ls)
  (or (null? ls) (and (f (car ls)) (all-true? f (cdr ls)))))
(define (map2* f l1 l2)
  ;; explicitly sequenced left-to-right: f may carry transformer side
  ;; effects, and the hosts disagree on argument evaluation order
  (if (null? l1)
      '()
      (let* ((h (f (car l1) (car l2)))
             (t (map2* f (cdr l1) (cdr l2))))
        (cons h t))))
;; Ascending sort keyed by a numeric projection: a merge sort, whose
;; recursion is as deep as the list's length is long in binary digits
;; and whose merge iterates.  It replaced an insertion sort that
;; recursed once per element both ways and took time quadratic in the
;; length, and a program with 20,000 strings and symbols in its
;; literals interns 20,000 constants that are sorted here.
;;
;; Elements whose keys are equal come out in the reverse of their
;; order in ls, which is what the insertion sort did: the list is
;; reversed, then sorted stably.  Every caller's keys are distinct
;; today, so this only keeps the answer the same if one ever is not.
(define (sort-by key ls)
  (define (merge a b)
    (let loop ((a a) (b b) (acc '()))
      (cond
       ((null? a) (append-reverse acc b))
       ((null? b) (append-reverse acc a))
       ((< (key (car b)) (key (car a))) (loop a (cdr b) (cons (car b) acc)))
       (else (loop (cdr a) b (cons (car a) acc))))))
  ;; the first n elements of l, sorted
  (define (sort l n)
    (if (< n 2)
        (if (= n 1) (list (car l)) '())
        (let ((h (quotient n 2)))
          (merge (sort l h) (sort (list-tail l h) (- n h))))))
  (let ((r (reverse ls)))
    (sort r (length r))))
(define (self-id x) x)
;; R6RS map may process elements in any order; codegen effects
;; (function indices, interned literals) need source order
(define (map-in-order f ls)
  (let loop ((ls ls) (acc '()))
    (if (null? ls)
        (reverse acc)
        (loop (cdr ls) (cons (f (car ls)) acc)))))

;;;; ------------------------------------------------------------------
;;;; byte trees

(define (flatten tree)
  ;; iterative with an explicit worklist: byte trees have spines far
  ;; deeper than the wasm call stack allows
  (let walk ((stack (cons tree '())) (acc '()))
    (cond
     ((null? stack) (reverse acc))
     ((null? (car stack)) (walk (cdr stack) acc))
     ((pair? (car stack))
      (walk (cons (car (car stack))
                  (cons (cdr (car stack)) (cdr stack)))
            acc))
     (else (walk (cdr stack) (cons (car stack) acc))))))

(define (uleb n)
  (let ((lo (bitwise-and n #x7f))
        (hi (bitwise-arithmetic-shift-right n 7)))
    (if (zero? hi)
        (list lo)
        (cons (bitwise-ior lo #x80) (uleb hi)))))

(define (sleb n)
  (let ((lo (bitwise-and n #x7f))
        (hi (bitwise-arithmetic-shift-right n 7)))
    (if (if (zero? (bitwise-and lo #x40))
            (zero? hi)
            (= hi -1))
        (list lo)
        (cons (bitwise-ior lo #x80) (sleb hi)))))

(define (counted items)
  (cons (uleb (length items)) items))

(define (sized tree)
  (let ((flat (flatten tree)))
    (list (uleb (length flat)) flat)))

(define (section id tree)
  (list id (sized tree)))

;;;; ------------------------------------------------------------------
;;;; value representation
;;;;
;;;; The universal Scheme value type is eqref.  Fixnums and characters
;;;; share i31ref with a one-bit tag: fixnum n is (n << 1), character
;;;; c is (c << 1) | 1.  That keeps both unboxed and eq?-comparable
;;;; and leaves 30-bit fixnums.  Everything else is a GC struct or
;;;; array.

(define T-EQREF #x6D)
(define T-I31 #x6C)
(define T-I32 #x7F)
(define T-I8 #x78)
(define T-FUNCREF #x70)

;; fixed type-table prefix
;;
;; Every closure struct carries two entry points: a fast arity-typed
;; one (field 0, used when the argument count matches statically) and
;; a generic one taking the arguments as a list (field 1, type $fnG,
;; used by apply, by variadic procedures, and when arities differ).
;; Fixed-arity closures share one generic adapter per arity that
;; unpacks the list and forwards to the fast entry.
(define TY-PAIR 0)          ; (struct (mut eqref) (mut eqref))
(define TY-SINGLETON 1)     ; (struct i32)
(define TY-STRING 2)        ; (array (mut i8))
(define TY-SYMBOL 3)        ; (struct (ref $string))
(define TY-FNG 4)           ; (func (ref $closbase) eqref -> eqref)
(define TY-CLOSBASE 5)      ; open (struct funcref (ref $fnG))
(define TY-CLOSV 6)         ; variadic closures: base + env field
(define TY-IOFN 7)          ; (func (param i32))
(define TY-IOIN 8)          ; (func (result i32))
(define TY-KTAG 9)          ; (func (param eqref)) -- the escape tag
(define TY-VECTOR 10)       ; (array (mut eqref))
(define TY-BV 11)           ; bytevector: (struct (mut (ref $string)))
(define TY-RECBASE 12)      ; open (struct (field eqref)) -- the rtd slot
(define TY-FLONUM 13)       ; (struct (field f64))
(define TY-BIGNUM 14)       ; (struct (field i32 sign) (field (ref $vector)))
(define TY-RATIO 15)        ; (struct (field eqref num) (field eqref den))
(define TY-COMPLEX 16)      ; (struct (field eqref re) (field eqref im))
(define TY-IOIN1 17)        ; (func (param i32) (result i32))
(define TY-IOOUT2 18)       ; (func (param i32 i32))
;; the JS bridge: host references wrapped in a struct so they live in
;; the eqref world
(define TY-JSREF 19)        ; (struct (field externref))
(define TY-JEXT0 20)        ; (func (result externref))
(define TY-JEXT1 21)        ; (func (param externref) (result externref))
(define TY-JEXT2 22)        ; (func (param externref externref) (result externref))
(define TY-JSET2 23)        ; (func (param externref externref))
(define TY-JPUSH 24)        ; (func (param externref))
(define TY-JNUM 25)         ; (func (param f64) (result externref))
(define TY-JTONUM 26)       ; (func (param externref) (result f64))
(define TY-JI32 27)         ; (func (param externref) (result i32))
(define TY-JEQ 28)          ; (func (param externref externref) (result i32))
(define TY-JFN 29)          ; (func (param eqref) (result externref))
(define TY-JARG 30)         ; (func (param i32) (result externref))
(define TY-FIRST-FREE 31)

;; imported functions come first in the function index space
(define FN-WRITE-BYTE 0)
(define FN-READ-BYTE 1)
(define FN-PATH-BYTE 2)     ; push a path byte to the host
(define FN-OPEN-READ 3)     ; open accumulated path; fd or -1
(define FN-OPEN-WRITE 4)
(define FN-FREAD 5)         ; (fd) -> byte or -1
(define FN-FWRITE 6)        ; (fd byte)
(define FN-FCLOSE 7)
;; the js.* bridge
(define FN-JS-ARG-BYTE 8)   ; push a name/string byte
(define FN-JS-GLOBAL 9)
(define FN-JS-GET 10)       ; property name from pushed bytes
(define FN-JS-SET 11)
(define FN-JS-PUSH 12)      ; push a call argument
(define FN-JS-CALL 13)      ; (fn this) with pushed args
(define FN-JS-NEW 14)       ; constructor call with pushed args
(define FN-JS-STRING 15)    ; JS string from pushed bytes
(define FN-JS-STR-LEN 16)   ; stage a JS string, get its length
(define FN-JS-STR-BYTE 17)  ; read a byte of the staged string
(define FN-JS-NUMBER 18)
(define FN-JS-TO-NUMBER 19)
(define FN-JS-EQ 20)
(define FN-JS-BOOL 21)
(define FN-JS-UNDEFINED 22)
(define FN-JS-FN 23)        ; wrap a Scheme closure as a JS function
(define FN-JS-CB-ARGC 24)   ; callback arguments, host side
(define FN-JS-CB-ARG 25)
(define FN-JS-CB-RET 26)    ; callback return value, Scheme -> host
(define FN-JS-AWAIT 27)     ; suspend on a promise (JSPI); identity without it
(define N-IMPORTS 28)

;; singleton globals, in index order
(define G-FALSE 0)
(define G-TRUE 1)
(define G-NULL 2)
(define G-VOID 3)
(define G-EOF 4)
(define G-FIRST-VAR 5)

;;;; ------------------------------------------------------------------
;;;; instruction emitters

(define (global-get g) (list #x23 (uleb g)))
(define (global-set g) (list #x24 (uleb g)))
(define (local-get i) (list #x20 (uleb i)))
(define (local-set i) (list #x21 (uleb i)))
(define (local-tee i) (list #x22 (uleb i)))
(define OP-DROP #x1A)
(define OP-REF-EQ #xD3)
(define OP-I32-EQZ #x45)

(define (gc-op . bytes) (cons #xFB bytes))
(define (i32const n) (list #x41 (sleb n)))
;; sleb of n*2 (+1 for chars) computed without forming the doubled
;; value: tagged literals near the fixnum limit would overflow it
(define (sleb-shifted n odd)
  (let ((lo (+ (* (bitwise-and n #x3f) 2) odd))
        (hi (bitwise-arithmetic-shift-right n 6)))
    (if (if (zero? (bitwise-and lo #x40)) (zero? hi) (= hi -1))
        (list lo)
        (cons (bitwise-ior lo #x80) (sleb hi)))))
(define (emit-fixnum n)
  (list #x41 (sleb-shifted n 0) (gc-op #x1C)))     ; ref.i31
(define (emit-char c)
  (list #x41 (sleb-shifted (char->integer c) 1) (gc-op #x1C)))
;; eqref -> raw tagged i32
(define (untag)
  (list (gc-op #x16 T-I31) (gc-op #x1D)))          ; ref.cast i31; i31.get_s
;; eqref fixnum -> machine integer
(define (unwrap-int)
  (list (untag) (i32const 1) #x75))                ; i32.shr_s
;; machine integer -> eqref fixnum
(define (wrap-int)
  (list (i32const 1) #x74 (gc-op #x1C)))           ; i32.shl; ref.i31
(define (ref-cast ty) (gc-op #x16 (sleb ty)))
(define (unwrap-fl)
  (list (gc-op #x16 (sleb TY-FLONUM)) (gc-op #x02 (uleb TY-FLONUM) (uleb 0))))
(define (unwrap-js)
  (list (gc-op #x16 (sleb TY-JSREF)) (gc-op #x02 (uleb TY-JSREF) (uleb 0))))
(define (ref-test ty) (gc-op #x14 (sleb ty)))
(define (struct-get ty i) (gc-op #x02 (uleb ty) (uleb i)))
(define (struct-set ty i) (gc-op #x05 (uleb ty) (uleb i)))
(define (struct-new ty) (gc-op #x00 (uleb ty)))
(define (ref-func idx) (list #xD2 (uleb idx)))

;; i32 on the stack -> Scheme boolean
(define (boolify)
  (list #x04 T-EQREF (global-get G-TRUE) #x05 (global-get G-FALSE) #x0B))

;; Scheme value on the stack -> i32 truth flag
(define (truthy)
  (list (global-get G-FALSE) OP-REF-EQ OP-I32-EQZ))

;;;; ------------------------------------------------------------------
;;;; hygiene
;;;;
;;;; Identifiers a macro template introduces are renamed to fresh
;;;; gensyms, one per identifier per expansion.  *marks* maps each
;;;; gensym back to the identifier it renamed; resolution everywhere
;;;; (keyword recognition, variable lookup, literal matching) falls
;;;; back through the table, and quote/syntax->datum strip it.
;;;; Binding forms bind the gensym itself, so introduced bindings
;;;; can't capture user code and vice versa.

(define *marks* '())      ; fresh -> original
(define *renames* '())    ; original -> fresh, per macro application
(define *macros* '())     ; name -> transformer meta-value

;; The definition scope an introduced identifier was written in.
;;
;; *marks* answers "what was this identifier spelled as before it was
;; renamed"; it cannot answer "in which environment was it written",
;; and those are different questions.  A library macro's introduced
;; car and a caller's substituted car arrive in one form and must
;; resolve against different environments, so the environment has to
;; travel with the identifier rather than be recovered from its
;; spelling.
;;
;; The handle is the defining library's name, or #f for a macro
;; defined at top level.  *scope-defines* records what each library
;; defines, so a library that binds car of its own is not treated as
;; meaning the primitive.
(define *intro-scope* '())   ; fresh -> defining library name, or #f
(define *scope-defines* '()) ; library name -> names it defines
(define *defining-scope* #f) ; the library whose macro is being applied

(define (marked-origin s)
  (let ((e (assq s *marks*)))
    (and e (cdr e))))
(define (unmark s)
  (let ((o (marked-origin s)))
    (if o (unmark o) s)))
;; The tag a form is dispatched on.  An intrinsic head answers with the
;; operation it names, so every pass that asks this question keeps
;; seeing the primitive it saw before the lowering replaced the symbol
;; with a record -- the record-type and arity scans, the dead-code seed
;; table, and the rest.  Without this each of them would have to learn
;; the record separately, and the ones that did not would fail far from
;; the cause: a pruned generic helper, a missing record type.
;; A head resolves to what it DENOTES here, not to how it is spelled.
;; Only a keyword is rewritten: the expander's output turns on whether
;; a head is syntax, and rewriting a variable's spelling in this
;; function would change a name the later passes key on.
;;
;; The origin name comes back, because that is what both dispatches
;; want -- xpand-core-form's case wants `if' for a renamed `if', and
;; (assq tag *macros*) wants the name the transformer is registered
;; under.  A lexically shadowed head never reaches here: xpand and
;; xpand-core check the bound-set first, which is why that piece had
;; to land before this one.
(define (resolve-tag x)
  (cond ((symbol? x)
         (let ((e (expand-entry (unmark x))))
           (if (and e (eq? (entry-kind e) 'keyword))
               (entry-origin e)
               (unmark x))))
        ((intrinsic? x) (intrinsic-op x))
        (else x)))

;; Resolving a reference against a top-level table.
;;
;; The tables are keyed by the identifier code generation registered --
;; marks included, the same key check-duplicate-defines! uses -- so two
;; expansions of one macro are two bindings and not a duplicate.  A
;; lookup that unmarks first therefore asks a question the key cannot
;; answer, and a definition a macro introduced can never be found by
;; the reference in its own expansion: both carry the mark, the table
;; holds the mark, and the lookup threw it away.
;;
;; So look for the identifier as it stands, and only then for the one
;; it renames, one step at a time.  That order is the whole rule:
;;
;;   - a reference from the template that made the definition carries
;;     the same mark and matches on the first try;
;;   - a reference from a template to a name the PROGRAM defined finds
;;     nothing under its mark and matches the origin, which is what
;;     lets a macro use the bindings visible where it was written;
;;   - a reference the USER wrote is unmarked, so it never has a mark
;;     to match and never reaches an introduced binding.  That last one
;;     is hygiene, and it survives because the fallback only ever walks
;;     from a mark towards its origin and never the other way.
(define (assq-marked s table)
  (let try ((x s))
    (let ((e (assq x table)))
      (if e
          e
          (let ((o (marked-origin x)))
            (and o (try o)))))))
(define (strip-marks x)
  (cond
   ((symbol? x) (unmark x))
   ;; Along the cdr by iteration, recurring only into the cars: a
   ;; quoted list is as long as the program makes it, and one frame per
   ;; element ran the self-hosted compiler out of stack.
   ((pair? x)
    (let spine ((l x) (rev '()))
      (if (pair? l)
          (spine (cdr l) (cons (strip-marks (car l)) rev))
          (let onto ((r rev) (acc (strip-marks l)))
            (if (null? r) acc (onto (cdr r) (cons (car r) acc)))))))
   (else x)))
(define (rename-introduced s)
  (let ((e (assq s *renames*)))
    (if e
        (cdr e)
        (let ((f (gensym (symbol->string (unmark s)))))
          (set! *marks* (cons (cons f s) *marks*))
          (set! *renames* (cons (cons s f) *renames*))
          ;; the fresh token carries its lookup name through *marks*
          ;; and its definition scope through this table
          (set! *intro-scope* (cons (cons f *defining-scope*) *intro-scope*))
          f))))

;; ---- the intrinsic head -------------------------------------------
;;
;; A head a user cannot write, cannot lexically bind, and that keeps the
;; node a proper list with the operation held outside the operand list.
;; Recognition is a record predicate and then a field, never a shape
;; test: a vector head would be forgeable, because this reader accepts
;; vector literals.
;;
;; One instance per operation, made once, so identity is eq? and
;; survives the traversals that rebuild forms.
(define-record-type (intrinsic make-intrinsic intrinsic?)
  (fields (immutable op intrinsic-op)))

;; Which primitive a head names, or #f when it names none.  A symbol
;; answers with its lookup name, an intrinsic with the operation it
;; carries.  Every emission fast path that recognises a primitive asks
;; through this, so a lowered head takes exactly the path the written
;; one took.  Without it those paths see a record where they expected a
;; symbol and fall through to the generic "evaluate, then test
;; truthiness" -- eight instructions per predicate test, and eleven
;; kilobytes of snapshot, for heads that name the same primitive.
;; Does the program define this name at top level, in EITHER spelling?
;; A function definition lands in *fns* and a value definition in
;; *vars*, and a guard that consults only the first answers "this is
;; the primitive" for a name the dispatcher has a definition for.  That
;; is how (define car (lambda (x) 99)) went on compiling as the
;; primitive while (define (car x) 99) shadowed: not two rules, one
;; rule asking half the question.
(define (top-level-defined? h)
  (or (assq-marked h *fns*) (assq-marked h *vars*)))

(define (head-op h)
  (cond ((symbol? h) (unmark h))
        ((intrinsic? h) (intrinsic-op h))
        (else #f)))

(define *intrinsics* '())
(define (intrinsic-for op)
  (let ((e (assq op *intrinsics*)))
    (if e
        (cdr e)
        (let ((i (make-intrinsic op)))
          (set! *intrinsics* (cons (cons op i) *intrinsics*))
          i))))

;; Does this identifier's definition scope bind name itself?  A library
;; that defines car means its own car there, not the primitive.
;; Keyed by equal?, not eq?: collect-macros! stores the name object it
;; stripped, and the library arm strips its own.  Two spellings of one
;; library name are one scope, and an eq? lookup would miss the entry
;; the arm just wrote.
(define (scope-binds? scope name)
  (let ((e (assoc scope *scope-defines*)))
    (and e (memq name (cdr e)) #t)))

;; The lookup name and defining scope of an introduced identifier, or #f
;; when the identifier was not introduced by a macro.
(define (intro-context s)
  (let ((e (assq s *intro-scope*)))
    (and e (cons (unmark s) (cdr e)))))

;;;; ------------------------------------------------------------------
;;;; the expander: derived forms and user macros.  Core forms after
;;;; expansion: quote if let begin lambda set! define, plus
;;;; applications.

;; ---- what the expander knows is lexically bound ------------------
;;
;; The expander had no notion of this at all: the lambda arm copied its
;; formals through and tracked nothing, so a let or lambda that bound a
;; MACRO's name still expanded the macro.  (let ((d2 ...)) (d2 4)) ran
;; the macro and answered 8 where Chez answers 99, for every macro,
;; with no import and no rename anywhere near it.
;;
;; A head that is lexically bound is a variable, whatever the macro
;; table says about its spelling -- and, once the import table lands,
;; whatever that says either.  So this is consulted BEFORE both.
;;
;; Saved and restored around each body rather than threaded through
;; xpand/xpand-core/xpand*, matching how *program-form?* already marks
;; a region of the expansion rather than a call.
(define *expand-bound* '())

;; The set holds each binder AS IT STANDS in its binding form -- a
;; symbol the program wrote, or the token a template introduced -- and
;; membership is identity.  Unmarking here made a template's `if' and a
;; program's local `if' one name, while the back end matches locals by
;; exact token, so the two halves of the compiler disagreed about the
;; same identifier.
(define (lexically-bound? x)
  (and (symbol? x) (memq x *expand-bound*) #t))

;; ---- spellings the passes after expansion dispatch on --------------
;;
;; A pass after expansion reads a head spelled quote, if, let, lambda,
;; begin, set!, define, %loop, apply, call/cc,
;; call-with-current-continuation, export or define-syntax as that form,
;; without first asking whether a local variable has that spelling.  So
;; a local binder spelled like one of these is bound under a FRESH name
;; -- an uninterned symbol, as the expander's temporaries are, never
;; entered in *marks*, so nothing can unmark it back -- and every
;; reference the expander emits for it uses that name.  After expansion
;; no registered local binder has one of these spellings, and no
;; application's head is a local variable spelled like one.  Other
;; binders keep their names.
(define $dispatched-spellings
  '(quote if let lambda begin set! define %loop apply call/cc
    call-with-current-continuation export define-syntax))

;; (identifier . fresh name) for the binders in scope that were renamed;
;; empty unless a program binds one of the spellings above.
(define *expand-renamed* '())

;; The direct definitions of the body being expanded, or #f outside any
;; body (the top level, a library's).  A define that reaches its arm in
;; a body and is not one of these is LATE: a macro produced it, or it
;; sits inside a begin.
(define *body-binders* #f)

;; Late binders spelled like a dispatched form, in scope: a CALL of one
;; would reach the later passes under its spelling, so it is refused.
(define *late-dispatched* '())

;; (id . the name it is emitted as) for each binder of one binding form
(define (fresh-renames ids)
  (map-in-order
   (lambda (id)
     (cons id
           (if (memq (unmark id) $dispatched-spellings)
               (gensym (symbol->string (unmark id)))
               id)))
   ids))

(define (renamed-ref x)
  (if (null? *expand-renamed*)
      x
      (let ((r (assq x *expand-renamed*)))
        (if r (cdr r) x))))

;; formals with each binder replaced by the name it is emitted as
(define (rename-formals f rn)
  (cond ((symbol? f) (cdr (assq f rn)))
        ((pair? f) (cons (cdr (assq (car f) rn)) (rename-formals (cdr f) rn)))
        (else f)))

;; A renamed VARIABLE keeps its written spelling and gets a binding.
;;
;; Resolving it to the origin here instead -- which is what "rename is
;; name resolution" would mean if taken to variables as well -- was
;; tried and is wrong, for a reason worth writing down: a rename FREES
;; the original spelling, so (rename (rnrs) (car hd)) leaves `car'
;; unbound and a program that writes `car' must be refused.  Rewrite
;; `hd' to `car' during expansion and the two programs are the same
;; text by the time the import rule reads them.  Resolution ERASES the
;; distinction the rule exists to draw.
;;
;; Keywords have no such option -- (define when-else if) cannot take a
;; special form's value -- which is why they resolve and variables
;; bind.  The asymmetry is the point, not an inconsistency.

;; A body's own internal definitions bind over the whole body, its
;; definitions' right-hand sides included, so they join the formals.
;; The body's direct definitions, in order: (names . forms).  A head is
;; read as define unless a definition EARLIER in this body bound its
;; spelling -- (define define f) and then (define 1 2) is a definition
;; and then a call of f.  The forms found are expanded as definitions
;; even though their head may be bound by the time they are reached.
(define (body-define-names body)
  (let loop ((b body) (names '()) (forms '()))
    (cond
     ((not (pair? b)) (cons names forms))
     ((and (pair? (car b))
           (not (memq (car (car b)) names))
           (definition-head? (car (car b)))
           (pair? (cdr (car b))))
      (let ((t (cadr (car b))))
        (loop (cdr b) (cons (if (pair? t) (car t) t) names)
              (cons (car b) forms))))
     (else (loop (cdr b) names forms)))))

;; A head that defines: one that resolves to define and is not a local
;; variable, or the expander's own define.
(define (definition-head? h)
  (cond ((core-head? h) (eq? (core-head-name h) 'define))
        ((symbol? h) (and (not (lexically-bound? h))
                          (eq? (resolve-tag h) 'define)))
        (else #f)))

;; A body: rn is (identifier . emitted name) for the binders of the form
;; that owns it (formals, let names).  They are in scope first, so a
;; formal spelled define makes (define ...) in the body a call; then the
;; body's direct definitions join them, and are renamed the same way.
(define (xpand-body* body rn)
  (let ((saved *expand-bound*)
        (saved-renamed *expand-renamed*)
        (saved-binders *body-binders*)
        (saved-late *late-dispatched*))
    (set! *expand-bound* (append (map car rn) saved))
    (let* ((found (body-define-names body))
           (defs (car found))
           (def-forms (cdr found))
           (drn (fresh-renames defs)))
      (set! *expand-bound* (append defs *expand-bound*))
      (set! *expand-renamed*
            (append (filter (lambda (r) (not (eq? (car r) (cdr r))))
                            (append rn drn))
                    saved-renamed))
      ;; A binder this body registers shadows a late binder of the same
      ;; identifier outside it, so within the body a call of it is a call
      ;; of this binding and is not refused.  Restored at the exit with
      ;; the rest.
      (unless (null? *late-dispatched*)
        (set! *late-dispatched*
              (filter (lambda (x) (not (or (memq x defs) (assq x rn))))
                      *late-dispatched*)))
      (set! *body-binders* defs)
      (let ((out (if (null? def-forms)
                     (xpand* body)
                     (map-tail (lambda (f)
                                 (if (memq f def-forms)
                                     (xpand-define f)
                                     (xpand f)))
                               body))))
        (set! *expand-bound* saved)
        (set! *expand-renamed* saved-renamed)
        (set! *body-binders* saved-binders)
        (set! *late-dispatched* saved-late)
        out))))

;; Which macro a spelling means, when two libraries export one.
;;
;; *macros* is keyed by the bare name and add-macro! conses, so assq
;; answers with whichever was registered LAST -- and a rename does not
;; separate them, because both spellings resolve to the same origin
;; name.  Both importers then reached the same transformer and the
;; program compiled, wrongly and quietly.
;;
;; No new table is needed: every entry already carries the scope it was
;; written in, because apply-macro installs that scope to resolve what
;; the template introduces.  The identity was recorded all along; only
;; the lookup threw it away.  So select on (library, name) -- the
;; identity the pre-expansion table already holds for this spelling --
;; and fall back to assq when the spelling is not an import at all,
;; which is every macro the program or the prelude defines itself.
(define (macro-by-identity x)
  (let ((en (expand-entry (unmark x))))
    (and en
         (eq? (entry-kind en) 'keyword)
         (let ((id (entry-identity en)))
           (and (pair? id)
                (let scan ((ms *macros*))
                  (cond
                   ((not (pair? ms)) #f)
                   ((and (eq? (car (car ms)) (cdr id))
                         (let ((sc (macro-scope (cdr (car ms)))))
                           (and sc (pair? sc)
                                (string=? (lib-name-string sc) (car id)))))
                    (car ms))
                   (else (scan (cdr ms))))))))))

(define (xpand e)
  (cond
   ((pair? e)
    ;; a form the expander built itself goes to its arm by the name it
    ;; carries: no macro, no local binding and no alias can take it
    (if (core-head? (car e))
        (xpand-tagged (core-head-name (car e)) e)
        (let ((macro (macro-for (car e))))
          (if macro
              (xpand (apply-macro (cdr macro) e))
              (xpand-core e)))))
   ((symbol? e)
    (let ((r (renamed-ref e)))
      (if (eq? r e) (builtin-value-ref e) r)))
   (else e)))

;; ---- the comparisons and not as procedures (ledger R20) -------------
;;
;; R6RS gives = < > <= >=, the char and string comparisons and the fl
;; comparisons two or more arguments, and not is a procedure as well as
;; what a call of it expands to.  The prelude has each as a procedure
;; that checks its count and every argument's type and then compares
;; neighbour to neighbour ($nary-compare, $not in src/prelude.ss).  The
;; expander sends there:
;;
;;   - a reference to one of them as a value -- a variable, an argument
;;     of map or apply;
;;   - a direct call of a comparison with three or more arguments, which
;;     as a call evaluates each argument once.
;;
;; A direct call with exactly two arguments is left as it was written
;; and compiles to the binary primitive or procedure it always did, so a
;; program that never does either of the above compiles to the same
;; bytes.  That call does not check its arguments' types (ledger R93).
;; A direct call with fewer than two, or a not with other than one, is
;; refused here, as a wrong count for a primitive is.
;;
;; number->string is sent the same way, by its operand count (ledger
;; R113; $count-dispatch below).  R6RS gives it an optional radix and an
;; optional precision, and the prelude's number->string takes one
;; argument.  A direct call with two operands goes to
;; $number->string/radix, one with three to $number->string/precision,
;; and a reference as a value to $number->string/any, which takes any
;; count.  A call with one operand is left as written and compiles to
;; the same bytes it always did; so is a call with any other count,
;; which is refused as a wrong argument count, as before.
;;
;; Only the binding (rnrs) exports is meant: a name is looked up in the
;; import table, so a local binding of the spelling, a program that
;; excludes it and defines its own, or the prelude (which expands
;; against no table) is left alone, and a rename reaches the procedure
;; under its new spelling.
(define $nary-comparisons
  '((= . $nary=) (< . $nary<) (> . $nary>) (<= . $nary<=) (>= . $nary>=)
    (char=? . $nary-char=?) (char<? . $nary-char<?) (char>? . $nary-char>?)
    (char<=? . $nary-char<=?) (char>=? . $nary-char>=?)
    (string=? . $nary-string=?) (string<? . $nary-string<?)
    (string>? . $nary-string>?) (string<=? . $nary-string<=?)
    (string>=? . $nary-string>=?)
    (fl=? . $nary-fl=?) (fl<? . $nary-fl<?) (fl>? . $nary-fl>?)
    (fl<=? . $nary-fl<=?) (fl>=? . $nary-fl>=?)))

;; The procedures sent by operand count: each entry is the origin name
;; and its companions, by count, or by `value' for a reference.
;; string->number is sent as number->string is (ledger R115): R6RS gives
;; it an optional radix, so a direct call with two operands goes to
;; $string->number/radix and a reference as a value to
;; $string->number/any; a call with one operand, or with three or more,
;; is left as written.
(define $count-dispatch
  '((number->string (2 . $number->string/radix)
                    (3 . $number->string/precision)
                    (value . $number->string/any))
    (string->number (2 . $string->number/radix)
                    (value . $string->number/any))))

;; Each n-ary comparison's two-argument companion in the prelude: as a
;; value the comparison is a closure with two entries, the companion for
;; a call of two arguments and the n-ary procedure for any other count
;; (ledger R97; compile-fn-value).
(define (two-entry-companion name)
  (and (assq-cdr name $nary-comparisons)
       (let ((s (symbol->string name)))
         (string->symbol (string-append "$nary2" (substring s 5 (string-length s)))))))
(define (assq-ref x alist)
  (let ((e (assq x alist))) (and e (cdr e))))
(define (assq-cdr x alist)
  (and (pair? alist)
       (or (eq? (cdr (car alist)) x) (assq-cdr x (cdr alist)))))

;; the import-table entry a free identifier refers to, or #f
(define (imported-entry x)
  (and (symbol? x)
       (not (lexically-bound? x))
       (eq? (renamed-ref x) x)
       (expand-entry (unmark x))))

;; (origin . procedure) when x names one of the comparisons, else #f
(define (nary-comparison-of x)
  (let ((e (imported-entry x)))
    (and e
         (eq? (entry-kind e) 'variable)
         (assq (entry-origin e) $nary-comparisons))))

;; the $count-dispatch entry when x names one of them, else #f
(define (count-dispatch-of x)
  (let ((e (imported-entry x)))
    (and e
         (eq? (entry-kind e) 'variable)
         (assq (entry-origin e) $count-dispatch))))

(define (names-not? x)
  (let ((e (imported-entry x)))
    (and e
         (eq? (entry-kind e) 'keyword)
         (eq? (entry-origin e) 'not))))

(define (builtin-value-ref x)
  (let ((c (nary-comparison-of x))
        (d (count-dispatch-of x)))
    (cond (c (cdr c))
          (d (cdr (assq 'value (cdr d))))
          ((names-not? x) '$not)
          (else x))))

;; how many operands a form has, or #f when they are not a proper list
(define (operand-count e)
  (let count ((l (cdr e)) (n 0))
    (cond ((pair? l) (count (cdr l) (+ n 1)))
          ((null? l) n)
          (else #f))))

(define (xpand-comparison-call c e)
  (let ((n (operand-count e)))
    (cond
     ((not n) (xpand-tagged (resolve-tag (car e)) e))
     ((= n 2) (cons (car e) (xpand* (cdr e))))
     ((< n 2)
      (errorf 'goeteia
              (string-append (symbol->string (unmark (car e)))
                             " takes two or more arguments:")
              (strip-marks e)))
     (else (cons (cdr c) (xpand* (cdr e)))))))

;; ---- the expander's own forms carry generated heads ----------------
;;
;; A form the expander builds and hands back to itself (when's if, do's
;; named let, case's tests, ...) is headed by one of these instead of a
;; plain symbol, so a program's local binding, its macro, or an import
;; alias of that spelling cannot take it.  One instance per name, as
;; for intrinsics, and a separate type: an intrinsic head means a
;; primitive operation to the back end, and these never reach it -- the
;; arm a generated head is dispatched to emits the plain head and
;; expands only the operands.
(define-record-type (core-head make-core-head core-head?)
  (fields (immutable name core-head-name)))
(define *core-heads* '())
(define (generated-head name)
  (let ((e (assq name *core-heads*)))
    (if e
        (cdr e)
        (let ((h (make-core-head name)))
          (set! *core-heads* (cons (cons name h) *core-heads*))
          h))))

;; The macro, if any, that a form with this head is handed to.  xpand
;; asks it of every form; the letrec arm also asks it of a head it is
;; about to generate, before deciding what to generate.
(define (macro-for head)
  (let ((tag (resolve-tag head)))
    (and (symbol? tag)
         (not (lexically-bound? head))
         (not (eq? tag 'quote))
         (not (eq? tag 'define-syntax))
         (or (macro-by-identity head)
             (assq tag *macros*)))))

(define (xpand-core e)
  (if (lexically-bound? (car e))
      ;; a bound name in head position is a call to that binding, not
      ;; the special form its spelling happens to name
      (begin
        (when (memq (car e) *late-dispatched*)
          (errorf 'goeteia
                  (string-append
                   (symbol->string (unmark (car e)))
                   " names a core form and is defined in this body by a"
                   " macro or inside a begin; calling it is not supported"
                   " -- write the definition directly in the body:")
                  (strip-marks e)))
        (xpand* e))
      (xpand-core-form e)))

;; A renamed keyword has to reach the LATER passes under the name they
;; know, not merely be dispatched on here: a form left spelled
;; `when-else' arrives at code generation as a call to something
;; nothing defines.  The head is resolved ONCE, here, and the arm is
;; chosen by that tag; each arm emits the plain head for it.  Resolving
;; the origin's spelling a second time read it through the alias table
;; again, so a swap of two keywords could not be written.
(define (xpand-core-form e)
  (let* ((c (nary-comparison-of (car e)))
         (d (and (not c) (count-dispatch-of (car e))))
         (n (and d (operand-count e)))
         (to (and n (assv n (cdr d)))))
    (cond
     (c (xpand-comparison-call c e))
     (to (cons (cdr to) (xpand* (cdr e))))
     (else (xpand-tagged (resolve-tag (car e)) e)))))

;; A keyword written under an alias: its origin is what is emitted.
(define (keyword-alias? h)
  (and (symbol? h)
       (let ((en (expand-entry (unmark h))))
         (and en
              (eq? (entry-kind en) 'keyword)
              (not (eq? (entry-origin en) (unmark h)))))))

;; The head an arm emits for a form it was dispatched with tag: the
;; plain tag for a generated head or an alias, the head as written
;; otherwise.
(define (head-out tag h)
  (cond ((core-head? h) tag)
        ((keyword-alias? h) tag)
        ((symbol? h) h)
        (else (xpand h))))

;; An if is a test and one or two branches, and nothing else is.  The
;; readers of an if after expansion take its parts by position --
;; compile-if, loop-ok?, the JavaScript back end's three -- and none
;; looks past the third: (if #t 'a 'b 'c) compiled to 'a and the fourth
;; part was never compiled, while (if #t) and (if) failed inside the
;; compiler with an error about its own list operations rather than
;; about the program.  So an if is checked here, as it is expanded, and
;; the transformer language, which meta-eval reads unexpanded, makes
;; the same check.  An improper tail is malformed too.
;;
;; What this does not cover, so that nobody reads it as a guarantee
;; that a back end never meets a malformed if:
;;   - an if the compiler builds itself is built well formed rather
;;     than checked: and, or, not and cond return theirs without
;;     expanding them again, and compile-nary-value writes its own
;;     after expansion.  (when, unless, do, case and a record type's
;;     accessors send theirs back through xpand, so those are checked
;;     here like any other.)
;;   - a head that is lexically bound is a call and never reaches this
;;     check.  lexically-bound? compares identifiers, so a macro's if
;;     under a local binding spelled if is still the keyword and is
;;     checked; the local binding is emitted under a fresh name, so the
;;     call reaches no back end under the spelling.
;;   - a transformer is checked only where it runs, so an if in a
;;     branch it never takes, or in a macro never used, is not.
;;
;; The check goes by the spelling, as every reader of an if does, so in
;; a program that excludes if from (rnrs) and defines its own, a
;; definition or call with other than two or three parts is refused
;; here as a malformed if.  What an excluded if means there is not
;; decided by this check; see docs/limits.md.
(define (check-if-form e)
  (let count ((l (cdr e)) (n 0))
    (cond ((pair? l) (count (cdr l) (+ n 1)))
          ((and (null? l) (or (= n 2) (= n 3))) #t)
          (else
           (errorf 'goeteia
                   "malformed if: it takes a test and one or two branches:"
                   (strip-marks e))))))

(define (xpand-tagged tag e)
  (case tag
        ((quote define-syntax)
         (if (or (core-head? (car e)) (keyword-alias? (car e)))
             (cons tag (cdr e))
             e))
        ((if) (check-if-form e)
         (cons (head-out tag (car e)) (xpand* (cdr e))))
        ((lambda)
         (let ((rn (fresh-renames (binder-names (cadr e)))))
           `(lambda ,(rename-formals (cadr e) rn)
              . ,(xpand-body* (cddr e) rn))))
        ((define) (xpand-define e))
        ((and)
         (cond
          ((null? (cdr e)) #t)
          ((null? (cddr e)) (xpand (cadr e)))
          (else `(if ,(xpand (cadr e))
                     ,(xpand (cons (generated-head 'and) (cddr e)))
                     #f))))
        ((or)
         (cond
          ((null? (cdr e)) #f)
          ((null? (cddr e)) (xpand (cadr e)))
          (else
           (let ((t (gensym "t")))
             `(let ((,t ,(xpand (cadr e))))
                (if ,t ,t ,(xpand (cons (generated-head 'or) (cddr e)))))))))
        ((not)
         (unless (eqv? (operand-count e) 1)
           (errorf 'goeteia "not takes exactly one argument:"
                   (strip-marks e)))
         `(if ,(xpand (cadr e)) #f #t))
        ;; the variable a set! assigns is a binder, not a value: it is
        ;; resolved as before, without builtin-value-ref, so assigning
        ;; an imported comparison is refused as it always was
        ((set!)
         (if (and (pair? (cdr e)) (symbol? (cadr e)))
             (cons (head-out tag (car e))
                   (cons (renamed-ref (cadr e)) (xpand* (cddr e))))
             (cons (head-out tag (car e)) (xpand* (cdr e)))))
        ((when)
         (xpand (list (generated-head 'if) (cadr e)
                      (cons (generated-head 'begin) (cddr e))
                      (list (generated-head 'begin)))))
        ((unless)
         (xpand (list (generated-head 'if) (cadr e)
                      (list (generated-head 'begin))
                      (cons (generated-head 'begin) (cddr e)))))
        ((%target-case)
         ;; (%target-case (js form...) (wasm form...)): the branch
         ;; matching the compiling backend splices as a begin, the
         ;; others never expand -- so a branch may use primitives the
         ;; other backend does not know
         (let pick ((cs (cdr e)))
           (cond
            ((null? cs) (xpand (list (generated-head 'begin))))
            ((eq? (resolve-tag (car (car cs))) *target*)
             (xpand (cons (generated-head 'begin) (cdr (car cs)))))
            (else (pick (cdr cs))))))
        ((cond) (xpand-cond (cdr e)))
        ((%guard-select) (xpand-guard-select (cdr e)))
        ;; A let* body is an R6RS <body>: it may open with definitions,
        ;; and they bind recursively, as a let's do.  The innermost level
        ;; is therefore a let with no bindings, not a begin: a begin in
        ;; expression position collects no definitions, so a define in
        ;; the body was reported unbound.  The outer levels stay one
        ;; binding each, which is what keeps let*'s sequential scope.
        ;;
        ;; Every let and let* here is the compiler's, not the program's,
        ;; so each carries a generated head: a program that excludes let
        ;; and defines a let macro of its own, or binds let locally, does
        ;; not capture a let it never wrote.
        ((let*)
         (let ((bs (cadr e)))
           (if (null? bs)
               (xpand (cons* (generated-head 'let) '() (cddr e)))
               (xpand (list (generated-head 'let) (list (car bs))
                            (cons* (generated-head 'let*) (cdr bs)
                                   (cddr e)))))))
        ((let)
         (if (symbol? (cadr e))
             ;; a named let whose name only ever recurs as a
             ;; correct-arity tail call lowers to %loop -- a wasm
             ;; loop block, no closure, no call per iteration.
             ;; Anything else keeps the letrec spelling.  The name and
             ;; the parameters are emitted as bound, which is what
             ;; loop-ok? and the %loop it builds read.
             (let* ((bs (caddr e))
                    (xinits (map-in-order (lambda (b) (xpand (cadr b)))
                                          bs))
                    (rn (fresh-renames (cons (cadr e) (map car bs))))
                    (name (cdr (car rn)))
                    (params (map cdr (cdr rn)))
                    (xbody (xpand-body* (cdddr e) rn)))
               (if (and (> *opt-level* 0)
                        (loop-ok? name (length params) params xbody))
                   `(%loop ,name ,params ,xinits . ,xbody)
                   `((let ((,name (begin)))
                       (set! ,name (lambda ,params . ,xbody))
                       ,name)
                     . ,xinits)))
             (let* ((xbs (map (lambda (b) (list (car b) (xpand (cadr b))))
                              (cadr e)))
                    (rn (fresh-renames (map car (cadr e)))))
               `(let ,(map (lambda (b r) (cons (cdr r) (cdr b))) xbs rn)
                  . ,(xpand-body* (cddr e) rn)))))
        ;; The body follows the assignments that initialise the bindings,
        ;; so it is wrapped in a let of its own: placed straight after
        ;; the set!s, its definitions came after expressions and were not
        ;; collected as the body's definitions.  Both lets, the set!s and
        ;; the (begin) placeholders are the compiler's, with generated
        ;; heads, so no let macro of the program's takes either let.
        ((letrec letrec*)
         (let ((bs (cadr e)))
           (xpand
            (cons* (generated-head 'let)
                   (map (lambda (b)
                          (list (car b) (list (generated-head 'begin))))
                        bs)
                   (append
                    (map (lambda (b)
                           (list (generated-head 'set!) (car b) (cadr b)))
                         bs)
                    (list (cons* (generated-head 'let) '() (cddr e))))))))
        ((do)
         (let ((bs (cadr e)) (tc (caddr e)) (cmds (cdddr e))
               (loop (gensym "loop")))
           (xpand
            (list (generated-head 'let) loop
                  (map (lambda (b) (list (car b) (cadr b))) bs)
                  (list (generated-head 'if) (car tc)
                        (cons (generated-head 'begin)
                              (if (null? (cdr tc))
                                  (list (list (generated-head 'begin)))
                                  (cdr tc)))
                        (cons (generated-head 'begin)
                              (append
                               cmds
                               (list
                                (cons loop
                                      (map (lambda (b)
                                             (if (pair? (cddr b))
                                                 (caddr b)
                                                 (car b)))
                                           bs))))))))))
        ((quasiquote) (xpand-qq (cadr e) 0))
        ((define-record-type) (xpand-record e))
        ((define-condition-type) (xpand-condition-type e))
        ((record-type-descriptor) (xpand-record-type-descriptor e))
        ((import)
         ;; Resolved by the driver, but the CLAUSE is read here, from
         ;; the program's own text.  An inline library's (import (a))
         ;; sits inside the (begin ...) that defines the library, so it
         ;; is not a top-level form and no driver ever marked it; read
         ;; at program level it reaches the importing scope's map
         ;; exactly as a top-level one does.  That this arm already
         ;; worked for the unmarked case is why the marker could go.
         (when *program-form?*
           (set! *program-clause?* #t)
           (set! *import-specs* (append *import-specs* (cdr e))))
         ;; No binding is emitted for a rename or a prefix any more.
         ;; An alias is a definition in a FLAT namespace, so "the
         ;; importer's binding" had no scope to live in: two scopes
         ;; importing one library emitted it twice, and a prefix
         ;; emitted one per export whether used or not -- which is why
         ;; `apply', having no value to bind, had to be excluded by
         ;; name.  A reference is resolved to its origin's key instead,
         ;; in the one pass that knows what a reference means.
         '(begin))
        ((export) e)                   ; top-level export declaration
        ((library)
         ;; (library (name ...) (export ...) (import ...) body ...)
         ;; libraries splice their definitions positionally: the
         ;; header export list is advisory (dead code elimination
         ;; prunes what goes unused), the driver has already inlined
         ;; the imports, and a mid-body (export ...) survives as a
         ;; top-level export declaration.
         ;;
         ;; The scope closes here, on the expanded body, because this
         ;; is the last point at which the library's own names are
         ;; separable from the top level it splices into
         (let ((saved *program-form?*)
               (saved-table *expand-table*)
               (saved-scope *expanding-scope*))
           ;; a library's definitions answer to the library's own
           ;; clause, not to the program's -- and so does its EXPANSION,
           ;; so the table moves with the flag
           (set! *program-form?* #f)
           (set! *expanding-scope* (strip-marks (cadr e)))
           (set! *expand-table*
                 (build-expand-table
                  (if (pair? (cadddr e)) (cdr (cadddr e)) '())))
           (let ((out (close-library-scope (strip-marks (cadr e))
                                           (cadddr e)
                                           (xpand* (cdr (cdddr e))))))
             (set! *program-form?* saved)
             (set! *expand-table* saved-table)
             (set! *expanding-scope* saved-scope)
             out)))
        ((case)
         ;; (case E ((d ...) body ...) ... (else body ...))
         (let ((t (gensym "t")))
           (xpand
            (list (generated-head 'let) (list (list t (cadr e)))
                  (build-case t (cddr e))))))
        ;; every other form keeps its shape: the head (the plain tag for a
        ;; generated head or an alias) and its operands expanded
        (else (cons (head-out tag (car e)) (xpand* (cdr e))))))

;; ---- definitions ----------------------------------------------------
;;
;; A procedure header is never expanded as a form: its formals are
;; binders over the body, and the body is a body.  The definition keeps
;; its shape -- the later passes tell (define (f x) ...) from
;; (define f (lambda ...)).
;;
;; At the top level or in a library the name is neither registered nor
;; renamed.  In a body, a direct definition was registered when the
;; body began and is emitted under its bound name.  Any other define in
;; a body is LATE -- a macro produced it, or it sits inside a begin --
;; and binds from here to the end of the body, its right-hand side
;; included, but is not renamed: uses before it were already emitted
;; under its spelling.  So if its spelling is one the later passes
;; dispatch on, a later call of it is refused (xpand-core).
(define (xpand-define e)
  (let* ((target (cadr e))
         (name (if (pair? target) (car target) target))
         (name-out (define-name! name)))
    (if (pair? target)
        (let ((rn (fresh-renames (binder-names (cdr target)))))
          (cons* 'define
                 (cons name-out (rename-formals (cdr target) rn))
                 (xpand-body* (cddr e) rn)))
        (cons* 'define name-out (xpand* (cddr e))))))

;; Spellings a top-level or library definition cannot make its own:
;; the forms the expander dispatches on by name, the auxiliaries it
;; recognises by spelling, apply (which the later passes take as the
;; form whatever is defined), and the prelude's macros of (rnrs).  Such
;; a definition is refused where it is written when the import table
;; does not have the name -- excluded, or never imported -- because a
;; use of the spelling would still mean the form and the definition
;; would be silently ignored.  (While the table has the name, the
;; import rule refuses the definition, as before.)  Names a top-level
;; definition does take over are not here: call/cc,
;; call-with-current-continuation, parameterize, export, syntax-rules,
;; syntax-case, with-syntax, syntax, list, cons, vector, and
;; define-syntax, which a program may define as its own macro.
(define $undefinable-at-top-level
  '(quote quasiquote unquote unquote-splicing if let let* letrec letrec*
    lambda begin set! define do case cond and or not when unless else =>
    define-record-type import library apply assert guard let-values
    let*-values endianness case-lambda define-enumeration
    record-type-descriptor define-condition-type))

;; set while the prelude is expanded, which has no clause and defines
;; what it likes
(define *expanding-prelude?* #f)

(define (define-name! name)
  (cond
   ((not *body-binders*)
    (when (and (not *expanding-prelude?*)
               (memq (unmark name) $undefinable-at-top-level)
               (not (expand-entry (unmark name))))
      (errorf 'goeteia
              (string-append "this names a core form, which a program cannot"
                             " yet define for itself; choose another name:")
              (unmark name)))
    name)
   ((memq name *body-binders*) (renamed-ref name))
   ;; A late definition of an identifier an enclosing binder renamed:
   ;; the references before it were emitted under the outer binder's
   ;; fresh name, and this one is not renamed, so the two cannot be told
   ;; apart afterwards.  Refused, as a call of a late core-form name is.
   ((not (eq? (renamed-ref name) name))
    (errorf 'goeteia
            (string-append
             (symbol->string (unmark name))
             " names a core form and is defined in this body by a"
             " macro or inside a begin, under a local binding of the"
             " same name; this is not supported"
             " -- write the definition directly in the body:")
            (unmark name)))
   (else
    (set! *expand-bound* (cons name *expand-bound*))
    (when (memq (unmark name) $dispatched-spellings)
      (set! *late-dispatched* (cons name *late-dispatched*)))
    name)))
;; (define-record-type <spec> (fields <field> ...)) with
;; <spec> = name | (name constructor predicate) and
;; <field> = name | (immutable name [acc]) | (mutable name [acc [mut]]).
;; Records are structs with an identity slot: the rtd is a record of
;; its own (see the prelude's $rtd-rtd), the predicate is a subtype
;; test plus rtd comparison.
(define (sym-cat parts)
  (string->symbol
   (fold-left string-append ""
              (map (lambda (x)
                     (if (symbol? x) (symbol->string (unmark x)) x))
                   parts))))

;; ---- record types: the scope being expanded, and the registry -----
;;
;; The scope whose forms are being expanded: the prelude (named, since
;; its forms record no scope), a library by its name, or the program.
;; Expansion is sequential -- the prelude, then the program's forms in
;; order, each library's body wholly inside the library arm -- and a
;; macro's output is expanded in the scope that used the macro, so one
;; variable, saved and restored by the library arm, is enough.
(define *expanding-scope* 'the-program)

;; One entry per record definition expanded so far, under the IDENTITY
;; of its record name -- the scope that defines it and the name -- not
;; its spelling: until canonicalise-prelude a library's exported point
;; and a program's own point are one spelling.  The scope is kept as
;; the defining scope introduced tokens take (a library's name, the
;; program's, the prelude's); the key compares it the way an import's
;; identity names a library, as its printed string.
(define *record-types* '())

;; What the registry knows of one definition.  A TYPE may be several
;; definitions -- the ones that share a uid -- so the type's own facts
;; (its descriptor globals, and whether it is open) live in a kind the
;; definitions share, while each definition keeps its own descriptor
;; global and, with a protocol, its own constructor descriptor.
(define-record-type (record-entry make-record-entry record-entry?)
  (fields (immutable key record-entry-key)
          (immutable scope record-entry-scope)
          (immutable rtd record-entry-rtd)
          (immutable total record-entry-total)
          (immutable parent record-entry-parent)
          (immutable sealed? record-entry-sealed?)
          (immutable opaque? record-entry-opaque?)
          (immutable uid record-entry-uid)
          (immutable cd record-entry-cd)
          (immutable fields record-entry-fields)
          (immutable kind record-entry-kind)))

;; A type's descriptor globals, one per definition, and whether some
;; definition names the type, or a descendant of it, as a parent.  An
;; open type's predicates walk the parent fields; a closed one's compare
;; slot 0 alone, which is today's code byte for byte.
(define-record-type (record-kind make-record-kind record-kind?)
  (fields (mutable globals record-kind-globals record-kind-globals-set!)
          (mutable open? record-kind-open? record-kind-open-set!)))

;; The descriptor globals of every open type, read by the back ends
;; after all expansion: a definition a macro produced counts, which a
;; scan before expansion would miss.
(define *open-rtds* '())

;; the rtd operand of a (%record? x rtd) is the global of an open type
(define (open-rtd-operand? args)
  (and (pair? args) (pair? (cdr args)) (symbol? (cadr args))
       (memq (unmark (cadr args)) *open-rtds*)
       #t))

;; The field counts that form the wasm struct chain (section 4 of the
;; records design): the totals of the record types that have a parent
;; or a child and whose descriptor survived dead-code removal, in
;; increasing order, 0 left out: a record with no fields is the base,
;; which every chain already starts from.  One chain per module: the
;; engine allows 63 supertypes and the base has none, so 63 distinct
;; non-zero counts is the limit.  The JS target's records are arrays and need none of this.
(define *rec-chain* '())

(define (record-chain-totals forms)
  (let ((live (make-eq-hashtable)))
    (for-each (lambda (f)
                (when (define-form? f)
                  (hashtable-set! live (unmark (def-name f)) #t)))
              forms)
    (let ((chain (sort-by self-id
                          (fold-left
                           (lambda (acc e)
                             (if (and (or (record-entry-parent e)
                                          (record-kind-open?
                                           (record-entry-kind e)))
                                      (hashtable-contains? live
                                                           (record-entry-rtd e))
                                      (> (record-entry-total e) 0)
                                      (not (memv (record-entry-total e) acc)))
                                 (cons (record-entry-total e) acc)
                                 acc))
                           '()
                           *record-types*))))
      (when (> (length chain) 63)
        (errorf 'goeteia
                (string-append "more than 63 distinct field counts among the"
                               " record types that have a parent or a child;"
                               " the engine allows 63 supertypes (wasm):")
                (length chain)))
      chain)))

;; uid -> the first definition that gave it
(define *record-uids* '())

;; makes the uid of a bare (nongenerative): from a counter, so that a
;; build is reproducible
(define *record-uid-counter* 0)

(define (open-record-kind! k)
  (unless (record-kind-open? k)
    (record-kind-open-set! k #t)
    (set! *open-rtds* (append (record-kind-globals k) *open-rtds*))))

(define (join-record-kind! k rtd)
  (record-kind-globals-set! k (cons rtd (record-kind-globals k)))
  (when (record-kind-open? k)
    (set! *open-rtds* (cons rtd *open-rtds*))))

;; a definition that names a parent opens that parent and every
;; ancestor of it
(define (open-record-lineage! e)
  (when e
    (open-record-kind! (record-entry-kind e))
    (open-record-lineage! (record-entry-parent e))))

(define (record-scope-key scope)
  (cond
   ((pair? scope) (lib-name-string scope))
   ((eq? scope *prelude-scope*) *prelude-scope*)
   (else 'the-program)))

;; an import identity's library, as a key: (rnrs) is the prelude
(define (identity-scope-key lib)
  (if (string=? lib "rnrs") *prelude-scope* lib))

(define (record-entry-at key name)
  (let loop ((es *record-types*))
    (cond
     ((null? es) #f)
     ((equal? (record-entry-key (car es)) (cons key name)) (car es))
     (else (loop (cdr es))))))

;; The record type X names in (parent X) or (record-type-descriptor X),
;; resolved once, here.  A written X is looked up in the scope being
;; expanded: its own definition, else the import entry its clause gives
;; (rename and prefix already resolved).  An X a macro introduced is
;; looked up first as itself, the token with its marks, among the
;; definitions of the scope being expanded: a record type the same
;; application of the macro defined is keyed so.  Then in the scope the
;; macro was written in: its own definition, else what that scope's
;; import clauses give.  Whether an alias variable exists plays no part.
(define (record-type-named x)
  (let ((ic (and (symbol? x) (intro-context x))))
    (or (and (symbol? x)
             (if ic
                 (let ((key (record-scope-key (cdr ic))) (n (car ic)))
                   (or (record-entry-at (record-scope-key *expanding-scope*)
                                        x)
                       (record-entry-at key n)
                       (if (string? key)
                           (let ((o (binding-origin key n)))
                             (record-entry-at (identity-scope-key (car o))
                                              (cdr o)))
                           (record-entry-imported (expand-entry n)))))
                 (or (record-entry-at (record-scope-key *expanding-scope*)
                                      (unmark x))
                     (record-entry-imported (expand-entry x)))))
        (errorf 'goeteia
                "not a record type defined with define-record-type:"
                (strip-marks x)))))

(define (record-entry-imported e)
  (and e
       (let ((id (entry-identity e)))
         (record-entry-at (identity-scope-key (car id)) (cdr id)))))

;; A reference to a registered type's descriptor, or its constructor
;; descriptor, from any scope: a token introduced in the scope that
;; defines it.  Both names are gensyms, so the token is judged where it
;; is bound and no other scope's definition can capture it.
(define (record-entry-rtd-ref entry)
  (introduced-in (record-entry-scope entry) (record-entry-rtd entry)))
(define (record-entry-cd-ref entry)
  (introduced-in (record-entry-scope entry) (record-entry-cd entry)))

;; (record-type-descriptor X)
(define (xpand-record-type-descriptor e)
  (unless (and (pair? (cdr e)) (null? (cddr e)))
    (errorf 'goeteia "record-type-descriptor takes one record name:"
            (strip-marks e)))
  (record-entry-rtd-ref (record-type-named (cadr e))))

;; The clause that carries the record name's WRITTEN spelling when the
;; namespacing of a library's private names has renamed it (ns-record).
;; Its head is this uninterned symbol, which no program can write.
(define $record-written-tag (gensym "written-name"))

(define $record-clause-tags
  '(fields parent protocol sealed opaque nongenerative))

;; The clauses of a definition, as (tag . clause), each checked for its
;; shape.  A clause the compiler does not implement, or one given
;; twice, is refused here by name: these used to be dropped without a
;; word, so a type compiled as one other than the type written.
(define (record-clauses e)
  (let loop ((cs (cddr e)) (acc '()))
    (if (null? cs)
        (reverse acc)
        (let ((c (car cs)))
          (unless (and (list? c) (pair? c) (symbol? (car c)))
            (errorf 'goeteia "define-record-type: not a clause:"
                    (strip-marks c)))
          (let ((tag (if (eq? (car c) $record-written-tag)
                         'written
                         (resolve-tag (car c)))))
            (cond
             ((eq? tag 'parent-rtd)
              (errorf 'goeteia
                      (string-append "define-record-type: the parent-rtd"
                                     " clause needs the procedural record"
                                     " layer, which is not implemented:")
                      (strip-marks c)))
             ((not (or (eq? tag 'written) (memq tag $record-clause-tags)))
              (errorf 'goeteia "define-record-type: unknown clause:"
                      (strip-marks c)))
             ((assq tag acc)
              (errorf 'goeteia "define-record-type: clause given twice:"
                      tag))
             ((and (memq tag '(parent protocol written))
                   (not (= (length c) 2)))
              (errorf 'goeteia "define-record-type: malformed clause:"
                      (strip-marks c)))
             ((and (eq? tag 'parent) (not (symbol? (cadr c))))
              (errorf 'goeteia "define-record-type: malformed clause:"
                      (strip-marks c)))
             ((and (memq tag '(sealed opaque))
                   (not (and (= (length c) 2) (boolean? (cadr c)))))
              (errorf 'goeteia
                      (string-append "define-record-type: sealed and opaque"
                                     " take #t or #f, written as such:")
                      (strip-marks c)))
             ((and (eq? tag 'nongenerative)
                   (not (or (null? (cdr c))
                            (and (= (length c) 2) (symbol? (cadr c))))))
              (errorf 'goeteia "define-record-type: malformed clause:"
                      (strip-marks c)))
             (else (loop (cdr cs) (cons (cons tag c) acc)))))))))

;; n fresh parameter names, for a constructor that takes fields of
;; several levels, whose names may repeat
(define (fresh-field-names n)
  (let loop ((k n) (acc '()))
    (if (= k 0) acc (loop (- k 1) (cons (gensym "f") acc)))))

;; Definitions that share a uid are one type, so they must agree on
;; everything but the protocol: the whole program is in front of the
;; compiler, which can say so before anything runs.
(define (record-uid-agrees! first uid parent sealed? opaque? fields)
  (define (differ what)
    (errorf 'goeteia
            (string-append "define-record-type: two definitions with one"
                           " uid differ in their " what ":")
            uid))
  (unless (eq? (and parent (record-entry-kind parent))
               (and (record-entry-parent first)
                    (record-entry-kind (record-entry-parent first))))
    (differ "parent"))
  (unless (and (eq? sealed? (record-entry-sealed? first))
               (eq? opaque? (record-entry-opaque? first)))
    (differ "sealed or opaque flag"))
  (unless (equal? fields (record-entry-fields first))
    (differ "fields")))

;; (define-condition-type type super make pred (field accessor) ...)
;; (R6RS 7.2): the record type with parent super and immutable fields,
;; make its constructor, and pred and each accessor procedures over the
;; prelude's $condition-is? and $condition-ref.  The record's own
;; predicate and each field's raw accessor are minted (minted-alias,
;; below), so nothing a program writes can name them.  It is a core form and not a prelude
;; macro because a top-level definition a macro of another scope
;; introduces does not reach a program here: the prelude's would be one
;; name for every use, a library's is unbound.
(define (condition-type-parts e)
  (unless (and (list? e) (>= (length e) 5)
               (symbol? (list-ref e 1)) (symbol? (list-ref e 2))
               (symbol? (list-ref e 3)) (symbol? (list-ref e 4)))
    (errorf 'goeteia
            (string-append "define-condition-type: expected (define-condition-type"
                           " type supertype constructor predicate"
                           " (field accessor) ...):")
            (strip-marks e)))
  (let* ((rest (list-tail e 5))
         (tagged (filter (lambda (c)
                           (and (pair? c) (eq? (car c) $record-written-tag)))
                         rest))
         (specs (filter (lambda (c)
                          (not (and (pair? c)
                                    (eq? (car c) $record-written-tag))))
                        rest)))
    (for-each (lambda (s)
                (unless (and (list? s) (= (length s) 2)
                             (symbol? (car s)) (symbol? (cadr s)))
                  (errorf 'goeteia
                          "define-condition-type: a field is (field accessor):"
                          (strip-marks s))))
              specs)
    (cons specs tagged)))

(define (condition-type-bound-names f)
  (if (and (list? f) (>= (length f) 5))
      (append (list (list-ref f 1) (list-ref f 3) (list-ref f 4))
              (fold-left (lambda (acc s)
                           (if (and (list? s) (= (length s) 2))
                               (append acc (list (cadr s)))
                               acc))
                         '()
                         (list-tail f 5)))
      '()))


;; A name the form mints for a binding of its own: a token marked as an
;; alias of $raw- and the public name it serves.  Its binding is its own,
;; and no name a program writes can reach it; where a name is printed or
;; quoted -- the failure path of a record accessor quotes the accessor's
;; name -- it is that spelling.  A gensym's own name must never get
;; there: the compiler hosted on Chez and the self-hosted one print it
;; differently, and a quoted symbol is interned at run time, where it
;; would stand for the program's own symbol of that spelling.  Nor may
;; the spelling be the public name itself: where a program redefines an
;; export, the prelude's definition of it is renamed by its spelling, and
;; an alias spelled the same would be renamed with it.
(define (minted-alias s)
  (let ((f (gensym "raw")))
    (set! *marks* (cons (cons f (sym-cat (list "$raw-" (unmark s))))
                        *marks*))
    f))

(define (xpand-condition-type e)
  (let* ((parts (condition-type-parts e))
         (specs (car parts))
         (type (list-ref e 1))
         (raws (map (lambda (s) (minted-alias (cadr s))) specs))
         (x (gensym "x")))
    (xpand
     `(,(generated-head 'begin)
       (,(generated-head 'define-record-type)
        (,type ,(list-ref e 3) ,(minted-alias (list-ref e 4)))
        (parent ,(list-ref e 2))
        (fields ,@(map (lambda (s r) (list 'immutable (car s) r)) specs raws))
        ,@(cdr parts))
       (,(generated-head 'define) (,(list-ref e 4) ,x)
        (,(compiler-introduced '$condition-is?) ,x ,type))
       ,@(map (lambda (s r)
                `(,(generated-head 'define) (,(cadr s) ,x)
                  (,(compiler-introduced '$condition-ref) ,x ,type ,r
                   (,(generated-head 'quote) ,(cadr s)))))
              specs raws)))))

;; (define-record-type <spec> <clause> ...) with <spec> = name | (name
;; constructor predicate), the clauses fields, parent, protocol,
;; sealed, opaque and nongenerative, and <field> = name | (immutable
;; name [acc]) | (mutable name [acc [mut]]).
;;
;; An instance is one flat struct: slot 0 its descriptor, then the
;; ancestors' fields, then its own, so field i of a type is slot
;; total(parent) + i + 1 and an ancestor's accessor reads a
;; descendant's instance where it reads its own.
(define (xpand-record e)
  (let* ((spec (cadr e))
         (name (if (pair? spec) (car spec) spec))
         (ctor (if (pair? spec) (cadr spec) (sym-cat (list "make-" name))))
         (pred (if (pair? spec) (caddr spec) (sym-cat (list name "?"))))
         (clauses (record-clauses e))
         (clause (lambda (tag)
                   (let ((c (assq tag clauses))) (and c (cdr c)))))
         ;; the spelling the program wrote, which the printer shows
         (written (let ((c (clause 'written)))
                    (unmark (if c (cadr c) name))))
         (fspecs (let ((c (clause 'fields))) (if c (cdr c) '())))
         ;; each field -> (name mutable? accessor mutator)
         (fields (map (lambda (fs) (parse-field fs name)) fspecs))
         (field-shape (map (lambda (f) (cons (unmark (car f)) (cadr f)))
                           fields))
         (nf (length fields))
         (rtd (gensym "rtd"))
         (fnames (map car fields))
         (parent (let ((c (clause 'parent)))
                   (and c (record-type-named (cadr c)))))
         ;; the parent's fields come first
         (m (if parent (record-entry-total parent) 0))
         (total (+ m nf))
         ;; a literal (protocol #f) is no protocol clause
         (proto (let ((c (clause 'protocol)))
                  (and c (not (eq? (cadr c) #f)) (cadr c))))
         ;; the prelude's types that (rnrs) does not export are sealed
         ;; and opaque without a clause: record? is #f for a hashtable
         (own? (and *expanding-prelude?*
                    (not (memq (unmark name) $rnrs-exports))))
         (sealed? (or own? (let ((c (clause 'sealed))) (and c (cadr c)))))
         ;; opaque is the effective value: a child of an opaque type is
         ;; opaque
         (opaque? (or own?
                      (let ((c (clause 'opaque))) (and c (cadr c)))
                      (and parent (record-entry-opaque? parent))))
         (uid (let ((c (clause 'nongenerative)))
                (and c
                     (if (pair? (cdr c))
                         (unmark (cadr c))
                         (begin
                           (set! *record-uid-counter*
                                 (+ *record-uid-counter* 1))
                           (sym-cat (list "goeteia-rtd-" written "-"
                                          (number->string
                                           *record-uid-counter*))))))))
         (flags (+ (if sealed? 1 0) (if opaque? 2 0) (if uid 4 0)))
         (cd (and proto (gensym "cd")))
         (first (and uid (let ((u (assq uid *record-uids*)))
                           (and u (cdr u)))))
         (kind (if first
                   (record-entry-kind first)
                   (make-record-kind '() #f))))
    (let loop ((fs field-shape))
      (when (pair? fs)
        (when (assq (car (car fs)) (cdr fs))
          (errorf 'goeteia "define-record-type: two fields have one name:"
                  (car (car fs))))
        (loop (cdr fs))))
    (when (and parent (record-entry-sealed? parent))
      (errorf 'goeteia
              "define-record-type: a sealed record type cannot be a parent:"
              (strip-marks (cadr (clause 'parent)))))
    ;; R6RS 6.2: with a parent clause and no protocol clause, the parent
    ;; must not have a protocol clause itself
    (when (and parent (record-entry-cd parent) (not proto))
      (errorf 'goeteia
              (string-append "define-record-type: the parent has a protocol,"
                             " so this definition needs a protocol clause"
                             " (R6RS 6.2):")
              written))
    (when first
      (record-uid-agrees! first uid parent sealed? opaque? field-shape))
    (let ((entry (make-record-entry
                  (cons (record-scope-key *expanding-scope*)
                        (if (intro-context name) name (unmark name)))
                  *expanding-scope* rtd total parent sealed? opaque? uid cd
                  field-shape kind)))
      (set! *record-types* (cons entry *record-types*))
      (unless first
        (when uid
          (set! *record-uids* (cons (cons uid entry) *record-uids*))))
      (join-record-kind! kind rtd)
      (open-record-lineage! parent))
    (cons 'begin
          (map xpand
               ;; The descriptor is a record of four fields, its slot 0
               ;; the prelude's descriptor of descriptors: name, parent,
               ;; flags, uid.  It and the definitions, tests and quotes
               ;; are the compiler's own, so they carry generated heads
               ;; and introduced references: a program that defines its
               ;; own error does not have it called by a record accessor.
               ;; A nongenerative descriptor comes from the prelude's
               ;; table by uid, so every definition of the type receives
               ;; the one object.
               (cons `(,(generated-head 'define) ,rtd
                       ,(if uid
                            `(,(compiler-introduced '$nongenerative-rtd)
                              (,(generated-head 'quote) ,uid)
                              (,(generated-head 'quote) ,written)
                              ,(if parent (record-entry-rtd-ref parent) #f)
                              ,flags)
                            `(%record ,(compiler-introduced '$rtd-rtd)
                                      (,(generated-head 'quote) ,written)
                                      ,(if parent
                                           (record-entry-rtd-ref parent)
                                           #f)
                                      ,flags
                                      #f)))
                     (append
                      ;; the record name is a variable whose value is the
                      ;; descriptor: a pure initialiser, so a program that
                      ;; never names it drops it.  The prelude binds only
                      ;; the names (rnrs) exports.
                      (if own?
                          '()
                          (list `(,(generated-head 'define) ,name ,rtd)))
                      ;; with a protocol the constructor is built once,
                      ;; here, by the prelude over constructor descriptors;
                      ;; finish allocates from a list it has counted
                      (if proto
                          (let ((as (fresh-field-names total)))
                            (list
                             `(,(generated-head 'define) ,cd
                               (,(compiler-introduced '$make-cd)
                                ,(if (and parent (record-entry-cd parent))
                                     (record-entry-cd-ref parent)
                                     #f)
                                ,proto
                                ,nf
                                ;; #f marks a root: a parent of total
                                ;; 0 still takes the child's shape
                                ,(and parent m)))
                             `(,(generated-head 'define) ,ctor
                               (,(compiler-introduced '$cd-constructor)
                                ,cd
                                ,total
                                (,(generated-head 'lambda) ,as
                                 (%record ,rtd . ,as))))))
                          ;; the constructor takes every field, the
                          ;; ancestors' first
                          (let ((as (if parent
                                        (fresh-field-names total)
                                        fnames)))
                            (list `(,(generated-head 'define) (,ctor . ,as)
                                    (%record ,rtd . ,as)))))
                      (cons `(,(generated-head 'define) (,pred x)
                              (%record? x ,rtd))
                            (let accs ((fs fields) (i m))
                              (if (null? fs)
                                  '()
                                  (let ((f (car fs)))
                                    (cons
                                     ;; The rtd is checked here and not
                                     ;; inside %record-ref: the primitive
                                     ;; casts to the struct type for a field
                                     ;; COUNT, so two records with the same
                                     ;; number of fields pass its cast and it
                                     ;; hands back a field of a stranger -- a
                                     ;; plausible number rather than a
                                     ;; failure.  The predicate already knows
                                     ;; the identity; this makes the accessor
                                     ;; ask it too, so the two can no longer
                                     ;; disagree about what a record of this
                                     ;; type is.
                                     ;;
                                     ;; SIZE: inlinable-body? admits this body
                                     ;; and rejects the mutator's below --
                                     ;; $inline-cap is 16 pairs and the two
                                     ;; land on opposite sides of it.  Nobody
                                     ;; chose that; it fell out of the mutator
                                     ;; carrying one more argument.  Measured,
                                     ;; the difference is not worth
                                     ;; recovering: hoisting the error call
                                     ;; into a helper puts the mutator back
                                     ;; under the cap and buys at most 13% of
                                     ;; the check's cost, with the run ranges
                                     ;; overlapping.  It is written down
                                     ;; because the next edit that lengthens
                                     ;; either body crosses the same line
                                     ;; silently.
                                     `(,(generated-head 'define)
                                       (,(caddr f) r)
                                       (,(generated-head 'if)
                                        (%record? r ,rtd)
                                        (%record-ref r ,total ,i)
                                        (,(compiler-introduced 'assertion-violation)
                                         (,(generated-head 'quote)
                                          ,(unmark (caddr f)))
                                         "not a record of this type"
                                         r)))
                                     (append
                                      (if (cadr f)
                                          (list
                                           ;; The check precedes the write,
                                           ;; so a refused mutation leaves
                                           ;; the object exactly as it was.
                                           ;;
                                           ;; This body is over $inline-cap
                                           ;; and the accessor's is under it
                                           ;; -- see the note there before
                                           ;; making either one longer.
                                           `(,(generated-head 'define)
                                             (,(cadddr f) r v)
                                             (,(generated-head 'if)
                                              (%record? r ,rtd)
                                              (%record-set! r ,total ,i v)
                                              (,(compiler-introduced 'assertion-violation)
                                               (,(generated-head 'quote)
                                                ,(unmark (cadddr f)))
                                               "not a record of this type"
                                               r))))
                                          '())
                                      (accs (cdr fs) (+ i 1))))))))))))))
(define (parse-field fs rec-name)
  (cond
   ((symbol? fs)
    (list fs #f (sym-cat (list rec-name "-" fs)) #f))
   ((eq? (resolve-tag (car fs)) 'immutable)
    (let ((f (cadr fs)))
      (list f #f
            (if (pair? (cddr fs))
                (caddr fs)
                (sym-cat (list rec-name "-" f)))
            #f)))
   ((eq? (resolve-tag (car fs)) 'mutable)
    (let ((f (cadr fs)))
      (list f #t
            (if (pair? (cddr fs))
                (caddr fs)
                (sym-cat (list rec-name "-" f)))
            (if (and (pair? (cddr fs)) (pair? (cdddr fs)))
                (cadddr fs)
                (sym-cat (list rec-name "-" f "-set!"))))))
   (else (errorf 'goeteia "bad field spec:" fs))))

;; case compiles to eq? chains; fixnums, characters, symbols and
;; booleans are all eq-comparable in goeteia
;; A datum for which eq? is exact, so case can compare with the
;; intrinsic and stay inline.  Anything else -- a flonum, a bignum, a
;; string, a list -- needs eqv?, which is a prelude procedure and so a
;; real call at every clause.  R6RS specifies eqv? for case; deciding
;; per clause keeps the answer right while leaving the common clause
;; (symbols, small integers) as cheap as the eq? it used to compile to.
;; Compiling every clause through eqv? instead cost 8 KB of snapshot.
(define (eq-exact-datum? d)
  (or (symbol? d)
      (boolean? d)
      (char? d)
      (null? d)
      (and (integer? d) (exact? d) (fits-fixnum? d))))

(define (build-case t clauses)
  (if (null? clauses)
      (list (generated-head 'begin))
      (let ((c (car clauses)))
        (if (auxiliary? (car c) 'else)
            (cons (generated-head 'begin) (cdr c))
            ;; the comparison is an intrinsic or an introduced identifier,
            ;; and the tests, quotes and sequences carry generated heads,
            ;; so no spelling here is one the program can capture
            (let ((cmp (if (all-true? eq-exact-datum? (car c))
                           (intrinsic-for 'eq?)
                           (compiler-introduced 'eqv?))))
              (list (generated-head 'if)
                    (cons (generated-head 'or)
                          (map (lambda (d)
                                 (list cmp t (list (generated-head 'quote) d)))
                               (car c)))
                    (cons (generated-head 'begin) (cdr c))
                    (build-case t (cdr clauses))))))))

;; An auxiliary keyword (else, =>) is one only where no local binding
;; of its spelling is in scope: (let ((else #f)) (cond (else 1) ...))
;; tests the variable.
(define (auxiliary? x name)
  (and (symbol? x)
       (not (lexically-bound? x))
       (eq? (resolve-tag x) name)))
;; quasiquote, with unquote-splicing via append
;; The quasiquote rule, written once.  Both the expander that emits code
;; (xpand-qq) and the interpreter that builds values inside a transformer
;; (meta-qq) are this one walker instantiated with different construction
;; operations, so an addition to the rule cannot reach one half and miss
;; the other.  They had already drifted that way: meta-qq never gained a
;; splicing branch, and neither side handled vectors at all.
;;
;; OPS is (active pair append vector literal).  The emitting instantiation
;; builds forms with compiler-introduced heads; the interpreting one calls
;; the real procedures, where ACTIVE really evaluates.  Every active datum
;; is therefore handed to ACTIVE exactly once, and operands are made
;; active before the rest of the sequence is walked.
(define (qq-active ops) (list-ref ops 0))
(define (qq-pair ops) (list-ref ops 1))
(define (qq-append ops) (list-ref ops 2))
(define (qq-vector ops) (list-ref ops 3))
(define (qq-literal ops) (list-ref ops 4))
;; whether an identifier is bound where the template is, so that
;; unquote, unquote-splicing and quasiquote spelled by it are list
;; structure and not the auxiliary keywords
(define (qq-bound? ops) (list-ref ops 5))
(define (qq-tag x ops)
  (if (and (symbol? x) ((qq-bound? ops) x)) #f (resolve-tag x)))

;; DATUM-OK? says whether the datum forms may be recognised at T itself.
;; A list's spine can end in a dotted (unquote e), so they are recognised
;; all along it; a vector's elements are a pure sequence, so #(unquote x)
;; is a two-element vector and not an unquote at all, and #(a unquote b)
;; keeps its symbol instead of becoming a dotted tail.  Conflating those
;; two positions is what made an earlier attempt at vectors unsound: it
;; reached the vector's elements through the datum walker, which reads a
;; leading unquote as the whole template.
(define (qq-walk t level datum-ok? ops)
  (if (not (pair? t))
      (if (vector? t)
          ((qq-vector ops) (qq-walk (vector->list t) level #f ops))
          ((qq-literal ops) t))
      (let ((tag (qq-tag (car t) ops))
            (head-tag (and (pair? (car t)) (qq-tag (caar t) ops))))
        (cond
         ((and datum-ok? (eq? tag 'unquote) (= level 0)
               (pair? (cdr t)) (null? (cddr t)))
          ((qq-active ops) (cadr t)))
         ((and datum-ok? (eq? tag 'unquote) (> level 0))
          ((qq-pair ops) ((qq-literal ops) 'unquote)
                         (qq-walk (cdr t) (- level 1) #t ops)))
         ((and datum-ok? (eq? tag 'unquote-splicing) (> level 0))
          ((qq-pair ops) ((qq-literal ops) 'unquote-splicing)
                         (qq-walk (cdr t) (- level 1) #t ops)))
         ((and datum-ok? (eq? tag 'quasiquote)
               (pair? (cdr t)) (null? (cddr t)))
          ((qq-pair ops) ((qq-literal ops) 'quasiquote)
                         (qq-walk (cdr t) (+ level 1) #t ops)))
         ((and (= level 0) (eq? head-tag 'unquote-splicing))
          (qq-splice (cdar t) (qq-append ops) ops
                     (lambda () (qq-walk (cdr t) level datum-ok? ops))))
         ((and (= level 0) (eq? head-tag 'unquote))
          (qq-splice (cdar t) (qq-pair ops) ops
                     (lambda () (qq-walk (cdr t) level datum-ok? ops))))
         (else
          (let ((head (qq-walk (car t) level #t ops)))
            ((qq-pair ops) head
                           (qq-walk (cdr t) level datum-ok? ops))))))))

;; Put an element-position (unquote e ...) or (unquote-splicing e ...) in
;; front of the rest of the sequence.  Zero operands contribute nothing
;; and many contribute one each, for both lists and vectors.
(define (qq-splice operands combine ops rest-thunk)
  (qq-fold-onto (qq-actives operands ops) combine rest-thunk))

;; Left to right, and each operand exactly once.  This is spelled out
;; rather than left to MAP because in the interpreting instantiation
;; these calls are the evaluation itself, and MAP's order is unspecified.
(define (qq-actives operands ops)
  (if (null? operands)
      '()
      (let ((v ((qq-active ops) (car operands))))
        (cons v (qq-actives (cdr operands) ops)))))

(define (qq-fold-onto vals combine rest-thunk)
  (if (null? vals)
      (rest-thunk)
      (let ((rest (qq-fold-onto (cdr vals) combine rest-thunk)))
        (combine (car vals) rest))))

(define (xpand-qq t level)
  (qq-walk t level #t
           (list (lambda (e) (xpand e))
                 (lambda (a b) (list (compiler-introduced 'cons) a b))
                 (lambda (a b) (list (compiler-introduced 'append) a b))
                 (lambda (ls) (list (compiler-introduced 'list->vector) ls))
                 (lambda (d) (list 'quote d))
                 lexically-bound?)))
(define (xpand* es)
  ;; first to last, iterating: a list of 20,000 forms is one level
  (let loop ((es es) (acc '()))
    (if (pair? es)
        (loop (cdr es) (cons (xpand (car es)) acc))
        (append-reverse acc es))))
(define (xpand-cond clauses)
  (if (null? clauses)
      '(begin)
      (let ((c (car clauses)))
        (cond
         ((auxiliary? (car c) 'else)
          (xpand (cons (generated-head 'begin) (cdr c))))
         ((null? (cdr c))
          (let ((t (gensym "t")))
            `(let ((,t ,(xpand (car c))))
               (if ,t ,t ,(xpand-cond (cdr clauses))))))
         ((and (pair? (cdr c)) (auxiliary? (cadr c) '=>))
          (let ((t (gensym "t")))
            `(let ((,t ,(xpand (car c))))
               (if ,t (,(xpand (caddr c)) ,t)
                   ,(xpand-cond (cdr clauses))))))
         (else `(if ,(xpand (car c))
                    ,(xpand (cons (generated-head 'begin) (cdr c)))
                    ,(xpand-cond (cdr clauses))))))))

;; (%guard-select clause ...), which the prelude's guard emits inside its
;; handler: the clauses read exactly as cond reads them -- else and =>
;; are recognised as cond recognises them, not where a local binding
;; shadows them -- but what a clause answers is a thunk of its body, or
;; of its receiver applied to the test's value, or of that value, and #f
;; when no test holds.  The tests run here; a body runs only when the
;; guard calls the thunk, after it has escaped.
(define (xpand-guard-select clauses)
  (if (null? clauses)
      #f
      (let ((c (car clauses)))
        (cond
         ((auxiliary? (car c) 'else)
          `(lambda () ,(xpand (cons (generated-head 'begin) (cdr c)))))
         ((null? (cdr c))
          (let ((t (gensym "t")))
            `(let ((,t ,(xpand (car c))))
               (if ,t (lambda () ,t) ,(xpand-guard-select (cdr clauses))))))
         ((and (pair? (cdr c)) (auxiliary? (cadr c) '=>))
          (let ((t (gensym "t")))
            `(let ((,t ,(xpand (car c))))
               (if ,t
                   (lambda () (,(xpand (caddr c)) ,t))
                   ,(xpand-guard-select (cdr clauses))))))
         (else `(if ,(xpand (car c))
                    (lambda ()
                      ,(xpand (cons (generated-head 'begin) (cdr c))))
                    ,(xpand-guard-select (cdr clauses))))))))

;;;; ------------------------------------------------------------------
;;;; macro transformers
;;;;
;;;; define-syntax accepts syntax-rules or a (lambda (x) ...) using
;;;; syntax-case.  Since the compiled program can't run at compile
;;;; time, transformers execute in a small interpreter over a Scheme
;;;; subset.  Syntax objects are plain s-expressions.

(define mv-closure (list 'mv-closure))  ; unique tag objects
(define mv-prim (list 'mv-prim))
(define mv-pvar (list 'mv-pvar))
(define (mv? tag v) (and (pair? v) (eq? (car v) tag)))
(define (make-pvar level value) (cons mv-pvar (cons level value)))
(define (pvar-level v) (cadr v))
(define (pvar-value v) (cddr v))

(define meta-prims
  '(car cdr caar cadr cdar cddr caddr cdddr cadddr cons list append
    reverse length list-ref list-tail memq member assq assoc
    pair? null? symbol? identifier? string? number? boolean? char?
    procedure? not eq? eqv? equal? zero? + - * quotient remainder
    < > <= >= = max map error gensym string->symbol symbol->string
    string-append string=? string-length substring
    free-identifier=? bound-identifier=?
    syntax->datum datum->syntax generate-temporaries void))
(define (base-meta-env)
  (map (lambda (n) (cons n (cons mv-prim n))) meta-prims))

(define (make-transformer spec)
  (let ((v (meta-eval spec (base-meta-env))))
    (unless (mv? mv-closure v)
      (errorf 'goeteia "transformer is not a procedure:" spec))
    v))
(define (macro-def? f)
  (and (pair? f) (symbol? (car f)) (eq? (unmark (car f)) 'define-syntax)))
(define *collecting-scope* #f)   ; the library collect-macros! is inside

;; A transformer is registered with the scope it was written in, so its
;; introduced identifiers can be resolved there later.  Today
;; registration builds from base-meta-env and application saves and
;; restores only the rename table, which is why the scope had nowhere
;; to live.
;; A macro's defining scope is where it is WRITTEN, not where the
;; expander happens to be when it meets the definition.  It meets it
;; twice: collect-macros! registers a library's macros with that
;; library in force, and expansion reaches the same definition again
;; through expand-spliced with no scope in force -- and the later
;; registration wins the assq.  Keeping the scope the first one
;; recorded is what stops a library's macro from being treated as if
;; the program had written it, which would put the program's own
;; definitions in its scope.
(define (add-macro! f)
  (let* ((name (unmark (cadr f)))
         (prior (assq name *macros*))
         (scope (if (and prior (not *collecting-scope*))
                    (macro-scope (cdr prior))
                    *collecting-scope*)))
    (set! *macros* (cons (cons name
                               (cons (make-transformer (caddr f)) scope))
                         *macros*))))
(define (macro-transformer m) (car m))
(define (macro-scope m) (cdr m))

;; The names a library body defines, so scope-binds? can tell a library
;; that means the primitive from one that binds the name itself.
;; The macros a library body defines, a define-syntax inside a
;; (begin ...) included.  begin splices, so such a macro is a
;; definition of the library exactly as one written directly in the
;; body is; reading only the body's top level left it out of the
;; library's definition list, and the rule that refuses redefining an
;; imported name never saw it.
(define (body-macro-names body)
  (let loop ((fs body) (acc '()))
    (cond
     ((not (pair? fs)) acc)
     ((macro-def? (car fs))
      (loop (cdr fs) (cons (unmark (cadr (car fs))) acc)))
     ((and (pair? (car fs)) (symbol? (car (car fs)))
           (eq? (unmark (car (car fs))) 'begin))
      (loop (cdr fs) (loop (cdr (car fs)) acc)))
     (else (loop (cdr fs) acc)))))

(define (library-defined-names body)
  (let loop ((fs body) (acc '()))
    (cond
     ((not (pair? fs)) acc)
     ((and (pair? (car fs)) (symbol? (car (car fs)))
           (eq? (unmark (car (car fs))) 'define))
      (let ((t (cadr (car fs))))
        (loop (cdr fs)
              (cons (unmark (if (pair? t) (car t) t)) acc))))
     (else (loop (cdr fs) acc)))))

;; The names a library's EXPANDED body defines.  library-defined-names
;; reads the body before expansion, so it cannot see a definition a
;; macro produced or a group a begin spliced; closing the scope needs
;; the identities that actually exist at the library's close.
(define (expanded-defined-names body)
  (let loop ((fs body) (acc '()))
    (cond
     ((not (pair? fs)) acc)
     ((and (pair? (car fs)) (symbol? (car (car fs)))
           (eq? (unmark (car (car fs))) 'begin))
      (loop (cdr fs) (loop (cdr (car fs)) acc)))
     ((and (pair? (car fs)) (symbol? (car (car fs)))
           (eq? (unmark (car (car fs))) 'define))
      (let ((t (cadr (car fs))))
        (loop (cdr fs)
              (cons (unmark (if (pair? t) (car t) t)) acc))))
     (else (loop (cdr fs) acc)))))

;; A written call-position identifier the library neither binds
;; lexically nor defines belongs to the library's imports, not to
;; whatever the user defines later at top level.  This slice protects
;; written car and nothing else, matching the resolver's reach.
;; A written call-position identifier the scope neither binds
;; lexically nor defines belongs to the scope's imports.  The set is
;; every primitive, not a chosen few: a library body calls vector-set!
;; by bare name exactly as the prelude calls car, and any name left out
;; is a name a program can capture.  No name here is also a prelude
;; procedure -- the intersection of `primitives' with the prelude's
;; top-level definitions is empty -- so nothing changes meaning by
;; being lowered.
(define (written-head-visit op bound scope)
  (and (symbol? op)
       (not (memq op bound))
       (not (intro-context op))
       (memq (unmark op) primitives)
       (not (scope-binds? scope (unmark op)))
       (rename-introduced op)))

;; Close a library's scope over its expanded body.
;;
;; Recording each such identifier with rename-introduced gives it the
;; shape an introduced identifier already has -- a fresh token whose
;; lookup name and defining scope are both known -- so the single
;; resolver at lower-intrinsics decides written and introduced heads
;; alike, and one rule lives in one place.
;;
;; Renaming rather than resolving here is deliberate.  An intrinsic
;; record placed during expansion would have to survive every pass
;; between here and the resolver, and a wrong decision made this early
;; could not be taken back; a token the resolver declines still reads
;; as car, because assq-marked walks its origin.
(define (close-scope scope body extra-bound)
  (set! *scope-defines*
        (cons (cons scope (append (expanded-defined-names body) extra-bound))
              (filter (lambda (e) (not (equal? (car e) scope)))
                      *scope-defines*)))
  (let ((saved-renames *renames*)
        (saved-scope *defining-scope*))
    ;; a fresh rename table, for the same reason apply-macro takes one:
    ;; this walk must not share renames with an expansion in progress
    (set! *renames* '())
    (set! *defining-scope* scope)
    (let ((out (map-in-order
                (lambda (f)
                  (walk-heads f '()
                              (lambda (op bnd)
                                (written-head-visit op bnd scope))))
                body)))
      (set! *renames* saved-renames)
      (set! *defining-scope* saved-scope)
      out)))

;; The names a library's import clause brings into its scope: the
;; exports of each library it names.  namespace-library recorded those
;; before expansion, which is the last pass that sees an export clause.
;; (rnrs) contributes nothing here and must not -- the primitives are
;; exactly what this scope wants lowered; a name a SISTER LIBRARY
;; exports is the opposite, a definition the program wrote and this
;; library asked for by name.
;; An import set may be built from another (R6RS 7.1 defines only,
;; except, rename and prefix over an <import set>), so the library is
;; found by unwrapping every level, not one: one level read the inner
;; set of (except (only (rnrs) car) car) as a library name.  What the
;; levels filter or rename is import-spec-bindings' business; this only
;; finds which library the clause draws on.
(define (import-spec-target spec)
  (if (and (pair? spec) (pair? (cdr spec))
           (memq (unmark (car spec)) '(only except rename prefix)))
      (import-spec-target (cadr spec))
      spec))

(define (imported-names import-clause)
  (if (not (pair? import-clause))
      '()
      (let loop ((specs (cdr import-clause)) (acc '()))
        (if (not (pair? specs))
            acc
            (let ((e (assoc (lib-name-string (import-spec-target (car specs)))
                            *lib-exports*)))
              (loop (cdr specs) (if e (append (cdr e) acc) acc)))))))

;; The body is returned under %library-body rather than begin.  Both
;; splice the same way, but the tag survives to expand-spliced, which
;; is where top-level forms are recorded -- and by then the library
;; arm has long since restored the flag that said "not the program's".
;; Without the tag a library's definitions are recorded as the
;; program's own, because at splice time they look exactly like them.
(define (close-library-scope name import-clause body)
  (let ((out (close-scope name body (imported-names import-clause))))
    ;; the library's own clause, its own definitions, its own forms
    (record-judgement-unit!
     (merge-import-bindings (if (pair? import-clause) (cdr import-clause) '()))
     (map (lambda (n) (list n 'define name))
          (append (expanded-defined-names out) (scope-macro-names name)))
     out
     name)
    ;; the tag carries the name so the splice can record which scope
    ;; wrote each form
    (cons (list '%library-body name) out)))

;; The prelude is not a library: no header, no exports, no imports, and
;; its marker is consumed before preparation.  What it does have is a
;; scope -- the definitions in the prefix, plus the primitives it does
;; not define -- and closing that scope before the user's forms are
;; expanded is what keeps a car written in the prelude out of reach of
;; a user definition of the same name.
;;
;; This protects references to primitives.  References to the prelude's
;; own procedures need exact definition identities and are not in this
;; slice.
(define *prelude-scope* '%prelude)

;; How many of prepare-program's input forms are the prelude prefix.
;;
;; A count is exact HERE and only here: it indexes the input, before
;; expansion, and the marker split produced it from that same list.
;; After expansion no count could stand -- expand-forms drops macro
;; definitions and expand-spliced turns one begin into many -- which is
;; why the prefix is separated before a form is expanded, not recovered
;; afterwards.
(define *prelude-prefix-n* 0)

;; A token the COMPILER introduces, under the prelude's defining scope.
;;
;; Two sites synthesize a call to a prelude procedure by writing its
;; bare name -- quasiquote's append and call/cc's $escape.  A bare name
;; is an ordinary reference, so a lexical binding of that name at the
;; use site captures it and the splice calls the user's append.
;;
;; rename-introduced memoizes against *renames*, so setting
;; *defining-scope* alone would hand back whatever token the enclosing
;; expansion had already minted for this symbol, carrying that
;; expansion's scope.  The isolation below is the one apply-macro and
;; close-scope take, for the same reason.
;;
;; What makes this enough for these two heads: emission matches a
;; lexical binding by exact token before it walks marks, so a fresh
;; token is not captured; and the token carries the prelude's scope in
;; *intro-scope*, which is what canonicalisation resolves it by.
;;
;; That second half used to read "the prelude's definition is the only
;; one a program can have, because a top-level redefinition is refused
;; as a duplicate".  That stopped being true: a program may exclude a
;; prelude name and define its own, and then there are two, the
;; prelude's under a key and the program's under the spelling.  What
;; protects these heads now is not scarcity but IDENTITY -- the scope
;; the token was minted under says which of the two it means, and
;; introduced-means-prelude? reads it.  A reader who still believes the
;; old sentence would conclude these heads are unprotected in exactly
;; the case where they are, so the mechanism is named here rather than
;; the coincidence that used to stand in for it.
;;
;; It is NOT a general implementation of contextual procedure
;; resolution.  It rests on those two properties, and a head lacking
;; either is not covered by it.
(define (compiler-introduced sym)
  (introduced-in *prelude-scope* sym))

;; The same token, minted under any scope: a library's name, the
;; program's, or the prelude's.  A record type's child names its
;; parent's descriptor this way when the parent was defined in another
;; scope -- the descriptor is a gensym that scope defines, so the token
;; is judged there, where it is bound, and no other scope can spell it.
(define (introduced-in scope sym)
  (let ((saved-renames *renames*)
        (saved-scope *defining-scope*))
    (set! *renames* '())
    (set! *defining-scope* scope)
    (let ((tok (rename-introduced sym)))
      (set! *renames* saved-renames)
      (set! *defining-scope* saved-scope)
      tok)))
;; register every define-syntax reachable at the top level -- directly,
;; or spliced through a (begin ...) or a (library ...) body -- so a
;; macro is live before any sibling form (including its own library
;; body) is expanded
(define (collect-macros! f)
  (cond
   ((macro-def? f) (add-macro! f))
   ((and (pair? f) (symbol? (car f)))
    (case (unmark (car f))
      ((begin) (for-each collect-macros! (cdr f)))
      ((library)
       (let ((name (strip-marks (cadr f)))
             (body (cdr (cdddr f)))
             (saved *collecting-scope*))
         ;; Record the export clause here as well as in
         ;; namespace-library, which only sees a library written at top
         ;; level: an inline one arrives inside a (begin ...), and this
         ;; is the pass that descends into it.  A sister library's
         ;; exports are what tell a scope that a primitive-spelled name
         ;; it uses is a definition the program wrote, not the
         ;; primitive.
         (unless (assoc (lib-name-string name) *lib-exports*)
           (set! *lib-exports*
                 (cons (cons (lib-name-string name)
                             (library-export-names f))
                       *lib-exports*)))
         (record-lib-origin! name f body)
         (set! *scope-defines*
               (cons (cons name (library-defined-names body)) *scope-defines*))
         (set! *collecting-scope* name)
         (set! *scope-macro-names*
               (cons (cons name (body-macro-names body))
                     *scope-macro-names*))
         (for-each collect-macros! body)
         (set! *collecting-scope* saved)))
      (else #f)))
   (else #f)))
(define (apply-macro m form)
  ;; each application gets a fresh rename table; that is what keeps
  ;; separate expansions of the same macro hygienic.  The defining
  ;; scope is installed for the same extent, so identifiers the
  ;; template introduces record where they were written while
  ;; substituted syntax, which is not renamed here, keeps the caller's.
  (let ((saved *renames*)
        (saved-scope *defining-scope*))
    (set! *renames* '())
    (set! *defining-scope* (macro-scope m))
    (let ((out (meta-apply (macro-transformer m) (list form))))
      (set! *renames* saved)
      (set! *defining-scope* saved-scope)
      out)))

(define (meta-eval e env)
  (cond
   ((symbol? e) (meta-ref e env))
   ;; a head the environment binds to a value is a variable, whatever
   ;; its spelling; a pattern variable is not a value here, since it
   ;; cannot be applied and desugar-rules builds (syntax ...) under one
   ((and (pair? e) (meta-value-bound? (car e) env))
    (meta-apply (meta-eval (car e) env)
                (map (lambda (a) (meta-eval a env)) (cdr e))))
   ((pair? e)
    (let ((tag (resolve-tag (car e))))
      (case tag
        ((quote) (strip-marks (cadr e)))
        ((syntax) (transcribe (cadr e) env #f))
        ((quasiquote) (meta-qq (cadr e) env 0))
        ((if)
         (check-if-form e)
         (if (not (eq? (meta-eval (cadr e) env) #f))
             (meta-eval (caddr e) env)
             (if (pair? (cdddr e)) (meta-eval (cadddr e) env) (void))))
        ((and) (meta-and (cdr e) env))
        ((or) (meta-or (cdr e) env))
        ((when)
         (if (not (eq? (meta-eval (cadr e) env) #f))
             (meta-seq (cddr e) env)
             (void)))
        ((unless)
         (if (eq? (meta-eval (cadr e) env) #f)
             (meta-seq (cddr e) env)
             (void)))
        ((cond) (meta-clauses (cdr e) env))
        ((let)
         (meta-seq (cddr e)
                   (append (map (lambda (b)
                                  (cons (car b) (meta-eval (cadr b) env)))
                                (cadr e))
                           env)))
        ((let*) (meta-let* (cadr e) (cddr e) env))
        ((letrec letrec*)
         (let* ((slots (map (lambda (b) (cons (car b) #f)) (cadr e)))
                (env (append slots env)))
           (let fill ((ss slots) (bs (cadr e)))
             (unless (null? ss)
               (set-cdr! (car ss) (meta-eval (cadr (car bs)) env))
               (fill (cdr ss) (cdr bs))))
           (meta-seq (cddr e) env)))
        ((lambda) (list mv-closure (cadr e) (cddr e) env))
        ((begin) (meta-seq (cdr e) env))
        ((set!)
         (let ((slot (assq (cadr e) env)))
           (unless slot
             (errorf 'goeteia "set! of an unbound name in a transformer:" (cadr e)))
           (set-cdr! slot (meta-eval (caddr e) env))
           (void)))
        ((syntax-case) (meta-syntax-case e env))
        ((with-syntax) (meta-with-syntax e env))
        ((syntax-rules) (meta-eval (desugar-rules e) env))
        (else (meta-apply (meta-eval (car e) env)
                          (map (lambda (a) (meta-eval a env)) (cdr e)))))))
   (else e)))

(define (meta-value-bound? x env)
  (and (symbol? x)
       (let ((slot (assq x env)))
         (and slot (not (mv? mv-pvar (cdr slot)))))))

(define (meta-ref name env)
  (let ((slot (assq name env)))
    (if slot
        (let ((v (cdr slot)))
          (if (mv? mv-pvar v)
              (if (zero? (pvar-level v))
                  (pvar-value v)
                  (errorf 'goeteia "pattern variable used at the wrong depth:" name))
              v))
        (let ((o (marked-origin name)))
          (if o
              (meta-ref o env)
              (errorf 'goeteia "unbound name in a transformer:" name))))))
(define (meta-seq es env)
  (cond
   ((null? es) (void))
   ((null? (cdr es)) (meta-eval (car es) env))
   (else (meta-eval (car es) env) (meta-seq (cdr es) env))))
(define (meta-and es env)
  (cond
   ((null? es) #t)
   ((null? (cdr es)) (meta-eval (car es) env))
   ((eq? (meta-eval (car es) env) #f) #f)
   (else (meta-and (cdr es) env))))
(define (meta-or es env)
  (if (null? es)
      #f
      (let ((v (meta-eval (car es) env)))
        (if (eq? v #f) (meta-or (cdr es) env) v))))
(define (meta-clauses clauses env)
  (if (null? clauses)
      (void)
      (let ((c (car clauses)))
        (if (and (not (meta-value-bound? (car c) env))
                 (eq? (resolve-tag (car c)) 'else))
            (meta-seq (cdr c) env)
            (let ((t (meta-eval (car c) env)))
              (cond
               ((eq? t #f) (meta-clauses (cdr clauses) env))
               ((null? (cdr c)) t)
               (else (meta-seq (cdr c) env))))))))
(define (meta-let* bs body env)
  (if (null? bs)
      (meta-seq body env)
      (meta-let* (cdr bs) body
                 (cons (cons (caar bs) (meta-eval (cadar bs) env)) env))))
(define (meta-qq t env level)
  (qq-walk t level #t
           (list (lambda (e) (meta-eval e env))
                 (lambda (a b) (cons a b))
                 (lambda (a b) (append a b))
                 (lambda (ls) (list->vector ls))
                 (lambda (d) d)
                 (lambda (x) (meta-value-bound? x env)))))

(define (meta-apply f args)
  (cond
   ((mv? mv-closure f)
    (let* ((params (cadr f))
           (body (caddr f))
           (cenv (cadddr f))
           (rest (formals-rest params)))
      (let bind ((ps (formals-fixed params)) (as args) (env cenv))
        (cond
         ((pair? ps)
          (unless (pair? as)
            (errorf 'goeteia "too few arguments in transformer call"))
          (bind (cdr ps) (cdr as) (cons (cons (car ps) (car as)) env)))
         (rest (meta-seq body (cons (cons rest as) env)))
         ((null? as) (meta-seq body env))
         (else (errorf 'goeteia "too many arguments in transformer call"))))))
   ((mv? mv-prim f) (meta-prim-apply (cdr f) args))
   (else (errorf 'goeteia "transformer applied a non-procedure"))))

;; The n-ary primitives a transformer can call.  They used to be
;; written (+ (a) (b)) and friends, which is not "n-ary with a limit":
;; it silently EVALUATES the extra arguments and then drops them, so
;; (+ 1 2 3) expanded to 3 and the macro produced a program that
;; compiles, runs, and is wrong.  A dropped argument leaves no trace at
;; all -- there is no arity error, no warning, and the expansion looks
;; exactly like one the author meant to write.
;;
;; fold-left rather than the host's apply: the order the arguments are
;; combined in is then written here rather than left to whichever host
;; is running the expander, and a transformer whose arguments came from
;; side-effecting code sees the same order on both.
(define (meta-fold f init args) (fold-left f init args))
(define (meta-chain ok? args)
  ;; (< a b c) is (and (< a b) (< b c)) -- every adjacent pair, which is
  ;; what R6RS says and what a two-argument version quietly was not.
  (let scan ((xs args))
    (or (null? xs) (null? (cdr xs))
        (and (ok? (car xs) (cadr xs)) (scan (cdr xs))))))

;; One of the fresh tokens of the application now running (a value of
;; its rename table, not a key).  apply-macro installs the table for
;; exactly the extent of the transformer's run.
(define (introduced-by-this-application? x)
  (and (symbol? x)
       (let scan ((rs *renames*))
         (and (pair? rs)
              (or (eq? (cdr (car rs)) x) (scan (cdr rs)))))))
;; every symbol of d, in lists and vectors, as the identifier the
;; template would have introduced had it written that spelling
(define (rename-datum d)
  (cond ((symbol? d) (rename-introduced d))
        ((pair? d) (cons (rename-datum (car d)) (rename-datum (cdr d))))
        ((vector? d) (list->vector (map rename-datum (vector->list d))))
        (else d)))

(define (meta-prim-apply name args)
  ;; Too few arguments used to reach the host as (car '()), which
  ;; arrives as a host error with no mention of the transformer or the
  ;; primitive.  It is a mistake in a macro, and it says so.
  (define (a)
    (if (pair? args)
        (car args)
        (errorf 'goeteia "too few arguments to a transformer primitive:" name)))
  (define (b)
    (if (and (pair? args) (pair? (cdr args)))
        (cadr args)
        (errorf 'goeteia "too few arguments to a transformer primitive:" name)))
  (case name
    ((car) (car (a))) ((cdr) (cdr (a)))
    ((caar) (caar (a))) ((cadr) (cadr (a)))
    ((cdar) (cdar (a))) ((cddr) (cddr (a)))
    ((caddr) (caddr (a))) ((cdddr) (cdddr (a))) ((cadddr) (cadddr (a)))
    ((cons) (cons (a) (b)))
    ((list) args)
    ((append)
     (if (null? args)
         '()
         ;; the last argument is returned as it is, so it may be improper
         (let join ((xs args))
           (if (null? (cdr xs)) (car xs) (append (car xs) (join (cdr xs)))))))
    ((reverse) (reverse (a)))
    ((length) (length (a)))
    ((list-ref) (list-ref (a) (b)))
    ((list-tail) (list-tail (a) (b)))
    ((memq) (memq (a) (b))) ((member) (member (a) (b)))
    ((assq) (assq (a) (b))) ((assoc) (assoc (a) (b)))
    ((pair?) (pair? (a))) ((null?) (null? (a)))
    ((symbol?) (symbol? (a))) ((identifier?) (symbol? (a)))
    ((string?) (string? (a))) ((number?) (number? (a)))
    ((boolean?) (boolean? (a))) ((char?) (char? (a)))
    ((procedure?) (or (mv? mv-closure (a)) (mv? mv-prim (a))))
    ((not) (not (a)))
    ((eq?) (eq? (a) (b))) ((eqv?) (eqv? (a) (b))) ((equal?) (equal? (a) (b)))
    ((zero?) (zero? (a)))
    ((+) (meta-fold + 0 args))
    ((*) (meta-fold * 1 args))
    ((-) (if (null? (cdr args)) (- (a)) (meta-fold - (a) (cdr args))))
    ((quotient) (quotient (a) (b))) ((remainder) (remainder (a) (b)))
    ((<) (meta-chain < args)) ((>) (meta-chain > args))
    ((<=) (meta-chain <= args)) ((>=) (meta-chain >= args))
    ((=) (meta-chain = args))
    ((max) (meta-fold max (a) (cdr args)))
    ;; map-in-order, not the host's map: transformers mutate through
    ;; their mapped closures (hole counters, gensyms), and the hosts
    ;; disagree on map's traversal order
    ((map) (if (pair? (cddr args))
               (map2* (lambda (x y) (meta-apply (a) (list x y)))
                      (b) (caddr args))
               (map-in-order (lambda (x) (meta-apply (a) (list x))) (b))))
    ;; a transformer calling (error ...): its own arguments are the
    ;; irritants, and the message says whose error it is
    ((error) (errorf 'macro-transformer "error raised by a macro transformer:" args))
    ((gensym) (gensym (if (and (pair? args) (string? (a))) (a) "g")))
    ((string->symbol) (string->symbol (a)))
    ((symbol->string) (symbol->string (unmark (a))))
    ((string-append) (fold-left string-append "" args))
    ((string=?) (string=? (a) (b)))
    ((string-length) (string-length (a)))
    ((substring) (substring (a) (b) (caddr args)))
    ((free-identifier=?) (eq? (unmark (a)) (unmark (b))))
    ((bound-identifier=?) (eq? (a) (b)))
    ((syntax->datum) (strip-marks (a)))
    ;; a context the current application introduced names that
    ;; application's identifiers; any other context leaves d bare
    ((datum->syntax)
     (if (introduced-by-this-application? (a))
         (rename-datum (b))
         (b)))
    ((generate-temporaries) (map-in-order (lambda (x) (gensym "t")) (a)))
    ((void) (void))
    (else (errorf 'goeteia "unhandled transformer primitive:" name))))

;;;; syntax-case pattern matching.  Match results are alists of
;;;; (pvar level . value); level is the ellipsis depth.

(define (ellipsis-id? x)
  (and (symbol? x) (eq? (unmark x) '...)))
(define (ellipsis-escape? x)
  ;; (... <form>) escapes the ellipses inside <form>
  (and (pair? x) (ellipsis-id? (car x))
       (pair? (cdr x)) (null? (cddr x))))
(define (sc-literal? x lits)
  (let ((u (unmark x)))
    (let scan ((ls lits))
      (and (pair? ls)
           (or (eq? u (unmark (car ls)))
               (scan (cdr ls)))))))
(define (improper-length ls)
  (if (pair? ls) (+ 1 (improper-length (cdr ls))) 0))

(define (sc-match pat v lits)
  (sc-match-pat pat v lits #f '()))
(define (sc-match-pat pat v lits esc acc)
  (cond
   ((symbol? pat)
    (cond
     ((eq? (unmark pat) '_) acc)
     ((sc-literal? pat lits)
      ;; A literal matches a use that DENOTES the same binding.  The
      ;; spelling test is the cheap half; the other half available
      ;; without the import table is that a lexically bound use cannot
      ;; denote the free identifier the pattern's literal is -- (let
      ;; ((else 5)) (pick else)) must reach the second clause.  Matching
      ;; a renamed alias to its origin needs the import table and is
      ;; not here yet.
      (and (symbol? v) (eq? (unmark v) (unmark pat))
           (not (lexically-bound? v))
           acc))
     (else (cons (cons pat (cons 0 v)) acc))))
   ((pair? pat)
    (cond
     ((and (not esc) (ellipsis-escape? pat))
      (sc-match-pat (cadr pat) v lits #t acc))
     ((and (not esc) (pair? (cdr pat)) (ellipsis-id? (cadr pat)))
      (sc-match-ellipsis (car pat) (cddr pat) v lits acc))
     ((pair? v)
      (let ((acc (sc-match-pat (car pat) (car v) lits esc acc)))
        (and acc (sc-match-pat (cdr pat) (cdr v) lits esc acc))))
     (else #f)))
   ((null? pat) (and (null? v) acc))
   (else (and (equal? pat v) acc))))
(define (sc-match-ellipsis sub tailpat v lits acc)
  (let ((nrep (- (improper-length v) (improper-length tailpat))))
    (and (>= nrep 0)
         (let collect ((v v) (n nrep) (per-item '()))
           (if (zero? n)
               (let ((vars (sc-pattern-vars sub lits 0)))
                 (sc-match-pat tailpat v lits #f
                               (append (sc-zip vars (reverse per-item)) acc)))
               (let ((m (sc-match-pat sub (car v) lits #f '())))
                 (and m (collect (cdr v) (- n 1) (cons m per-item)))))))))
(define (sc-pattern-vars pat lits depth)
  ;; -> ((pvar . depth) ...)
  (cond
   ((symbol? pat)
    (cond
     ((eq? (unmark pat) '_) '())
     ((ellipsis-id? pat) '())
     ((sc-literal? pat lits) '())
     (else (list (cons pat depth)))))
   ((pair? pat)
    (cond
     ((ellipsis-escape? pat) (sc-pattern-vars (cadr pat) lits depth))
     ((and (pair? (cdr pat)) (ellipsis-id? (cadr pat)))
      (append (sc-pattern-vars (car pat) lits (+ depth 1))
              (sc-pattern-vars (cddr pat) lits depth)))
     (else (append (sc-pattern-vars (car pat) lits depth)
                   (sc-pattern-vars (cdr pat) lits depth)))))
   (else '())))
(define (sc-zip vars per-item)
  ;; rebind each pvar to the list of its per-item values, one level up
  (map (lambda (var)
         (cons (car var)
               (cons (+ (cdr var) 1)
                     (map (lambda (m)
                            (let ((e (assq (car var) m)))
                              (unless e
                                (errorf 'goeteia "missing pattern variable:"
                                        (car var)))
                              (cddr e)))
                          per-item))))
       vars))
(define (sc-extend bindings env)
  (append (map (lambda (bnd)
                 (cons (car bnd) (make-pvar (cadr bnd) (cddr bnd))))
               bindings)
          env))

(define (meta-syntax-case e env)
  ;; (syntax-case E (lit ...) clause ...)
  (let ((v (meta-eval (cadr e) env))
        (lits (caddr e)))
    (let try ((clauses (cdddr e)))
      (if (null? clauses)
          (errorf 'goeteia "no matching syntax-case clause for:" v)
          (let* ((clause (car clauses))
                 (bindings (sc-match (car clause) v lits)))
            (if bindings
                (let ((env* (sc-extend bindings env)))
                  (if (null? (cddr clause))
                      (meta-eval (cadr clause) env*)
                      ;; (pattern fender output)
                      (if (eq? (meta-eval (cadr clause) env*) #f)
                          (try (cdr clauses))
                          (meta-eval (caddr clause) env*))))
                (try (cdr clauses))))))))
(define (meta-with-syntax e env)
  ;; (with-syntax ((pat expr) ...) body ...)
  (let bind ((bs (cadr e)) (env* env))
    (if (null? bs)
        (meta-seq (cddr e) env*)
        (let ((m (sc-match (caar bs) (meta-eval (cadar bs) env) '())))
          (unless m
            (errorf 'goeteia "with-syntax pattern mismatch:" (caar bs)))
          (bind (cdr bs) (sc-extend m env*))))))
(define (desugar-rules e)
  ;; (syntax-rules (lit ...) (pattern template) ...)
  (let ((x (gensym "stx")))
    `(lambda (,x)
       (syntax-case ,x ,(cadr e)
         . ,(map (lambda (rule)
                   (let ((pat (car rule)) (tmpl (cadr rule)))
                     `((_ . ,(if (pair? pat) (cdr pat) '()))
                       (syntax ,tmpl))))
                 (cddr e))))))

;;;; template transcription

(define (transcribe tmpl env esc)
  (cond
   ((symbol? tmpl)
    (let ((slot (assq tmpl env)))
      (if (and slot (mv? mv-pvar (cdr slot)))
          (let ((pv (cdr slot)))
            (if (zero? (pvar-level pv))
                (pvar-value pv)
                (errorf 'goeteia "too few ellipses after:" tmpl)))
          (rename-introduced tmpl))))
   ((pair? tmpl)
    (cond
     ((and (not esc) (ellipsis-escape? tmpl))
      (transcribe (cadr tmpl) env #t))
     ((and (not esc) (pair? (cdr tmpl)) (ellipsis-id? (cadr tmpl)))
      (let* ((extra (let count ((t (cddr tmpl)) (n 0))
                      (if (and (pair? t) (ellipsis-id? (car t)))
                          (count (cdr t) (+ n 1))
                          n)))
             (rest (list-tail (cddr tmpl) extra)))
        (append (transcribe-repeat (car tmpl) env (+ 1 extra))
                (transcribe rest env #f))))
     (else (cons (transcribe (car tmpl) env esc)
                 (transcribe (cdr tmpl) env esc)))))
   (else tmpl)))
(define (template-vars tmpl env acc)
  ;; pattern variables of depth > 0 occurring in tmpl
  (cond
   ((symbol? tmpl)
    (let ((slot (assq tmpl env)))
      (if (and slot
               (mv? mv-pvar (cdr slot))
               (> (pvar-level (cdr slot)) 0)
               (not (assq tmpl acc)))
          (cons (cons tmpl (cdr slot)) acc)
          acc)))
   ((pair? tmpl)
    (template-vars (cdr tmpl) env (template-vars (car tmpl) env acc)))
   (else acc)))
(define (transcribe-repeat sub env depth)
  ;; each extra ellipsis iterates a level deeper and splices
  (let ((vars (template-vars sub env '())))
    (when (null? vars)
      (errorf 'goeteia "no pattern variables under ellipsis in template"))
    (let ((n (length (pvar-value (cdar vars)))))
      (unless (all-true? (lambda (v) (= (length (pvar-value (cdr v))) n)) vars)
        (errorf 'goeteia "mismatched ellipsis counts in template"))
      (let iterate ((i 0))
        (if (= i n)
            '()
            (let ((env* (append
                         (map (lambda (v)
                                (cons (car v)
                                      (make-pvar (- (pvar-level (cdr v)) 1)
                                                 (list-ref (pvar-value (cdr v)) i))))
                              vars)
                         env)))
              (if (= depth 1)
                  (cons (transcribe sub env* #f) (iterate (+ i 1)))
                  (append (transcribe-repeat sub env* (- depth 1))
                          (iterate (+ i 1))))))))))

;;;; ------------------------------------------------------------------
;;;; lambda formals: a proper list (fixed), an improper list (fixed
;;;; plus rest), or a single symbol (all arguments as a list)

(define (formals-fixed f)
  (if (pair? f)
      (cons (car f) (formals-fixed (cdr f)))
      '()))
(define (formals-rest f)
  (cond
   ((symbol? f) f)
   ((pair? f) (formals-rest (cdr f)))
   (else #f)))
(define (formals-names f)
  (let ((r (formals-rest f)))
    (if r
        (append (formals-fixed f) (list r))
        (formals-fixed f))))

;;;; ------------------------------------------------------------------
;;;; assignment conversion: assigned lexicals are boxed in pairs

(define (assigned-vars e acc)
  (if (pair? e)
      (case (resolve-tag (car e))
        ((quote) acc)
        ((set!) (assigned-vars (caddr e)
                               (if (memq (cadr e) acc)
                                   acc
                                   (cons (cadr e) acc))))
        ;; The recursion read the cdr before the car, the cdr as a form
        ;; of its own.  The spine is walked by iteration instead, up to
        ;; a tail headed by quote or set! -- which the recursion read
        ;; as that form -- and that tail is read first, then the
        ;; elements from the last to the first, so acc collects the
        ;; same names in the same order.
        (else
         (let spine ((p e) (rev '()))
           (let ((d (cdr p)))
             (if (and (pair? d)
                      (not (memq (resolve-tag (car d)) '(quote set!))))
                 (spine d (cons (car p) rev))
                 (let fold ((rev (cons (car p) rev))
                            (acc (assigned-vars d acc)))
                   (if (null? rev)
                       acc
                       (fold (cdr rev) (assigned-vars (car rev) acc)))))))))
      acc))

(define (avc e scope assigned)
  (cond
   ((symbol? e)
    (let ((s (assq e scope)))
      (if (and s (cdr s)) (list (intrinsic-for 'car) e) e)))
   ((pair? e)
    (case (resolve-tag (car e))
      ((quote) e)
      ((set!)
       (let ((v (avc (caddr e) scope assigned)))
         (if (assq (cadr e) scope)
             (list (intrinsic-for 'set-car!) (cadr e) v)
             `(set! ,(cadr e) ,v))))
      ((lambda)
       (let* ((formals (cadr e))
              (names (formals-names formals))
              (boxed (filter (lambda (p) (memq p assigned)) names))
              (scope* (append (map (lambda (p)
                                     (cons p (and (memq p assigned) #t)))
                                   names)
                              scope))
              (body (avc-body (cddr e) scope* assigned)))
         (if (null? boxed)
             `(lambda ,formals . ,body)
             `(lambda ,formals
                (let ,(map (lambda (p) `(,p (cons ,p '()))) boxed)
                  . ,body)))))
      ((let)
       (let* ((bs (cadr e))
              (scope* (append (map (lambda (b)
                                     (cons (car b)
                                           (and (memq (car b) assigned) #t)))
                                   bs)
                              scope)))
         `(let ,(map (lambda (b)
                       (let ((init (avc (cadr b) scope assigned)))
                         (if (memq (car b) assigned)
                             `(,(car b) (cons ,init '()))
                             `(,(car b) ,init))))
                     bs)
            . ,(avc-body (cddr e) scope* assigned))))
      ((%loop)
       ;; loop-ok? already rejected assigned params and names, so
       ;; the binders convert unboxed; inits in the outer scope
       (let* ((params (caddr e))
              (scope* (append (map (lambda (p) (cons p #f)) params)
                              (cons (cons (cadr e) #f) scope))))
         `(%loop ,(cadr e) ,params
                 ,(avc* (cadddr e) scope assigned)
                 . ,(avc-body (cdr (cdddr e)) scope* assigned))))
      (else (avc* e scope assigned))))
   (else e)))
(define (avc* es scope assigned)
  ;; first to last, iterating: a list of 20,000 forms is one level
  (let loop ((es es) (acc '()))
    (if (pair? es)
        (loop (cdr es) (cons (avc (car es) scope assigned) acc))
        (append-reverse acc es))))
;; a body may open with internal defines; they become boxed
;; letrec*-style bindings so mutual recursion works
(define (internal-def? f)
  (and (pair? f) (eq? (resolve-tag (car f)) 'define)))
(define (internal-def-name d)
  (if (pair? (cadr d)) (car (cadr d)) (cadr d)))
(define (internal-def-value d)
  (if (pair? (cadr d))
      (cons 'lambda (cons (cdr (cadr d)) (cddr d)))
      (caddr d)))
(define (avc-body body scope assigned)
  (if (and (pair? body) (internal-def? (car body)))
      (let* ((defs (let take ((b body))
                     (if (and (pair? b) (internal-def? (car b)))
                         (cons (car b) (take (cdr b)))
                         '())))
             (rest (let skip ((b body))
                     (if (and (pair? b) (internal-def? (car b)))
                         (skip (cdr b))
                         b)))
             (names (map (lambda (d) (internal-def-name d)) defs))
             (scope* (fold-left (lambda (sc n) (cons (cons n #t) sc))
                                scope names)))
        (list
         (cons 'let
               (cons (map (lambda (n) (list n (list (intrinsic-for 'cons) '(begin) ''())))
                          names)
                     (append
                      (map (lambda (d)
                             (list (intrinsic-for 'set-car!) (internal-def-name d)
                                   (avc (internal-def-value d) scope* assigned)))
                           defs)
                      (avc-body rest scope* assigned))))))
      (avc* body scope assigned)))

(define (convert-assignments form)
  (let ((assigned (assigned-vars form '())))
    (if (and (pair? form) (eq? (car form) 'define) (pair? (cadr form)))
        (let* ((formals (cdadr form))
               (names (formals-names formals))
               (boxed (filter (lambda (p) (memq p assigned)) names))
               (scope (map (lambda (p) (cons p (and (memq p assigned) #t)))
                           names))
               (body (avc-body (cddr form) scope assigned)))
          (if (null? boxed)
              `(define ,(cadr form) . ,body)
              `(define ,(cadr form)
                 (let ,(map (lambda (p) `(,p (cons ,p '()))) boxed)
                   . ,body))))
        (avc form '() assigned))))

;;;; ------------------------------------------------------------------
;;;; program state (one program per compiler run)

;; 0 is script mode: the passes whose ANALYSIS is what makes compiles
;; slow -- flonum function specialization and named-let loop lowering
;; (the post-optimizer-batch-2 additions) -- switch off, for callers
;; who compile on every keystroke.  The cheap old passes (inlining,
;; DCE) always run.  The drivers set this from a (%opt 0) stream
;; directive or a --script flag; the default is everything on.
(define *opt-level* 2)

(define *fns* '())        ; name -> (index n-fixed variadic?)
(define *fn-specs* '())   ; name -> boolean list: which params are f64
(define *fn-spec-ty* '()) ; name -> specialized wasm type index
(define *vars* '())       ; name -> global index
(define *plain-ty* '())   ; arity -> type index (top-level functions)
(define *clos-ty* '())    ; arity -> (fn-type . struct-type)
(define *rec-ty* '())     ; record field count -> struct type index
(define *lifted* '())     ; fn index -> (type-idx n-params extra f64-slots code)
;; local slots holding a raw f64 in the function being compiled;
;; reset at every function-body boundary, collected into its entry
(define *f64-slots* '())
;; active %loop labels: (name slots base-blocks) -- scoped to the
;; body compile; and the open-block counter brs measure against
(define *loops* '())
(define *blocks* 0)
(define *next-fn* 0)
(define *wrappers* '())   ; top-level fn name -> wrapper fn index
(define *adapters* '())   ; arity -> generic-entry adapter fn index
(define *interned* '())   ; (kind . datum) -> global index
(define *next-global* 0)
;; The list-of-interned-symbols function: its index is reserved up
;; front, its body is recorded after everything else has compiled and
;; the interned set is complete.  The prelude's string->symbol pulls
;; the list lazily, which keeps runtime interning eq-consistent with
;; compile-time symbol literals.
(define *reg-fn* 0)

(define (alloc-fn!)
  (let ((i *next-fn*))
    (set! *next-fn* (+ i 1))
    i))
(define (record-fn! idx entry)
  (when (assv idx *lifted*)
    (errorf 'goeteia "duplicate function index:" idx))
  (set! *lifted* (cons (cons idx entry) *lifted*)))

(define (clos-ty arity)
  (let ((e (assv arity *clos-ty*)))
    (unless e (errorf 'goeteia "missing closure type for arity:" arity))
    (cdr e)))
;; A record with no fields is the base struct itself, one descriptor
;; slot: no type is declared for the count 0, so it takes no place in
;; the chain.
(define (rec-ty nfields)
  (if (eqv? nfields 0)
      TY-RECBASE
      (let ((e (assv nfields *rec-ty*)))
        (unless e (errorf 'goeteia "missing record type for a record with this many fields:" nfields))
        (cdr e))))

(define (intern! kind datum)
  (let find ((es *interned*))
    (cond
     ((null? es)
      (let ((g *next-global*))
        (set! *next-global* (+ g 1))
        (set! *interned* (cons (cons (cons kind datum) g) *interned*))
        g))
     ((and (eq? (car (caar es)) kind) (equal? (cdr (caar es)) datum))
      (cdar es))
     (else (find (cdr es))))))

;;;; ------------------------------------------------------------------
;;;; free variables (over the converted core language)

;; may (let name ...) lower to a wasm loop?  Only when every
;; occurrence of the name is the operator of a correct-arity
;; application in tail position of the loop body -- no value uses,
;; no set!, no appearance inside a nested lambda, no capture-prone
;; corner.  The body arrives expanded, so only core forms walk here.
(define (loop-mentions? v e)
  (cond
   ((eq? e v) #t)
   ((pair? e) (or (loop-mentions? v (car e)) (loop-mentions? v (cdr e))))
   (else #f)))

(define (loop-ok? name arity params xbody)
  (define (expr-ok e tail?)
    (cond
     ((eq? e name) #f)                  ; a bare value reference
     ((not (pair? e)) #t)
     (else
      (case (resolve-tag (car e))
        ((quote) #t)
        ((lambda) (not (loop-mentions? name e)))
        ((set!) (and (not (eq? (cadr e) name))
                     (expr-ok (caddr e) #f)))
        ((if) (and (expr-ok (cadr e) #f)
                   (expr-ok (caddr e) tail?)
                   (or (null? (cdddr e))
                       (expr-ok (cadddr e) tail?))))
        ((let)
         (and (not (symbol? (cadr e)))  ; named lets are gone by now
              (let ok ((binds (cadr e)))
                (or (null? binds)
                    (and (expr-ok (cadr (car binds)) #f)
                         (ok (cdr binds)))))
              (if (memq name (map car (cadr e)))
                  (not (loop-mentions? name (cddr e)))
                  (body-ok (cddr e) tail?))))
        ((begin) (body-ok (cdr e) tail?))
        ((define)                        ; internal defines, pre-avc
         (and (not (eq? (if (pair? (cadr e)) (car (cadr e)) (cadr e))
                        name))
              (expr-ok (if (pair? (cadr e))
                           (cons 'lambda (cons (cdr (cadr e)) (cddr e)))
                           (caddr e))
                       #f)))
        ((%loop)
         (if (or (eq? (cadr e) name) (memq name (caddr e)))
             (not (loop-mentions? name (cdr (cdddr e))))
             (and (let ok ((is (cadddr e)))
                    (or (null? is)
                        (and (expr-ok (car is) #f) (ok (cdr is)))))
                  (body-ok (cdr (cdddr e)) tail?))))
        (else                            ; an application
         (if (eq? (car e) name)
             (and tail?
                  (= (length (cdr e)) arity)
                  (let ok ((as (cdr e)))
                    (or (null? as)
                        (and (expr-ok (car as) #f) (ok (cdr as))))))
             (let ok ((es e))
               (or (null? es)
                   (and (expr-ok (car es) #f) (ok (cdr es)))))))))))
  (define (body-ok es tail?)
    (cond
     ((null? es) #t)
     ((null? (cdr es)) (expr-ok (car es) tail?))
     (else (and (expr-ok (car es) #f) (body-ok (cdr es) tail?)))))
  (and (not (memq name params))          ; a param shadowing the name
       ;; a set! of a loop parameter would need boxing; keep those
       ;; on the letrec path
       (let ((assigned (assigned-vars (cons 'begin xbody) '())))
         (and (not (memq name assigned))
              (let ok ((ps params))
                (or (null? ps)
                    (and (not (memq (car ps) assigned))
                         (ok (cdr ps)))))))
       (body-ok xbody #t)))

(define (free-vars e bound)
  (cond
   ((symbol? e) (if (memq e bound) '() (list e)))
   ((pair? e)
    (case (car e)
      ((quote) '())
      ((set!) (free-vars (caddr e) bound))
      ((lambda) (free-vars-body (cddr e)
                                (append (formals-names (cadr e)) bound)))
      ((let)
       (union (free-vars-body (map cadr (cadr e)) bound)
              (free-vars-body (cddr e)
                              (append (map car (cadr e)) bound))))
      ((%loop)
       (union (free-vars-body (cadddr e) bound)
              (free-vars-body (cdr (cdddr e))
                              (cons (cadr e)
                                    (append (caddr e) bound)))))
      ((begin if) (free-vars-body (cdr e) bound))
      (else (free-vars-body e bound))))
   (else '())))
(define (free-vars-body es bound)
  (fold-left (lambda (acc e) (union acc (free-vars e bound))) '() es))
(define (union a b)
  (fold-left (lambda (acc x) (if (memq x acc) acc (cons x acc))) a b))

;;;; ------------------------------------------------------------------
;;;; expression compiler

(define (fresh-local! cell)
  (let ((i (car cell)))
    (set-car! cell (+ i 1))
    i))

;; The n-ary arithmetic primitives, and the whole of what "n-ary" means
;; for each: the value of the zero-argument call, and what one argument
;; answers.  Two readers -- the direct-call fold in compile-prim* and
;; the variadic eta-expansion a reference-as-value builds, in both
;; backends -- take the rule from here, so `(+)' and `(apply + '())'
;; cannot come to disagree.
;;
;;   (op zero-value unary)   unary: 'self or 'negate; #f zero-value
;;   means the zero-argument call has no answer and must fail.
(define prim-nary
  '((+ 0 self) (* 1 self) (- #f negate)
    (bitwise-and -1 with-zero) (bitwise-ior 0 with-zero)
    (bitwise-xor 0 with-zero)))

(define (nary? op) (and (assq op prim-nary) #t))
(define (nary-zero op) (cadr (assq op prim-nary)))
(define (nary-unary op) (caddr (assq op prim-nary)))

(define prim-arity
  '((car . 1) (cdr . 1) (cons . 2) (pair? . 1) (null? . 1) (zero? . 1)
    (+ . 2) (- . 2) (* . 2) (quotient . 2) (remainder . 2)
    (= . 2) (< . 2) (eq? . 2)
    ;; the prelude's named comparisons: < <= = with the operation the
    ;; program wrote, a quoted symbol, passed to the slow path (R93)
    (%lt . 3) (%le . 3) (%eq . 3)
    (set-car! . 2) (set-cdr! . 2)
    (fixnum? . 1) (char? . 1) (string? . 1) (symbol? . 1)
    (flonum? . 1) (fl+ . 2) (fl- . 2) (fl* . 2) (fl/ . 2)
    (fl=? . 2) (fl<? . 2) (flsqrt . 1) (flfloor . 1) (fltruncate . 1)
    (fixnum->flonum . 1) (%fl->fx . 1)
    (%fl->bits16 . 2) (%bits16->fl . 4) (%single->bits16 . 2)
    (%bits16->single . 2)
    (%bignum? . 1) (%make-bignum . 2) (%bignum-sign . 1) (%bignum-limbs . 1)
    (boolean? . 1) (procedure? . 1)
    (char->integer . 1) (%integer->char . 1)
    (string-length . 1) (string-ref . 2) (string-set! . 3)
    (symbol->string . 1) (eof-object? . 1)
    (bitwise-and . 2) (bitwise-ior . 2) (bitwise-xor . 2)
    (bitwise-arithmetic-shift-left . 2)
    (bitwise-arithmetic-shift-right . 2)
    (vector? . 1) (vector-length . 1) (vector-ref . 2) (vector-set! . 3)
    (bytevector? . 1) (bytevector-length . 1)
    (bytevector-u8-ref . 2) (bytevector-u8-set! . 3)
    (%make-vector . 2) (%make-bytevector . 2)
    (%write-byte . 1)
    (%mem-u8-ref . 1) (%mem-u8-set! . 2)
    (%mem-i32-ref . 1) (%mem-i32-set! . 2)
    (%mem-f32-ref . 1) (%mem-f32-set! . 2)
    (%mem-f64-ref . 1) (%mem-f64-set! . 2)
    (%mem-size . 0) (%mem-grow . 1)
    (%f32x4-add! . 3) (%f32x4-sub! . 3) (%f32x4-mul! . 3)
    (%f32x4-scale! . 3) (%f32x4-axpy! . 4) (%f32x4-dot . 2)
    (%big-add . 2) (%big-neg . 1) (%big-mul . 2)
    (%big-quot . 2) (%big-rem . 2) (%big-lt . 2) (%big-eq . 2)
    (%big-norm . 1) (%fx->big . 1) (%big->fl . 1) (%big->str . 1)
    (%js-await . 1)))

;; ---- the export manifest of (rnrs) --------------------------------
;;
;; A written list, not a rule that computes one.  It was DERIVED from
;; the prelude's plainly-named definitions plus the primitives whose
;; names carry neither the dollar nor the percent prefix, but that
;; derivation is history: from here the list IS the manifest, and a
;; name enters or leaves it by being edited here, where the change
;; shows in a diff.
;;
;; Nine of these are not R6RS and are goeteia's own, living in the
;; composite because there is no component to put them in: void,
;; gensym, errorf, string-map, open-input-string, open-output-string,
;; get-output-string, with-output-to-string, with-input-from-string.
;;
;; COMPONENT LIBRARIES ARE REJECTED, NOT IMPLEMENTED.  (rnrs base) and
;; its siblings would need every name here assigned to a component by
;; hand from R6RS's own library lists, and a misassignment would be
;; silent because nothing would exercise it: measured on this tree,
;; ZERO files import a component while 323 import plain (rnrs).  The
;; split is recorded as KNOWN OPEN, and an rnrs spec with anything
;; after the name is refused by name -- which at least ends the
;; silence, since today both drivers accept (rnrs base) and quietly
;; hand back the whole of (rnrs).
;;
;; A primitive that no imported library exports -- every dollar- and
;; percent-prefixed one, which is to say the implementation's own
;; vocabulary -- is in scope under its own name and cannot be shadowed
;; by an import, there being nothing to shadow it with.  Read that as
;; an implicit import of the implementation's primitives: should they
;; ever want a library of their own, it is one additive step (a library
;; exporting exactly that set) and this rule's wording does not change.
;; Defining one is refused like any other collision.  The manifest
;; decides which names an import clause governs, never the spelling.
(define $rnrs-exports
  '(
    ;; R6RS exports its syntax as well as its procedures.  The
    ;; derivation could not see these: they are neither prelude
    ;; definitions nor primitives, but arms of the expander, and a
    ;; manifest built from definitions alone silently omits every one
    ;; of them -- which would let a program define `case' or `lambda'
    ;; and be told nothing.
    ;; apply, call/cc and call-with-current-continuation are R6RS
    ;; exports the derivation could not see for the same reason the
    ;; keywords were missed: they are handled by the compiler rather
    ;; than defined by the prelude.  The check itself found them --
    ;; one missing name accounted for 111 red cells in a sweep.
    apply call/cc call-with-current-continuation
    ;; not is an arm of the expander in the operator position and a
    ;; procedure as a value ($not); it is exported as syntax, since a
    ;; variable cannot be imported under a spelling the expander takes
    not
    and begin case cond define define-record-type define-syntax do
    else if lambda let let* letrec letrec* or parameterize
    quasiquote quote set! syntax-rules unless unquote
    unquote-splicing when =>
    * + - / < <= = > >= abs append assert assoc assq assv bitwise-and
    bitwise-arithmetic-shift-left bitwise-arithmetic-shift-right
    bitwise-ior bitwise-xor boolean? bytevector bytevector-length
    bytevector-u8-ref bytevector-u8-set! bytevector=? bytevector? caadr
    caar cadar cadddr caddr cadr call-with-input-file
    call-with-output-file call-with-values car cdadr cdar cdddr cddr cdr
    char->integer char-alphabetic? char-downcase char-numeric?
    char-upcase char-whitespace? char<=? char<? char=? char>=? char>?
    char? close-input-port close-output-port close-port complex? cons
    cons* cos current-input-port current-output-port denominator display
    div div0 dynamic-wind eof-object eof-object? eq? equal-hash equal?
    eqv? error errorf exact exact->inexact exact? file-exists? filter
    fixnum->flonum fixnum? fl* fl+ fl- fl/ fl<? fl=? flfloor flonum?
    floor flsqrt fltruncate fold-left fold-right for-each gcd gensym
    get-output-string guard hashtable-contains? hashtable-delete!
    hashtable-keys hashtable-ref hashtable-set! hashtable-size
    hashtable-update! imag-part inexact inexact->exact inexact?
    input-port? integer->char integer? lcm length let*-values let-values
    list list->string list->vector list-ref list-tail list? magnitude
    make-bytevector make-eq-hashtable make-eqv-hashtable make-hashtable
    make-list make-rectangular make-string make-vector map max member
    memq memv min mod mod0 newline null? number->string number?
    numerator open-input-file open-input-string open-output-file
    open-output-string output-port? pair? peek-char procedure? quotient
    raise raise-continuable rational? read read-char real-part real?
    remainder remq reverse set-car! set-cdr! sin sqrt string
    string->list string->number string->symbol string->utf8
    string-append string-copy string-downcase string-fill!
    string-for-each string-hash string-length string-map string-ref
    string-set! string-upcase string<=? string<? string=? string>=?
    string>? string? substring symbol->string symbol? tan truncate
    utf8->string values vector vector->list vector-fill! vector-for-each
    vector-length vector-map vector-ref vector-set! vector? void
    with-input-from-file with-input-from-string with-output-to-file
    with-output-to-string write write-char zero?
    ;; R20a: names written in the prelude over what it already had,
    ;; grouped as its section is (numbers, lists, characters and
    ;; strings, vectors, bytevectors).  endianness is syntax and is
    ;; listed in $rnrs-syntax as well.
    positive? negative? odd? even? round ceiling finite? infinite? nan?
    integer-valued? rational-valued? real-valued? exact-integer-sqrt
    div-and-mod div0-and-mod0 boolean=? symbol=? greatest-fixnum
    least-fixnum fixnum-width
    exists for-all find memp assp remp remove remv partition list-sort
    caaar cdaar cddar caaaar caaadr caadar caaddr cadaar cadadr caddar
    cdaaar cdaadr cdadar cdaddr cddaar cddadr cdddar cddddr
    char-ci=? char-ci<? char-ci>? char-ci<=? char-ci>=? string-ci=?
    string-ci<? string-ci>? string-ci<=? string-ci>=? char-upper-case?
    char-lower-case? char-foldcase string-foldcase
    vector-sort vector-sort!
    bytevector-copy bytevector-copy! bytevector-fill! bytevector->u8-list
    u8-list->bytevector bytevector-s8-ref bytevector-s8-set!
    bytevector-u16-ref bytevector-s16-ref bytevector-u16-set!
    bytevector-s16-set! bytevector-u32-ref bytevector-s32-ref
    bytevector-u32-set! bytevector-s32-set! bytevector-u64-ref
    bytevector-s64-ref bytevector-u64-set! bytevector-s64-set!
    bytevector-u16-native-ref bytevector-s16-native-ref
    bytevector-u16-native-set! bytevector-s16-native-set!
    bytevector-u32-native-ref bytevector-s32-native-ref
    bytevector-u32-native-set! bytevector-s32-native-set!
    bytevector-u64-native-ref bytevector-s64-native-ref
    bytevector-u64-native-set! bytevector-s64-native-set!
    bytevector-uint-ref bytevector-sint-ref bytevector-uint-set!
    bytevector-sint-set! bytevector->uint-list bytevector->sint-list
    uint-list->bytevector sint-list->bytevector endianness
    native-endianness
    ;; R20b: the fl and fx families, the bitwise procedures on exact
    ;; integers of any size, and string ports, also prelude definitions
    fl<=? fl>=? fl>? flabs flmax flmin flzero? flpositive? flnegative?
    flodd? fleven? flinteger? flfinite? flinfinite? flnan? flceiling
    flround fldiv flmod fldiv0 flmod0 fldiv-and-mod fldiv0-and-mod0
    flnumerator fldenominator flsin flcos fltan real->flonum fx+ fx- fx*
    fx=? fx<? fx>? fx<=? fx>=? fxzero? fxpositive? fxnegative? fxodd?
    fxeven? fxmax fxmin fxdiv fxmod fxdiv0 fxmod0 fxdiv-and-mod
    fxdiv0-and-mod0 fx+/carry fx-/carry fx*/carry fxnot fxand fxior
    fxxor fxif fxbit-count fxlength fxfirst-bit-set fxbit-set?
    fxcopy-bit fxbit-field fxcopy-bit-field fxarithmetic-shift
    fxarithmetic-shift-left fxarithmetic-shift-right fxrotate-bit-field
    fxreverse-bit-field bitwise-not bitwise-arithmetic-shift
    bitwise-bit-count bitwise-length bitwise-first-bit-set
    bitwise-bit-set? bitwise-if bitwise-copy-bit bitwise-bit-field
    bitwise-copy-bit-field bitwise-rotate-bit-field
    bitwise-reverse-bit-field open-string-output-port
    call-with-string-output-port open-string-input-port
    ;; R20c: case-lambda (syntax, also in $rnrs-syntax), the textual
    ;; port procedures and the hashtable extras
    case-lambda get-char lookahead-char get-line get-string-n
    get-string-n! get-string-all get-datum put-char put-string put-datum
    flush-output-port port-eof? textual-port? binary-port?
    call-with-port hashtable-copy hashtable-mutable? hashtable-clear!
    hashtable-entries hashtable-equivalence-function
    hashtable-hash-function symbol-hash string-ci-hash
    ;; R20d: the enumerations (define-enumeration is syntax, also in
    ;; $rnrs-syntax) and rationalize
    make-enumeration enum-set-universe enum-set-indexer
    enum-set-constructor enum-set->list enum-set-member?
    enum-set-subset? enum-set=? enum-set-union enum-set-intersection
    enum-set-difference enum-set-complement enum-set-projection
    define-enumeration rationalize
    ;; R20e: the syntactic record layer (record-type-descriptor is
    ;; syntax, also in $rnrs-syntax)
    record-type-descriptor record? record-rtd record-type-name
    record-type-parent record-type-uid record-type-generative?
    record-type-sealed? record-type-opaque? record-type-descriptor?
    record-predicate
    ;; R20f: conditions and exceptions (define-condition-type is
    ;; syntax, also in $rnrs-syntax), and hashtable? and port?, which
    ;; the prelude bound without the table naming them
    &assertion &condition &error &i/o &i/o-decoding &i/o-encoding
    &i/o-file-already-exists &i/o-file-does-not-exist
    &i/o-file-is-read-only &i/o-file-protection &i/o-filename
    &i/o-invalid-position &i/o-port &i/o-read &i/o-write
    &implementation-restriction &irritants &lexical &message
    &no-infinities &no-nans &non-continuable &serious &syntax &undefined
    &violation &warning &who assertion-violation? condition
    condition-accessor condition-irritants condition-predicate
    condition-who condition? define-condition-type error?
    i/o-decoding-error? i/o-encoding-error-char i/o-encoding-error?
    i/o-error-filename i/o-error-port i/o-error-position i/o-error?
    i/o-file-already-exists-error? i/o-file-does-not-exist-error?
    i/o-file-is-read-only-error? i/o-file-protection-error?
    i/o-filename-error? i/o-invalid-position-error? i/o-port-error?
    i/o-read-error? i/o-write-error?
    implementation-restriction-violation? irritants-condition?
    lexical-violation? make-assertion-violation make-error
    make-i/o-decoding-error make-i/o-encoding-error make-i/o-error
    make-i/o-file-already-exists-error
    make-i/o-file-does-not-exist-error make-i/o-file-is-read-only-error
    make-i/o-file-protection-error make-i/o-filename-error
    make-i/o-invalid-position-error make-i/o-port-error
    make-i/o-read-error make-i/o-write-error
    make-implementation-restriction-violation make-irritants-condition
    make-lexical-violation make-message-condition
    make-no-infinities-violation make-no-nans-violation
    make-non-continuable-violation make-serious-condition
    make-syntax-violation make-undefined-violation make-violation
    make-warning make-who-condition message-condition?
    no-infinities-violation? no-nans-violation?
    non-continuable-violation? serious-condition? simple-conditions
    syntax-violation-form syntax-violation-subform syntax-violation?
    undefined-violation? violation? warning? who-condition?
    with-exception-handler assertion-violation syntax-violation
    condition-message hashtable? port?
    ;; R20h: the IEEE accessors of bytevectors
    bytevector-ieee-single-ref bytevector-ieee-single-set!
    bytevector-ieee-single-native-ref bytevector-ieee-single-native-set!
    bytevector-ieee-double-ref bytevector-ieee-double-set!
    bytevector-ieee-double-native-ref bytevector-ieee-double-native-set!
    ;; and UTF-16 and UTF-32
    string->utf16 string->utf32 utf16->string utf32->string
    ;; R20i: binary ports over bytevectors
    open-bytevector-input-port open-bytevector-output-port
    call-with-bytevector-output-port get-u8 lookahead-u8 get-bytevector-n
    get-bytevector-n! get-bytevector-some get-bytevector-all put-u8
    put-bytevector
    ;; R20 (programs): exit and command-line, prelude definitions that
    ;; reach the host through the js bridge
    exit command-line
    ;; R124: make-polar, a prelude definition
    make-polar))

;; ---- the import map ----------------------------------------------
;;
;; A clause is a map from LOCAL NAME to BINDING IDENTITY, not a set of
;; names: (rename (rnrs) (car first)) forbids defining first and leaves
;; car free, and two imports of one spelling are legal exactly when
;; they are the same binding.  An identity is (library-string . name
;; there), so a re-export carries the same identity through both paths
;; and merging accepts it, while two genuinely different bindings under
;; one local name is the error this shape exists to catch.
(define *import-specs* '())
(define *import-map* '())

;; Which definitions are the PROGRAM's own.
;;
;; After the flat splice a definition is a definition: the prelude's
;; display, a library's, and the program's all arrive as top-level
;; forms and nothing in the result says which is which.  The import
;; rule governs only what the program wrote, so the answer has to be
;; recorded while it is still knowable -- during expansion, where the
;; clause marker says "the program's own forms start here" and the
;; library arm says "these are not".
;;
;; The names are collected now and judged after the map exists, which
;; is a landing later: collecting and checking cannot happen at the
;; same moment because the map is not built until expansion is done.
(define *program-form?* #f)
;; whether the program wrote an import clause at all, which is a
;; different question from whether the clause brought anything in
(define *program-clause?* #f)
(define *program-defines* '())
(define *program-forms* '())

(define (record-program-define! name kind loc)
  (when *program-form?*
    (set! *program-defines*
          (cons (list (unmark name) kind loc) *program-defines*))))

;; What a library exports is not always what it defines.  A name it
;; re-exports is the SAME binding as the one it imported, and identity
;; is exactly what the two-bindings-under-one-name rule compares -- so
;; giving a re-export the re-exporting library's own name made
;; importing both the origin and the re-exporter look like a collision
;; between two different bindings.  Tracing an export the library does
;; not define back through the library's own clause is what makes the
;; two agree.
(define *lib-provenance* '())
(define *provenance-seen* '())

(define (record-lib-origin! name f body)
  (let ((k (lib-name-string name)))
    (unless (assoc k *lib-provenance*)
      (set! *lib-provenance*
            (cons (list k
                        (append (library-defined-names body)
                                (body-macro-names body))
                        (if (and (pair? (cdddr f)) (pair? (cadddr f))
                                 (symbol? (car (cadddr f)))
                                 (eq? (unmark (car (cadddr f))) 'import))
                            (cdr (cadddr f))
                            '()))
                  *lib-provenance*)))))

;; A library that names itself somewhere up its own import chain would
;; otherwise be followed forever, so a library already on the chain
;; answers for the name itself.
(define (binding-origin lib name)
  (let ((e (assoc lib *lib-provenance*)))
    (cond
     ((not e) (cons lib name))
     ((memq name (cadr e)) (cons lib name))
     ((member lib *provenance-seen*) (cons lib name))
     (else
      (let ((saved *provenance-seen*))
        (set! *provenance-seen* (cons lib *provenance-seen*))
        (let scan ((specs (caddr e)))
          (cond
           ((not (pair? specs))
            (set! *provenance-seen* saved)
            (cons lib name))
           (else
            (let ((b (assq name (import-spec-bindings (car specs)))))
              (cond
               (b (set! *provenance-seen* saved) (cdr b))
               (else (scan (cdr specs))))))))))))) 

(define (import-binding-set target)
  (let ((n (map unmark target)))
    (cond
     ((equal? n '(rnrs))
      (map (lambda (x) (cons x (cons "rnrs" x))) $rnrs-exports))
     ((and (pair? n) (eq? (car n) 'rnrs))
      ;; the silence ends here: this used to be accepted and quietly
      ;; mean the whole of (rnrs)
      (errorf 'goeteia
              "component libraries of (rnrs) are not supported; write (rnrs):"
              target))
     (else
      (let ((e (assoc (lib-name-string target) *lib-exports*)))
        (if e
            (map (lambda (x)
                   (cons (unmark x) (binding-origin (car e) (unmark x))))
                 (cdr e))
            '()))))))

;; ---- what the EXPANDER needs to know before it expands ----------
;;
;; Per identifier it is about to expand: is this spelling a keyword or
;; a variable here, which transformer if it is a keyword, and which
;; binding a syntax-rules literal denotes.  That is strictly less than
;; the full map -- a value reference's meaning does not change what the
;; expander PRODUCES, only what its output later resolves to -- so this
;; much is built before expansion and the rest stays after.
;;
;; An entry is (spelling kind origin-name identity), with kind one of
;; `keyword' or `variable'.  origin-name is the spelling the binding
;; has where it was DEFINED, which is what a renamed keyword has to
;; dispatch on: (rename (rnrs) (if when-else)) must send `when-else'
;; to the `if' arm, and (rename (m) (dbl double)) must find (m)'s
;; transformer, which is registered under `dbl'.
(define *expand-table* '())

(define (expand-entry spelling)
  (assq spelling *expand-table*))
(define (entry-kind e) (cadr e))
(define (entry-origin e) (caddr e))
(define (entry-identity e) (cadddr e))

;; A binding is a keyword if the scope it came from defines it with
;; define-syntax, or if it is one of (rnrs)'s syntactic exports.  Both
;; questions are answerable before expansion: collect-macros! has
;; already walked every library, and core syntax is a constant.
;; A macro's scope is the library NAME as a list and an identity's
;; library is its printed string, so the comparison goes in the
;; printing direction: there is no inverse of lib-name-string and
;; inventing one would be a second spelling of the same fact.
;; (rnrs)'s syntactic exports, which is a WIDER set than $core-syntax:
;; that list exists to exempt what the expander's own output contains,
;; and guard, assert, let-values and let*-values are none of its
;; business but are still syntax.  Measured rather than recalled -- a
;; name with no value binding is one an alias cannot express, and
;; taking (define x <name>) for every export named exactly these plus
;; `apply'.
(define $rnrs-syntax
  '(=> and assert begin case cond define define-record-type
    define-syntax do else guard if lambda let let* let*-values
    let-values letrec letrec* or parameterize quasiquote quote set!
    syntax-rules unless unquote unquote-splicing when endianness
    case-lambda define-enumeration record-type-descriptor
    define-condition-type not))

(define (identity-keyword? id)
  (let ((lib (car id)) (name (cdr id)))
    (if (string=? lib "rnrs")
        (and (memq name $rnrs-syntax) #t)
        (let scan ((ms *macros*))
          (and (pair? ms)
               (or (and (eq? (car (car ms)) name)
                        (let ((sc (macro-scope (cdr (car ms)))))
                          (and sc (pair? sc)
                               (string=? (lib-name-string sc) lib))))
                   (scan (cdr ms))))))))

;; Every clause the program writes, read from the form list before a
;; thing is expanded.  A clause inside a top-level (begin ...) counts:
;; that is how a program imports a library it defines itself, and the
;; expander has to know about those bindings as much as any other.
(define (program-clause-specs forms)
  (let loop ((fs forms) (acc '()))
    (cond
     ((not (pair? fs)) acc)
     ((and (pair? (car fs)) (symbol? (car (car fs)))
           (eq? (unmark (car (car fs))) 'import))
      (loop (cdr fs) (append acc (cdr (car fs)))))
     ((and (pair? (car fs)) (symbol? (car (car fs)))
           (eq? (unmark (car (car fs))) 'begin))
      (loop (cdr fs) (loop (cdr (car fs)) acc)))
     (else (loop (cdr fs) acc)))))

;; A VARIABLE cannot be imported under a spelling a top-level
;; definition cannot take ($undefinable-at-top-level), apply excepted:
;; it is the same rule's second entry.  Wherever such a spelling is
;; recognised -- a head after expansion, a cond clause's else or =>, a
;; quasiquote's unquote -- it is read as the form or the auxiliary and
;; not as the variable, so the import is refused where it is written,
;; by name.  Judged per entry of the table, so a rename, a prefix or any
;; other clause that produces such a spelling counts.  apply, call/cc
;; and call-with-current-continuation reach the variable in every
;; position and are accepted.  A keyword imported under another
;; keyword's name (a swap) is not a variable and is not affected; a
;; spelling imported both ways is the import conflict rule's.
(define (unimportable-as-variable? spelling)
  (and (memq spelling $undefinable-at-top-level)
       (not (eq? spelling 'apply))))

(define (build-expand-table specs)
  (map (lambda (b)
         (let* ((spelling (car b))
                (id (cdr b))
                (kw (identity-keyword? id)))
           (when (and (not kw) (unimportable-as-variable? spelling))
             (errorf 'goeteia
                     (string-append "this names a core form, and a variable"
                                    " cannot be imported under it;"
                                    " choose another name:")
                     spelling))
           (list spelling (if kw 'keyword 'variable) (cdr id) id)))
       (merge-import-bindings specs)))

;; R6RS 7.1: every identifier an only, an except or a rename names must
;; be in the set it applies to, and naming one that is not is a syntax
;; violation.  Ignored, it let a misspelt except remove nothing and say
;; nothing, and an only naming a missing identifier import less than it
;; appeared to.  The set is the one this level applies to, after every
;; inner level, so only naming what an inner except removed, or except
;; naming the unprefixed spelling of what an inner prefix renamed, is
;; refused as well.
(define (import-set-provides! tag base names)
  (for-each
   (lambda (n)
     (unless (assq n base)
       (errorf 'goeteia
               (string-append "(" (symbol->string tag)
                              " ...) names an identifier its import set"
                              " does not provide:")
               n)))
   names))

(define (import-spec-bindings spec)
  (let ((tag (and (pair? spec) (symbol? (car spec)) (unmark (car spec)))))
    (case tag
      ((except)
       (let ((base (import-spec-bindings (cadr spec)))
             (drop (map unmark (cddr spec))))
         (import-set-provides! 'except base drop)
         (filter (lambda (b) (not (memq (car b) drop))) base)))
      ((only)
       (let ((base (import-spec-bindings (cadr spec)))
             (keep (map unmark (cddr spec))))
         (import-set-provides! 'only base keep)
         (filter (lambda (b) (memq (car b) keep)) base)))
      ((rename)
       ;; the original is freed and the alias is bound, which is why
       ;; defining the original after a rename is legal
       (let* ((base (import-spec-bindings (cadr spec)))
              (pairs (map (lambda (pr) (cons (unmark (car pr)) (unmark (cadr pr))))
                          (cddr spec)))
              (olds (map car pairs)))
         (import-set-provides! 'rename base olds)
         (fold-left (lambda (acc pr)
                      (let ((e (assq (car pr) base)))
                        (if e (cons (cons (cdr pr) (cdr e)) acc) acc)))
                    (filter (lambda (b) (not (memq (car b) olds))) base)
                    pairs)))
      ((prefix)
       ;; Supported now, and what made it impossible is gone.  A
       ;; prefixed name used to need an alias binding to exist, the
       ;; aliases for a prefix are the whole export set, the driver
       ;; could not enumerate it, and generating them here would have
       ;; defined a name the map brings in -- refused by this same
       ;; slice.  With rename as RESOLUTION there is no alias to
       ;; generate: a prefixed spelling denotes the origin, and the
       ;; expander rewrites references to it like any other rename.
       (let ((base (import-spec-bindings (cadr spec)))
             (pre (symbol->string (unmark (caddr spec)))))
         (map (lambda (b)
                (cons (string->symbol
                       (string-append pre (symbol->string (car b))))
                      (cdr b)))
              base)))
      (else (import-binding-set spec)))))

;; A program may not define a name its own clause brings in.  The
;; message carries the provenance and the spelling that makes the
;; definition legal, because the author's next question is always
;; "then how do I define it".
;; Each scope is judged against ITS OWN clause: a library body answers
;; to the library's imports, the program to the program's.  R6RS gives
;; a library body no exemption, and treating one as exempt would leave
;; the legal form of "a library redefines a name it excluded"
;; unreachable.
(define *judgement-units* '())

;; The macro names each library defines.  expanded-defined-names sees
;; `define' and nothing else, and by the time a library's scope closes
;; its macro definitions have already been consumed -- so a library
;; that defines a macro and mentions the name has no record that it
;; owns it.  collect-macros! walks the body before expansion, which is
;; the last moment the definitions are there to be counted.
(define *scope-macro-names* '())

(define (scope-macro-names name)
  (let ((e (assoc name *scope-macro-names*)))
    (if e (cdr e) '())))

;; The scope's NAME rides along so a diagnostic can say whose clause
;; failed to bring a name in.  Without it every unbound message reads
;; the same whether the program or some library three levels down is
;; the one missing the import, and the reader cannot tell which file to
;; open.
(define (record-judgement-unit! map defines forms who)
  (set! *judgement-units*
        (cons (list map defines forms who) *judgement-units*)))

(define (refuse-imported-definitions! map defines)
  (for-each
   (lambda (d)
     (let ((b (assq (car d) map)))
       (when b
         ;; Literal message, irritants after it -- the convention every
         ;; other errorf in this file follows, so the two hosts word a
         ;; diagnostic the same way and test/reader-diagnostics.mjs can
         ;; compare the bodies.
         (errorf 'goeteia
                 "imported name may not be defined; exclude it with except:"
                 (car d) (car (cdr b)) (caddr d)))))
   (reverse defines)))

;; Assigning to an imported variable is refused for the same reason
;; defining one is: the program does not own that binding.  A LOCAL of
;; the same spelling is untouched, which is why this walk carries the
;; bound names rather than matching on the spelling alone.
(define *assignment-map* '())

(define (refuse-imported-assignment! form bound)
  (cond
   ((not (pair? form)) #f)
   ((macro-def? form) #f)
   ((not (symbol? (car form)))
    (walk-forms-for-set! form bound))
   ((eq? (resolve-tag (car form)) 'quote) #f)
   ((and (eq? (resolve-tag (car form)) 'set!)
         (pair? (cdr form)) (symbol? (cadr form)))
    (let ((n (unmark (cadr form))))
      (unless (memq (cadr form) bound)
        (let ((b (assq n *assignment-map*)))
          (when b
            (errorf 'goeteia
                    "imported name may not be assigned; exclude it with except:"
                    n (car (cdr b))))))
      (when (pair? (cddr form))
        (refuse-imported-assignment! (caddr form) bound))))
   ((and (eq? (resolve-tag (car form)) 'lambda) (pair? (cdr form)))
    (let ((inner (append (binder-names (cadr form)) bound)))
      (walk-forms-for-set! (cddr form) inner)))
   ((and (eq? (resolve-tag (car form)) 'let) (pair? (cdr form)))
    (let* ((named (symbol? (cadr form)))
           (bs (if named (caddr form) (cadr form)))
           (body (if named (cdddr form) (cddr form)))
           (names (let f ((l bs))
                    (if (pair? l)
                        (if (pair? (car l)) (cons (car (car l)) (f (cdr l))) (f (cdr l)))
                        '()))))
      (walk-forms-for-set! (let-binding-inits bs) bound)
      (walk-forms-for-set! body (append names bound))))
   (else (walk-forms-for-set! (cdr form) bound))))

(define (walk-forms-for-set! fs bound)
  (cond ((pair? fs)
         (refuse-imported-assignment! (car fs) bound)
         (walk-forms-for-set! (cdr fs) bound))
        (else #f)))

(define (refuse-imported-assignments! map forms)
  (set! *assignment-map* map)
  (for-each (lambda (f) (refuse-imported-assignment! f '()))
            (reverse forms)))

;; A reference the scope's clause does not bring in is unbound, at
;; compile time, in call and value position alike.  Four things are NOT
;; program references and must not trip it:
;;
;;   an intrinsic head            the compiler put it there
;;   a compiler-introduced token  likewise -- it carries its own scope
;;   a name the scope defines     including the bindings a record makes
;;   a primitive no library exports   the implementation's own vocabulary
;;
;; The last is the allowance: the manifest decides which names a clause
;; governs, so a primitive outside it is reachable and a primitive
;; inside it (car, cdr) is governed like any other name.
;; R6RS core syntax, which the reference check MUST NOT judge.
;;
;; The check runs after expansion, and by then `if' and `begin' and
;; `set!' are mostly the EXPANDER'S output, not the program's text:
;; `and' expands to `if', `letrec' to `begin' and `set!', a record type
;; to several of them.  A post-expansion walk cannot tell the program's
;; `if' from the one `and' just produced, so judging these names here
;; refuses legal programs -- (import (only (rnrs) and)) (and #t #t) was
;; refused for an `if' the program never wrote.
;;
;; They are still governed where the question IS decidable: a program
;; that DEFINES `case' or `if' is refused, because a definition is the
;; program's own text and is judged before any of this.
(define $core-syntax
  '(and begin case cond define define-record-type define-syntax do
    else if lambda let let* letrec letrec* or parameterize
    quasiquote quote set! syntax-rules unless unquote
    unquote-splicing when =>))

;; A token a macro's template introduced is judged where the template
;; was WRITTEN, not where it was used: a library whose clause excludes
;; car may not write car in a template and have it resolve in the
;; caller's scope.  Exempting every introduced token, as this did, let
;; a library reach past its own clause through a macro.
;;
;; A scope with no recorded unit stays exempt -- the prelude's
;; introductions and the compiler's own have no clause to be judged
;; against, and inventing one for them would refuse the expander's own
;; output.
(define *scope-maps* '())

(define (intro-token-answer ic)
  (let ((e (assoc (cdr ic) *scope-maps*)))
    (or (not e)
        (bound-in-scope? (car ic) (cadr e) (caddr e)))))

;; The scope's own answer, with no appeal to the scope the form is
;; being read in.  Kept apart from reference-bound? because an
;; introduced token's verdict has to be FINAL: folding it in as one
;; disjunct meant a token its own scope refused fell through to the
;; caller's map and was accepted there, which is the whole of what
;; this rule is meant to stop.
(define (bound-in-scope? n map defined)
  (or (memq n $core-syntax)
      (assq n map)
      ;; defined is the scope's table of the names it defines
      (hashtable-contains? defined n)
      (and (memq n primitives) (not (memq n $rnrs-exports)))
      (and (scope-binds? *prelude-scope* n)
           (not (memq n $rnrs-exports)))))

(define (reference-bound? r map defined bound)
  (or (not (symbol? r))
      (memq r bound)
      ;; One answer, not a chain of chances: an introduced token is
      ;; judged in the scope that wrote it and that verdict stands.
      (let ((ic (intro-context r)))
        (if ic
            (intro-token-answer ic)
            (bound-in-scope? (unmark r) map defined)))))

(define (check-references! form bound map defined where)
  (cond
   ((symbol? form)
    (unless (reference-bound? form map defined bound)
      ;; "unbound variable:" is the wording the old path used and the
      ;; wording test/reader-diagnostics.mjs compares across hosts; the
      ;; scope follows as an irritant so the reader knows whose clause
      ;; failed to bring the name in.
      (if (and (eq? where 'the-program) (not *program-clause?*))
          ;; A program that wrote no clause imports NOTHING, so the
          ;; first name it uses is unbound and so is every other one.
          ;; Saying only "unbound variable: display" sends the reader
          ;; hunting for a typo; the cause is that the program never
          ;; began with an import form, and that is what to say.
          (errorf 'goeteia
                  (string-append
                   "unbound variable: no import clause -- a program "
                   "begins with an import form:")
                  (unmark form) where)
          (errorf 'goeteia "unbound variable:" (unmark form) where))))
   ((not (pair? form)) #f)
   ;; A macro definition is not code: its patterns and templates are
   ;; data until something applies it, and the wildcard `_' inside a
   ;; syntax-rules pattern is not a reference to anything.  Top-level
   ;; macro definitions never reach here because expand-forms drops
   ;; them, but a LIBRARY body goes through xpand*, which does not --
   ;; so a library's macros arrive here intact.
   ((macro-def? form) #f)
   ((intrinsic? (car form))
    (walk-refs (cdr form) bound map defined where))
   ((not (symbol? (car form)))
    (walk-refs form bound map defined where))
   ((eq? (resolve-tag (car form)) 'quote) #f)
   ;; (export name ...) declares, it does not reference
   ((eq? (resolve-tag (car form)) 'export) #f)
   ;; Assigning an imported variable is refused here rather than in a
   ;; walker of its own.  The old one kept its own lexical accounting
   ;; and knew only lambda and let, so a parameter, an internal
   ;; definition or a case-lambda formal spelled like an imported name
   ;; was read as the import itself and the program was refused for
   ;; assigning its own binding.  There is one walker now, and the
   ;; accounting it already does is the accounting this rule needs.
   ((and (eq? (resolve-tag (car form)) 'set!)
         (pair? (cdr form)) (symbol? (cadr form)))
    (unless (memq (cadr form) bound)
      (let ((b (assq (unmark (cadr form)) *assignment-map*)))
        (when b
          (errorf 'goeteia
                  "imported name may not be assigned; exclude it with except:"
                  (unmark (cadr form)) (car (cdr b))))))
    (walk-refs (cdr form) bound map defined where))
   ((and (eq? (resolve-tag (car form)) 'lambda) (pair? (cdr form)))
    (walk-refs (cddr form)
               (body-bound (cddr form)
                           (append (binder-names (cadr form)) bound))
               map defined where))
   ((and (eq? (resolve-tag (car form)) 'let) (pair? (cdr form)))
    (let* ((named (symbol? (cadr form)))
           (bs (if named (caddr form) (cadr form)))
           (body (if named (cdddr form) (cddr form)))
           (names (let f ((l bs))
                    (if (pair? l)
                        (if (pair? (car l)) (cons (car (car l)) (f (cdr l))) (f (cdr l)))
                        '())))
           (inner (body-bound body
                              (append names
                                      (if named (list (cadr form)) '())
                                      bound))))
      (walk-refs (let-binding-inits bs) bound map defined where)
      (walk-refs body inner map defined where)))
   ((and (eq? (resolve-tag (car form)) '%loop)
         (pair? (cdr form)) (pair? (cddr form)) (pair? (cdddr form)))
    (let ((inner (body-bound (cdr (cdddr form))
                            (cons (cadr form)
                                  (append (caddr form) bound)))))
      (walk-refs (cadddr form) bound map defined where)
      (walk-refs (cdr (cdddr form)) inner map defined where)))
   ((and (eq? (resolve-tag (car form)) 'define) (pair? (cdr form)))
    (let ((target (cadr form)))
      (walk-refs (cddr form)
                 (body-bound (cddr form)
                             (if (pair? target)
                                 (append (binder-names (cdr target)) bound)
                                 bound))
                 map defined where)))
   (else (walk-refs form bound map defined where))))

(define (walk-refs fs bound map defined where)
  (cond ((pair? fs)
         (check-references! (car fs) bound map defined where)
         (walk-refs (cdr fs) bound map defined where))
        ((symbol? fs) (check-references! fs bound map defined where))
        (else #f)))

;; Each form is judged inside $with-loc, so a diagnostic carries the
;; at-line the old unbound path carried.  The check runs after
;; expansion, outside the dynamic extent that used to supply it, so
;; without this the position is simply absent -- which six subtests of
;; test/reader-diagnostics.mjs read as "this host prints no at-line".
;; The old path reported from compile-toplevel-fn, whose loc carries
;; the enclosing DEFINITION'S name -- library forms splice, so their
;; defines all share the library's line and only the name narrows it.
;; A bare line is therefore a different diagnostic, not a shorter one,
;; and the cell compares the shape across hosts.
(define (judge-loc f)
  (let ((l (form-loc f)))
    (and l
         (if (and (pair? f) (pair? (cdr f))
                  (eq? (unmark (car f)) 'define))
             (string-append l " (" (symbol->string
                                    (unmark (def-name f))) ")")
             l))))

(define (judge-one-form! f map defined who)
  ($with-loc (judge-loc f)
             (lambda ()
               (check-references! f '() map defined who))))

(define (judge-scopes!)
  ;; every scope's map, so a token introduced by one scope's macro can
  ;; be judged in that scope while another scope's forms are being read
  ;;
  ;; What a scope defines is one table per scope, built here once and
  ;; shared by every form the scope judges.  The list of names used to
  ;; be rebuilt for each form and then searched for each reference,
  ;; N-squared in a scope of N definitions.
  (set! *scope-maps*
        (map (lambda (u)
               (let ((defined (make-eq-hashtable)))
                 (for-each (lambda (d) (hashtable-set! defined (car d) #t))
                           (cadr u))
                 (list (cadddr u) (car u) defined)))
             *judgement-units*))
  (for-each (lambda (u)
              (refuse-imported-definitions! (car u) (cadr u))
              (set! *assignment-map* (car u))
              ;; A reference the scope's clause does not bring in is
              ;; unbound here, before dead-code elimination, in call
              ;; and value position alike.  Turning this on cost five
              ;; passes over the whole suite: 179 red, then 128, then
              ;; 37, then 24, then 12 -- and every drop was a cause,
              ;; not a tweak.  The suite is the measurement for a check
              ;; that touches every reference in the tree; seven
              ;; hand-written programs said it was fine when 179 cells
              ;; said otherwise.
              (let ((defined (caddr (assq (cadddr u) *scope-maps*))))
                (for-each (lambda (f)
                            (judge-one-form! f (car u) defined (cadddr u)))
                          (reverse (caddr u)))))
            (reverse *judgement-units*)))
(define (merge-import-bindings specs)
  (fold-left
   (lambda (acc spec)
     (fold-left
      (lambda (a b)
        (let ((prior (assq (car b) a)))
          (cond
           ((not prior) (cons b a))
           ((equal? (cdr prior) (cdr b)) a)
           (else
            (errorf 'goeteia
                    "two different bindings imported under one name:"
                    (car b))))))
      acc
      (import-spec-bindings spec)))
   '()
   specs))

(define primitives
  '(+ - * quotient remainder = < %eq %lt %le eq? cons car cdr pair? null? zero?
    set-car! set-cdr! fixnum? char? string? symbol? boolean? procedure?
    flonum? fl+ fl- fl* fl/ fl=? fl<? flsqrt flfloor fltruncate
    fixnum->flonum %fl->fx
    %fl->bits16 %bits16->fl %single->bits16 %bits16->single
    %bignum? %make-bignum %bignum-sign %bignum-limbs
    %big-add %big-neg %big-mul %big-quot %big-rem
    %big-lt %big-eq %big-norm %fx->big %big->fl %big->str
    %ratio? %make-ratio %ratio-num %ratio-den
    %complex? %make-complex %cx-re %cx-im
    %path-byte %open-read %open-write %fread %fwrite %fclose
    %js-ref? %js-arg-byte %js-global %js-get %js-set! %js-push
    %js-call %js-new %js-string %js-str-len %js-str-byte
    %js-number %js-to-number %js-eq %js-bool %js-undefined
    %js-fn %js-cb-argc %js-cb-arg %js-cb-ret %js-await
    char->integer %integer->char
    string-length string-ref symbol->string
    string-set! eof-object eof-object?
    bitwise-and bitwise-ior bitwise-xor
    bitwise-arithmetic-shift-left bitwise-arithmetic-shift-right
    vector? vector-length vector-ref vector-set!
    bytevector? bytevector-length bytevector-u8-ref bytevector-u8-set!
    %make-vector %make-bytevector
    %record %record? %record-ref %record-set! %recbase? %record-rtd
    %write-byte %read-byte %make-string %make-symbol %interned-symbols
    %mem-u8-ref %mem-u8-set! %mem-i32-ref %mem-i32-set!
    %mem-f32-ref %mem-f32-set! %mem-f64-ref %mem-f64-set!
    %mem-size %mem-grow
    %f32x4-add! %f32x4-sub! %f32x4-mul! %f32x4-scale! %f32x4-axpy!
    %f32x4-dot
    %unreachable %throw-k))

(define (compile-exp e locals cell tail?)
  (cond
   ((and (integer? e) (exact? e) (fits-fixnum? e)) (emit-fixnum e))
   ((number? e) (compile-datum e))
   ((boolean? e) (global-get (if e G-TRUE G-FALSE)))
   ((char? e) (emit-char e))
   ((string? e) (global-get (intern! 'str e)))
   ((symbol? e) (compile-ref e locals cell))
   ((pair? e)
    (case (resolve-tag (car e))
      ((quote)
       (let ((d (cadr e)))
         (if (literal-token? d)
             (global-get (literal-slot d))
             (compile-datum (strip-marks d)))))
      ((if) (compile-if e locals cell tail?))
      ((let) (compile-let e locals cell tail?))
      ((%loop) (compile-%loop e locals cell tail?))
      ((begin) (compile-body (cdr e) locals cell tail?))
      ((lambda) (compile-lambda (cadr e) (cddr e) locals cell))
      ((set!) (compile-global-set e locals cell))
      ((apply) (compile-apply e locals cell tail?))
      ((call/cc call-with-current-continuation)
       (compile-callcc e locals cell))
      (else (compile-app e locals cell tail?))))
   (else (errorf 'goeteia "cannot compile:" e))))

;; An unbound name that is really a number the reader could not read:
;; the self-hosted reader has no exponent syntax, so 1e-3 arrives here
;; as a symbol and the bare "unbound variable" names a cause nobody
;; guesses.  Shape: an optional sign, then digits and dots with at
;; least one digit, then e or E, an optional sign, and digits to the
;; end.  Ordinary names that merely contain an e (elf-3, vec3) fail
;; the very first test, since they do not start like a number.
(define (compile-ref e locals cell)
  ;; lexical bindings are found by identity; unbound marked
  ;; identifiers resolve like the identifier they renamed
  (let ((slot (assq e locals)))
    (if slot
        (cond
         ((memv (cdr slot) *f64-slots*)
          ;; an f64 slot referenced generically: box it here
          (list (local-get (cdr slot)) (struct-new TY-FLONUM)))
         ((memv (- -100000 (cdr slot)) *f64-slots*)
          ;; an i32 slot: a fixnum by construction, box it
          (list (local-get (cdr slot)) (wrap-int)))
         (else (local-get (cdr slot))))
        (let* ((r (unmark e))
               (v (assq-marked e *vars*)))
          (if v
              (global-get (cdr v))
              (let ((f (assq-marked e *fns*)))
                (if f
                    (compile-fn-value (car f) (cdr f))
                    (let ((p (assq r prim-arity)))
                      (if p
                          (compile-prim-value r (cdr p))
                          (errorf 'goeteia "unbound variable:" e))))))))))

;; A primitive used as a VALUE: one eta-expansion, held in a global,
;; however many times the name is referenced -- the same rule as
;; compile-fn-value, for the same reason.  `(eq? car car)' is true in
;; R6RS and in Chez; synthesizing the wrapper at each reference site
;; made it false, and made `car' unfindable in a list or an
;; eq-hashtable that held it.
;;
;; It shares *wrappers* and the `fn' interning key with user functions,
;; and the two cannot collide: the *fns* lookup above runs BEFORE this
;; one, so a name that a module defines at top level never reaches
;; here, and a name that reaches here is not defined in that module.
;;
;; Only the VALUE path goes through the global.  A direct call `(car x)'
;; is compiled as the primitive it is, with no closure and no
;; indirection -- that is the hot path, and this changes nothing on it.
(define (compile-prim-value name arity)
  (if (assq name *wrappers*)
      (global-get (intern! 'fn name))
      (if (nary? name)
          (compile-nary-value name)
          (compile-fixed-prim-value name arity))))

;; An n-ary primitive as a value is a VARIADIC closure: `+' called
;; directly takes any number of arguments, so `+' passed to `map' or
;; reached through `apply' has to as well.  A two-argument eta-expansion
;; answered 3 for `(apply + (list 1 2 3))' -- a wrong answer with no
;; error, which is the worst of the three outcomes.
;;
;; The body folds with the SAME binary operation the direct call folds
;; with, and takes the zero- and one-argument answers from prim-nary,
;; so there is one statement of what n-ary means and four readers of
;; it: the direct call and the value form, in each of the two backends.
;; It references only primitives, never a prelude procedure: dead-code
;; elimination runs over the source, where this body does not exist
;; yet, so a prelude name here would be pruned out from under it.
(define (compile-nary-value name)
  (let* ((idx (alloc-fn!))
         (a (gensym "a"))
         (acc (gensym "acc"))
         (l (gensym "l"))
         (lp (gensym "lp"))
         (zero (nary-zero name))
         (body
          (list
           (list 'if (list (intrinsic-for 'null?) a)
                 ;; no zero-argument answer means the call must fail
                 ;; rather than invent one.  KNOWN GAP: this failure is
                 ;; not equivalent to the direct call's.  `(-)' written
                 ;; out is a named compile-time error; reached through
                 ;; the value form it is an unreachable trap on wasm and
                 ;; a "wrong argument count" on js -- a runtime failure
                 ;; that does not name the primitive.  Deliberate, not
                 ;; an oversight: naming it would need the name to
                 ;; survive into the lifted body.
                 (if zero zero (list '%unreachable))
                 (list 'if (list (intrinsic-for 'null?)
                                 (list (intrinsic-for 'cdr) a))
                       (case (nary-unary name)
                         ((negate)
                          (list (intrinsic-for '-) 0 (list (intrinsic-for 'car) a)))
                         ;; the binary operation with its identity, so
                         ;; the one argument is checked as two are
                         ((with-zero)
                          (list name zero (list (intrinsic-for 'car) a)))
                         (else (list (intrinsic-for 'car) a)))
                       (list '%loop lp (list acc l)
                             (list (list (intrinsic-for 'car) a)
                                   (list (intrinsic-for 'cdr) a))
                             (list 'if (list (intrinsic-for 'null?) l)
                                   acc
                                   (list lp
                                         (list name acc (list (intrinsic-for 'car) l))
                                         (list (intrinsic-for 'cdr) l)))))))))
    (lift-variadic! idx '() a body '() #f)
    (if (memq name '(bitwise-and bitwise-ior bitwise-xor))
        ;; two entries (ledger R97): a call of two arguments takes the
        ;; typed entry, the binary operation, and allocates nothing
        (let ((tidx (alloc-fn!))
              (x (gensym "x"))
              (y (gensym "y")))
          (lift-fixed! tidx (list x y) (list (list name x y)) '())
          (set! *wrappers* (cons (list name tidx idx 2 #f) *wrappers*)))
        (set! *wrappers* (cons (list name idx idx 0 #t) *wrappers*)))
    (global-get (intern! 'fn name))))

(define (compile-fixed-prim-value name arity)
  (let ((idx (alloc-fn!))
        (ps (map (lambda (i) (gensym "p")) (nums-below arity))))
        ;; the eta-expansion closes over nothing, so its environment is
        ;; G-NULL and the closure is a constant -- which is what lets it
        ;; live in a global initializer
    (lift-fixed! idx ps (list (cons name ps)) '())
    (let ((gidx (adapter! arity)))
      (set! *wrappers* (cons (list name idx gidx arity #f) *wrappers*))
      (global-get (intern! 'fn name)))))

;; walk an argument list held in local t, pushing n elements.  Every
;; generic entry is (closure, argument list) in locals 0 and 1, and a
;; list shorter than n -- or, when exact?, longer -- calls $wrong-count
;; with the two, n and whether more are taken, and returns what it
;; answers, which is never: it raises &assertion (ledger R65).  A pair
;; is tested before it is read, so a short list no longer traps on the
;; cast.
(define (wrong-count-unless test n exact?)
  (list test OP-I32-EQZ
        #x04 #x40
        (local-get 0) (local-get 1) (emit-fixnum n) (emit-fixnum (if exact? 0 1))
        (generic-call '$wrong-count) #x0F
        #x0B))
(define (unpack-args t n exact?)
  (list
   (map (lambda (_)
          (list (wrong-count-unless (list (local-get t) (ref-test TY-PAIR))
                                    n exact?)
                (local-get t) (ref-cast TY-PAIR) (struct-get TY-PAIR 0)
                (local-get t) (ref-cast TY-PAIR) (struct-get TY-PAIR 1)
                (local-set t)))
        (nums-below n))
   (if exact?
       (wrong-count-unless (list (local-get t) (global-get G-NULL) OP-REF-EQ)
                           n exact?)
       '())))

;; the shared generic entry for fixed-arity closures: unpack the
;; argument list and forward to the fast entry
(define (adapter! arity)
  (let ((a (assv arity *adapters*)))
    (if a
        (cdr a)
        (let ((idx (alloc-fn!))
              (tys (clos-ty arity)))
          (set! *adapters* (cons (cons arity idx) *adapters*))
          (record-fn!
           idx
           (list TY-FNG 2 1 '()
                 (let ((t 2))
                   (list (local-get 0) (ref-cast (cdr tys))
                         (local-get 1) (local-set t)
                         (unpack-args t arity #t)
                         (local-get 0) (ref-cast (cdr tys))
                         (struct-get (cdr tys) 0)
                         #x15 (uleb (car tys)))))) ; return_call_ref
          idx))))

(define (compile-fn-value name entry)
  ;; A top-level function used as a value: wrap it in a closure -- ONE
  ;; closure, held in a global, however many times the name is
  ;; referenced.
  ;;
  ;; This is a semantic requirement, not an optimization.  A variable
  ;; names one object: R6RS says `(eq? f f)' is true, and the JS target
  ;; and the Chez host both say so.  Allocating a fresh closure at each
  ;; reference made `(eq? f f)' false for a `(define (f x) ...)' while
  ;; `(define f (lambda ...))' stayed true, so two spellings of the same
  ;; binding disagreed -- and `memq' could not find a procedure in a
  ;; list holding it, nor a hashtable key on one.  The global also costs
  ;; less: a reference is one `global.get' instead of four instructions
  ;; and an allocation.
  (let ((idx (car entry))
        (nfixed (cadr entry))
        (variadic? (caddr entry))
        (w (assq name *wrappers*)))
    (if w
        (global-get (intern! 'fn name))
        (let ((widx (alloc-fn!)))
          (if variadic?
              ;; generic-only wrapper: unpack the fixed arguments,
              ;; pass the remainder as the rest list
              (let ((t 2)
                    (companion (two-entry-companion name)))
                (record-fn!
                 widx
                 (list TY-FNG 2 1 '()
                       (list (local-get 1) (local-set t)
                             (unpack-args t nfixed #f)
                             (local-get t)
                             #x12 (uleb idx))))   ; return_call f
                (if (and companion (assq companion *fns*))
                    ;; two entries (ledger R97): the closure is one of
                    ;; arity two, whose typed entry tail-calls the
                    ;; two-argument companion and whose generic entry is
                    ;; the wrapper above
                    (let ((cidx (cadr (assq companion *fns*)))
                          (tidx (alloc-fn!))
                          (tys (clos-ty 2)))
                      (record-fn!
                       tidx
                       (list (car tys) 3 0 '()
                             (list
                              ;; the numeric ones compare two fixnums
                              ;; here, in i32 on the tagged values, and
                              ;; call the companion only otherwise: a
                              ;; character is an i31 too, told by its
                              ;; low bit, and goes to the companion,
                              ;; which refuses it (M58 rule 7)
                              (let ((cmp (assq-ref name
                                                   '(($nary= . #x46) ($nary< . #x48)
                                                     ($nary> . #x4A) ($nary<= . #x4C)
                                                     ($nary>= . #x4E)))))
                                (if cmp
                                    (list (local-get 1) (gc-op #x14 T-I31)
                                          (local-get 2) (gc-op #x14 T-I31)
                                          #x71
                                          #x04 #x40
                                          (local-get 1) (untag) (local-get 2) (untag)
                                          #x72 (i32const 1) #x71 OP-I32-EQZ
                                          #x04 #x40
                                          (local-get 1) (untag) (local-get 2) (untag)
                                          cmp (boolify) #x0F
                                          #x0B
                                          #x0B)
                                    '()))
                              (local-get 1) (local-get 2)
                              #x12 (uleb cidx))))
                      (set! *wrappers*
                            (cons (list name tidx widx 2 #f) *wrappers*)))
                    (set! *wrappers*
                          (cons (list name widx widx nfixed #t) *wrappers*)))
                (global-get (intern! 'fn name)))
              ;; typed wrapper plus the shared per-arity adapter
              (let ((tys (clos-ty nfixed)))
                (record-fn!
                 widx
                 (list (car tys) (+ nfixed 1) 0 '()
                       (list (map (lambda (i) (local-get (+ i 1)))
                                  (nums-below nfixed))
                             #x12 (uleb idx))))
                (let ((gidx (adapter! nfixed)))
                  (set! *wrappers*
                        (cons (list name widx gidx nfixed #f) *wrappers*))
                  (global-get (intern! 'fn name)))))))))

(define (make-closure-code code-idx generic-idx arity variadic?)
  (list (ref-func code-idx)
        (ref-func generic-idx)
        (global-get G-NULL)
        (struct-new (if variadic? TY-CLOSV (cdr (clos-ty arity))))))

;; f64 bits of a flonum, little-endian, using only flonum compare
;; and arithmetic so it runs identically under both hosts.
;;
;; This used to say "Normal numbers and zero; source literals don't
;; produce the rest", and a source literal produces the rest as soon as
;; anyone writes one.  That sentence named a class and was believed
;; instead of checked, three times: the first rewrite of it here
;; handled the subnormals and left the non-finite values unhandled;
;; the second added those and left negative zero collapsing into
;; positive zero -- each under a comment that read as though the class
;; were closed.  So this one states the partition, says how many
;; inhabitants each part has, and the code holds every one of them.
;;
;; An f64 is exactly one of five things, and each has a branch below:
;; NaN, zero, infinite, subnormal, normal.  There is no sixth.
;;
;; But completeness of the PARTITION is not completeness of the code,
;; and that is how this went wrong a third time: "zero" is one class
;; with two members and two bit patterns, +0.0 and -0.0, and a branch
;; that answers the class encoded them alike.  Ask of every class here
;; whether it has more than one inhabitant -- zero does, and the sign
;; of a zero is observable ((fl/ 1.0 -0.0) is -inf), which is exactly
;; why it is preserved here while the sign of a NaN is not.
;;
;;   NaN     is tested first and only by (not (fl=? x x)) -- it is the
;;           one value that compares false against itself, so every
;;           other test here would otherwise take a branch by accident
;;           (it is not less than, equal to, or greater than zero).
;;           The emitted pattern is the canonical quiet NaN, 7ff8...:
;;           the sign bit and the payload are CHOSEN, not preserved, so
;;           -nan.0 and a NaN with a payload both come out as the one
;;           NaN the runtime itself produces from 0.0/0.0.  Preserving
;;           them would be a promise about bits R6RS does not give the
;;           reader, and the two spellings would then disagree with
;;           every computed NaN in the program.
;;
;;           That choice is THIS ENCODER'S policy and covers literals
;;           in source text and nothing else.  (web sexpr) takes its
;;           own position on NaN payloads, arrived at by measurement
;;           and stated as non-guaranteed; neither artifact speaks for
;;           the other, and a change here is not a change there.
;;           So a green cell for -nan.0 is evidence that the encoder
;;           matches the policy stated here -- NOT that it matches
;;           what another implementation emits, which for -nan.0 would
;;           be fff8... and is deliberately not what comes out.
;;   inf     is recognised by doubling being a fixed point.  Zero has
;;           that property too, which is why zero is settled first.
;;           Before this branch existed the scale loop below divided
;;           infinity by two forever: the compiler HUNG on +inf.0,
;;           which is the one failure a test run cannot report.
;;
;; A subnormal has no implicit leading 1 and a zero exponent field: it
;; is exactly M * 2^-1074 for an integer M in [1, 2^52).  Doubling a
;; flonum is exact, so scaling the magnitude up by 2^1074 recovers M
;; with nothing lost, and its bits ARE the mantissa field.  Without
;; that branch the scale loop drove `e` past -1022, `(+ e 1023)` went
;; negative, exp-bits took `remainder` of a negative number and
;; returned negative bits, and the compiler died in
;; u8-list->bytevector with "invalid value -129" -- loud, but naming a
;; byte rather than the literal that produced it.
(define (zero-bits n)                   ; n zero bits, for the fields
  (let z ((i 0) (acc '())) (if (= i n) acc (z (+ i 1) (cons 0 acc)))))
(define (ieee-bytes x)
  (cond
   ((not (fl=? x x))                     ; NaN -- see the note above
    (assemble-f64 #f 2047 (cons 1 (zero-bits 51))))
   ((fl=? x (fixnum->flonum 0))
    ;; Both zeros land here -- (fl=? -0.0 0.0) is true -- and they must
    ;; not leave here alike.  The usual sign test is no help either:
    ;; (fl<? -0.0 0.0) is false, so a negative zero reaching the code
    ;; below would be encoded as positive.  Dividing separates them,
    ;; because 1/-0.0 is -inf and 1/+0.0 is +inf, and it stays inside
    ;; this file's rule of flonum compare and arithmetic only.
    (if (fl<? (fl/ (fixnum->flonum 1) x) (fixnum->flonum 0))
        '(0 0 0 0 0 0 0 128)                 ; -0.0: sign bit alone
        '(0 0 0 0 0 0 0 0)))
   (else
      (let* ((neg (fl<? x (fixnum->flonum 0)))
             (mag (if neg (fl- (fixnum->flonum 0) x) x))
             (one (fixnum->flonum 1))
             (two (fixnum->flonum 2))
             ;; 2^-1022, the smallest normal, built by halving so that
             ;; this file needs no literal of its own magnitude
             (min-normal (let h ((v one) (k 0))
                           (if (= k 1022) v (h (fl/ v two) (+ k 1))))))
        (if (fl=? mag (fl* mag two))     ; infinite: doubling is a fixed
            (assemble-f64 neg 2047 (zero-bits 52))   ; point (zero is gone)
        (if (fl<? mag min-normal)
            (let up ((m mag) (k 0))
              (if (< k 1074)
                  (up (fl* m two) (+ k 1))
                  ;; m now holds the integer M; take 52 bits of it,
                  ;; most significant first, by the same compare-and-
                  ;; subtract the normal path uses
                  (assemble-f64
                   neg 0
                   (let ((p51 (let d ((v one) (k 0))
                                (if (= k 51) v (d (fl* v two) (+ k 1))))))
                     (let bits ((v m) (p p51) (i 0) (acc '()))
                       (if (= i 52)
                           (reverse acc)
                           (if (fl<? v p)
                               (bits v (fl/ p two) (+ i 1) (cons 0 acc))
                               (bits (fl- v p) (fl/ p two) (+ i 1)
                                     (cons 1 acc)))))))))
        (let scale ((m mag) (e 0))
          (cond
           ((fl<? m one) (scale (fl* m two) (- e 1)))
           ((or (fl<? two m) (fl=? two m)) (scale (fl/ m two) (+ e 1)))
           (else
            (let bits ((frac (fl- m one)) (i 0) (acc '()))
              (if (= i 52)
                  (assemble-f64 neg (+ e 1023) (reverse acc))
                  (let ((d (fl* frac two)))
                    (if (or (fl<? one d) (fl=? one d))
                        (bits (fl- d one) (+ i 1) (cons 1 acc))
                        (bits d (+ i 1) (cons 0 acc)))))))))))))))
(define (assemble-f64 neg biased mant)
  ;; mant: 52 bits, most significant first -> 8 LE bytes
  (let* ((bits (append (list (if neg 1 0))
                       (exp-bits biased 11)
                       mant))
         (bytes (let byte ((bs bits) (acc '()))
                  (if (null? bs)
                      acc                       ; big-endian built, reversed
                      (byte (list-tail bs 8)
                            (cons (bits->byte (first-n bs 8)) acc))))))
    bytes))
(define (exp-bits n k)
  (if (zero? k)
      '()
      (append (exp-bits (quotient n 2) (- k 1))
              (list (remainder n 2)))))
(define (bits->byte bs)
  (fold-left (lambda (acc b) (+ (* acc 2) b)) 0 bs))

(define (fits-fixnum? n)
  (and (< n 536870912) (< -536870913 n)))
(define (compile-datum d)
  (cond
   ((and (integer? d) (exact? d) (fits-fixnum? d)) (emit-fixnum d))
   ((and (integer? d) (exact? d))
    ;; a bignum literal: decompose into 15-bit limbs with generic
    ;; arithmetic (works on host bignums under Chez and on goeteia
    ;; bignums when self-hosted) and rebuild at runtime
    (let* ((neg (< d 0))
           (mag (if neg (- 0 d) d))
           (limbs (let split ((m mag) (acc '()))
                    (if (and (fits-fixnum? m) (< m 16384))
                        (reverse (cons m acc))
                        (split (quotient m 16384)
                               (cons (remainder m 16384) acc)))))
           (codes (map-in-order emit-fixnum limbs)))
      (list (i32const (if neg 1 0))
            codes
            (gc-op #x08 (uleb TY-VECTOR) (uleb (length limbs)))
            (struct-new TY-BIGNUM))))
   ((flonum? d)
    (list #x44 (ieee-bytes d) (struct-new TY-FLONUM)))
   ((and (rational? d) (exact? d))
    ;; an exact ratio, already canonical from either host's reader
    (let* ((n (compile-datum (numerator d)))
           (dd (compile-datum (denominator d))))
      (list n dd (struct-new TY-RATIO))))
   ((and (number? d) (not (real? d)))
    (let* ((re (compile-datum (real-part d)))
           (im (compile-datum (imag-part d))))
      (list re im (struct-new TY-COMPLEX))))
   ((boolean? d) (global-get (if d G-TRUE G-FALSE)))
   ((char? d) (emit-char d))
   ((string? d) (global-get (intern! 'str d)))
   ((symbol? d) (global-get (intern! 'sym d)))
   ((null? d) (global-get G-NULL))
   ((vector? d)
    ;; array.new_fixed takes at most 10,000 operands in the engines that
    ;; run this output (V8 refuses 10,001), so a longer vector literal
    ;; is refused here, at its source, instead of failing when the
    ;; module is instantiated
    (when (> (vector-length d) 10000)
      (errorf 'goeteia
              "a vector literal over 10000 elements, more than a wasm constant builds:"
              (vector-length d)))
    (let ((els (map-in-order compile-datum (vector->list d))))
      (list els (gc-op #x08 (uleb TY-VECTOR) (uleb (length els))))))
   ((pair? d)
    ;; Along the cdr spine by iteration, recurring only into the cars:
    ;; a list literal is as long as the program makes it, and one frame
    ;; per element ran the self-hosted compiler out of stack on a list
    ;; of 20,000.  The bytes are those of the recursive form -- every
    ;; element in order, the tail, then one struct.new per pair -- and
    ;; the elements are still compiled in order, so what they intern is
    ;; interned in the same order.
    (let ((pair-new (struct-new TY-PAIR)))
      (let spine ((x d) (heads '()) (n 0))
        (if (pair? x)
            (spine (cdr x) (cons (compile-datum (car x)) heads) (+ n 1))
            (list (reverse heads)
                  (compile-datum x)
                  (let news ((i 0) (acc '()))
                    (if (= i n) acc (news (+ i 1) (cons pair-new acc)))))))))
   (else (errorf 'goeteia "unsupported datum:" d))))

(define (compile-if e locals cell tail?)
  ;; compile in source order: codegen effects (function indices,
  ;; interned literals) must not depend on the host's argument
  ;; evaluation order.  The arms live one block deeper -- %loop brs
  ;; measure their label distance through *blocks*
  (let ((t (compile-test (cadr e) locals cell)))
    (set! *blocks* (+ *blocks* 1))
    (let* ((c (compile-exp (caddr e) locals cell tail?))
           (a (if (null? (cdddr e))
                  (global-get G-VOID)
                  (compile-exp (cadddr e) locals cell tail?))))
      (set! *blocks* (- *blocks* 1))
      (list t #x04 T-EQREF c #x05 a #x0B))))
;; a test position wants an i32; predicates skip the boolean
;; boxing/unboxing round trip
(define (compile-test e locals cell)
  (cond
   ;; fixnum =/< over i32 expressions: compare raw, no boxing
   ((and (pair? e)
         (memq (head-op (car e)) '(= <))
         (not (assq (car e) locals))
         (not (top-level-defined? (car e)))
         (= (length (cdr e)) 2)
         (i32-expr? (cadr e) locals)
         (i32-expr? (caddr e) locals))
    (let* ((a (compile-i32 (cadr e) locals cell))
           (b (compile-i32 (caddr e) locals cell)))
      (list a b (if (eq? (head-op (car e)) '=) #x46 #x48))))
   ;; flonum comparisons compare in the f64 context and land i32
   ;; directly -- no boolean box, and f64-slotted arguments never box
   ((and (pair? e)
         (memq (head-op (car e)) '(fl<? fl=?))
         (not (assq (car e) locals))
         (not (top-level-defined? (car e)))
         (= (length (cdr e)) 2))
    (let* ((a (compile-f64 (cadr e) locals cell (head-op (car e))))
           (b (compile-f64 (caddr e) locals cell (head-op (car e)))))
      (list a b (if (eq? (head-op (car e)) 'fl=?) #x61 #x63))))
   ((and (pair? e)
         (memq (head-op (car e)) i32-predicates)
         (let ((expect (assq (head-op (car e)) prim-arity)))
           (and expect (= (length (cdr e)) (cdr expect))))
         (not (assq (car e) locals))
         (not (top-level-defined? (car e))))
    (pred-i32 (head-op (car e))
              (map-in-order (lambda (a) (compile-exp a locals cell #f))
                            (cdr e))
              cell))
   (else (list (compile-exp e locals cell #f) (truthy)))))

;; does a form contain a lambda? (quote subtrees don't count) -- a
;; binding captured by an inner lambda cannot live in an f64 slot,
;; since closure environments carry eqref
(define (contains-lambda? e)
  (and (pair? e)
       (let ((tag (resolve-tag (car e))))
         (cond
          ((eq? tag 'quote) #f)
          ((eq? tag 'lambda) #t)
          (else (or (contains-lambda? (car e))
                    (contains-lambda? (cdr e))))))))

;; does the symbol occur anywhere in e? identity walk, quotes and all
;; -- over-approximating occurrence keeps the capture test safe
(define (mentions? v e)
  (cond
   ((eq? e v) #t)
   ((pair? e) (or (mentions? v (car e)) (mentions? v (cdr e))))
   (else #f)))

;; could a lambda nested in e capture v?  Any lambda subtree that so
;; much as mentions the symbol counts (shadowing ignored -- that only
;; costs a boxing, never correctness).  This is the per-binding
;; refinement of contains-lambda?: a loop in the body no longer
;; denies f64 slots to bindings the loop never touches
(define (lambda-captures? v e)
  (and (pair? e)
       (let ((tag (resolve-tag (car e))))
         (cond
          ((eq? tag 'quote) #f)
          ((eq? tag 'lambda) (mentions? v e))
          (else (or (lambda-captures? v (car e))
                    (lambda-captures? v (cdr e))))))))

;; a two-armed if whose branches are both flonum expressions is one
;; itself -- min/max/clamp/abs arrive in this shape once the inliner
;; has erased the helper call
(define (fl-if? e locals)
  (and (pair? e)
       (eq? (resolve-tag (car e)) 'if)
       (= (length e) 4)
       (fl-expr? (caddr e) locals)
       (fl-expr? (cadddr e) locals)))

;; is e statically a flonum expression? (an unshadowed fl form, a
;; flonum literal, a reference to an f64-slotted local, or an if
;; with two flonum arms)
(define (fl-expr? e locals)
  (cond
   ((and (number? e) (flonum? e)) #t)
   ((symbol? e)
    (let ((slot (assq e locals)))
      (and slot (memv (cdr slot) *f64-slots*) #t)))
   ((pair? e)
    (let* ((h (car e))
           (rop (head-op h)))
      (or (and rop (memq rop fl-direct-ops)
               (not (assq h locals))
               ;; changed for consistency with the other six guards.
               ;; HYPOTHESIS, not a reading: no cell can observe this one,
               ;; because a wrong "yes" here costs an f64 slot rather than a
               ;; value -- compile-f64 still declines to emit the unboxing.
               ;; Eight fixtures failed to witness it.
               (not (top-level-defined? h))
               (let ((a (assq rop prim-arity)))
                 (and a (= (length (cdr e)) (cdr a)))))
          (fl-if? e locals))))
   (else #f)))

(define (compile-let e locals cell tail?)
  ;; a binding whose value is statically a flonum gets a raw f64 slot
  ;; when no lambda in the body could capture IT (other bindings may
  ;; well be captured); reads inside float expressions then use the
  ;; slot directly, others box on reference
  (let ((lambda-free (not (contains-lambda? (cddr e)))))
    (let loop ((bs (cadr e)) (code '()) (scope locals))
      (if (null? bs)
          (list (reverse code)
                (compile-body (cddr e) scope cell tail?))
          (let* ((b (car bs))
                 (slot (fresh-local! cell)))
            (cond
             ((and (fl-expr? (cadr b) locals)
                   (or lambda-free
                       (not (lambda-captures? (car b) (cddr e)))))
              (set! *f64-slots* (cons slot *f64-slots*))
              (loop (cdr bs)
                    (cons (list (compile-f64 (cadr b) locals cell)
                                (local-set slot))
                          code)
                    (cons (cons (car b) slot) scope)))
             ((and (i32-expr? (cadr b) locals)
                   (or lambda-free
                       (not (lambda-captures? (car b) (cddr e)))))
              (set! *f64-slots* (cons (- -100000 slot) *f64-slots*))
              (loop (cdr bs)
                    (cons (list (compile-i32 (cadr b) locals cell)
                                (local-set slot))
                          code)
                    (cons (cons (car b) slot) scope)))
             (else
              (loop (cdr bs)
                    (cons (list (compile-exp (cadr b) locals cell #f)
                                (local-set slot))
                          code)
                    (cons (cons (car b) slot) scope)))))))))

;; (%loop name (p ...) (init ...) body ...): the loop that never
;; calls.  Parameters are plain locals, iteration is a br back to
;; the loop header with the new values set, and the body's normal
;; fall-through is the loop's value.  Self-calls push every new
;; value on the wasm stack, then set the parameter locals in
;; reverse -- parallel binding for free
;; every self-call's argument list within the (already verified)
;; loop body.  Structural walk: binding lists are not applications,
;; and a binder that shadows the name closes its region (loop-ok?
;; proved lambdas mention nothing)
(define (loop-sites name e acc)
  (define (walk* es acc)
    (if (pair? es)
        (walk* (cdr es) (loop-sites name (car es) acc))
        acc))
  (cond
   ((not (pair? e)) acc)
   (else
    (case (and (symbol? (car e)) (resolve-tag (car e)))
      ((quote) acc)
      ((lambda) acc)
      ((let)
       (let ((acc (fold-left (lambda (a b)
                               (loop-sites name (cadr b) a))
                             acc (cadr e))))
         (if (memq name (map (lambda (b) (car b)) (cadr e)))
             acc
             (walk* (cddr e) acc))))
      ((%loop)
       (let ((acc (walk* (cadddr e) acc)))
         (if (or (eq? (cadr e) name) (memq name (caddr e)))
             acc
             (walk* (cdr (cdddr e)) acc))))
      (else
       (walk* e (if (eq? (car e) name) (cons (cdr e) acc) acc)))))))

(define (compile-%loop e locals cell tail?)
  (let* ((name (cadr e))
         (params (caddr e))
         (inits (cadddr e))
         (body (cdr (cdddr e)))
         (slots (map-in-order (lambda (p) (fresh-local! cell)) params))
         (scope (append (map cons params slots) locals))
         (sites (loop-sites name (cons 'begin body) '()))
         (base-f64s *f64-slots*)
         (encode (lambda (cls slot)
                   (case cls
                     ((f64) slot)
                     ((i32) (- -100000 slot))
                     (else #f))))
         ;; loop variables earn typed slots when the init AND every
         ;; iteration's argument stay in one context -- decided by a
         ;; demote-only fixpoint (params may depend on each other)
         ;;
         ;; A parameter an inner lambda can capture keeps the boxed
         ;; slot whatever its arguments look like.  A closure's
         ;; environment is built by a struct.new declared to hold
         ;; eqref, so handing it a raw i32 or f64 local produces a
         ;; module the engine refuses to instantiate -- not a wrong
         ;; answer, a program that will not start.  compile-let has
         ;; asked this about its own bindings since it grew typed
         ;; slots; the loop never did, and the two now ask it the same
         ;; way, per parameter rather than per body, so a loop that
         ;; captures one variable does not lose the slots of the rest.
         (lambda-free (not (contains-lambda? body)))
         (typed-ok
          (lambda (p) (or lambda-free (not (lambda-captures? p body)))))
         (classes
          (let seed ((is inits) (ps params) (cs '()))
            (if (pair? is)
                (seed (cdr is) (cdr ps)
                      (cons (cond ((and (fl-expr? (car is) locals)
                                        (typed-ok (car ps)))
                                   'f64)
                                  ((and (i32-expr? (car is) locals)
                                        (typed-ok (car ps)))
                                   'i32)
                                  (else 'eq))
                            cs))
                (let settle ((classes (reverse cs)))
                  (set! *f64-slots*
                        (let reg ((cs classes) (ss slots)
                                  (acc base-f64s))
                          (if (pair? cs)
                              (reg (cdr cs) (cdr ss)
                                   (let ((en (encode (car cs)
                                                     (car ss))))
                                     (if en (cons en acc) acc)))
                              acc)))
                  (let ((demoted
                         (let per-site ((st sites) (cs classes)
                                        (hit #f))
                           (if (null? st)
                               (and hit cs)
                               (let per-arg ((as (car st))
                                             (cs2 cs) (out '())
                                             (hit hit))
                                 (if (null? as)
                                     (per-site (cdr st)
                                               (reverse out) hit)
                                     (let* ((cls (car cs2))
                                            (ok (case cls
                                                  ((f64)
                                                   (fl-expr? (car as)
                                                             scope))
                                                  ((i32)
                                                   (i32-expr? (car as)
                                                              scope))
                                                  (else #t))))
                                       (per-arg (cdr as) (cdr cs2)
                                                (cons (if ok cls 'eq)
                                                      out)
                                                (or hit
                                                    (not ok))))))))))
                    (if demoted
                        (settle demoted)
                        classes))))))
         (init-code (map2* (lambda (i cls)
                             (case cls
                               ((f64) (compile-f64 i locals cell))
                               ((i32) (compile-i32 i locals cell))
                               (else (compile-exp i locals cell #f))))
                           inits classes)))
    (set! *blocks* (+ *blocks* 1))      ; the loop's own label
    (set! *loops* (cons (list name slots *blocks* classes) *loops*))
    (let ((body-code (compile-body body scope cell tail?)))
      (set! *loops* (cdr *loops*))
      (set! *blocks* (- *blocks* 1))
      (list (map2* (lambda (code slot) (list code (local-set slot)))
                   init-code slots)
            #x03 T-EQREF                ; loop (result eqref)
            body-code
            #x0B))))

(define (compile-body es locals cell tail?)
  (cond
   ((null? es) (global-get G-VOID))
   ((null? (cdr es)) (compile-exp (car es) locals cell tail?))
   ;; The expressions compile first to last, by iteration, and the code
   ;; is then nested from the last outward: the same tree the
   ;; recursion built, without a stack frame per expression.
   (else
    (let loop ((es es) (heads '()))
      (if (null? (cdr es))
          (let build ((hs heads)
                      (code (compile-exp (car es) locals cell tail?)))
            (if (null? hs)
                code
                (build (cdr hs) (list (car hs) OP-DROP code))))
          (loop (cdr es)
                (cons (compile-exp (car es) locals cell #f) heads)))))))

(define (compile-global-set e locals cell)
  (let* ((r (unmark (cadr e)))
         (v (and (symbol? (cadr e)) (assq-marked (cadr e) *vars*))))
    ;; "unbound" is a claim about a NAME, and this target may not be
    ;; one.  Reporting (set! 5 1) as an unbound variable sends the
    ;; reader looking for a missing definition that cannot exist.  The
    ;; two faults get two messages, and the wrong one is not a weaker
    ;; version of the right one -- it points somewhere else.
    (unless (symbol? r)
      (errorf 'goeteia "set! target must be an identifier, not:" (cadr e)))
    (unless v
      (errorf 'goeteia "set! of unbound variable:" (cadr e)))
    (list (compile-exp (caddr e) locals cell #f)
          (global-set (cdr v))
          (global-get G-VOID))))

;;; closures

(define (compile-lambda formals body locals cell)
  ;; A lambda of more fixed parameters than a function type can carry,
  ;; and no rest, is lifted as a variadic one is: its body is its own
  ;; generic entry and unpacks the parameters from the argument list.
  ;; The rest it is given is a fresh name nothing refers to, and it must
  ;; come out empty: surplus arguments raise, as too few do (ledger R65).
  (let* ((rest (or (formals-rest formals)
                   (and (not (typed-arity? (length (formals-fixed formals))))
                        (gensym "rest"))))
         (names (formals-names formals))
         (free (filter (lambda (v) (assq v locals))
                       (free-vars-body body names)))
         (idx (alloc-fn!)))
    (if rest
        (begin
          (lift-variadic! idx (formals-fixed formals) rest body free
                          (not (formals-rest formals)))
          (list (ref-func idx)
                (ref-func idx)
                (env-chain free locals)
                (struct-new TY-CLOSV)))
        (let ((arity (length formals))
              (gidx (adapter! (length formals))))
          (lift-fixed! idx formals body free)
          (list (ref-func idx)
                (ref-func gidx)
                (env-chain free locals)
                (struct-new (cdr (clos-ty arity))))))))

(define (env-chain free locals)
  (if (null? free)
      (global-get G-NULL)
      (list (local-get (cdr (assq (car free) locals)))
            (env-chain (cdr free) locals)
            (struct-new TY-PAIR))))

;; bind the captured environment chain (field 2) into fresh locals
(define (env-prologue free locals cell env-ty)
  (if (null? free)
      '()
      (let ((envtmp (fresh-local! cell)))
        (list (local-get 0)
              (if (eqv? env-ty TY-CLOSV) (ref-cast TY-CLOSV) '())
              (struct-get env-ty 2)
              (local-set envtmp)
              (map (lambda (v)
                     (list (local-get envtmp) (ref-cast TY-PAIR)
                           (struct-get TY-PAIR 0)
                           (local-set (cdr (assq v locals)))
                           (local-get envtmp) (ref-cast TY-PAIR)
                           (struct-get TY-PAIR 1)
                           (local-set envtmp)))
                   free)))))

(define (number-locals names first)
  (let loop ((ns names) (i first))
    (if (null? ns)
        '()
        (cons (cons (car ns) i) (loop (cdr ns) (+ i 1))))))

(define (slot-locals! names cell acc)
  (if (null? names)
      acc
      (slot-locals! (cdr names) cell
                    (cons (cons (car names) (fresh-local! cell)) acc))))

(define (lift-fixed! idx formals body free)
  (let* ((arity (length formals))
         (tys (clos-ty arity))
         (cell (list (+ arity 1)))
         (locals (slot-locals! free cell (number-locals formals 1)))
         (prologue (env-prologue free locals cell (cdr tys)))
         (saved *f64-slots*)
         (saved-loops *loops*)
         (saved-blocks *blocks*))
    (set! *f64-slots* '())
    (set! *loops* '())
    (set! *blocks* 0)
    (let* ((body-code (compile-body body locals cell #t))
           (f64s *f64-slots*))
      (set! *f64-slots* saved)
      (set! *loops* saved-loops)
      (set! *blocks* saved-blocks)
      (record-fn! idx (list (car tys) (+ arity 1)
                            (- (car cell) (+ arity 1)) f64s
                            (list prologue body-code))))))

(define (lift-variadic! idx fixed rest body free exact?)
  ;; the body is its own generic entry: (closure args-list) -> value.
  ;; Too few arguments for the fixed parameters raise through
  ;; $wrong-count; so do surplus ones when exact? -- a wide lambda whose
  ;; rest is not the program's (ledger R65)
  (let* ((cell (list 2))
         (t (fresh-local! cell))
         (locals (slot-locals! (cons rest fixed) cell '()))
         (locals (slot-locals! free cell locals))
         (prologue
          (list (local-get 1) (local-set t)
                (map (lambda (p)
                       (list (wrong-count-unless
                              (list (local-get t) (ref-test TY-PAIR))
                              (length fixed) exact?)
                             (local-get t) (ref-cast TY-PAIR)
                             (struct-get TY-PAIR 0)
                             (local-set (cdr (assq p locals)))
                             (local-get t) (ref-cast TY-PAIR)
                             (struct-get TY-PAIR 1)
                             (local-set t)))
                     fixed)
                (if exact?
                    (wrong-count-unless
                     (list (local-get t) (global-get G-NULL) OP-REF-EQ)
                     (length fixed) exact?)
                    '())
                (local-get t) (local-set (cdr (assq rest locals)))
                (env-prologue free locals cell TY-CLOSV)))
         (saved *f64-slots*)
         (saved-loops *loops*)
         (saved-blocks *blocks*))
    (set! *f64-slots* '())
    (set! *loops* '())
    (set! *blocks* 0)
    (let* ((body-code (compile-body body locals cell #t))
           (f64s *f64-slots*))
      (set! *f64-slots* saved)
      (set! *loops* saved-loops)
      (set! *blocks* saved-blocks)
      (record-fn! idx (list TY-FNG 2 (- (car cell) 2) f64s
                            (list prologue body-code))))))

;;; applications

(define (compile-app e locals cell tail?)
  (let* ((op (car e))
         (args (cdr e))
         (rop (and (symbol? op) (unmark op))))
    (cond
     ;; an intrinsic head names its operation directly: no table is
     ;; consulted and no spelling can reach this arm
     ((intrinsic? op)
      (compile-prim (intrinsic-op op) args locals cell))
     ((and (symbol? op) (assq op locals))
      (compile-indirect (compile-ref op locals cell) args locals cell tail?))
     ;; a %loop self-call: new values on the stack, parameters set
     ;; in reverse, one br to the header.  loop-ok? proved every
     ;; such site is in tail position of the loop body
     ((and (symbol? op) (assq op *loops*))
      (let* ((entry (assq op *loops*))
             (slots (cadr entry))
             (base (caddr entry))
             (classes (cadddr entry))
             (acode (map2* (lambda (a cls)
                             (case cls
                               ((f64) (compile-f64 a locals cell))
                               ((i32) (compile-i32 a locals cell))
                               (else (compile-exp a locals cell #f))))
                           args classes)))
        (list acode
              (map (lambda (slot) (local-set slot)) (reverse slots))
              #x0C (uleb (- *blocks* base)))))
     ((and rop (memq rop primitives) (not (top-level-defined? op)))
      (compile-prim rop args locals cell))
     ((and rop (assq-marked op *fns*))
      (compile-direct (cdr (assq-marked op *fns*)) e args locals cell tail?
                      (assq rop *fn-specs*)))
     ((and rop (assq-marked op *vars*))
      (compile-indirect (compile-ref op locals cell) args locals cell tail?))
     ((pair? op)
      (compile-indirect (compile-exp op locals cell #f) args locals cell tail?))
     (else (errorf 'goeteia "cannot call:" op)))))

(define (compile-direct entry e args locals cell tail? spec)
  (let ((idx (car entry))
        (nfixed (cadr entry))
        (variadic? (caddr entry)))
    ;; a lowered function is variadic now, but a direct call of it is
    ;; checked against the parameters it was written with
    (let ((low (assv idx *lowered*)))
      (when low
        (if (caddr low)
            (when (< (length args) (cadr low))
              (errorf 'goeteia "too few arguments in:" e))
            (unless (= (length args) (cadr low))
              (errorf 'goeteia "wrong argument count in:" e)))))
    (if variadic?
        ;; extra arguments are consed into the rest list at the call
        (let ((n (length args)))
          (when (< n nfixed)
            (errorf 'goeteia "too few arguments in:" e))
          (let* ((fixed (map-in-order (lambda (a) (compile-exp a locals cell #f))
                                      (first-n args nfixed)))
                 (extras (arg-chain (list-tail args nfixed)
                                    (global-get G-NULL) locals cell)))
            (list fixed extras (if tail? #x12 #x10) (uleb idx))))
        (begin
          (unless (= nfixed (length args))
            (errorf 'goeteia "wrong argument count in:" e))
          ;; f64 parameter positions take the argument in the f64
          ;; context (the analysis proved every such argument is a
          ;; flonum expression)
          (list (if spec
                    (let go ((as args) (bs (cdr spec)))
                      (if (null? as)
                          '()
                          (cons (if (and (pair? bs) (car bs))
                                    (compile-f64 (car as) locals cell)
                                    (compile-exp (car as) locals cell #f))
                                (go (cdr as)
                                    (if (pair? bs) (cdr bs) '())))))
                    (map-in-order
                     (lambda (a) (compile-exp a locals cell #f)) args))
                (if tail? #x12 #x10)
                (uleb idx))))))

(define (arg-chain args tail-code locals cell)
  (cons-chain (map-in-order (lambda (a) (compile-exp a locals cell #f)) args)
              tail-code))

;; Code that conses the values of codes, first to last, onto the list
;; tail-code leaves: each code runs in order and the pairs are made
;; innermost first.  Built backwards in a loop, so the length of an
;; argument list costs no compiler stack.
(define (cons-chain codes tail-code)
  (fold-left (lambda (acc code) (list code acc (struct-new TY-PAIR)))
             tail-code
             (reverse codes)))

(define (compile-indirect fcode args locals cell tail?)
  (indirect-call-code
   fcode
   (map-in-order (lambda (a) (compile-exp a locals cell #f)) args)
   cell tail?))
(define (indirect-call-code fcode argc cell tail?)
  (if (typed-arity? (length argc))
      (typed-call-code fcode argc cell tail?)
      (generic-call-code fcode argc cell tail?)))
;; A call of more arguments than a function type can carry has no fast
;; entry to try: the callee first, then the arguments left to right,
;; consed on the operand stack, into its generic entry -- compile-apply's
;; code without a final list.
(define (generic-call-code fcode argc cell tail?)
  (let ((tmp (fresh-local! cell)))
    (list fcode (local-set tmp)
          (local-get tmp) (ref-cast TY-CLOSBASE)
          (cons-chain argc (global-get G-NULL))
          (local-get tmp) (ref-cast TY-CLOSBASE) (struct-get TY-CLOSBASE 1)
          (if tail? #x15 #x14)
          (uleb TY-FNG))))
(define (typed-call-code fcode argc cell tail?)
  ;; dual dispatch: the fast arity-typed entry when the callee's
  ;; closure type matches this call's arity, the generic list-taking
  ;; entry otherwise (variadic callee or arity mismatch).  The
  ;; arguments compile once; both branches spill them to locals.
  (let* ((arity (length argc))
         (tys (clos-ty arity))
         (tmp (fresh-local! cell))
         (slots (map-in-order (lambda (a) (fresh-local! cell)) argc)))
    (list fcode (local-set tmp)
          (map2* (lambda (code slot) (list code (local-set slot))) argc slots)
          (local-get tmp) (ref-test (cdr tys))
          #x04 T-EQREF
          (local-get tmp) (ref-cast (cdr tys))
          (map (lambda (slot) (local-get slot)) slots)
          (local-get tmp) (ref-cast (cdr tys)) (struct-get (cdr tys) 0)
          (if tail? #x15 #x14)
          (uleb (car tys))
          #x05
          (local-get tmp) (ref-cast TY-CLOSBASE)
          (fold-right (lambda (slot rest)
                        (list (local-get slot) rest (struct-new TY-PAIR)))
                      (global-get G-NULL)
                      slots)
          (local-get tmp) (ref-cast TY-CLOSBASE) (struct-get TY-CLOSBASE 1)
          (if tail? #x15 #x14)
          (uleb TY-FNG)
          #x0B)))

(define (compile-apply e locals cell tail?)
  ;; (apply f a b ... lst): always through the generic entry, with
  ;; the leading arguments consed onto the final list
  (let ((f (cadr e))
        (args (cddr e)))
    (when (null? args)
      (errorf 'goeteia "apply needs an argument list in:" e))
    (let* ((leading (first-n args (- (length args) 1)))
           (final (car (list-tail args (- (length args) 1))))
           (tmp (fresh-local! cell))
           (fc (compile-exp f locals cell #f))
           (heads (map-in-order (lambda (a) (compile-exp a locals cell #f))
                                leading))
           (chain (cons-chain heads (compile-exp final locals cell #f))))
      (list fc (local-set tmp)
            (local-get tmp) (ref-cast TY-CLOSBASE)
            chain
            (local-get tmp) (ref-cast TY-CLOSBASE) (struct-get TY-CLOSBASE 1)
            (if tail? #x15 #x14)
            (uleb TY-FNG)))))

;; Escape continuations over wasm exception handling.  call/cc makes
;; a unique token; the continuation is a closure that throws the tag
;; with (token . value) as payload; call/cc catches, keeps a matching
;; token's value, and rethrows anyone else's.  The continuation is
;; one-shot and upward-only: invoking it after call/cc has returned
;; does not resume, it traps as an uncaught exception.
(define (compile-callcc e locals cell)
  (let* ((tok (fresh-local! cell))
         (wind (fresh-local! cell))
         (tokname (gensym "ktok"))
         (wname (gensym "kwind"))
         (vname (gensym "v"))
         (fcode (compile-exp (cadr e) locals cell #f))
         (kcode (compile-lambda (list vname)
                                (list (list (compiler-introduced '$escape)
                                            tokname wname vname))
                                (cons (cons tokname tok)
                                      (cons (cons wname wind) locals))
                                cell))
         (tmp (fresh-local! cell)))
    (list
     ;; the token: a fresh pair, compared by identity
     (global-get G-NULL) (global-get G-NULL) (struct-new TY-PAIR)
     (local-set tok)
     ;; capture the winder stack for dynamic-wind
     (global-get (cdr (assq '$winders *vars*)))
     (local-set wind)
     #x06 T-EQREF                       ; try (result eqref)
     (indirect-call-code fcode (list kcode) cell #f)
     #x07 (uleb 0)                      ; catch $escape -> payload
     (local-set tmp)
     (local-get tmp) (ref-cast TY-PAIR) (struct-get TY-PAIR 0)
     (local-get tok) OP-REF-EQ
     #x04 T-EQREF                       ; ours?
     (local-get tmp) (ref-cast TY-PAIR) (struct-get TY-PAIR 1)
     #x05
     (local-get tmp) #x08 (uleb 0)      ; someone else's: rethrow
     #x0B                               ; end if
     #x0B)))                            ; end try

;; predicates that produce a raw i32 truth value; used directly in
;; test position (no boolean boxing) and boolified elsewhere
(define i32-predicates '(= < %lt %le %eq zero? eq? pair? null? string? symbol?
                         procedure? eof-object?))
;; call a generic arithmetic helper from the prelude by name
(define (generic-call name)
  (let ((f (assq name *fns*)))
    (unless f (errorf 'goeteia "missing generic helper:" name))
    (list #x10 (uleb (cadr f)))))
(define (pred-i32 op argc cell)
  (define (arg i) (list-ref argc i))
  ;; the operation's name, which the slow path hands the generic helper
  ;; so that it refuses a non-number in that name (ledger R93)
  (define (who-code name) (compile-exp (list 'quote name) '() cell #f))
  (case op
    ((= < %eq %lt %le)
     ;; both fixnums: compare tagged; otherwise the generic helper.  The
     ;; operands are evaluated in source order; %lt and %le compare the
     ;; first with the second, as < does
     (let* ((ta (fresh-local! cell)) (tb (fresh-local! cell)))
       (list (arg 0) (local-set ta) (arg 1) (local-set tb)
             (local-get ta) (gc-op #x14 T-I31)
             (local-get tb) (gc-op #x14 T-I31)
             #x71
             #x04 T-I32
             (local-get ta) (untag) (local-get tb) (untag)
             (case op ((= %eq) #x46) ((%le) #x4C) (else #x48))
             #x05
             (local-get ta) (local-get tb)
             (case op
               ((=) (who-code '=))
               ((<) (who-code '<))
               (else (arg 2)))
             (generic-call (case op ((= %eq) '$eq2) ((%le) '$le2) (else '$lt2)))
             (truthy)
             #x0B)))
    ((zero?)
     (let ((ta (fresh-local! cell)))
       (list (arg 0) (local-set ta)
             (local-get ta) (gc-op #x14 T-I31)
             #x04 T-I32
             (local-get ta) (untag) OP-I32-EQZ
             #x05
             (local-get ta) (emit-fixnum 0) (who-code 'zero?) (generic-call '$eq2)
             (truthy)
             #x0B)))
    ((eq?) (list (arg 0) (arg 1) OP-REF-EQ))
    ((pair?) (list (arg 0) (ref-test TY-PAIR)))
    ((null?) (list (arg 0) (global-get G-NULL) OP-REF-EQ))
    ((string?) (list (arg 0) (ref-test TY-STRING)))
    ((symbol?) (list (arg 0) (ref-test TY-SYMBOL)))
    ((procedure?) (list (arg 0) (ref-test TY-CLOSBASE)))
    ((eof-object?) (list (arg 0) (global-get G-EOF) OP-REF-EQ))))

;; one binary arithmetic op: fixnum fast path inline, generic helper
;; otherwise.  The fast + and - work on tagged values and re-derive
;; the sum for the 30-bit overflow check instead of spending a local;
;; * checks its range in 64 bits.
(define (arith2 op acode bcode cell)
  (let* ((ta (fresh-local! cell))
         (tb (fresh-local! cell))
         (slow (list (local-get ta) (local-get tb)
                     (generic-call (case op
                                     ((+) '$add2) ((-) '$sub2) ((*) '$mul2)
                                     ((quotient) '$quot2) (else '$rem2)))))
         (tagged-op (lambda ()
                      (list (local-get ta) (untag)
                            (local-get tb) (untag)
                            (if (eq? op '+) #x6A #x6B)))))
    (list acode (local-set ta) bcode (local-set tb)
          (local-get ta) (gc-op #x14 T-I31)
          (local-get tb) (gc-op #x14 T-I31)
          #x71
          #x04 T-EQREF
          (case op
            ((+ -)
             ;; overflow iff bits 30 and 31 of the tagged result differ
             (list (tagged-op) (i32const 30) #x75
                   (tagged-op) (i32const 31) #x75
                   #x46
                   #x04 T-EQREF
                   (tagged-op) (gc-op #x1C)
                   #x05 slow #x0B))
            ((*)
             ;; p = a * (b<<1) must fit in 31 signed bits
             (let ((p64 (lambda ()
                          (list (local-get ta) (unwrap-int) #xAC
                                (local-get tb) (untag) #xAC
                                #x7E))))
               (list (p64) (p64) #xC4 #x51        ; i64.eq with extend32_s
                     #x04 T-I32
                     (p64) #xA7 (i32const 30) #x75
                     (p64) #xA7 (i32const 31) #x75
                     #x46
                     #x05 (i32const 0) #x0B
                     #x04 T-EQREF
                     (p64) #xA7 (gc-op #x1C)
                     #x05 slow #x0B)))
            ((quotient)
             ;; A quotient of two fixnums is in range except for one
             ;; case: |a/b| <= |a| always, with equality only when
             ;; |b| = 1, and dividing by 1 cannot leave the range.  So
             ;; the only overflow is the most negative fixnum over -1,
             ;; whose quotient is one past the top.  Divisor -1 is
             ;; therefore sent to the generic path, which promotes;
             ;; the fast path is wrong for that one input and would
             ;; wrap it back to itself rather than raise.  A zero
             ;; divisor goes there too, where it raises: the divide
             ;; below would trap.  One test takes both, b + 1 below 2
             ;; unsigned.
             (list (local-get tb) (unwrap-int) (i32const 1) #x6A
                   (i32const 2) #x49
                   #x04 T-EQREF
                   slow
                   #x05
                   (local-get ta) (unwrap-int)
                   (local-get tb) (unwrap-int)
                   #x6D (wrap-int)
                   #x0B))
            (else
             ;; remainder: a zero divisor goes to the generic path,
             ;; where it raises; the divide would trap
             (list (local-get tb) (untag) #x45
                   #x04 T-EQREF
                   slow
                   #x05
                   (local-get ta) (untag)
                   (local-get tb) (untag)
                   #x6F (gc-op #x1C)
                   #x0B)))
          #x05 slow #x0B)))

;; ---- unboxed float expressions ----
;; Inside a float expression tree the f64 stays on the wasm stack:
;; (fl+ (fl* a b) (fl* c d)) boxes only its final result. compile-f64
;; emits code leaving a raw f64; fl-expressions recurse directly, and
;; anything else compiles normally and unboxes at the boundary.
(define fl-direct-ops
  '(fl+ fl- fl* fl/ flsqrt flfloor fltruncate fixnum->flonum
    %mem-f64-ref %mem-f32-ref %f32x4-dot))

;; (%f32x4-dot a b): four lanes of [a]*[b] summed to one f64 -- the
;; quaternion/plane dot.  The product parks in a v128 local (encoded
;; as (- -1 slot) in *f64-slots*, see locals-decl) so each lane
;; extracts without recomputing
(define (compile-f32x4-dot args locals cell)
  (let ((v (fresh-local! cell)))
    (set! *f64-slots* (cons (- -1 v) *f64-slots*))
    (let* ((pa (compile-exp (car args) locals cell #f))
           (pb (compile-exp (cadr args) locals cell #f)))
    (list pa (unwrap-int)
          #xFD (uleb 0) (uleb 0) (uleb 0)      ; v128.load
          pb (unwrap-int)
          #xFD (uleb 0) (uleb 0) (uleb 0)
          #xFD (uleb 230)                      ; f32x4.mul
          (local-set v)
          (local-get v) #xFD (uleb 31) 0       ; f32x4.extract_lane k
          (local-get v) #xFD (uleb 31) 1
          #x92                                 ; f32.add
          (local-get v) #xFD (uleb 31) 2
          #x92
          (local-get v) #xFD (uleb 31) 3
          #x92
          #xBB))))                             ; f64.promote_f32

;; ---- the i32 context: raw machine integers in locals ----
;; The closed set: operations whose result always fits i31 given
;; fixnum inputs, so boxing at a generic reference (wrap-int) is
;; always faithful.  The two shifts answer exactly or refuse (see
;; checked-shift), so what they leave is a fixnum too; quotient
;; requires a positive literal divisor ((-2^30)/(-1) would escape
;; i31); remainder/quotient demand provably-fixnum arguments, since
;; their generic spelling handles bignums.  i32 slots ride
;; *f64-slots* encoded as (- -100000 slot)
(define (i32-literal? e)
  (and (integer? e) (exact? e) (fits-fixnum? e)))

(define (i32-slot? e locals)
  (let ((slot (assq e locals)))
    (and slot (memv (- -100000 (cdr slot)) *f64-slots*) #t)))

(define (i32-if? e locals)
  (and (pair? e)
       (eq? (resolve-tag (car e)) 'if)
       (= (length e) 4)
       (i32-expr? (caddr e) locals)
       (i32-expr? (cadddr e) locals)))

(define ($i32-prim-of e locals)         ; the op, when e is a direct form
  (let* ((h (car e))
         (rop (head-op h)))
    (and rop
         (not (assq h locals))
         (not (top-level-defined? h))
         (let ((a (assq rop prim-arity)))
           (and a (= (length (cdr e)) (cdr a))))
         rop)))

;; A typed left shift must not leave the fixnum range, so it is typed
;; only when the compiler can bound it: a literal count k from 0 to 29
;; and an operand whose magnitude is at most b -- a literal, a
;; bitwise-and with a non-negative literal mask, a byte load, a
;; remainder by a non-zero literal -- with bit-length(b) + k <= 29,
;; that is b * 2^k < 2^29.  The test is written without expt so that
;; the self-hosted compiler, whose fixnums stop at 2^29, gives the same
;; bytes.
(define (bit-length-of n)
  (let loop ((n n) (k 0))
    (if (= n 0) k (loop (quotient n 2) (+ k 1)))))
(define (typed-shift-bound e locals)
  (cond
   ((i32-literal? e) (abs e))
   ((not (pair? e)) #f)
   ((eq? ($i32-prim-of e locals) 'bitwise-and)
    (cond ((and (i32-literal? (caddr e)) (>= (caddr e) 0)) (caddr e))
          ((and (i32-literal? (cadr e)) (>= (cadr e) 0)) (cadr e))
          (else #f)))
   ((eq? ($i32-prim-of e locals) '%mem-u8-ref) 255)
   ((and (eq? ($i32-prim-of e locals) 'remainder)
         (i32-literal? (caddr e)) (not (= (caddr e) 0)))
    (- (abs (caddr e)) 1))
   (else #f)))
;; a literal the compiler can mask with in a typed tree: an i32 literal
;; that is not negative, so the masked answer is a fixnum of its bits
(define (mask-literal? e) (and (i32-literal? e) (>= e 0)))

;; One operand of a typed bitwise-and whose other operand is the
;; literal mask m.  A typed operand is compiled as any other; one that
;; is not is evaluated on the generic path and tested once, in the
;; shape bitwise2's fast path uses: br_on_cast tests and casts it in one
;; step, so an i31 is read once.  A fixnum, an i31 whose low bit is
;; clear, is unwrapped.  Anything else -- a character, an i31 with the
;; low bit set, or a value that is not an i31 -- goes to the prelude's
;; $band2 with m, whose answer (within m's bits, or a raise for an
;; operand that is not an exact integer) is a fixnum and is unwrapped.
;; The tree then ands with m as always, which changes nothing on the
;; slow path.
;;
;;   block $out (result i32)
;;     block $slow
;;       block (result i31ref) t; br_on_cast 0 eq->i31; drop; br 1 end
;;       i31.get_s; local.tee r; and 1; br_if 0
;;       local.get r; shr_s 1; br 1
;;     end
;;     t m call $band2, unwrapped
;;   end
(define (compile-and-operand x m locals cell)
  (if (i32-expr? x locals)
      (compile-i32 x locals cell)
      ;; two lets, not one, as in checked-shift: each allocates a local
      (let ((t (fresh-local! cell)))
       (let ((r (i32-scratch! cell)))
        (list (compile-exp x locals cell #f) (local-set t)
              #x02 T-I32
              #x02 #x40
              #x02 T-I31
              (local-get t)
              ;; br_on_cast, flags 1: the input may be null, the output
              ;; not; the label is the enclosing block, eq to i31
              (gc-op #x18) #x01 (uleb 0) T-EQREF T-I31
              #x1A
              #x0C (uleb 1)
              #x0B
              (gc-op #x1D) (local-tee r)
              ;; a character is an i31 with its low bit set
              (i32const 1) #x71 #x0D (uleb 0)
              (local-get r) (i32const 1) #x75
              #x0C (uleb 1)
              #x0B
              (local-get t) (emit-fixnum m) (generic-call '$band2) (unwrap-int)
              #x0B)))))

;; the two operands of a typed tree's binary operation, in source order
(define (compile-i32-operands rop e locals cell)
  (if (and (eq? rop 'bitwise-and)
           (not (and (i32-expr? (cadr e) locals)
                     (i32-expr? (caddr e) locals))))
      (if (mask-literal? (caddr e))
          (let* ((a (compile-and-operand (cadr e) (caddr e) locals cell))
                 (b (compile-i32 (caddr e) locals cell)))
            (list a b))
          (let* ((a (compile-i32 (cadr e) locals cell))
                 (b (compile-and-operand (caddr e) (cadr e) locals cell)))
            (list a b)))
      (let* ((a (compile-i32 (cadr e) locals cell))
             (b (compile-i32 (caddr e) locals cell)))
        (list a b))))

(define (typed-shift-fits? x k locals)
  (and (i32-literal? k) (>= k 0) (< k 30)
       (let ((b (typed-shift-bound x locals)))
         (and b (<= (+ (bit-length-of b) k) 29)))))

(define (i32-expr? e locals)
  (cond
   ((i32-literal? e) #t)
   ((symbol? e) (i32-slot? e locals))
   ((pair? e)
    (or (i32-if? e locals)
        (case ($i32-prim-of e locals)
          ((%mem-u8-ref) #t)
          ;; a bitwise form is a typed tree only over typed operands,
          ;; as remainder is: its operands are then machine integers
          ;; in the fixnum range, and so is its result (ledger R76)
          ((bitwise-ior bitwise-xor bitwise-arithmetic-shift-right)
           (and (i32-expr? (cadr e) locals)
                (i32-expr? (caddr e) locals)))
          ;; and with a non-negative literal mask is a typed tree whatever
          ;; the other operand: its answer lies within the mask's bits, a
          ;; fixnum, so an operand that is not typed becomes a typed leaf
          ;; (compile-and-operand) -- amendment 1 of R76
          ((bitwise-and)
           (or (and (i32-expr? (cadr e) locals)
                    (i32-expr? (caddr e) locals))
               (mask-literal? (cadr e))
               (mask-literal? (caddr e))))
          ;; a left shift only where it cannot leave that range
          ((bitwise-arithmetic-shift-left)
           (and (i32-expr? (cadr e) locals)
                (i32-expr? (caddr e) locals)
                (typed-shift-fits? (cadr e) (caddr e) locals)))
          ((remainder)
           (and (i32-expr? (cadr e) locals)
                (i32-expr? (caddr e) locals)))
          ((quotient)
           (and (i32-expr? (cadr e) locals)
                (i32-literal? (caddr e))
                (> (caddr e) 0)))
          (else #f))))
   (else #f)))

(define (compile-i32 e locals cell)
  (cond
   ((i32-literal? e) (i32const e))
   ((symbol? e)
    (if (i32-slot? e locals)
        (local-get (cdr (assq e locals)))
        (list (compile-exp e locals cell #f) (unwrap-int))))
   ((and (pair? e) (i32-if? e locals))
    (let* ((t (compile-test (cadr e) locals cell))
           (c (compile-i32 (caddr e) locals cell))
           (alt (compile-i32 (cadddr e) locals cell)))
      (list t #x04 #x7F c #x05 alt #x0B)))
   ((and (pair? e) (i32-expr? e locals))
    (let ((rop ($i32-prim-of e locals)))
      (if (eq? rop '%mem-u8-ref)
          (list (compile-exp (cadr e) locals cell #f) (unwrap-int)
                #x2D (uleb 0) (uleb 0))
          ;; compile in source order: codegen effects must not
          ;; depend on the host's argument evaluation order
          (let ((ab (compile-i32-operands rop e locals cell)))
            (case rop
              ((bitwise-and) (list ab #x71))
              ((bitwise-ior) (list ab #x72))
              ((bitwise-xor) (list ab #x73))
              ((bitwise-arithmetic-shift-right bitwise-arithmetic-shift-left)
               (list ab (checked-shift rop cell)))
              ((remainder) (list ab (checked-remainder cell)))
              ;; i32-expr? takes a quotient only by a positive literal
              ((quotient) (list ab #x6D)))))))
   (else (list (compile-exp e locals cell #f) (unwrap-int)))))

;; the prims that route through the context whatever their
;; arguments: raw in, one box out -- a chain of them keeps its
;; intermediates on the wasm stack
(define i32-context-prims
  '(bitwise-and bitwise-ior bitwise-xor
    bitwise-arithmetic-shift-left bitwise-arithmetic-shift-right))
;; A direct call of one of the five.  A typed tree -- every operand
;; typed, and a left shift that cannot overflow (i32-expr?) -- is the
;; machine operation on machine integers, as it always was.  Any other
;; call takes exact integers of any size (ledger R76): two operands go
;; through bitwise2, and bitwise-and, -ior and -xor take any number,
;; folded two at a time, with the answers prim-nary gives for none and
;; one.  The shifts take exactly two.
(define (compile-i32-prim op args locals cell)
  (let ((n (length args)))
    (cond
     ((and (= n 2) (i32-expr? (cons op args) locals))
      (let ((ab (compile-i32-operands op (cons op args) locals cell)))
        (list ab
              (case op
                ((bitwise-and) #x71)
                ((bitwise-ior) #x72)
                ((bitwise-xor) #x73)
                (else (checked-shift op cell)))
              (wrap-int))))
     ((or (= n 2) (nary? op))
      ;; arguments compile once, in source order
      (let ((argc (map-in-order (lambda (a) (compile-exp a locals cell #f))
                                args)))
        (cond
         ((= n 0) (emit-fixnum (nary-zero op)))
         ((= n 1) (bitwise2 op (emit-fixnum (nary-zero op)) (car argc) cell))
         (else
          (nary-fold (lambda (x y) (bitwise2 op x y cell)) argc args cell)))))
     (else (errorf 'goeteia "wrong argument count for primitive:" op)))))

;; One of the five on two operands of any kind, the eqrefs acode and
;; bcode leave.  Both fixnums is the fast path inline: and, ior and xor
;; straight on the tagged values, whose low bit stays clear; the left
;; shift when the count is 0 to 29 and the result a fixnum, which it
;; tests as checked-shift does; the right shift when the count is not
;; negative, a count of 31 or more answering by the sign.  Everything
;; else -- a bignum, an overflowing or negative shift, a value that is
;; not an exact integer -- calls the prelude's two-operand procedure,
;; which answers exactly or raises.
;;
;; The layout keeps the fast path short (amendment 3 of R76).  Each
;; operand is tested and cast in one step by br_on_cast, so the fast
;; path holds no second test; every way off it is a branch to the end
;; of one block, after which the call is emitted once:
;;
;;   block $out (result eqref)
;;     block $slow
;;       block (result i31ref) ta; br_on_cast 0 eq->i31; drop; br 1 end
;;       i31.get_s -> ra
;;       block (result i31ref) tb; br_on_cast 0 eq->i31; drop; br 1 end
;;       i31.get_s -> rb
;;       (ra | rb) & 1, br_if 0: a character is an i31 with the low bit set
;;       the operation on ra and rb, br_if 0 where it cannot answer
;;       br 1 (to $out, with the answer)
;;     end
;;     ta tb call the procedure
;;   end
(define (bitwise2 op acode bcode cell)
  (let ((ta (fresh-local! cell)))
   (let ((tb (fresh-local! cell)))
    (let ((ra (i32-scratch! cell)))
     (let ((rb (i32-scratch! cell)))
      (define (raw t r)
        (list #x02 T-I31
              (local-get t)
              ;; br_on_cast, flags 1: the input may be null, the output
              ;; not; the label is the enclosing block, eq to i31
              (gc-op #x18) #x01 (uleb 0) T-EQREF T-I31
              #x1A
              #x0C (uleb 1)
              #x0B
              (gc-op #x1D) (local-set r)))
      (list acode (local-set ta) bcode (local-set tb)
            #x02 T-EQREF
            #x02 #x40
            (raw ta ra)
            (raw tb rb)
            ;; a character is an i31 too, told from a fixnum by its low
            ;; bit: either one set goes to the procedure, which refuses
            ;; it (amendment 4 of R76)
            (local-get ra) (local-get rb) #x72 (i32const 1) #x71
            #x0D (uleb 0)
            (case op
              ((bitwise-and bitwise-ior bitwise-xor)
               (list (local-get ra) (local-get rb)
                     (case op
                       ((bitwise-and) #x71)
                       ((bitwise-ior) #x72)
                       (else #x73))
                     (gc-op #x1C)))
              (else (fast-shift op ra rb cell)))
            #x0C (uleb 1)
            #x0B
            (local-get ta) (local-get tb)
            (generic-call (case op
                            ((bitwise-and) '$band2)
                            ((bitwise-ior) '$bior2)
                            ((bitwise-xor) '$bxor2)
                            ((bitwise-arithmetic-shift-left) '$shl2)
                            (else '$shr2)))
            #x0B))))))

;; the fast path of a shift of the raw tagged fixnums in ra and rb,
;; inside bitwise2's $slow block: it leaves the eqref answer, or
;; branches to the end of that block (br_if 0) where it cannot answer.
;; As in checked-shift, one local per let.
(define (fast-shift op ra rb cell)
  (let ((n (i32-scratch! cell)))
   (let ((k (i32-scratch! cell)))
    ;; n sign-extended, shifted by k, in 64 bits
    (define (wide)
      (list (local-get n) #xAC (local-get k) #xAD #x86))
    (list
     (local-get ra) (i32const 1) #x75 (local-set n)
     (local-get rb) (i32const 1) #x75 (local-set k)
     (if (eq? op 'bitwise-arithmetic-shift-left)
         (list
          ;; a count from 0 to 29, unsigned
          (local-get k) (i32const 30) #x4F #x0D (uleb 0)
          ;; the result fits 32 bits, and then bits 29 to 31 agree, as
          ;; in checked-shift
          (wide) (wide) #xC4 #x52 #x0D (uleb 0)
          (wide) #xA7 (i32const 29) #x75
          (wide) #xA7 (i32const 31) #x75
          #x47 #x0D (uleb 0)
          (wide) #xA7 (wrap-int))
         (list
          (local-get k) (i32const 0) #x48 #x0D (uleb 0)
          ;; select keeps k when k < 31, unsigned, and 31 otherwise
          (local-get n)
          (local-get k) (i32const 31)
          (local-get k) (i32const 31) #x49
          #x1B
          #x75
          (wrap-int)))))))

;; i32.rem_s of two raw i32s on the stack, with a zero divisor sent to
;; the prelude's generic remainder, which raises the condition naming
;; remainder; the divide itself would trap, and a trap is not
;; catchable.  The unreachable after the call tells the validator that
;; nothing comes back.  As in checked-shift, one local per let.
(define (checked-remainder cell)
  (let ((n (i32-scratch! cell)))
   (let ((d (i32-scratch! cell)))
    (list (local-set d) (local-set n)
          (local-get d) #x45
          #x04 #x40
          (local-get n) (wrap-int) (local-get d) (wrap-int)
          (generic-call '$rem2) #x00
          #x0B
          (local-get n) (local-get d) #x6F))))

;; An arithmetic shift of two machine integers on the stack, leaving
;; the exact result or refusing.  Fixnums run from -2^29 to 2^29 - 1.
;; The bare instructions are wrong at both ends: i32.shl wraps a result
;; that does not fit (1 << 29 came out -2^29) and both shifts take the
;; count modulo 32 (1 << 32 came out 1, 1024 >> 40 came out 4).
;;
;; Left: a count from 0 to 29 shifts in 64 bits, where nothing is lost,
;; and the result must land in the fixnum range; zero shifted by any
;; non-negative count is zero; anything else -- a larger count, a
;; negative one, a result out of range -- is refused.  Right: a
;; negative count is refused, and a count of 31 or more answers what 31
;; answers, 0 or -1 by the sign, which is the exact result.
;;
;; A refusal calls the prelude's $shl-refused or $shr-refused, which
;; raise a condition naming the procedure, so a guard catches it; the
;; unreachable after the call only tells the validator that nothing
;; comes back.  A trap would not be catchable, and a compile-time error
;; would refuse a program whose overflowing shift is never reached.
(define (checked-shift op cell)
  ;; two lets, not one: each allocates a local, and the two hosts that
  ;; run this compiler need not evaluate one let's inits in the same
  ;; order.  Not let* either: the expander makes its innermost body a
  ;; begin, which the internal defines below may not sit in
  (let ((n (i32-scratch! cell)))
   (let ((k (i32-scratch! cell)))
    (define (refuse)
      (list (local-get n) (wrap-int) (local-get k) (wrap-int)
            (generic-call (if (eq? op 'bitwise-arithmetic-shift-left)
                              '$shl-refused
                              '$shr-refused))
            #x00))
    ;; n sign-extended, shifted by k, in 64 bits
    (define (wide)
      (list (local-get n) #xAC (local-get k) #xAD #x86))
    (list
     (local-set k) (local-set n)
     (if (eq? op 'bitwise-arithmetic-shift-left)
         (list (local-get k) (i32const 30) #x49
               #x04 T-I32
               ;; in range iff it fits 32 bits and then bits 29 to 31
               ;; agree -- the test * makes, with small constants only,
               ;; because a constant of 2^29 or more is not a fixnum in
               ;; the self-hosted compiler and sleb could not encode it
               (wide) (wide) #xC4 #x51
               #x04 T-I32
               (wide) #xA7 (i32const 29) #x75
               (wide) #xA7 (i32const 31) #x75
               #x46
               #x05 (i32const 0) #x0B
               #x04 T-I32 (wide) #xA7 #x05 (refuse) #x0B
               #x05
               (local-get n) OP-I32-EQZ
               (local-get k) (i32const 0) #x4E
               #x71
               #x04 T-I32 (i32const 0) #x05 (refuse) #x0B
               #x0B)
         (list (local-get k) (i32const 0) #x48
               #x04 T-I32
               (refuse)
               #x05
               ;; select keeps k when k < 31, unsigned, and 31 otherwise
               (local-get n)
               (local-get k) (i32const 31)
               (local-get k) (i32const 31) #x49
               #x1B
               #x75
               #x0B))))))

;; A local that holds a raw i32 rather than an eqref: locals-decl reads
;; the (- -100000 slot) entry in *f64-slots* as i32.
(define (i32-scratch! cell)
  (let ((v (fresh-local! cell)))
    (set! *f64-slots* (cons (- -100000 v) *f64-slots*))
    v))

;; who, when given, is the fl comparison whose own operand e is: a generic
;; operand is then tested with br_on_cast and refused in that name
;; ($fl-refuse) instead of cast.  It applies to e's own unwrap only, not
;; to the operands of an fl+ inside it: the fl arithmetic family casts as
;; before (docs/limits.md, ledger R102).
(define (compile-f64 e locals cell . who)
  (define (leaf)
    (if (pair? who) (checked-unwrap-fl (car who) cell) (unwrap-fl)))
  (define (direct rop)
    (case rop
      ((fl+ fl- fl* fl/)
       (let* ((a (compile-f64 (cadr e) locals cell))
              (b (compile-f64 (caddr e) locals cell)))
         (list a b (case rop ((fl+) #xA0) ((fl-) #xA1)
                     ((fl*) #xA2) (else #xA3)))))
      ((flsqrt flfloor fltruncate)
       (list (compile-f64 (cadr e) locals cell)
             (case rop ((flsqrt) #x9F) ((flfloor) #x9C) (else #x9D))))
      ((fixnum->flonum)
       (list (compile-exp (cadr e) locals cell #f) (unwrap-int) #xB7))
      ((%mem-f64-ref)
       (list (compile-exp (cadr e) locals cell #f) (unwrap-int)
             #x2B (uleb 3) (uleb 0)))
      ((%mem-f32-ref)
       (list (compile-exp (cadr e) locals cell #f) (unwrap-int)
             #x2A (uleb 2) (uleb 0) #xBB))
      ((%f32x4-dot) (compile-f32x4-dot (cdr e) locals cell))))
  (cond
   ((and (number? e) (flonum? e)) (list #x44 (ieee-bytes e)))
   ((symbol? e)
    (let ((slot (assq e locals)))
      (if (and slot (memv (cdr slot) *f64-slots*))
          (local-get (cdr slot))               ; raw f64 slot, no unbox
          (list (compile-exp e locals cell #f) (leaf)))))
   ((pair? e)
    (let* ((h (car e))
           (rop (head-op h)))
      ;; direct only when the head really is the primitive: not
      ;; lexically bound, not redefined at top level, arity right
      (cond
       ((and rop (memq rop fl-direct-ops)
             (not (assq h locals))
             (not (top-level-defined? h))
             (let ((a (assq rop prim-arity)))
               (and a (= (length (cdr e)) (cdr a)))))
        (direct rop))
       ;; an if with two flonum arms stays in the f64 context: the
       ;; wasm if blocks type f64 and neither branch boxes
       ((fl-if? e locals)
        (let* ((t (compile-test (cadr e) locals cell))
               (c (compile-f64 (caddr e) locals cell))
               (alt (compile-f64 (cadddr e) locals cell)))
          (list t #x04 T-F64 c #x05 alt #x0B)))
       (else (list (compile-exp e locals cell #f) (leaf))))))
   (else (list (compile-exp e locals cell #f) (leaf)))))

;; an eqref that should be a flonum, to its f64: br_on_cast to the
;; flonum, which is the test the cast makes, and otherwise the prelude's
;; $fl-refuse, which raises &assertion in the comparison's name
(define (checked-unwrap-fl who cell)
  (let ((t (fresh-local! cell)))
    (list (local-set t)
          #x02 #x64 (sleb TY-FLONUM)
          (local-get t)
          ;; br_on_cast, flags 1: the input may be null, the output not;
          ;; to the block's end, eq to the flonum struct
          (gc-op #x18) #x01 (uleb 0) T-EQREF (sleb TY-FLONUM)
          #x1A
          (compile-exp (list 'quote who) '() cell #f) (local-get t)
          (generic-call '$fl-refuse)
          #x00
          #x0B
          (gc-op #x02 (uleb TY-FLONUM) (uleb 0)))))

;; float primitives bypass the generic path so their arguments compile
;; in the f64 context (no intermediate boxing)
(define fl-context-prims
  '(fl+ fl- fl* fl/ fl=? fl<? flsqrt flfloor fltruncate
    fixnum->flonum %fl->fx %mem-f64-set! %mem-f32-set!
    %f32x4-scale! %f32x4-axpy! %f32x4-dot
    %fl->bits16 %bits16->fl %single->bits16 %bits16->single))
(define (compile-fl-prim op args locals cell)
  (let ((expect (assq op prim-arity)))
    (unless (= (length args) (cdr expect))
      (errorf 'goeteia "wrong argument count for primitive:" op)))
  (case op
    ((fl+ fl- fl* fl/)
     (let* ((a (compile-f64 (car args) locals cell))
            (b (compile-f64 (cadr args) locals cell)))
       (list a b (case op ((fl+) #xA0) ((fl-) #xA1) ((fl*) #xA2) (else #xA3))
             (struct-new TY-FLONUM))))
    ((fl=? fl<?)
     (let* ((a (compile-f64 (car args) locals cell op))
            (b (compile-f64 (cadr args) locals cell op)))
       (list a b (if (eq? op 'fl=?) #x61 #x63) (boolify))))
    ((flsqrt flfloor fltruncate)
     (list (compile-f64 (car args) locals cell)
           (case op ((flsqrt) #x9F) ((flfloor) #x9C) (else #x9D))
           (struct-new TY-FLONUM)))
    ((fixnum->flonum)
     (list (compile-exp (car args) locals cell #f) (unwrap-int) #xB7
           (struct-new TY-FLONUM)))
    ((%fl->fx)
     (list (compile-f64 (car args) locals cell) #xAA (wrap-int)))
    ;; The bits of an IEEE number, 16 at a time, so that every piece is
    ;; a fixnum: (%fl->bits16 x i) is bits 16i to 16i+15 of the double
    ;; x, (%single->bits16 x i) the same of x rounded to a single
    ;; (f32.demote_f64: to nearest, ties to even), and the other two
    ;; build a number from its pieces, the lowest first.  The
    ;; reinterpret instructions do the work; JS does it with a DataView
    ;; and gives the same bits.
    ((%fl->bits16)
     (let* ((x (compile-f64 (car args) locals cell))
            (i (compile-exp (cadr args) locals cell #f)))
       ;; i64.reinterpret_f64, shifted right by 16i (i64.extend_i32_u,
       ;; i64.shr_u), i32.wrap_i64, the low 16 bits
       (list x #xBD i (unwrap-int) (i32const 4) #x74 #xAD #x88 #xA7
             (i32const 65535) #x71 (wrap-int))))
    ((%single->bits16)
     (let* ((x (compile-f64 (car args) locals cell))
            (i (compile-exp (cadr args) locals cell #f)))
       ;; f32.demote_f64, i32.reinterpret_f32, i32.shr_u by 16i
       (list x #xB6 #xBC i (unwrap-int) (i32const 4) #x74 #x76
             (i32const 65535) #x71 (wrap-int))))
    ((%bits16->fl)
     ;; each piece i64.extend_i32_u, shifted left by 16i, or-ed in;
     ;; f64.reinterpret_i64
     (let ((pieces (map-in-order (lambda (a) (compile-exp a locals cell #f))
                                 args)))
       (list (car pieces) (unwrap-int) #xAD
             (let more ((ps (cdr pieces)) (shift 16))
               (if (null? ps)
                   '()
                   (list (car ps) (unwrap-int) #xAD #x42 (sleb shift) #x86
                         #x84
                         (more (cdr ps) (+ shift 16)))))
             #xBF (struct-new TY-FLONUM))))
    ((%bits16->single)
     ;; f32.reinterpret_i32 of the two pieces, f64.promote_f32
     (let* ((lo (compile-exp (car args) locals cell #f))
            (hi (compile-exp (cadr args) locals cell #f)))
       (list lo (unwrap-int) hi (unwrap-int) (i32const 16) #x74 #x72
             #xBE #xBB (struct-new TY-FLONUM))))
    ((%f32x4-dot)
     (list (compile-f32x4-dot args locals cell)
           (struct-new TY-FLONUM)))
    ((%mem-f64-set!)
     (let* ((a (compile-exp (car args) locals cell #f))
            (v (compile-f64 (cadr args) locals cell)))
       (list a (unwrap-int) v #x39 (uleb 3) (uleb 0) (global-get G-VOID))))
    ((%mem-f32-set!)
     (let* ((a (compile-exp (car args) locals cell #f))
            (v (compile-f64 (cadr args) locals cell)))
       (list a (unwrap-int) v #xB6 #x38 (uleb 2) (uleb 0)
             (global-get G-VOID))))
    ;; ---- wasm SIMD, the scalar-mixing pair: the flonum argument
    ;; compiles in the f64 context, demotes, and splats to 4 lanes
    ((%f32x4-scale!)
     ;; (%f32x4-scale! dst a s): [dst] = [a] * splat(s)
     (let* ((d (compile-exp (car args) locals cell #f))
            (a (compile-exp (cadr args) locals cell #f))
            (s (compile-f64 (caddr args) locals cell)))
       (list d (unwrap-int)
             a (unwrap-int) #xFD (uleb 0) (uleb 0) (uleb 0)
             s #xB6 #xFD (uleb 19)                  ; f32x4.splat
             #xFD (uleb 230)                        ; f32x4.mul
             #xFD (uleb 11) (uleb 0) (uleb 0)       ; v128.store
             (global-get G-VOID))))
    ((%f32x4-axpy!)
     ;; (%f32x4-axpy! dst a b s): [dst] = [a] + [b] * splat(s) --
     ;; one column of a matrix product per call, as an explicit
     ;; mul then add.  (A fused relaxed_madd is ~3% faster on V8 but
     ;; fails to validate on engines without relaxed SIMD -- this
     ;; kernel is memory bound, so the portable spelling wins)
     (let* ((d (compile-exp (car args) locals cell #f))
            (a (compile-exp (cadr args) locals cell #f))
            (b (compile-exp (caddr args) locals cell #f))
            (s (compile-f64 (cadddr args) locals cell)))
       (list d (unwrap-int)
             a (unwrap-int) #xFD (uleb 0) (uleb 0) (uleb 0)
             b (unwrap-int) #xFD (uleb 0) (uleb 0) (uleb 0)
             s #xB6 #xFD (uleb 19)
             #xFD (uleb 230)                        ; f32x4.mul
             #xFD (uleb 228)                        ; f32x4.add
             #xFD (uleb 11) (uleb 0) (uleb 0)
             (global-get G-VOID))))))

(define (compile-prim op args locals cell)
  (cond
   ((memq op fl-context-prims) (compile-fl-prim op args locals cell))
   ((memq op i32-context-prims) (compile-i32-prim op args locals cell))
   ;; provably-fixnum quotient/remainder skip the bignum dispatch
   ((and (memq op '(quotient remainder))
         (= (length args) 2)
         (i32-expr? (cons (if (eq? op 'quotient) 'quotient 'remainder)
                          args)
                    locals))
    (let* ((a (compile-i32 (car args) locals cell))
           (b (compile-i32 (cadr args) locals cell)))
      ;; i32-expr? takes a quotient only by a positive literal
      (list a b
            (if (eq? op 'quotient) #x6D (checked-remainder cell))
            (wrap-int))))
   (else (compile-prim* op args locals cell))))

;; The code of two or more arguments of an n-ary operation combined left
;; to right by combine, given the arguments' code (codes) and their
;; source (args).  A fold that combines the first two before evaluating
;; the third skips the rest when that combination raises (ledger R99).
;; Where every argument after the second is a literal, a quote form or a
;; variable reference, which neither has an effect nor raises, nothing
;; can tell, and the fold is the plain one.  Otherwise every argument is
;; stored in a local first, in source order, and the fold reads them
;; back: all or nothing, since a variable read after the first
;; combination could follow a later argument that assigns it.
(define (nary-fold combine codes args cell)
  (define (fold cs)
    (let loop ((code (car cs)) (rest (cdr cs)))
      (if (null? rest)
          code
          (loop (combine code (car rest)) (cdr rest)))))
  (if (nary-inert-operands? (cddr args))
      (fold codes)
      (let ((sg (nary-args-first codes cell)))
        (list (car sg) (fold (cdr sg))))))

;; Expressions whose code neither has an effect nor raises: the
;; literals and quote forms compile-exp compiles to a constant, and a
;; variable reference, local or top-level (compile-ref).
(define (nary-inert-operands? es)
  (or (null? es)
      (let ((e (car es)))
        (and (or (symbol? e) (number? e) (boolean? e) (char? e) (string? e)
                 (and (pair? e) (eq? (resolve-tag (car e)) 'quote)))
             (nary-inert-operands? (cdr es))))))

;; Each of codes stored in a local: (setup . gets), setup evaluating
;; them all in source order and gets reading them back.
(define (nary-args-first codes cell)
  (let loop ((cs codes) (setup '()) (gets '()))
    (if (null? cs)
        (cons (reverse setup) (reverse gets))
        (let ((t (fresh-local! cell)))
          (loop (cdr cs)
                (cons (list (car cs) (local-set t)) setup)
                (cons (local-get t) gets))))))

(define (compile-prim* op args locals cell)
  ;; arguments compile once, in source order
  (define argc (map-in-order (lambda (a) (compile-exp a locals cell #f)) args))
  (define (arg i) (list-ref argc i))
  ;; a silently dropped argument is a miscompile; check arities here
  (let ((expect (assq op prim-arity)))
    (when (and expect
               (not (memq op '(+ - *)))
               (not (= (length args) (cdr expect))))
      (errorf 'goeteia "wrong argument count for primitive:" op)))
  (case op
    ((+ - *)
     ;; n-ary as nested binary ops, each with a fixnum fast path and
     ;; a generic fallback (bignum promotion, flonum contagion).  The
     ;; zero- and one-argument answers come from prim-nary, which the
     ;; value form reads too.
     (cond
      ((= (length args) 1)
       (if (eq? (nary-unary op) 'negate)
           (arith2 '- (emit-fixnum 0) (arg 0) cell)
           (arg 0)))
      ((= (length args) 0)
       (let ((z (nary-zero op)))
         (if z
             (emit-fixnum z)
             (errorf 'goeteia "this primitive needs an argument:" op))))
      (else
       (nary-fold (lambda (x y) (arith2 op x y cell)) argc args cell))))
    ((quotient remainder)
     (arith2 op (arg 0) (arg 1) cell))
    ((= < %lt %le %eq zero? eq?) (list (pred-i32 op argc cell) (boolify)))
    ((cons) (list (arg 0) (arg 1) (struct-new TY-PAIR)))
    ((car) (list (arg 0) (ref-cast TY-PAIR) (struct-get TY-PAIR 0)))
    ((cdr) (list (arg 0) (ref-cast TY-PAIR) (struct-get TY-PAIR 1)))
    ((set-car!) (list (arg 0) (ref-cast TY-PAIR) (arg 1)
                      (struct-set TY-PAIR 0) (global-get G-VOID)))
    ((set-cdr!) (list (arg 0) (ref-cast TY-PAIR) (arg 1)
                      (struct-set TY-PAIR 1) (global-get G-VOID)))
    ((pair? null?) (list (pred-i32 op argc cell) (boolify)))
    ((fixnum? char?)
     ;; i31 with the right tag bit
     (let ((tmp (fresh-local! cell)))
       (list (arg 0) (local-set tmp)
             ;; abstract heap types are single-byte negative codes,
             ;; not sleb-encoded type indices
             (local-get tmp) (gc-op #x14 T-I31)
             #x04 T-I32
             (local-get tmp) (untag) (i32const 1) #x71 ; i32.and
             (if (eq? op 'fixnum?) OP-I32-EQZ '())
             #x05 (i32const 0) #x0B
             (boolify))))
    ((flonum?) (list (arg 0) (ref-test TY-FLONUM) (boolify)))
    ;; fl arithmetic, %fl->fx and %mem-f*-set! never reach here: they
    ;; dispatch to compile-fl-prim so arguments compile unboxed
    ((%bignum?) (list (arg 0) (ref-test TY-BIGNUM) (boolify)))
    ((%make-bignum)
     ;; (sign-fixnum limbs-vector)
     (list (arg 0) (unwrap-int) (arg 1) (ref-cast TY-VECTOR)
           (struct-new TY-BIGNUM)))
    ((%bignum-sign)
     (list (arg 0) (ref-cast TY-BIGNUM) (struct-get TY-BIGNUM 0) (wrap-int)))
    ((%bignum-limbs)
     (list (arg 0) (ref-cast TY-BIGNUM) (struct-get TY-BIGNUM 1)))
    ((%ratio?) (list (arg 0) (ref-test TY-RATIO) (boolify)))
    ((%make-ratio) (list (arg 0) (arg 1) (struct-new TY-RATIO)))
    ((%ratio-num) (list (arg 0) (ref-cast TY-RATIO) (struct-get TY-RATIO 0)))
    ((%ratio-den) (list (arg 0) (ref-cast TY-RATIO) (struct-get TY-RATIO 1)))
    ((%complex?) (list (arg 0) (ref-test TY-COMPLEX) (boolify)))
    ((%make-complex) (list (arg 0) (arg 1) (struct-new TY-COMPLEX)))
    ((%cx-re) (list (arg 0) (ref-cast TY-COMPLEX) (struct-get TY-COMPLEX 0)))
    ((%cx-im) (list (arg 0) (ref-cast TY-COMPLEX) (struct-get TY-COMPLEX 1)))
    ((%path-byte)
     (list (arg 0) (unwrap-int) #x10 (uleb FN-PATH-BYTE) (global-get G-VOID)))
    ((%open-read) (list #x10 (uleb FN-OPEN-READ) (wrap-int)))
    ((%open-write) (list #x10 (uleb FN-OPEN-WRITE) (wrap-int)))
    ((%fread)
     (list (arg 0) (unwrap-int) #x10 (uleb FN-FREAD) (wrap-int)))
    ((%fwrite)
     (list (arg 0) (unwrap-int) (arg 1) (unwrap-int)
           #x10 (uleb FN-FWRITE) (global-get G-VOID)))
    ((%fclose)
     (list (arg 0) (unwrap-int) #x10 (uleb FN-FCLOSE) (global-get G-VOID)))
    ((%js-ref?) (list (arg 0) (ref-test TY-JSREF) (boolify)))
    ((%js-arg-byte)
     (list (arg 0) (unwrap-int) #x10 (uleb FN-JS-ARG-BYTE)
           (global-get G-VOID)))
    ((%js-global)
     (list #x10 (uleb FN-JS-GLOBAL) (struct-new TY-JSREF)))
    ((%js-get)
     (list (arg 0) (unwrap-js) #x10 (uleb FN-JS-GET) (struct-new TY-JSREF)))
    ((%js-await)
     (list (arg 0) (unwrap-js) #x10 (uleb FN-JS-AWAIT) (struct-new TY-JSREF)))
    ((%js-set!)
     (list (arg 0) (unwrap-js) (arg 1) (unwrap-js)
           #x10 (uleb FN-JS-SET) (global-get G-VOID)))
    ((%js-push)
     (list (arg 0) (unwrap-js) #x10 (uleb FN-JS-PUSH) (global-get G-VOID)))
    ((%js-call)
     (list (arg 0) (unwrap-js) (arg 1) (unwrap-js)
           #x10 (uleb FN-JS-CALL) (struct-new TY-JSREF)))
    ((%js-new)
     (list (arg 0) (unwrap-js) #x10 (uleb FN-JS-NEW) (struct-new TY-JSREF)))
    ((%js-string)
     (list #x10 (uleb FN-JS-STRING) (struct-new TY-JSREF)))
    ((%js-str-len)
     (list (arg 0) (unwrap-js) #x10 (uleb FN-JS-STR-LEN) (wrap-int)))
    ((%js-str-byte)
     (list (arg 0) (unwrap-int) #x10 (uleb FN-JS-STR-BYTE) (wrap-int)))
    ((%js-number)
     (list (arg 0) (unwrap-fl) #x10 (uleb FN-JS-NUMBER)
           (struct-new TY-JSREF)))
    ((%js-to-number)
     (list (arg 0) (unwrap-js) #x10 (uleb FN-JS-TO-NUMBER)
           (struct-new TY-FLONUM)))
    ((%js-eq)
     (list (arg 0) (unwrap-js) (arg 1) (unwrap-js)
           #x10 (uleb FN-JS-EQ) (boolify)))
    ((%js-bool)
     (list (arg 0) (unwrap-js) #x10 (uleb FN-JS-BOOL) (boolify)))
    ((%js-undefined)
     (list #x10 (uleb FN-JS-UNDEFINED) (struct-new TY-JSREF)))
    ((%js-fn)
     ;; the closure crosses as an opaque eqref; the host hands it
     ;; back through $jscb when the JS function is invoked
     (list (arg 0) #x10 (uleb FN-JS-FN) (struct-new TY-JSREF)))
    ((%js-cb-argc) (list #x10 (uleb FN-JS-CB-ARGC) (wrap-int)))
    ((%js-cb-arg)
     (list (arg 0) (unwrap-int) #x10 (uleb FN-JS-CB-ARG)
           (struct-new TY-JSREF)))
    ((%js-cb-ret)
     (list (arg 0) (unwrap-js) #x10 (uleb FN-JS-CB-RET)
           (global-get G-VOID)))
    ((string? symbol? procedure?) (list (pred-i32 op argc cell) (boolify)))
    ((boolean?)
     (let ((tmp (fresh-local! cell)))
       (list (arg 0) (local-set tmp)
             (local-get tmp) (global-get G-TRUE) OP-REF-EQ
             (local-get tmp) (global-get G-FALSE) OP-REF-EQ
             #x72                       ; i32.or
             (boolify))))
    ((char->integer)
     ;; (c<<1)|1 -> c<<1: clear the tag bit
     (list (arg 0) (untag) (i32const -2) #x71 (gc-op #x1C)))
    ((%integer->char)
     ;; n<<1 -> (n<<1)|1: set the tag bit.  The RAW primitive: it
     ;; enforces nothing, which is why the exported integer->char is a
     ;; prelude procedure that checks the Unicode scalar range first.
     ;; Callers use this name only where the bound is visible at the
     ;; call site.
     (list (arg 0) (untag) (i32const 1) #x72 (gc-op #x1C)))
    ((string-length)
     (list (arg 0) (ref-cast TY-STRING) (gc-op #x0F) (wrap-int)))
    ((string-ref)
     (list (arg 0) (ref-cast TY-STRING)
           (arg 1) (unwrap-int)
           (gc-op #x0D (uleb TY-STRING)) ; array.get_u
           (i32const 1) #x74 (i32const 1) #x72 (gc-op #x1C)))
    ((symbol->string)
     (list (arg 0) (ref-cast TY-SYMBOL) (struct-get TY-SYMBOL 0)))
    ((string-set!)
     ;; (string-set! s i char)
     (list (arg 0) (ref-cast TY-STRING)
           (arg 1) (unwrap-int)
           (arg 2) (untag) (i32const 1) #x75          ; char code
           (gc-op #x0E (uleb TY-STRING))              ; array.set
           (global-get G-VOID)))
    ((eof-object) (global-get G-EOF))
    ((eof-object?) (list (pred-i32 op argc cell) (boolify)))
    ;; ---- the linear staging memory ----
    ;; a plain wasm memory, exported as "memory": Scheme writes bulk
    ;; numeric data here and the host reads it zero-copy as a typed
    ;; array (and vice versa). Addresses are byte offsets (fixnums);
    ;; i32 slots carry fixnum-range values.
    ((%mem-u8-ref)
     (list (arg 0) (unwrap-int) #x2D (uleb 0) (uleb 0) (wrap-int)))
    ((%mem-u8-set!)
     (list (arg 0) (unwrap-int) (arg 1) (unwrap-int)
           #x3A (uleb 0) (uleb 0) (global-get G-VOID)))
    ((%mem-i32-ref)
     (list (arg 0) (unwrap-int) #x28 (uleb 2) (uleb 0) (wrap-int)))
    ((%mem-i32-set!)
     (list (arg 0) (unwrap-int) (arg 1) (unwrap-int)
           #x36 (uleb 2) (uleb 0) (global-get G-VOID)))
    ((%mem-f32-ref)                                  ; load f32, promote, box
     (list (arg 0) (unwrap-int) #x2A (uleb 2) (uleb 0)
           #xBB (struct-new TY-FLONUM)))
    ((%mem-f64-ref)
     (list (arg 0) (unwrap-int) #x2B (uleb 3) (uleb 0)
           (struct-new TY-FLONUM)))
    ((%mem-size) (list #x3F #x00 (wrap-int)))        ; pages (64 KiB each)
    ((%mem-grow) (list (arg 0) (unwrap-int) #x40 #x00 (wrap-int)))
    ;; ---- wasm SIMD over staging memory: [dst] = [a] OP [b], four
    ;; f32 lanes per instruction.  The v128 lives only on the wasm
    ;; stack inside this one sequence, so no new types anywhere
    ((%f32x4-add! %f32x4-sub! %f32x4-mul!)
     (list (arg 0) (unwrap-int)
           (arg 1) (unwrap-int) #xFD (uleb 0) (uleb 0) (uleb 0)
           (arg 2) (unwrap-int) #xFD (uleb 0) (uleb 0) (uleb 0)
           #xFD (uleb (case op
                        ((%f32x4-add!) 228)          ; f32x4.add
                        ((%f32x4-sub!) 229)          ; f32x4.sub
                        (else 230)))                 ; f32x4.mul
           #xFD (uleb 11) (uleb 0) (uleb 0)          ; v128.store
           (global-get G-VOID)))
    ((bitwise-and bitwise-ior bitwise-xor)
     ;; the *2 fixnum tag passes through and/ior/xor unchanged
     (list (arg 0) (untag) (arg 1) (untag)
           (case op ((bitwise-and) #x71) ((bitwise-ior) #x72) (else #x73))
           (gc-op #x1C)))
    ((bitwise-arithmetic-shift-left bitwise-arithmetic-shift-right)
     (list (arg 0) (unwrap-int) (arg 1) (unwrap-int)
           (checked-shift op cell) (wrap-int)))
    ((vector?) (list (arg 0) (ref-test TY-VECTOR) (boolify)))
    ((%make-vector)
     ;; (fill n) on the stack; array.new
     (list (arg 1) (arg 0) (unwrap-int) (gc-op #x06 (uleb TY-VECTOR))))
    ((vector-length)
     (list (arg 0) (ref-cast TY-VECTOR) (gc-op #x0F) (wrap-int)))
    ((vector-ref)
     (list (arg 0) (ref-cast TY-VECTOR) (arg 1) (unwrap-int)
           (gc-op #x0B (uleb TY-VECTOR))))
    ((vector-set!)
     (list (arg 0) (ref-cast TY-VECTOR) (arg 1) (unwrap-int) (arg 2)
           (gc-op #x0E (uleb TY-VECTOR)) (global-get G-VOID)))
    ((bytevector?) (list (arg 0) (ref-test TY-BV) (boolify)))
    ((%make-bytevector)
     ;; (fill-byte n) -> fresh byte array wrapped in the bv struct
     (list (arg 1) (unwrap-int) (arg 0) (unwrap-int)
           (gc-op #x06 (uleb TY-STRING))
           (struct-new TY-BV)))
    ((bytevector-length)
     (list (arg 0) (ref-cast TY-BV) (struct-get TY-BV 0)
           (gc-op #x0F) (wrap-int)))
    ((bytevector-u8-ref)
     (list (arg 0) (ref-cast TY-BV) (struct-get TY-BV 0)
           (arg 1) (unwrap-int)
           (gc-op #x0D (uleb TY-STRING)) (wrap-int)))
    ((bytevector-u8-set!)
     (list (arg 0) (ref-cast TY-BV) (struct-get TY-BV 0)
           (arg 1) (unwrap-int) (arg 2) (unwrap-int)
           (gc-op #x0E (uleb TY-STRING)) (global-get G-VOID)))
    ((%record)
     ;; (%record rtd v ...): field count decides the struct type
     (list argc (struct-new (rec-ty (- (length args) 1)))))
    ((%recbase?) (list (arg 0) (ref-test TY-RECBASE) (boolify)))
    ((%record-rtd)
     (list (arg 0) (ref-cast TY-RECBASE) (struct-get TY-RECBASE 0)))
    ((%record?)
     ;; (%record? x rtd): x is an instance of the type rtd denotes.
     ;; CLOSED (the type has no descendant): a record struct whose slot
     ;; 0 is rtd.  OPEN: that test, and when it fails, the prelude's
     ;; $record-is-a?, which walks the parent fields from x's own
     ;; descriptor.
     (if (open-rtd-operand? args)
         (let* ((tmp (fresh-local! cell))
                (rtmp (fresh-local! cell))
                (xname (gensym "x"))
                (rname (gensym "rtd"))
                (walk (compile-exp
                       (list (compiler-introduced '$record-is-a?) xname rname)
                       (cons (cons xname tmp) (cons (cons rname rtmp) locals))
                       cell #f)))
           (list (arg 0) (local-set tmp)
                 (arg 1) (local-set rtmp)
                 (local-get tmp) (ref-test TY-RECBASE)
                 #x04 T-I32
                 (local-get tmp) (ref-cast TY-RECBASE)
                 (struct-get TY-RECBASE 0)
                 (local-get rtmp) OP-REF-EQ
                 #x05 (i32const 0) #x0B
                 #x04 T-EQREF (global-get G-TRUE) #x05 walk #x0B))
         (let ((tmp (fresh-local! cell)))
           (list (arg 0) (local-set tmp)
                 (local-get tmp) (ref-test TY-RECBASE)
                 #x04 T-I32
                 (local-get tmp) (ref-cast TY-RECBASE)
                 (struct-get TY-RECBASE 0)
                 (arg 1) OP-REF-EQ
                 #x05 (i32const 0) #x0B
                 (boolify)))))
    ((%record-ref)
     ;; (%record-ref x nfields index) with literal nfields/index
     (list (arg 0) (ref-cast (rec-ty (cadr args)))
           (struct-get (rec-ty (cadr args)) (+ (caddr args) 1))))
    ((%record-set!)
     ;; (%record-set! x nfields index v)
     (list (arg 0) (ref-cast (rec-ty (cadr args)))
           (arg 3)
           (struct-set (rec-ty (cadr args)) (+ (caddr args) 1))
           (global-get G-VOID)))
    ((%unreachable) (list #x00))
    ((%throw-k)
     ;; (token . value) is the exception payload; the instruction
     ;; never returns, so any result type is fine
     (list (arg 0) (arg 1) (struct-new TY-PAIR) #x08 (uleb 0)))
    ((%write-byte)
     (list (arg 0) (unwrap-int) #x10 (uleb FN-WRITE-BYTE)
           (global-get G-VOID)))
    ((%read-byte)
     (list #x10 (uleb FN-READ-BYTE) (wrap-int)))
    ((%make-string)
     (list (arg 0) (unwrap-int) (gc-op #x07 (uleb TY-STRING)))) ; array.new_default
    ((%make-symbol)
     (list (arg 0) (ref-cast TY-STRING) (struct-new TY-SYMBOL)))
    ((%interned-symbols)
     (list #x10 (uleb *reg-fn*)))
    (else (errorf 'goeteia "unhandled primitive:" op))))

;;;; ------------------------------------------------------------------
;;;; top level

(define (define-form? f)
  (and (pair? f) (eq? (car f) 'define)))
;; ---- flonum function specialization ----
;; A top-level fixed-arity function that is only ever called directly
;; (never used as a value) may take some parameters as raw f64: a
;; parameter qualifies when every call site passes a flonum
;; expression for it, and the body then computes over the unboxed
;; parameter instead of unwrapping it on every use -- the prelude's
;; $sin-fl family (which is why the trig implementation is split into
;; a flonum layer and the widening R6RS entries) and the collide
;; predicates are the customers.  Results stay boxed, so
;; callers only change by passing f64.  Qualification is a
;; monotonic-demotion fixpoint: whether a call-site argument is a
;; flonum expression can itself depend on the enclosing function's
;; parameters being f64.

;; fl-expr? with an explicit f64-name set (analysis time -- no slots
;; exist yet); a call result is never a flonum expression here, since
;; specialization keeps results boxed
;; `bound' is the lexical scope at the point of use, and it is a
;; SEPARATE question from f64names: that one says which names hold
;; flonums, this one says which spellings are not what they look like.
;; A locally rebound fl+ is not the primitive, so (fl+ 1.0 2.0) under
;; (let ((fl+ (lambda (x y) 5))) ...) is the exact 5 -- and reading it
;; as a flonum expression specialised a parameter to f64 and put that 5
;; in the slot.  The parameter fix's monotonicity argument does not
;; reach this: it shows the subtraction introduces no unsound typing,
;; not that a SURVIVING classification is sound, and this was a
;; surviving one.
;;
;; The scope rides through the `if' recursion because an if binds
;; nothing -- its branches are in the same scope the call is.
(define (fl-expr-in? e f64names bound)
  (cond
   ((and (number? e) (flonum? e)) #t)
   ((symbol? e) (and (memq e f64names) #t))
   ((pair? e)
    (let* ((h (car e))
           (rop (head-op h)))
      (or (and rop (memq rop fl-direct-ops)
               ;; a head the program bound is the program's, whatever it
               ;; is spelled
               (not (memq h bound))
               ;; changed for consistency with the other six guards.
               ;; HYPOTHESIS, not a reading: no cell can observe this one,
               ;; because a wrong "yes" here costs an f64 slot rather than a
               ;; value -- compile-f64 still declines to emit the unboxing.
               ;; Eight fixtures failed to witness it.
               (not (top-level-defined? h))
               (let ((a (assq rop prim-arity)))
                 (and a (= (length (cdr e)) (cdr a)))))
          (and (eq? (resolve-tag h) 'if) (= (length e) 4)
               (fl-expr-in? (caddr e) f64names bound)
               (fl-expr-in? (cadddr e) f64names bound)))))
   (else #f)))

;; The binders introduced BELOW the enclosing function's parameters.
;;
;; spec-scan is seeded with the parameters themselves as bound0, so the
;; bound set always contains them -- subtracting all of it from
;; f64names emptied that set at EVERY call, shadow or no shadow, and
;; destroyed ordinary parameter forwarding: (zq a (fl+ b 1.0)) with no
;; shadowing anywhere went from (zq #t #t) to (zq #f #t).  Neither the
;; suite nor the c02 product battery caught it, because every call in
;; them passes a flonum EXPRESSION, and fl-expr-in? judges those by
;; head without consulting the name set at all.
;;
;; bound0 is a shared tail of every bound list built from it, so the
;; inner binders are exactly the prefix in front of that tail.  It is
;; eq? on the tail rather than a set difference against the parameter
;; names, because a local that genuinely shadows a parameter HAS that
;; parameter's spelling and has to survive.
(define (inner-binders bound base)
  (cond ((eq? bound base) '())
        ((not (pair? bound)) '())
        (else (cons (car bound) (inner-binders (cdr bound) base)))))

;; collect operator-position calls (name inner-binders . arglist) in e;
;; a name that appears anywhere else (a value use) is added to escaped
(define (spec-scan e cand escaped calls bound0)
  ;; cand: the table of names that are specialization candidates;
  ;; mutating the escaped hashtable and returning the call list
  ;;
  ;; Each stack entry is (form . bound): the form to walk, and the
  ;; names lexically bound around it.  A name in that set is a local,
  ;; so an occurrence of it is neither a call to nor an escape of the
  ;; top-level candidate that happens to share its spelling -- without
  ;; it, (let ((g ...)) (quotient n g)) inside the prelude reads as a
  ;; call to a user function named g and then escapes it.
  ;;
  ;; Three binding forms reach this pass: let, %loop and lambda.
  ;; let*, letrec, do, internal define, case-lambda, let-values and
  ;; guard are all written in the prelude but are lowered to these
  ;; before the pass runs.  A named let arrives as %loop when
  ;; loop-ok? accepts it and as a letrec spelling when it does not,
  ;; and only the second reads as `let` -- which is why a census whose
  ;; fixture held no qualifying named let reported no %loop at all.
  ;;
  ;; The set holds binder symbols AS WRITTEN, and membership is tested
  ;; on the raw symbol: a binder a macro introduces and a program's own
  ;; name of the same spelling are different bindings, and unmarking on
  ;; the way in would let a template's binder hide the program's call.
  ;; Only cand and the recorded call name are compared unmarked.
  (let walk ((stack (list (cons e bound0))) (calls calls))
    (if (null? stack)
        calls
        (let* ((entry (car stack))
               (x (car entry))
               (bound (cdr entry))
               (rest (cdr stack)))
          (cond
           ;; A bare symbol reaches here as a form in its own right --
           ;; a let init, a body expression, a dotted tail.  The
           ;; binding branches enqueue those individually, and nothing
           ;; else looks at them, so the escape one may represent has
           ;; to be recorded here: a candidate's name in a value
           ;; position is an escape unless it is bound.  Before the
           ;; binding branches existed, the enclosing list's own mark
           ;; walk caught these, which is why this arm could discard
           ;; them.
           ((not (pair? x))
            (when (and (symbol? x)
                       (not (memq x bound))
                       (hashtable-contains? cand (unmark x)))
              (hashtable-set! escaped (unmark x) #t))
            (walk rest calls))
           ((and (symbol? (car x)) (eq? (resolve-tag (car x)) 'quote))
            (walk rest calls))
           ;; (let ((v init) ...) body ...) and (let name ((v init) ...)
           ;; body ...): the inits are outside the bindings' scope, and
           ;; a named let's own name is in scope only in its body
           ((and (symbol? (car x)) (eq? (resolve-tag (car x)) 'let)
                 (pair? (cdr x)))
            (let* ((named (symbol? (cadr x)))
                   (bs (if named (caddr x) (cadr x)))
                   (body (if named (cdddr x) (cddr x)))
                   (names (let f ((l bs))
                            (if (pair? l)
                                (if (pair? (car l))
                                    (cons (car (car l)) (f (cdr l)))
                                    (f (cdr l)))
                                '())))
                   (inner (append names
                                  (if named (list (cadr x)) '())
                                  bound)))
              (walk (append (map (lambda (b)
                                   (cons (if (pair? b) (cadr b) b) bound))
                                 bs)
                            (append (map (lambda (f) (cons f inner)) body)
                                    rest))
                    calls)))
           ;; (%loop name (param ...) (init ...) body ...): what a
           ;; named let becomes when loop-ok? accepts it, so it is a
           ;; binding form too.  The name and the parameters bind in
           ;; the body; the inits are evaluated outside.
           ((and (symbol? (car x)) (eq? (resolve-tag (car x)) '%loop)
                 (pair? (cdr x)) (pair? (cddr x)) (pair? (cdddr x)))
            (let* ((body (cdr (cdddr x)))
                   (inner (cons (cadr x) (append (caddr x) bound))))
              (walk (append (map (lambda (i) (cons i bound)) (cadddr x))
                            (append (map (lambda (f) (cons f inner)) body)
                                    rest))
                    calls)))
           ;; (lambda formals body ...): formals bind, proper or dotted
           ((and (symbol? (car x)) (eq? (resolve-tag (car x)) 'lambda)
                 (pair? (cdr x)))
            (let ((inner (append (binder-names (cadr x)) bound)))
              (walk (append (map (lambda (f) (cons f inner)) (cddr x)) rest)
                    calls)))
           ;; There is deliberately no guard branch.  guard is a
           ;; prelude macro, lowered to let/lambda/cond before this
           ;; pass, so it never reaches this walk; the `guard' tag a
           ;; census of the incoming forms reports comes from an
           ;; ordinary prelude local of that name.  A branch for it
           ;; would also have been wrong: a clause's test position
           ;; reads as an operator, so (guard (e (zq 1)) 0) would have
           ;; recorded a call to zq where the clause only evaluates it.
           (else
            (let* ((h (car x))
                   (rop (and (symbol? h) (unmark h)))
                   (local? (and (symbol? h) (memq h bound) #t))
                   (called (and rop (not local?)
                                (hashtable-contains? cand rop) rop)))
              ;; the operator, when a call to a candidate, is not a
              ;; value use; a candidate name in any other position is
              ;; an escape.  A locally bound name is neither.  Push car
              ;; and cdr separately so dotted formal lists ((x . more))
              ;; don't reach append
              (let mark ((es (if called (cdr x) x)))
                (when (pair? es)
                  (when (and (symbol? (car es))
                             (not (memq (car es) bound))
                             (hashtable-contains? cand (unmark (car es))))
                    (hashtable-set! escaped (unmark (car es)) #t))
                  (mark (cdr es))))
              ;; flatten x's elements onto the stack as individual
              ;; forms, each carrying this form's bound set (the
              ;; operator skipped when it's a candidate call); a dotted
              ;; tail rides on too but is a bare symbol, harmless
              (let push ((es (if called (cdr x) x)) (st rest))
                (cond
                 ((pair? es) (push (cdr es) (cons (cons (car es) bound) st)))
                 ((null? es)
                  (walk st (if called
                               (cons (cons rop (cons (inner-binders bound bound0) (cdr x))) calls)
                               calls)))
                 (else
                  (walk (cons (cons es bound) st)
                        (if called
                            (cons (cons rop (cons (inner-binders bound bound0) (cdr x))) calls)
                            calls))))))))))))

;; the arithmetic helpers codegen calls by index (arith2's slow
;; path, compile-test) with eqref operands -- these hidden call
;; sites bypass the spec, so the helpers must never specialize
;;
;; $escape is here for the same reason and not a different one:
;; compile-callcc builds its call at EMISSION, after this pass has
;; run, so no call to $escape is ever visible here.  What kept that
;; safe was the rule below for candidates nothing calls -- with no
;; visible call $escape was marked escaped, its vector cleared, and
;; with no entry compile-direct emitted eqref operands.
;;
;; A lexical binding of the name defeats that rule.  The walk feeding
;; this pass carries no bound set and cannot tell a binding form from
;; an application, so the pair in (let (($escape 5)) ...) is recorded
;; as a call to $escape.  The name then counts as called, the rule
;; does not fire, and the optimistic seed is published -- parameter 1
;; demoted by the type of the binder's initialiser, which is the fake
;; call's only argument, and the rest left optimistic because no call
;; ever supplies them.
;;
;; $record-is-a? is here for the reason $escape is: the open record
;; predicate's call of it is built at emission.
;;
;; Listing $escape here makes the emitted operands independent of all
;; of that.  The general fault -- a binding pair read as a call, and a
;; seed published for a function nothing calls -- is pinned by
;; test/defect-spec-candidate-by-name.mjs.
(define $spec-denylist
  '($add2 $sub2 $mul2 $quot2 $rem2 $eq2 $lt2 $le2 $fl-refuse $escape
    $shl-refused $shr-refused $record-is-a?
    $band2 $bior2 $bxor2 $shl2 $shr2 $wrong-count
    $nary2= $nary2< $nary2> $nary2<= $nary2>=
    $nary2-char=? $nary2-char<? $nary2-char>? $nary2-char<=? $nary2-char>=?
    $nary2-string=? $nary2-string<? $nary2-string>? $nary2-string<=?
    $nary2-string>=?
    $nary2-fl=? $nary2-fl<? $nary2-fl>? $nary2-fl<=? $nary2-fl>=?))

(define (compute-fn-specs! fn-defs main-steps)
  (set! *fn-specs* '())
  (let* ((cand (fold-left
                (lambda (acc d)
                  (let ((fs (cdadr d)))
                    (if (and (fixed-formals? fs)
                             (pair? fs)     ; at least one parameter
                             (not (memq (unmark (def-name d))
                                        $spec-denylist)))
                        (cons (unmark (def-name d)) acc)
                        acc)))
                '() fn-defs))
         (escaped (make-eq-hashtable))
         ;; Tables for what was searched as a list on every visit: the
         ;; candidates, asked at each definition and at each call
         ;; spec-scan meets, and the definition of each caller, which
         ;; the fixed-point loop below found by a linear search for
         ;; every context -- N-squared in N functions even when none
         ;; is a candidate.  def-of keeps the first definition of a
         ;; name, as that search found it.
         (cand-set (let ((t (make-eq-hashtable)))
                     (for-each (lambda (n) (hashtable-set! t n #t)) cand)
                     t))
         (def-of (let ((t (make-eq-hashtable)))
                   (for-each (lambda (d)
                               (let ((n (unmark (def-name d))))
                                 (unless (hashtable-contains? t n)
                                   (hashtable-set! t n d))))
                             fn-defs)
                   t))
         (spec (make-eq-hashtable)))     ; name -> vector of booleans
    ;; seed every candidate optimistic: all params f64
    (for-each
     (lambda (d)
       (let ((name (unmark (def-name d))))
         (when (hashtable-contains? cand-set name)
           (let* ((fs (cdadr d))
                  (body (cddr d))
                  (assigned (assigned-vars (cons 'begin body) '()))
                  ;; a param captured by an inner lambda lands in the
                  ;; closure env as eqref, so it cannot ride an f64
                  ;; slot -- same rule as an f64 let binding
                  (v (list->vector
                      (map (lambda (p)
                             (and (not (memq p assigned))
                                  (not (lambda-captures? p
                                        (cons 'begin body)))))
                           (formals-names fs)))))
             (hashtable-set! spec name v)))))
     fn-defs)
    ;; collect all calls, each tagged with its enclosing function's
    ;; parameter names (for the f64 scope), and note escapes
    (let ((call-ctxs
           (fold-left
            (lambda (acc d)
              (let* ((name (unmark (def-name d)))
                     (params (formals-names (cdadr d)))
                     ;; a function's own parameters bind in its body,
                     ;; as written: a parameter spelled like a
                     ;; candidate is that parameter, not a call to the
                     ;; top-level function of the same name
                     (calls (spec-scan (cons 'begin (cddr d))
                                       cand-set escaped '() params)))
                ;; The enclosing function's NAME, whether or not it is a
                ;; specialisation candidate.  It used to be recorded only
                ;; for candidates, which left hparams empty for every
                ;; other function -- and hparams is half the lexical
                ;; scope the operator-position check needs, so a
                ;; primitive shadowed by a parameter of a NON-candidate
                ;; (a variadic one, say) was still read as the
                ;; primitive.  The hv lookup below already answers #f
                ;; for a non-candidate, so f64names stays empty for
                ;; them exactly as before; only the scope is recovered.
                (cons (cons name calls) acc)))
            (list (cons #f (spec-scan (cons 'begin main-steps)
                                      cand-set escaped '() '())))
            fn-defs)))
      ;; a function with NO source-level call site proves nothing --
      ;; the arithmetic helpers and the call/cc internals are reached
      ;; only from synthesized codegen (generic-call, throw/catch),
      ;; which bypasses the spec -- so they, and every escape, are
      ;; cleared to all-eqref
      (let ((called (make-eq-hashtable)))
        (for-each (lambda (ctx)
                    (for-each (lambda (call)
                                (hashtable-set! called (car call) #t))
                              (cdr ctx)))
                  call-ctxs)
        (for-each
         (lambda (n)
           (unless (hashtable-ref called n #f)
             (hashtable-set! escaped n #t)))
         cand))
      ;; escapes disqualify every parameter at once
      (let ((keys (vector->list (hashtable-keys escaped))))
        (for-each (lambda (n)
                    (let ((v (hashtable-ref spec n #f)))
                      (when v
                        (let clr ((i 0))
                          (when (< i (vector-length v))
                            (vector-set! v i #f) (clr (+ i 1)))))))
                  keys))
      ;; the demotion fixpoint
      (let loop ()
        (let ((changed #f))
          (for-each
           (lambda (ctx)
             (let* ((home (car ctx))
                    (hv (and home (hashtable-ref spec home #f)))
                    (hparams (if home
                                 (formals-names
                                  (cdadr (hashtable-ref def-of home #f)))
                                 '()))
                    (f64names
                     (if hv
                         (let pick ((ps hparams) (i 0) (acc '()))
                           (if (null? ps)
                               acc
                               (pick (cdr ps) (+ i 1)
                                     (if (vector-ref hv i)
                                         (cons (car ps) acc)
                                         acc))))
                         '())))
               (for-each
                (lambda (call)
                  (let ((tv (hashtable-ref spec (car call) #f)))
                    (when tv
                      ;; The names lexically bound AT THE CALL are
                      ;; locals, whatever the enclosing function's own
                      ;; formals are called.  Without this subtraction,
                      ;; (let ((a 5)) ... (f a ...)) inside a function
                      ;; whose parameter is an f64 `a' reads that
                      ;; argument as the parameter, declines to demote,
                      ;; and puts the let's exact 5 into an f64 slot --
                      ;; an illegal cast at run time.  spec-scan already
                      ;; carried the set; only the call record threw it
                      ;; away.
                      ;; the FULL lexical scope at the call: the inner
                      ;; binders the record carries, plus the enclosing
                      ;; function's own parameters, which can shadow a
                      ;; primitive's spelling as readily as a let can
                      (let* ((shadowed (cadr call))
                             (call-bound (append shadowed hparams))
                             (names (if (null? shadowed)
                                        f64names
                                        (filter
                                         (lambda (nm)
                                           (not (memq nm shadowed)))
                                         f64names))))
                        (let arg ((as (cddr call)) (i 0))
                          (when (and (pair? as) (< i (vector-length tv)))
                            (when (and (vector-ref tv i)
                                       (not (fl-expr-in? (car as) names
                                                       call-bound)))
                              (vector-set! tv i #f)
                              (set! changed #t))
                            (arg (cdr as) (+ i 1))))))))
                (cdr ctx))))
           call-ctxs)
          (when changed (loop))))
      ;; publish specs that have at least one f64 parameter
      (for-each
       (lambda (name)
         (let ((v (hashtable-ref spec name #f)))
           (when (and v (let any ((i 0))
                          (and (< i (vector-length v))
                               (or (vector-ref v i) (any (+ i 1))))))
             (set! *fn-specs*
                   (cons (cons name (vector->list v)) *fn-specs*)))))
       cand))))


(define (fn-define? f)
  (and (define-form? f) (pair? (cadr f))))
(define (var-define? f)
  (and (define-form? f) (symbol? (cadr f))))

;; every application or lambda arity might need a closure type
;; Which closure arities the program needs a type for.  A FORM and a
;; LIST OF FORMS are different things here and must not share an entry
;; point: handing a body -- or the top level -- to the form scanner
;; makes it read that list, and every tail of it, as an application,
;; so a body of n forms asked for closure types of every arity below
;; n.  That is where 190KB of the compiler's own type section came
;; from.  Over-recording an arity only wastes a type; missing one
;; would be a miscompile, so the application case stays generous.
(define (scan-arity-list es acc)
  (if (pair? es)
      (scan-arity-list (cdr es) (scan-arities (car es) acc))
      acc))
(define (scan-arities e acc)
  (if (pair? e)
      (case (car e)
        ((quote) acc)
        ;; an arity no function type can carry is not recorded -- its
        ;; lambda and its calls take the generic convention -- but what
        ;; is inside is still scanned
        ((lambda)
         (scan-arity-list (cddr e)
                          (let ((a (length (formals-fixed (cadr e)))))
                            (if (or (memv a acc) (not (typed-arity? a)))
                                acc
                                (cons a acc)))))
        ((if begin set! define)
         (scan-arity-list (cdr e) acc))
        ((let)
         (scan-arity-list (map cadr (cadr e))
                          (scan-arity-list (cddr e) acc)))
        (else
         (let ((acc (if (list? e)
                        (let ((a (length (cdr e))))
                          (if (or (memv a acc) (not (typed-arity? a)))
                              acc
                              (cons a acc)))
                        acc)))
           (scan-arity-list e acc))))
      acc))

(define (scan-recs e acc)
  (let walk ((stack (cons e '())) (acc acc))
    (if (null? stack)
        acc
        (let ((e (car stack)) (stack (cdr stack)))
          (if (and (pair? e)
                   (not (eq? (resolve-tag (car e)) 'quote)))
              (walk (cons (car e) (cons (cdr e) stack))
                    (cond
                     ((and (eq? (resolve-tag (car e)) '%record) (list? e))
                      (let ((n (- (length (cdr e)) 1)))
                        (if (memv n acc) acc (cons n acc))))
                     ((and (memq (resolve-tag (car e))
                                 '(%record-ref %record-set!))
                           (list? e)
                           (integer? (caddr e)))
                      (let ((n (caddr e)))
                        (if (memv n acc) acc (cons n acc))))
                     (else acc)))
              (walk stack acc))))))

(define (compile-toplevel-fn form)
  ;; a variadic definition's rest parameter is its final wasm
  ;; parameter and receives a list
  (let* ((formals (cdadr form))
         (names (formals-names formals))
         (arity (length names))
         (cell (list arity))
         (locals (number-locals names 0))
         (spec (assq (unmark (def-name form)) *fn-specs*))
         (saved *f64-slots*)
         (saved-loops *loops*)
         (saved-blocks *blocks*))
    ;; f64 parameters ride raw slots (indices 0..arity-1); the type
    ;; declares them f64 and refs read them unboxed / box on generic
    ;; use, exactly like an f64 let binding
    (set! *f64-slots*
          (if spec
              (let seed ((bs (cdr spec)) (i 0) (acc '()))
                (if (null? bs)
                    acc
                    (seed (cdr bs) (+ i 1)
                          (if (car bs) (cons i acc) acc))))
              '()))
    (set! *loops* '())
    (set! *blocks* 0)
    (let* ((code (compile-body (cddr form) locals cell #t))
           (f64s *f64-slots*))
      (set! *f64-slots* saved)
      (set! *loops* saved-loops)
      (set! *blocks* saved-blocks)
      (list (if spec
                (cdr (assq (unmark (def-name form)) *fn-spec-ty*))
                (cdr (assv arity *plain-ty*)))
            arity
            (cons (- (car cell) arity) (cons f64s code))))))

(define T-F64 #x7C)
(define T-V128 #x7B)
(define (locals-decl n-params extra f64s)
  ;; run-length local groups from index n-params up, eqref except the
  ;; f64 slots (scanned by index, so order of collection is irrelevant)
  (if (zero? extra)
      (counted '())
      (let loop ((i n-params) (groups '()) (cur #f) (n 0))
        (define (flush)
          (if (> n 0) (cons (list (uleb n) cur) groups) groups))
        (if (= i (+ n-params extra))
            (counted (reverse (flush)))
            (let ((ty (cond ((memv i f64s) T-F64)
                            ((memv (- -1 i) f64s) T-V128)
                            ((memv (- -100000 i) f64s) #x7F)
                            (else T-EQREF))))
              (if (eqv? ty cur)
                  (loop (+ i 1) groups cur (+ n 1))
                  (loop (+ i 1) (flush) ty 1)))))))

(define (fn-code-entry n-params extra f64s code)
  (sized (list (locals-decl n-params extra f64s)
               code
               #x0B)))

;; expand each top-level form; a define-syntax produced by a macro is
;; collected, so macros can define macros
;; ---- source locations for error context ----
;; The drivers pass a loc string ("file:line") per top-level input
;; form; expansion tags every resulting form, and the per-function
;; compile wraps in $with-loc so an error names its source.  Locs
;; feed error messages only -- never the emitted bytes.

;; expanded form (by identity) -> "file:line".  A table: every pass
;; that rewrites a form asks where it came from, and an assq over a
;; list with an entry per form made each such pass N-squared in a
;; program of N forms.
(define *form-locs* (make-eq-hashtable))

(define (record-loc! f loc)
  (when (and loc (pair? f))
    ;; a later record for the same form replaces the earlier one, as the
    ;; most recent entry won the assq
    (hashtable-set! *form-locs* f loc)))
(define (form-loc f)
  (hashtable-ref *form-locs* f #f))
(define ($with-loc loc thunk)
  (if loc
      (guard (e (#t (display "at ") (display loc) (newline) (raise e)))
        (thunk))
      (thunk)))

(define (expand-forms fs locs)
  (let loop ((fs fs) (ls locs) (acc '()))
    (if (null? fs)
        (reverse acc)
        (let ((loc (and (pair? ls) (car ls)))
              (rest (if (pair? ls) (cdr ls) '())))
          (if (macro-def? (car fs))     ; collected before this pass
              ;; recorded here and not at the splice: a macro
              ;; definition never reaches expand-spliced, because this
              ;; pass drops it
              (begin
                (record-program-define! (cadr (car fs)) 'define-syntax loc)
                (loop (cdr fs) rest acc))
              (loop (cdr fs) rest
                    (expand-spliced
                     ($with-loc loc (lambda () (xpand (car fs))))
                     loc acc)))))))
(define *splice-scope* #f)
(define *form-scope* '())

(define (form-scope f)
  (let ((e (assq f *form-scope*)))
    (and e (cdr e))))

(define (expand-spliced x loc acc)
  (cond
   ((and (pair? x) (pair? (car x))
         (symbol? (car (car x)))
         (eq? (unmark (car (car x))) '%library-body))
    ;; splices exactly like a begin, but nothing inside is the
    ;; program's own definition.  The tag carries the library's NAME,
    ;; because this is the single point every final top-level form
    ;; passes through and the only place that can say which scope
    ;; wrote one -- an inline library's forms all carry the enclosing
    ;; begin's loc, so nothing downstream can tell two of them apart.
    (let ((saved *program-form?*)
          (saved-scope *splice-scope*))
      (set! *program-form?* #f)
      (set! *splice-scope* (cadr (car x)))
      (let ((out (let splice ((subs (cdr x)) (acc acc))
                   (if (null? subs)
                       acc
                       (splice (cdr subs)
                               (expand-spliced (car subs) loc acc))))))
        (set! *program-form?* saved)
        (set! *splice-scope* saved-scope)
        out)))
   ((and (pair? x) (symbol? (car x)) (eq? (unmark (car x)) 'begin))
    ;; top-level begin splices recursively (its subforms are already
    ;; expanded), so macros, define-record-type and libraries can nest
    ;; groups of defines
    (let splice ((subs (cdr x)) (acc acc))
      (if (null? subs)
          acc
          (splice (cdr subs) (expand-spliced (car subs) loc acc)))))
   ((macro-def? x)
    ;; a macro definition produced by expansion (inside a begin, or by
    ;; another macro) does reach here
    (record-program-define! (cadr x) 'define-syntax loc)
    (add-macro! x) acc)
   (else
    (let ((nf (normalize-define x)))
      (record-loc! nf loc)
      (when (and (pair? nf) (symbol? (car nf))
                 (eq? (unmark (car nf)) 'define))
        (record-program-define! (if (pair? (cadr nf)) (car (cadr nf)) (cadr nf))
                                'define loc))
      ;; the whole form, not just its name: an assignment to an
      ;; imported variable can sit anywhere inside it
      (when *program-form?*
        (set! *program-forms* (cons nf *program-forms*)))
      ;; which scope wrote this form, recorded where the answer is known
      (set! *form-scope*
            (cons (cons nf (if *program-form?* 'the-program *splice-scope*))
                  *form-scope*))
      (cons nf acc)))))
(define (normalize-define f)
  ;; top-level forms built by macros have marked heads
  (if (and (pair? f) (symbol? (car f)) (eq? (unmark (car f)) 'define))
      (cons 'define (cdr f))
      f))

;; ---- one definition per top-level name ----
;; The flat top level made a second definition of a name silently win
;; for some readers and lose for others.  Refuse it by name instead.
;; R6RS makes all three shapes an error anyway: a program defining a
;; name it imported, two libraries exporting one name, and one file
;; defining a name twice.
;;
;; The key is the definition name AS CODE GENERATION REGISTERS IT --
;; marks included.  Two expansions of one macro introduce two
;; hygienically distinct top-level bindings, which are two names here
;; and not a duplicate; a program's own `define' is unmarked and can
;; never collide with an introduced one.  Duplicate define-syntax is
;; not checked here: expansion has already consumed those forms.
;; ---- every exported name must be defined ----
;; The top-level (export ...) path has had this check since it existed:
;; emitting the export section asks *fns* for the name and refuses when
;; the answer is no.  A library's export clause never had one, and the
;; two failures a missing definition produces are both bad in their own
;; way -- the name is called and the message names the IMPORTER's file,
;; or the name is never called and the build succeeds in silence, so a
;; library ships with an export nothing provides.
;;
;; The comparison is between identifiers AS WRITTEN, not their origins.
;; A definition a macro's template introduced carries a fresh name, and
;; that is exactly the case worth catching: the export clause names one
;; identifier and the template defined another.  Unmarking here would
;; make the two look equal and the check would pass on the one program
;; it exists for.  (Chez refuses the same library, for the same reason.)
;;
;; Runs after expansion because most exports are defined BY expansion:
;; define-record-type alone provides the predicate and every accessor
;; in nearly every library in this tree.
;;
;; A library may also export a MACRO, and expansion consumes those --
;; (web sx), (web component), (gfx scene) and (gfx sgpu) all do -- so
;; the macro table answers for them.  That arm is looser than the
;; other one: *macros* is keyed by the UNMARKED name, so a macro a
;; template introduced would satisfy an export clause naming its
;; origin.  Nobody in this tree writes that, and tightening the macro
;; table is a separate change with its own hygiene questions; the
;; looseness is recorded rather than left to be discovered.
;;
;; A library may export a binding it IMPORTED (R6RS 7.1), under the
;; name its own clause gives it: (export g) over (rename (a) (f g)),
;; a:f over (prefix (a) a:), or a name from (rnrs).  None of those is
;; defined anywhere under the exported spelling, so the third arm asks
;; binding-origin, the same trace references resolve through, whether
;; the library's clause carries the name to another library.  A name
;; the clause does not provide traces to the library itself and is
;; still refused.
;;
;; The first arm counts only this library's OWN definitions.  It read
;; every scope's, so a library could export a name its clause had left
;; out -- (only (a) h), (except (a) f), (rename (a) (f g)) -- as long
;; as some other scope happened to define it, and the export then named
;; that other scope's binding.  Which scope wrote each final top-level
;; form is recorded at the splice, in *form-scope*, and a library's
;; scope is its name, so each library gets the table of what it
;; defines, keyed by its printed name as *lib-exports* is.
;;
;; The table is built by walking *form-scope* once.  Asking form-scope
;; for each definition searched that list per definition, N-squared in
;; a program of N definitions with or without a library.  A form object
;; recorded twice under two scopes would count under both here, where
;; form-scope answered with the later one; that form would be one
;; definition written twice at top level, which check-duplicate-defines!
;; refuses after this check.
(define (check-library-exports! forms)
  (let ((defined (make-hashtable string-hash string=?)))
    (for-each (lambda (e)
                (let ((f (car e)) (sc (cdr e)))
                  (when (and (pair? sc) (define-form? f))
                    (let* ((k (lib-name-string sc))
                           (t (or (hashtable-ref defined k #f)
                                  (let ((t (make-eq-hashtable)))
                                    (hashtable-set! defined k t)
                                    t))))
                      (hashtable-set! t (def-name f) #t)))))
              *form-scope*)
    (for-each
     (lambda (lib)
       (for-each
        (lambda (n)
          (unless (or (let ((t (hashtable-ref defined (car lib) #f)))
                        (and t (hashtable-contains? t n)))
                      (assq n *macros*)
                      (not (equal? (binding-origin (car lib) n)
                                   (cons (car lib) n))))
            (errorf 'goeteia "library exports a name nothing defines:"
                    n 'in (car lib))))
        (cdr lib)))
     *lib-exports*))
  forms)

;; ---- canonical keys ----------------------------------------------
;;
;; The flat splice puts every scope's definitions in one namespace, so
;; two scopes that define one spelling meet as a duplicate.  R6RS says
;; they are two bindings: a program that excludes (rnrs)'s length and
;; defines its own has its own, while the prelude's list->vector keeps
;; calling the prelude's.
;;
;; The key is a SYMBOL, scope-prefixed, the way namespace-library
;; already renames a library's privates.  Every pass that keys on a
;; symbol therefore keeps working untouched, which is where the risk
;; would otherwise concentrate.  It is deterministic per compile --
;; cross-host byte identity depends on that, so no gensym -- and
;; forgeable, with the duplicate check as the guard: a program that
;; writes %prelude:length itself meets a refusal, not a miscompile.
;;
;; Only names that CAN collide are keyed.  The prelude's $- and
;; %-prefixed internals cannot: the import rule's own allowance is
;; "the prelude binds it AND it is not an (rnrs) export", so a program
;; cannot write one, and $spec-denylist, $escape and the emitter
;; helpers keep their spellings and their lookups.
;; $- and %-prefixed names are the implementation's own: the emitter
;; helpers and the generic tables look them up BY SPELLING, and a
;; program cannot write one, so they can never collide and must never
;; be keyed.  This is the line the import rule's prelude allowance
;; already draws.
(define (internal-name? n)
  (let ((str (symbol->string n)))
    (and (< 0 (string-length str))
         (let ((c (string-ref str 0)))
           (or (char=? c #\$) (char=? c #\%))))))

(define (scope-key scope n)
  (sym-cat (list scope ":" n)))

;; The walker does not visit a define's target -- it is a binder, not a
;; reference -- so the definition itself is renamed here.
(define (rename-scope-form f table)
  (let ((out (walk-refs-too
              f '()
              (lambda (n bnd)
                (and (not (memq n bnd))
                     (let ((e (assq (unmark n) table)))
                       (and e (cdr e))))))))
    (if (and (pair? out) (symbol? (car out))
             (eq? (unmark (car out)) 'define) (pair? (cdr out)))
        (let* ((t (cadr out))
               (nm (if (pair? t) (car t) t))
               (e (assq (unmark nm) table)))
          (if e
              (cons (car out)
                    (cons (if (pair? t) (cons (cdr e) (cdr t)) (cdr e))
                          (cddr out)))
              out))
        out)))

;; The prelude's definitions get keys only where another scope defines
;; the same spelling.  Keying every prelude name would move every
;; reference in every program for no gain, and would break the four
;; lookups that name prelude internals by spelling.
;; Which scope wrote a top-level form.  The prelude is the prefix, by
;; position; everything else says so itself, recorded at the splice.
(define (scope-of-form f i prefix-len)
  (if (< i prefix-len) *prelude-scope* (or (form-scope f) 'the-program)))

;; A library's key is spelled with its PRINTED name, the one spelling
;; resolved-key also builds from: a reference only ever has the origin
;; library's printed string, and there is no inverse back to the name
;; list.  lib-prefix joins the parts with "/" where the printed name
;; joins them with a space, so the two agreed only for a one-part name,
;; and no other scope could reach a keyed definition in (a b).  The
;; privates namespace-library renames keep lib-prefix; they are never
;; referenced from outside the library.
(define (scope-prefix scope)
  (cond ((eq? scope 'the-program) "%program")
        ((eq? scope *prelude-scope*) "%prelude")
        ((pair? scope) (lib-name-string scope))
        (else "%anon")))

;; (form . scope) for every top-level form, in order.
(define (attribute-forms forms prefix-len)
  (let loop ((fs forms) (i 0) (acc '()))
    (if (not (pair? fs))
        (reverse acc)
        (loop (cdr fs) (+ i 1)
              (cons (cons (car fs) (scope-of-form (car fs) i prefix-len))
                    acc)))))

;; Every spelling defined in more than one scope.  Those are the only
;; ones that need keys: a name only one scope defines means one thing
;; already, and moving it would churn every reference for nothing.
;; The answer is a table, asked only whether it holds a name.
(define (colliding-names attributed)
  (let* ((defs (fold-left
                (lambda (acc p)
                  (fold-left (lambda (a nm) (cons (cons nm (cdr p)) a))
                             acc
                             (expanded-defined-names (list (car p)))))
                '()
                attributed))
         ;; A spelling collides when some definition of it is in a
         ;; scope other than the first one met.  That used to be asked
         ;; of every definition by scanning all of them, and the answer
         ;; was a list that every later question scanned again, so a
         ;; program of N top-level definitions -- or two libraries
         ;; defining the same N names -- was N-squared here.  One pass
         ;; records each spelling's first scope and the spellings met
         ;; in another; the $- and %-names stay out, as they did.
         (first (make-eq-hashtable))
         (collides (make-eq-hashtable)))
    (for-each (lambda (d)
                (let ((s0 (hashtable-ref first (car d) first)))
                  (cond
                   ((eq? s0 first) (hashtable-set! first (car d) (cdr d)))
                   ((and (not (equal? s0 (cdr d)))
                         (not (internal-name? (car d))))
                    (hashtable-set! collides (car d) #t)))))
              defs)
    collides))

;; What a name means in a scope: the scope's own key if it defines it,
;; else the key of whatever its clause says it is.  This is the ONE
;; place that answers that question -- the alias route answered it in
;; five and needed all five to agree.
;; The collision is a property of the ORIGIN, not of the spelling that
;; reaches it: (rename (b) (f g)) writes `g', which collides with
;; nothing, while the binding it names is the `f' that does.  Gating on
;; the written name left every renamed reference unresolved.
(define (resolved-key scope name dup own-defs)
  (cond
   ;; own-defs is the scope's table of the names it defines (see
   ;; canonicalise-prelude): a list here was searched once per
   ;; reference, N-squared in a scope of N definitions
   ((hashtable-contains? own-defs name)
    (and (hashtable-contains? dup name) (scope-key (scope-prefix scope) name)))
   (else
    (let ((b (assq name (scope-map-of scope))))
      (and b (pair? (cdr b))
           (let ((lib (car (cdr b))) (there (cdr (cdr b))))
             (cond
              ;; the origin was keyed: reach the key
              ((hashtable-contains? dup there)
               (scope-key (if (string=? lib "rnrs") "%prelude" lib) there))
              ;; A rename or a prefix reaches a binding that did NOT
              ;; collide, so nothing was keyed -- but the written
              ;; spelling still is not the binding's name, and with no
              ;; alias to stand in for it the reference has to reach
              ;; the origin itself.  "Only collidable names are keyed"
              ;; governs DEFINITIONS; a reference resolves whenever its
              ;; spelling is not what the binding is called.
              ((not (eq? there name)) there)
              (else #f))))))))

;; Definitions move only where two scopes collide; references move to
;; whatever their own scope's clause says they mean.  One pass, one
;; place, and it runs after the judgement -- so the import rule has
;; already read the spellings the program wrote and cannot be fooled by
;; a resolution that erases the difference between an alias and the
;; original a rename freed.
(define (canonicalise-prelude forms prefix-len)
  (let* ((attributed (attribute-forms forms prefix-len))
         (dup (colliding-names attributed)))
    ;; Always run: a collision is what makes a DEFINITION move, but a
    ;; rename or a prefix makes a REFERENCE move with no collision
    ;; anywhere, and short-circuiting on an empty dup left every such
    ;; reference pointing at a spelling nothing defines.
    ;;
    ;; What each scope defines is collected once, as one table per
    ;; scope, before the forms are walked.  It used to be gathered again
    ;; for every form, by folding over every form of the program, so a
    ;; program of N top-level forms paid N times N here -- 16 of the 17
    ;; seconds a begin of 10,000 assignments took to compile.  Scopes
    ;; are few (the prelude, the program, each library) and are told
    ;; apart with equal?, as before.
    (let ((by-scope
           (fold-left
            (lambda (acc q)
              (let* ((e (assoc (cdr q) acc))
                     (t (if e (cdr e) (make-eq-hashtable))))
                (for-each (lambda (nm) (hashtable-set! t nm #t))
                          (expanded-defined-names (list (car q))))
                (if e acc (cons (cons (cdr q) t) acc))))
            '()
            attributed)))
        (map (lambda (p)
               (let* ((scope (cdr p))
                      (own (expanded-defined-names (list (car p))))
                      (defs (cdr (assoc scope by-scope)))
                      (out (walk-refs-too
                            (car p) '()
                            (lambda (n bnd)
                              (and (not (memq n bnd))
                                   (let ((ic (intro-context n)))
                                     (if ic
                                         (and (introduced-means-prelude? ic)
                                              (hashtable-contains? dup (car ic))
                                              (scope-key "%prelude" (car ic)))
                                         (resolved-key scope (unmark n)
                                                       dup defs))))))))
                 ;; the walker does not visit a define's target: it is a
                 ;; binder, not a reference
                 (if (and (pair? out) (symbol? (car out))
                          (eq? (unmark (car out)) 'define) (pair? (cdr out))
                          (pair? own) (hashtable-contains? dup (car own)))
                     (let* ((t (cadr out))
                            (key (scope-key (scope-prefix scope) (car own))))
                       (cons (car out)
                             (cons (if (pair? t) (cons key (cdr t)) key)
                                   (cddr out))))
                     out)))
             attributed))))

;; A token the COMPILER introduced under the prelude's scope means the
;; prelude's binding wherever it appears -- quasiquote's append is the
;; prelude's append even inside a program that defined its own.  It
;; carries that scope in *intro-scope*, so it is recognisable in the
;; middle of another scope's forms, which a spelling never would be.
(define (scope-map-of scope)
  (let scan ((us *judgement-units*))
    (cond ((not (pair? us)) '())
          ((equal? (cadddr (car us)) scope) (car (car us)))
          (else (scan (cdr us))))))

;; An introduced token means the PRELUDE's binding when the scope that
;; wrote it meant the prelude's: either the compiler introduced it
;; under the prelude's own scope, or a library's template wrote it and
;; that library's clause brings the name in from (rnrs).  A library
;; macro's append is the prelude's append even when it lands in a
;; program that excluded and redefined its own.
(define (introduced-means-prelude? ic)
  (or (eq? (cdr ic) *prelude-scope*)
      (let ((b (assq (car ic) (scope-map-of (cdr ic)))))
        (and b (pair? (cdr b))
             (string=? (car (cdr b)) "rnrs")
             (eq? (cdr (cdr b)) (car ic))))))

(define (rename-introduced-form f table)
  (walk-refs-too
   f '()
   (lambda (n bnd)
     (and (not (memq n bnd))
          (let ((ic (intro-context n)))
            (and ic
                 (introduced-means-prelude? ic)
                 (let ((e (assq (unmark n) table)))
                   (and e (cdr e)))))))))

(define (check-duplicate-defines! forms)
  ;; seen maps each name defined so far to where it was defined.  It was
  ;; a list searched once per definition, N-squared in N definitions;
  ;; the first definition of a name is the one the message reports, as
  ;; it was.
  (let ((seen (make-eq-hashtable)))
    (let loop ((fs forms))
      (cond
       ((null? fs) forms)
       ((define-form? (car fs))
        (let* ((n (def-name (car fs)))
               (p (hashtable-ref seen n seen)))
          (unless (eq? p seen)
            (errorf 'goeteia "top-level name defined twice:"
                    (unmark n)
                    (origin-string p)
                    (origin-string (form-loc (car fs)))))
          (hashtable-set! seen n (form-loc (car fs)))
          (loop (cdr fs))))
       (else (loop (cdr fs)))))))

;; ---- dead code elimination ----
;; The prelude is compiled into every module; keep only definitions
;; reachable from the program's expressions.  Any identifier occurring
;; outside quote counts as a reference (safe for macros, since this
;; runs after expansion).

(define (def-name f)
  (if (pair? (cadr f)) (car (cadr f)) (cadr f)))
(define (form-refs e acc)
  ;; worklist traversal: form spines outrun the wasm stack
  ;;
  ;; Each entry is (x . expression?).  The flag is #t for something
  ;; that is an expression and #f for a LIST TAIL produced by taking
  ;; one apart, and the binding arms may fire only on an expression.
  ;; The generic arm pushes car and cdr separately, so the tail of
  ;; (vector lambda foo) is the pair (lambda foo) -- read as an
  ;; expression that would be a lambda whose formals are foo, whose
  ;; reference would then be skipped and whose definition would be
  ;; pruned out from under it.  The same trap exists for let and
  ;; %loop, reached through a variable of that name.  The quote arm
  ;; was the fourth to need the flag, and it had been losing a live
  ;; reference since before any of the binding-form work: the tail
  ;; of (vector quote foo) is (quote foo), which that arm skipped
  ;; whole, so foo's definition was pruned while foo still referred
  ;; to it.
  ;;
  ;; seen answers "is it in acc already" without searching acc, which
  ;; one form referring to N distinct names made N-squared; it starts
  ;; with what the caller's acc holds, and acc is built as before.
  (let ((seen (make-eq-hashtable)))
   (for-each (lambda (n) (hashtable-set! seen n #t)) acc)
   (let walk ((stack (list (cons e #t))) (acc acc))
    (if (null? stack)
        acc
        (let* ((entry (car stack))
               (x (car entry))
               (expression? (cdr entry))
               (rest (cdr stack)))
          (cond
           ((symbol? x)
            ;; Identifiers go in AS WRITTEN, marks and all.  Unmarking
            ;; here would answer for a macro-introduced reference the
            ;; question its ORIGIN asks, and the table these names are
            ;; looked up in is keyed by the mark -- so an introduced
            ;; definition would never be found by the reference in its
            ;; own expansion, and would be pruned out from under it.
            ;; assq-marked walks from the mark to the origin at the
            ;; lookup instead, which reaches both.
            (walk rest (if (hashtable-contains? seen x)
                           acc
                           (begin (hashtable-set! seen x #t)
                                  (cons x acc)))))
           ;; An intrinsic head names its operation directly, and the
           ;; seed table below keys on the bare symbol: (cons '< '(begin
           ;; $lt2)) keeps the generic helper alive only while something
           ;; still refers to `<'.  Once the lowering puts a record where
           ;; that symbol was, the reference disappears, the helper is
           ;; pruned, and emission fails with "missing generic helper".
           ;; So an intrinsic contributes its operation's name.
           ((intrinsic? x)
            (let ((u (intrinsic-op x)))
              (walk rest (if (hashtable-contains? seen u)
                             acc
                             (begin (hashtable-set! seen u #t)
                                    (cons u acc))))))
           ((not (pair? x)) (walk rest acc))
           ((and expression? (eq? (resolve-tag (car x)) 'quote))
            (walk rest acc))
           ;; Binding forms: a binder's name is not a reference to the
           ;; top-level definition that shares its spelling.  Inits,
           ;; bodies and every other position are walked as before.
           ;;
           ;; There is deliberately NO bound set here.  A reference in
           ;; a body to a name that is also lexically bound STILL
           ;; counts, which over-approximates in the safe direction: a
           ;; definition may be kept that could have been pruned, and
           ;; none is pruned while something still needs it.
           ((and expression? (symbol? (car x))
                 (eq? (resolve-tag (car x)) 'let) (pair? (cdr x)))
            (let* ((named (symbol? (cadr x)))
                   (bs (if named (caddr x) (cadr x)))
                   (body (if named (cdddr x) (cddr x))))
              (walk (append (map (lambda (f) (cons f #t))
                                 (let-binding-inits bs))
                            (map (lambda (f) (cons f #t)) body)
                            rest)
                    acc)))
           ((and expression? (symbol? (car x))
                 (eq? (resolve-tag (car x)) '%loop)
                 (pair? (cdr x)) (pair? (cddr x)) (pair? (cdddr x)))
            (walk (append (map (lambda (f) (cons f #t)) (cadddr x))
                          (map (lambda (f) (cons f #t)) (cdr (cdddr x)))
                          rest)
                  acc))
           ((and expression? (symbol? (car x))
                 (eq? (resolve-tag (car x)) 'lambda) (pair? (cdr x)))
            (walk (append (map (lambda (f) (cons f #t)) (cddr x)) rest)
                  acc))
           (else
            ;; the car of a form is an expression; its cdr is a tail
            (walk (cons (cons (car x) #t)
                        (cons (cons (cdr x) #f) rest))
                  acc))))))))

;; The init expression of each binding in a let's binding list.  A
;; binder with no init contributes nothing: only its name would be
;; there, and a name in binder position is not a reference.
(define (let-binding-inits bs)
  (let loop ((l bs))
    (cond ((not (pair? l)) '())
          ((and (pair? (car l)) (pair? (cdr (car l))))
           (cons (cadr (car l)) (loop (cdr l))))
          (else (loop (cdr l))))))
;; A top-level initializer is pure when evaluating it can neither
;; perform IO nor observably fail: literals, quotes, variable reads,
;; closure creation, and known-allocating constructors over pure
;; arguments.  A variable read is pure only when it resolves to a
;; top-level definition, primitive, or enclosing let binding; otherwise
;; keeping the initializer lets normal name resolution report the error.
;; Calls to anything else stay impure.
(define (pure-init? e known)
  (cond
   ;; a head the initialiser's own let binds is a call of that local,
   ;; whatever constructor its spelling names
   ((and (pair? e) (symbol? (car e)) (memq (unmark (car e)) (car known)))
    #f)
   ((pair? e)
    (case (resolve-tag (car e))
      ((quote lambda) #t)
      ;; Variable-sized allocation can reject an invalid length, so
      ;; make-vector must remain observable even when its result is dead.
      ;; `string` validates that every argument is a character, so even
      ;; though it only allocates on success its failure is observable.
      ((cons)
       (and (list? (cdr e))
            (= (length (cdr e)) 2)
            (all-true? (lambda (x) (pure-init? x known)) (cdr e))))
      ((vector list %record)
       (all-true? (lambda (x) (pure-init? x known)) (cdr e)))
      ((if begin)
       (all-true? (lambda (x) (pure-init? x known)) (cdr e)))
      ((let)
       (and (list? (cadr e))
            (all-true? (lambda (b) (and (pair? b) (pair? (cdr b))
                                        (pure-init? (cadr b) known)))
                       (cadr e))
            (let ((body-known
                   (cons (append (map-in-order
                                  (lambda (b) (unmark (car b)))
                                  (cadr e))
                                 (car known))
                         (cdr known))))
              (all-true? (lambda (x) (pure-init? x body-known))
                         (cddr e)))))
      (else #f)))
   ((symbol? e)
    ;; known is (locals . table): a let's names, then the top level's
    ;; table (see prune-dead); a list of every top-level name was
    ;; searched for each reference
    (or (memq (unmark e) (car known))
        (hashtable-contains? (cdr known) (unmark e))
        (memq (unmark e) primitives)))
   (else #t)))
;; Names whose use pulls in machinery the program never mentions:
;; call/cc reaches the escape pair, and arithmetic reaches the generic
;; helpers.  Kept out of the definition table so a program that defines
;; one of these names cannot shadow the entry and prune the helper.
(define $behind-the-scenes
  (list (cons 'call/cc '(begin $escape $winders))
        (cons 'call-with-current-continuation '(begin $escape $winders))
        (cons '+ '(begin $add2))
        (cons '- '(begin $sub2))
        (cons '* '(begin $mul2))
        (cons 'quotient '(begin $quot2))
        (cons 'remainder '(begin $rem2))
        (cons '= '(begin $eq2))
        (cons '< '(begin $lt2))
        (cons 'zero? '(begin $eq2))
        (cons '%eq '(begin $eq2))
        (cons '%lt '(begin $lt2))
        (cons '%le '(begin $le2 $lt2 $eq2))
        (cons 'fl<? '(begin $fl-refuse))
        (cons 'fl=? '(begin $fl-refuse))
        (cons 'bitwise-and '(begin $band2))
        ;; an n-ary comparison as a value calls its companion (R97)
        (cons '$nary= '(begin $nary2=)) (cons '$nary< '(begin $nary2<))
        (cons '$nary> '(begin $nary2>)) (cons '$nary<= '(begin $nary2<=))
        (cons '$nary>= '(begin $nary2>=))
        (cons '$nary-char=? '(begin $nary2-char=?))
        (cons '$nary-char<? '(begin $nary2-char<?))
        (cons '$nary-char>? '(begin $nary2-char>?))
        (cons '$nary-char<=? '(begin $nary2-char<=?))
        (cons '$nary-char>=? '(begin $nary2-char>=?))
        (cons '$nary-string=? '(begin $nary2-string=?))
        (cons '$nary-string<? '(begin $nary2-string<?))
        (cons '$nary-string>? '(begin $nary2-string>?))
        (cons '$nary-string<=? '(begin $nary2-string<=?))
        (cons '$nary-string>=? '(begin $nary2-string>=?))
        (cons '$nary-fl=? '(begin $nary2-fl=?))
        (cons '$nary-fl<? '(begin $nary2-fl<?))
        (cons '$nary-fl>? '(begin $nary2-fl>?))
        (cons '$nary-fl<=? '(begin $nary2-fl<=?))
        (cons '$nary-fl>=? '(begin $nary2-fl>=?))
        (cons 'bitwise-ior '(begin $bior2))
        (cons 'bitwise-xor '(begin $bxor2))
        (cons 'bitwise-arithmetic-shift-left '(begin $shl-refused $shl2))
        (cons 'bitwise-arithmetic-shift-right '(begin $shr-refused $shr2))))

(define (prune-dead forms extra-roots)
  (let ((table (fold-left (lambda (acc f)
                            (if (define-form? f)
                                (cons (cons (def-name f) f) acc)
                                acc))
                          ;; call/cc expands to code that calls the
                          ;; escape machinery behind the scenes, and
                          ;; arithmetic reaches the generic helpers
                          $behind-the-scenes
                          forms)))
    ;; Every lookup here is a table, built once.  The definition table,
    ;; the live set and the names pure-init? may assume were lists
    ;; searched once per reference, N-squared in a program of N
    ;; definitions that refer to one another.
    ;;
    ;; by-name keeps the FIRST entry for a key: the program's own
    ;; definitions come before $behind-the-scenes in table, so they still
    ;; shadow it, as they won the assq before.  known is (locals . table)
    ;; for pure-init?, which adds a let's names to the locals.
    (let ((known (cons '()
                       (let ((t (make-eq-hashtable)))
                         (for-each (lambda (e)
                                     (hashtable-set! t (unmark (car e)) #t))
                                   table)
                         t)))
          (by-name (make-eq-hashtable))
          ;; an open record predicate calls $record-is-a? from the code
          ;; the back ends emit, after this pass, so no call of it is
          ;; visible here: it is live exactly when the descriptor of an
          ;; open type is
          (open (let ((t (make-eq-hashtable)))
                  (for-each (lambda (g) (hashtable-set! t g #t)) *open-rtds*)
                  t)))
      (for-each (lambda (e)
                  (unless (hashtable-contains? by-name (car e))
                    (hashtable-set! by-name (car e) (cdr e))))
                table)
      ;; form-refs collects each form's references into a fresh list:
      ;; given the queue as its accumulator it searched the whole queue
      ;; for every reference it added.  A name may now sit in the queue
      ;; more than once, which is harmless -- live is checked before a
      ;; definition is followed, so none is followed twice.
      (let grow ((live (make-eq-hashtable))
               ;; roots: program expressions, exported names, plus the
               ;; initializers of top-level variables kept for their
               ;; side effects
               (queue (fold-left (lambda (acc f)
                                   (cond
                                    ((not (define-form? f))
                                     (append (form-refs f '()) acc))
                                    ((and (var-define? f)
                                          (pair? (cddr f))
                                          (not (pure-init? (caddr f) known)))
                                     (append (form-refs (caddr f) '()) acc))
                                    (else acc)))
                                 extra-roots
                                 forms)))
      (cond
       ((null? queue)
        (filter (lambda (f)
                  (or (not (define-form? f))
                      (hashtable-contains? live (def-name f))
                      ;; keep variables whose initializer has effects
                      (and (var-define? f)
                           (pair? (cddr f))
                           (not (pure-init? (caddr f) known)))))
                forms))
       (else
        ;; live records the TABLE'S key -- (car entry) -- and not the
        ;; identifier that was in the queue.  The two differ whenever a
        ;; reference resolved through its mark to an origin: a template
        ;; that mentions a name the PROGRAM defined puts the marked
        ;; symbol on the queue, while the definition it found is keyed
        ;; by the bare one.
        ;;
        ;; Record the queue's identifier instead and the marked symbol
        ;; goes into live, the filter below asks with the definition's
        ;; own (bare) name, the membership test misses, and the
        ;; program's definition is deleted as dead -- while the code
        ;; that referenced it is kept.  Nothing warns: the failure
        ;; arrives later as an unbound variable naming something the
        ;; author can see written in the file in front of them.
        ;;
        ;; So the rule is: resolve with the reference, remember with
        ;; the definition.
        ;; The behind-the-scenes entries are consulted IN ADDITION to
        ;; the table entry, never instead of it.  They used to seed the
        ;; table itself, where a program's own (define (< a b) ...) was
        ;; consed on top and won the assq -- so the helper the emitter
        ;; still needs was pruned, and compilation failed with "missing
        ;; generic helper" naming something the program never wrote.
        (let* ((name (car queue))
               (behind (assq (unmark name) $behind-the-scenes))
               (rest (if behind
                         (append (form-refs (cdr behind) '()) (cdr queue))
                         (cdr queue)))
               ;; assq-marked's search, through the table: the name as
               ;; written, then each origin its marks lead to
               (entry (let try ((x name))
                        (let ((f (hashtable-ref by-name x #f)))
                          (if f
                              (cons x f)
                              (let ((o (marked-origin x)))
                                (and o (try o))))))))
          (cond
           ((not entry) (grow live rest))
           ((hashtable-contains? live (car entry)) (grow live rest))
           (else
            (hashtable-set! live (car entry) #t)
            (grow live
                  (append (form-refs (cdr entry) '())
                          (if (hashtable-contains? open (unmark (car entry)))
                              (cons '$record-is-a? rest)
                              rest))))))))))))

;; ---- a conservative inliner ----
;; A small, once-defined, fixed-arity top-level function whose body
;; is a single binder-free expression inlines at its call sites as
;; (let ((param arg) ...) body): the let keeps arguments evaluated
;; once, in order, in the caller's scope, and codegen gives the
;; parameters plain locals -- the call disappears.  A site is left
;; alone whenever its lexical scope rebinds the callee's name or any
;; free name of the body, so nothing can be captured.  The transform
;; is a pure left-to-right tree walk: both hosts emit the same bytes.

(define $inline-cap 16)                 ; body size ceiling, in pairs

(define (fixed-formals? fs)
  (or (null? fs) (and (pair? fs) (fixed-formals? (cdr fs)))))

;; every (set! name ...) target, anywhere outside quote
(define (collect-set-names forms)
  (let walk ((stack (cons forms '())) (acc '()))
    (cond
     ((null? stack) acc)
     ((pair? (car stack))
      (let ((e (car stack)))
        (if (and (symbol? (car e)) (eq? (resolve-tag (car e)) 'quote))
            (walk (cdr stack) acc)
            (walk (cons (car e) (cons (cdr e) (cdr stack)))
                  (if (and (symbol? (car e))
                           (eq? (resolve-tag (car e)) 'set!)
                           (pair? (cdr e)) (symbol? (cadr e)))
                      (cons (cadr e) acc)
                      acc)))))
     (else (walk (cdr stack) acc)))))

;; symbols referenced by e, kept verbatim (marks and all): capture
;; is about exact identifiers, unlike DCE's unmarked liveness
(define (raw-refs e acc)
  (let walk ((stack (cons e '())) (acc acc))
    (cond
     ((null? stack) acc)
     ((symbol? (car stack))
      (walk (cdr stack)
            (if (memq (car stack) acc) acc (cons (car stack) acc))))
     ((and (pair? (car stack))
           (not (and (symbol? (car (car stack)))
                     (eq? (resolve-tag (car (car stack))) 'quote))))
      (walk (cons (car (car stack))
                  (cons (cdr (car stack)) (cdr stack)))
            acc))
     (else (walk (cdr stack) acc)))))

;; binder-free (params stay params at the new site), bounded size
(define (inlinable-body? e)
  (let walk ((stack (cons e '())) (n 0))
    (cond
     ((> n $inline-cap) #f)
     ((null? stack) #t)
     ((pair? (car stack))
      (let ((h (car (car stack))))
        (cond
         ((and (symbol? h) (eq? (resolve-tag h) 'quote))
          (walk (cdr stack) (+ n 1)))
         ((and (symbol? h)
               (memq (resolve-tag h)
                     '(lambda define set! let letrec letrec* %loop)))
          #f)
         (else (walk (cons (car (car stack))
                           (cons (cdr (car stack)) (cdr stack)))
                     (+ n 1))))))
     (else (walk (cdr stack) n)))))

;; name -> (name formals body frees)
;;
;; How often each name is defined, and which names are assigned, are
;; tables keyed by the name as written.  They were an alist and a list
;; searched once per definition, N-squared in a program of N
;; definitions before a single call site was looked at.
(define (inline-candidates forms)
  (let ((set-names (let ((t (make-eq-hashtable)))
                     (for-each (lambda (n) (hashtable-set! t n #t))
                               (collect-set-names forms))
                     t))
        (counts (make-eq-hashtable)))
    (for-each (lambda (f)
                (when (define-form? f)
                  (let ((n (def-name f)))
                    (hashtable-set! counts n
                                    (+ (hashtable-ref counts n 0) 1)))))
              forms)
    (let scan ((fs forms) (acc '()))
      (if (null? fs)
          acc
          (let ((f (car fs)))
            (if (and (fn-define? f)
                     (fixed-formals? (cdadr f))
                     (pair? (cddr f)) (null? (cdddr f))
                     (= 1 (hashtable-ref counts (def-name f) 0))
                     (not (hashtable-contains? set-names (def-name f)))
                     (inlinable-body? (caddr f))
                     (not (memq (def-name f) (raw-refs (caddr f) '()))))
                (let* ((formals (cdadr f))
                       (frees (filter (lambda (n) (not (memq n formals)))
                                      (raw-refs (caddr f) '()))))
                  (scan (cdr fs)
                        (cons (list (def-name f) formals (caddr f) frees)
                              acc)))
                (scan (cdr fs) acc)))))))

;; map that returns the original list when nothing changed, so
;; untouched forms keep their identity (and their recorded locs)
;;
;; f runs first to last; the list is then rebuilt from its end, and a
;; suffix in which nothing changed is the original suffix itself, the
;; sharing the recursion gave.  Callers test the answer with eq?.  The
;; walk iterates both ways, so a long list costs no stack.
(define (map-same f ls)
  (let collect ((p ls) (rev '()))
    (if (null? p)
        (let rebuild ((rev rev) (t '()))
          (if (null? rev)
              t
              (let ((q (car (car rev))) (h (cdr (car rev))))
                (rebuild (cdr rev)
                         (if (and (eq? h (car q)) (eq? t (cdr q)))
                             q
                             (cons h t))))))
        (collect (cdr p) (cons (cons p (f (car p))) rev)))))

(define ($inline-binding f scope cands)   ; one let binding (n v)
  (lambda (b)
    (let ((ni (inline-sites (cadr b) scope cands)))
      (if (eq? ni (cadr b)) b (list (car b) ni)))))

(define ($inline-app e scope cands)
  ;; rewrite the subforms, then the site itself
  (let* ((head (car e))
         (args (map-same (lambda (x) (inline-sites x scope cands)) (cdr e)))
         (nh (if (pair? head) (inline-sites head scope cands) head))
         (e2 (if (and (eq? args (cdr e)) (eq? nh head)) e (cons nh args))))
    (if (and (symbol? head) (not (memq head scope)))
        ;; cands is a table (see inline-forms)
        (let ((c (hashtable-ref cands head #f)))
          (if (and c
                   (= (length args) (length (cadr c)))
                   (let overlap ((fs (cadddr c)))
                     (cond ((null? fs) #t)
                           ((memq (car fs) scope) #f)
                           (else (overlap (cdr fs))))))
              (if (null? (cadr c))
                  (caddr c)
                  (cons 'let (cons (map2* list (cadr c) (cdr e2))
                                   (list (caddr c)))))
              e2))
        e2)))

(define (inline-sites e scope cands)
  (if (not (pair? e))
      e
      (let ((h (car e)))
        (if (not (symbol? h))
            ($inline-app e scope cands)
            (case (resolve-tag h)
              ((quote) e)
              ((lambda)
               (let* ((scope2 (append (formals-names (cadr e)) scope))
                      (nb (map-same (lambda (x) (inline-sites x scope2 cands))
                                    (cddr e))))
                 (if (eq? nb (cddr e)) e (cons h (cons (cadr e) nb)))))
              ((let)
               (if (and (pair? (cdr e)) (symbol? (cadr e)))
                   (let* ((name (cadr e))          ; named let
                          (bs (caddr e))
                          (inits (map-same ($inline-binding e scope cands) bs))
                          (scope2 (cons name (append (map car bs) scope)))
                          (nb (map-same (lambda (x)
                                          (inline-sites x scope2 cands))
                                        (cdddr e))))
                     (if (and (eq? inits bs) (eq? nb (cdddr e)))
                         e
                         (cons h (cons name (cons inits nb)))))
                   (let* ((bs (cadr e))
                          (inits (map-same ($inline-binding e scope cands) bs))
                          (scope2 (append (map car bs) scope))
                          (nb (map-same (lambda (x)
                                          (inline-sites x scope2 cands))
                                        (cddr e))))
                     (if (and (eq? inits bs) (eq? nb (cddr e)))
                         e
                         (cons h (cons inits nb))))))
              ((define)
               (if (pair? (cadr e))
                   (let* ((scope2 (append (formals-names (cdadr e)) scope))
                          (nb (map-same (lambda (x)
                                          (inline-sites x scope2 cands))
                                        (cddr e))))
                     (if (eq? nb (cddr e)) e (cons h (cons (cadr e) nb))))
                   (if (pair? (cddr e))
                       (let ((ne (inline-sites (caddr e) scope cands)))
                         (if (eq? ne (caddr e)) e (list h (cadr e) ne)))
                       e)))
              ((set!)
               (let ((ne (inline-sites (caddr e) scope cands)))
                 (if (eq? ne (caddr e)) e (list h (cadr e) ne))))
              ((%loop)
               (let* ((name (cadr e))
                      (params (caddr e))
                      (inits (cadddr e))
                      (body (cdr (cdddr e)))
                      (scope2 (cons name (append params scope)))
                      (ninits (map-same (lambda (x)
                                          (inline-sites x scope cands))
                                        inits))
                      (nb (map-same (lambda (x)
                                      (inline-sites x scope2 cands))
                                    body)))
                 (if (and (eq? ninits inits) (eq? nb body))
                     e
                     (cons h (cons name (cons params (cons ninits nb)))))))
              (else ($inline-app e scope cands)))))))

(define (inline-forms forms)
  ;; The candidates are a table keyed by name, built once: a list here
  ;; was searched at every call site, N-squared in a program of N small
  ;; functions that call one another.  The first candidate of a name is
  ;; kept, as the assq found it.
  (let ((cands (let ((l (inline-candidates forms)))
                 (and (pair? l)
                      (let ((t (make-eq-hashtable)))
                        (for-each (lambda (c)
                                    (unless (hashtable-contains? t (car c))
                                      (hashtable-set! t (car c) c)))
                                  l)
                        t)))))
    (if (not cands)
        forms
        (map-in-order
         (lambda (f)
           (let ((nf (inline-sites f '() cands)))
             (unless (eq? nf f) (record-loc! nf (form-loc f)))
             nf))
         forms))))

;; ---- library-private namespacing ----
;; The driver splices every imported library positionally into one
;; flat top level, so two libraries' private helpers that happen to
;; share a name become one name with two definitions, and the call
;; sites of both bind to whichever the later passes pick.  That is not
;; a pruning accident: it silently swaps one library's helper for
;; another's, with a different meaning.  Before anything else reads
;; the forms, rewrite each library's PRIVATE names to `path:name'.
;; Exported names are untouched, so every program and every other
;; library sees the same API.
;;
;; A library may export a macro whose template mentions a private
;; helper, and that template is expanded in the importing program.
;; So inside a define-syntax the rewrite is TOTAL -- quoted symbols
;; there are code the transformer emits, not data.  Outside one,
;; quoted data and case labels are left alone: a symbol used as a
;; datum keeps its printed name.  (Both halves are load-bearing here:
;; (web sx) quotes $sx-build inside its transformer and needs the
;; rename, and quotes the data tags $sx-l / $sx-d on both sides of the
;; transformer boundary -- those are never DEFINED, so they are not
;; private names and neither half touches them.)

;; loc string -> the library name that form came from, so a duplicate
;; can say WHICH library, not just which file

;; (library-name-string . exported-names) for every library in the
;; stream, collected before expansion because expansion splices a
;; library into a begin and its export clause stops existing.  Read by
;; check-library-exports! once the definitions exist.
(define *lib-exports* '())

(define (lib-name-string spec)
  (let loop ((l spec) (acc ""))
    (if (or (null? l) (not (pair? l)))
        acc
        (loop (cdr l)
              (string-append acc (if (string=? acc "") "" " ")
                             (symbol->string (unmark (car l))))))))

;; loc string -> the library name that form came from, so a duplicate
;; can say WHICH library, not just which file
(define *lib-origins* '())

(define (record-lib-origins! forms locs)
  (set! *lib-origins* '())
  (let loop ((fs forms) (ls locs))
    (unless (null? fs)
      (when (and (pair? ls) (car ls)
                 (pair? (car fs)) (symbol? (car (car fs)))
                 (eq? (resolve-tag (car (car fs))) 'library)
                 (pair? (cdr (car fs))))
        (set! *lib-origins*
              (cons (cons (car ls) (lib-name-string (cadr (car fs))))
                    *lib-origins*)))
      (loop (cdr fs) (if (pair? ls) (cdr ls) '())))))

(define (origin-string loc)
  (if (not loc)
      "unknown origin"
      (let loop ((l *lib-origins*))
        (cond
         ((null? l) loc)
         ((string=? (car (car l)) loc)
          (string-append "(" (cdr (car l)) ") " loc))
         (else (loop (cdr l)))))))

(define (lib-prefix spec)
  (let loop ((l spec) (acc ""))
    (if (or (null? l) (not (pair? l)))
        acc
        (loop (cdr l)
              (string-append acc (if (string=? acc "") "" "/")
                             (symbol->string (unmark (car l))))))))

(define (define-target x)
  (if (pair? x) (define-target (car x)) x))

;; the record name, ctor, predicate, accessors and mutators, derived
;; exactly as xpand-record derives them.  The record name is a
;; top-level variable whose value is the descriptor.
(define (record-bound-names e)
  (let* ((spec (cadr e))
         (name (if (pair? spec) (car spec) spec))
         (ctor (if (pair? spec) (cadr spec) (sym-cat (list "make-" name))))
         (pred (if (pair? spec) (caddr spec) (sym-cat (list name "?"))))
         (fspecs (let find ((cs (cddr e)))
                   (cond
                    ((null? cs) '())
                    ((eq? (resolve-tag (car (car cs))) 'fields) (cdr (car cs)))
                    (else (find (cdr cs))))))
         (fields (map (lambda (fs) (parse-field fs name)) fspecs)))
    (cons name
          (cons (define-target ctor)
          (cons (define-target pred)
                (fold-left (lambda (acc f)
                             (append acc (cons (caddr f)
                                               (if (cadr f)
                                                   (list (cadddr f))
                                                   '()))))
                           '()
                           fields))))))

;; the names one top-level form of a library body binds
(define (bound-names f)
  (if (not (pair? f))
      '()
      (case (resolve-tag (car f))
        ((define) (list (define-target (cadr f))))
        ((define-syntax) (list (define-target (cadr f))))
        ((define-record-type) (record-bound-names f))
        ((define-condition-type) (condition-type-bound-names f))
        ((begin) (fold-left (lambda (acc x) (append acc (bound-names x)))
                            '()
                            (cdr f)))
        (else '()))))

;; every symbol an export clause mentions, `(rename (a b))' included:
;; naming a symbol in an export list is enough to keep it unrenamed.
(define (export-entry-names x)
  (cond
   ((symbol? x) (list (unmark x)))
   ((pair? x) (fold-left (lambda (acc y) (append acc (export-entry-names y)))
                         '()
                         x))
   (else '())))

(define (library-export-names lib)
  (let ((header (caddr lib)))
    (let loop ((fs (cdr (cdddr lib)))
               (acc (if (and (pair? header)
                             (eq? (resolve-tag (car header)) 'export))
                        (export-entry-names (cdr header))
                        '())))
      (cond
       ((null? fs) acc)
       ((and (pair? (car fs))
             (eq? (resolve-tag (car (car fs))) 'export))
        (loop (cdr fs) (append acc (export-entry-names (cdr (car fs))))))
       (else (loop (cdr fs) acc))))))

(define (ns-lookup s table)
  (let ((e (assq s table)))
    (if e (cdr e) s)))

;; total rewrite: every symbol, quotes included.  Used inside
;; define-syntax, where a quoted symbol is code the macro emits.
(define (ns-total x table)
  (cond
   ((symbol? x) (ns-lookup x table))
   ((pair? x) (cons (ns-total (car x) table) (ns-total (cdr x) table)))
   ((vector? x)
    (list->vector (map (lambda (y) (ns-total y table)) (vector->list x))))
   (else x)))

(define (ns-qq x table depth)
  (cond
   ((not (pair? x)) x)
   ((and (symbol? (car x)) (eq? (resolve-tag (car x)) 'unquote))
    (if (= depth 0)
        (list (car x) (ns-walk (cadr x) table #f))
        (list (car x) (ns-qq (cadr x) table (- depth 1)))))
   ((and (symbol? (car x)) (eq? (resolve-tag (car x)) 'quasiquote))
    (list (car x) (ns-qq (cadr x) table (+ depth 1))))
   ((and (pair? (car x)) (symbol? (car (car x)))
         (eq? (resolve-tag (car (car x))) 'unquote-splicing))
    (cons (if (= depth 0)
              (list (car (car x)) (ns-walk (cadr (car x)) table #f))
              (list (car (car x)) (ns-qq (cadr (car x)) table (- depth 1))))
          (ns-qq (cdr x) table depth)))
   (else (cons (ns-qq (car x) table depth) (ns-qq (cdr x) table depth)))))

(define (ns-walk-list l table total?)
  (cond
   ((pair? l) (cons (ns-walk (car l) table total?) (ns-walk-list (cdr l) table total?)))
   ((null? l) '())
   (else (ns-walk l table total?))))

;; A record type's implicit names -- make-<t>, <t>?, <t>-<f>, and the
;; mutator -- are derived at EXPANSION, long after this rewrite runs,
;; so renaming only the references would leave the definitions behind
;; under their bare names: the library would call `L:make-point' and
;; define `make-point'.  Write the derived names out explicitly here,
;; already renamed, and the expander then produces exactly them.
;;
;; The record name is a top-level variable too, and is scoped like the
;; constructor; its WRITTEN spelling, which the descriptor carries and
;; the printer shows, travels beside it in a clause whose head no
;; program can write, rather than being recovered later by taking a
;; prefix off.  The X of (parent X) is scoped as a reference, and a
;; protocol is an expression of the library like any other.
(define (ns-record e table)
  (let* ((spec (cadr e))
         (name (if (pair? spec) (car spec) spec))
         (ctor (if (pair? spec) (cadr spec) (sym-cat (list "make-" name))))
         (pred (if (pair? spec) (caddr spec) (sym-cat (list name "?"))))
         (fields (map (lambda (fs) (parse-field fs name))
                      (let find ((cs (cddr e)))
                        (cond
                         ((null? cs) '())
                         ((eq? (resolve-tag (car (car cs))) 'fields) (cdr (car cs)))
                         (else (find (cdr cs))))))))
    (let ((scoped (ns-lookup name table)))
      (cons (car e)
            (cons (list scoped (ns-lookup ctor table) (ns-lookup pred table))
                  (append
                   (map (lambda (c)
                          (let ((tag (and (pair? c) (symbol? (car c))
                                          (resolve-tag (car c)))))
                            (cond
                             ((eq? tag 'fields)
                              (cons (car c)
                                    (map (lambda (f)
                                           (if (cadr f)
                                               (list 'mutable (car f)
                                                     (ns-lookup (caddr f) table)
                                                     (ns-lookup (cadddr f) table))
                                               (list 'immutable (car f)
                                                     (ns-lookup (caddr f) table))))
                                         fields)))
                             ((eq? tag 'parent)
                              (cons (car c)
                                    (map (lambda (x) (ns-lookup x table))
                                         (cdr c))))
                             ((eq? tag 'protocol)
                              (cons (car c) (ns-walk-list (cdr c) table #f)))
                             (else c))))
                        (cddr e))
                   (if (eq? scoped name)
                       '()
                       (list (list $record-written-tag name)))))))))

(define (ns-walk x table total?)
  (cond
   ((symbol? x) (ns-lookup x table))
   ((not (pair? x)) x)
   (total? (ns-total x table))
   (else
    (let ((h (car x)))
      (cond
       ((and (symbol? h) (eq? (resolve-tag h) 'quote)) x)
       ((and (symbol? h) (eq? (resolve-tag h) 'quasiquote))
        (list h (ns-qq (cadr x) table 0)))
       ((and (symbol? h) (eq? (resolve-tag h) 'define-syntax))
        (cons h (ns-total (cdr x) table)))
       ((and (symbol? h) (eq? (resolve-tag h) 'define-record-type)
             (pair? (cdr x)))
        (ns-record x table))
       ;; every part is a name the form binds or a field name, so the
       ;; plain walk scopes it; a renamed type keeps its written spelling
       ;; for the printer, as ns-record keeps a record's
       ((and (symbol? h) (eq? (resolve-tag h) 'define-condition-type)
             (pair? (cdr x)) (symbol? (cadr x)))
        (let ((scoped (ns-walk-list x table #f)))
          (if (eq? (cadr scoped) (cadr x))
              scoped
              (append scoped (list (list $record-written-tag (cadr x)))))))
       ((and (symbol? h) (eq? (resolve-tag h) 'case) (pair? (cdr x)))
        (cons h (cons (ns-walk (cadr x) table #f)
                      (map (lambda (c)
                             (if (and (pair? c) (pair? (car c)))
                                 (cons (car c) (ns-walk-list (cdr c) table #f))
                                 (ns-walk-list c table #f)))
                           (cddr x)))))
       (else (ns-walk-list x table #f)))))))

(define (namespace-library f)
  (if (and (pair? f) (symbol? (car f)) (eq? (resolve-tag (car f)) 'library)
           (pair? (cdr f)) (pair? (cddr f)) (pair? (cdddr f)))
      (let* ((prefix (lib-prefix (cadr f)))
             (exports (library-export-names f))
             (body (cdr (cdddr f)))
             (table (let loop ((fs body) (acc '()))
                      (if (null? fs)
                          acc
                          (loop (cdr fs)
                                (fold-left
                                 (lambda (a n)
                                   (if (or (not (symbol? n))
                                           (memq (unmark n) exports)
                                           (assq n a))
                                       a
                                       (cons (cons n (sym-cat (list prefix ":" n)))
                                             a)))
                                 acc
                                 (bound-names (car fs))))))))
        ;; recorded here rather than where the check runs, because this
        ;; is the last pass that sees the export clause: expansion
        ;; turns the library into a begin and the clause is gone.
        (set! *lib-exports*
              (cons (cons (lib-name-string (cadr f)) exports) *lib-exports*))
        (record-lib-origin! (cadr f) f body)
        (if (null? table)
            f
            (cons (car f)
                  (cons (cadr f)
                        (cons (caddr f)
                              (cons (cadddr f)
                                    (map (lambda (x) (ns-walk x table #f)) body)))))))
      f))

;; ---- resolving introduced call heads, once definition scope is complete
;;
;; Runs after check-duplicate-defines! and before inline-forms: the
;; first point at which the top-level name set is known.  Only
;; call-position heads are considered, and only identifiers a macro
;; introduced -- substituted syntax carries the caller's context and is
;; left alone, which is what keeps two differently bound car's in one
;; form distinguishable.
;;
;; Resolution is lexical first.  An introduced identifier that a binder
;; in the expanded program captures is that binder's, whatever its
;; definition scope said; a template that introduces its own car binder
;; must keep meaning the binder.  Only when no binder captures it does
;; the stored name get looked up in the stored scope.
;;
;; This slice lowers car and nothing else.  Value position, arithmetic,
;; predicates and the synthesis sites migrate afterwards, on the same
;; heads.
(define (lowerable-head? op bound)
  (and (symbol? op)
       (not (memq op bound))
       (let ((ctx (intro-context op)))
         (and ctx
              (memq (car ctx) primitives)
              (not (scope-binds? (cdr ctx) (car ctx)))))))

(define (binder-names formals)
  (let loop ((f formals) (acc '()))
    (cond ((symbol? f) (cons f acc))
          ((pair? f) (loop (cdr f) (cons (car f) acc)))
          (else acc))))

;; Names a body's leading internal definitions bind.  They are
;; letrec*-like: live for every form in the body, including the
;; definitions' own right-hand sides.
(define (body-bound body bound)
  (let loop ((b body) (acc bound))
    (if (and (pair? b) (internal-def? (car b)))
        (loop (cdr b) (cons (internal-def-name (car b)) acc))
        acc)))

;; One walker, two visitors.  Lexical accounting -- formals, let
;; bindings, define targets, internal definition groups and %loop
;; labels -- lives here and nowhere else, so the scope-close renamer
;; and the top-level resolver cannot disagree about what is bound.
;;
;; visit receives a call-position symbol head and the names in scope,
;; and returns a replacement head or #f to leave it alone.
(define (walk-heads f bound visit) (walk-heads* f bound visit #f))

;; The same walk, also visiting symbols in VALUE position.
;; Canonicalisation has to rewrite every reference, not only the
;; ones in call position, and it must respect exactly the lexical
;; accounting this walker already owns -- writing a second walker
;; for it would put that accounting in two places, which is the
;; thing the set! rule was folded in here to stop.
(define (walk-refs-too f bound visit) (walk-heads* f bound visit #t))

(define (walk-heads* f bound visit refs?)
  (if (not (pair? f))
      (if (and refs? (symbol? f)) (or (visit f bound) f) f)
      (let ((h (car f)))
        (cond
         ((and (symbol? h) (eq? (unmark h) 'quote)) f)
         ((and (symbol? h) (eq? (unmark h) 'lambda))
          (let ((inner (body-bound (cddr f)
                                   (append (binder-names (cadr f)) bound))))
            (cons h (cons (cadr f)
                          (map-tail (lambda (b) (walk-heads* b inner visit refs?))
                                    (cddr f))))))
         ((and (symbol? h) (eq? (unmark h) 'let))
          (let* ((bs (cadr f))
                 (inner (body-bound (cddr f) (append (map car bs) bound))))
            (cons h
                  (cons (map-tail (lambda (b)
                                    (list (car b) (walk-heads* (cadr b) bound visit refs?)))
                                  bs)
                        (map-tail (lambda (b) (walk-heads* b inner visit refs?))
                                  (cddr f))))))
         ;; (%loop name (param ...) (init ...) body ...): the label and
         ;; the parameters are bound in the body; the inits are not,
         ;; they are evaluated in the enclosing scope
         ((and (symbol? h) (eq? (unmark h) '%loop))
          (let* ((body (cdr (cdddr f)))
                 (inner (body-bound body
                                    (cons (cadr f) (append (caddr f) bound)))))
            (cons h
                  (cons (cadr f)
                        (cons (caddr f)
                              (cons (map-tail (lambda (i) (walk-heads* i bound visit refs?))
                                              (cadddr f))
                                    (map-tail (lambda (b) (walk-heads* b inner visit refs?))
                                              body)))))))
         ;; a define's target may be a dotted formals list, which is not
         ;; a form and must not be walked as one
         ((and (symbol? h) (eq? (unmark h) 'define))
          (let ((target (cadr f)))
            (cons h (cons target
                          (map-tail (lambda (b)
                                      (walk-heads*
                                       b
                                       (if (pair? target)
                                           (body-bound
                                            (cddr f)
                                            (append (binder-names (cdr target))
                                                    bound))
                                           bound)
                                       visit refs?))
                                    (cddr f))))))
         ;; After expansion an if, begin or set! head is that form and
         ;; nothing else -- a local binder so spelled was renamed, and a
         ;; variable cannot be imported under these spellings
         ;; (unimportable-as-variable?) -- so it is not a reference to
         ;; visit.
         ;; Visiting it let canonicalisation read the expander's plain
         ;; `if' through the program's import map a second time: under
         ;; (rename (rnrs) (when if) (if when)) it became `when'.
         ((and (symbol? h) (memq (unmark h) '(if begin set!)))
          (cons h (map-tail (lambda (a) (walk-heads* a bound visit refs?))
                            (cdr f))))
         (else
          (let ((head (if (symbol? h) (or (visit h bound) h) h)))
            (cons (if (pair? h) (walk-heads* h bound visit refs?) head)
                  (map-tail (lambda (a) (walk-heads* a bound visit refs?)) (cdr f)))))))))

(define (lower-intrinsics f bound)
  ;; the operation is the identifier's own lookup name, not a constant
  (walk-intrinsics f bound))

(define (walk-intrinsics f bound)
  (walk-heads f bound
              (lambda (op bnd)
                (and (lowerable-head? op bnd)
                     (intrinsic-for (car (intro-context op)))))))

;; Map over a possibly improper list, keeping the tail.
;;
;; The shape this exists for is a dotted formals list reaching a form
;; walker: (define (f . args) ...) puts (f . args) where a walker
;; expects a form, and an ordinary map over it raises rather than
;; walking. The define arm below does not walk formals at all; this
;; keeps the generic arm safe for every other improper tail.
;;
;; It iterates, first to last, so a long list costs no stack.
(define (map-tail g l)
  (let loop ((l l) (acc '()))
    (cond ((pair? l) (loop (cdr l) (cons (g (car l)) acc)))
          (else (append-reverse acc l)))))

;;;; ------------------------------------------------------------------
;;;; compound literals: one object per quote

;; A quote evaluates to the datum its text represents, one object
;; (R6RS 11.4.1), so a quoted pair or vector is built once, before the
;; program starts, and every evaluation of that quote yields it.  Built
;; where the quote was compiled, it was rebuilt each time the
;; expression ran: (eq? (f) (f)) was #f for (define (f) '(1 2)), and
;; every top-level literal's construction sat in the module's main
;; function, which a hot top-level loop then made the engine optimise
;; whole.
;;
;; The identity is fixed by OCCURRENCE, before anything can copy an
;; expression: number-literals runs after lower-intrinsics and before
;; inline-forms, and replaces the datum of each compound quote with a
;; token.  The inliner copies a body to every call site, and both back
;; ends strip marks at a quote, which rebuilds the pair tree; a literal
;; identified later, by its datum or by the visit that compiles it,
;; would be one object per copy.  A token is opaque to every pass (none
;; walks into a quote, and strip-marks passes a vector through), so all
;; the copies carry the same one, and the back ends map it to one
;; global (wasm) or one module const (JS).
;;
;; One literal per occurrence: two quotes of equal data are two objects
;; (R6RS allows either), and two expansions of one macro template are
;; two occurrences.  Equal literals are not coalesced, which would need
;; an equal? search over every literal.  A quasiquote is not a literal:
;; it rebuilds its pairs and vectors each time it runs and quotes only
;; atoms.  The pass rebuilds the spine around a replaced quote and
;; never writes into the forms it is given, which may share structure
;; with a macro's template.
;;
;; Only the literals still referenced after DCE are emitted, in
;; occurrence order.  The state is per compilation: it is reset at the
;; top of prepare-program, which each embed sub-compilation runs for
;; itself, before the host's begins.
;; the tokens, newest first, and how many there are
(define *literals* '())
(define *literal-n* 0)
;; the tokens' mark: a fresh object per compilation, so no datum a
;; program writes can carry it
(define *literal-tag* (list 'literal))
;; occurrence index -> the back end's handle for a live literal (a
;; global index, or a JS name); #f for one DCE removed
(define *literal-slots* (make-vector 0 #f))
;; wasm: (global-index type code) per live literal, in index order
(define *literal-globals* '())

(define (reset-literals!)
  (set! *literals* '())
  (set! *literal-n* 0)
  (set! *literal-tag* (list 'literal))
  (set! *literal-slots* (make-vector 0 #f))
  (set! *literal-globals* '()))

;; a token is #(tag index datum), the datum with its marks stripped
(define (literal-token? x)
  (and (vector? x)
       (= (vector-length x) 3)
       (eq? (vector-ref x 0) *literal-tag*)))
(define (literal-index t) (vector-ref t 1))
(define (literal-datum t) (vector-ref t 2))
(define (literal-slot t)
  (or (vector-ref *literal-slots* (literal-index t))
      (errorf 'goeteia
              "a literal reached code generation that the live scan did not find:"
              (literal-datum t))))

(define (new-literal! d)
  (let ((t (vector *literal-tag* *literal-n* d)))
    (set! *literal-n* (+ *literal-n* 1))
    (set! *literals* (cons t *literals*))
    t))

;; Only a quote in EXPRESSION position is a literal.  The walk takes
;; positions as form-refs does: the car of a form is an expression and
;; its cdr a list tail, never itself an expression, and let, %loop and
;; lambda enter only their inits and bodies, not their binders or
;; formals.  A pair headed by quote in any other position is not a
;; quote but a program's variable of that name: the tail of
;; (choose quote (cons 7 8)) is (quote (cons 7 8)), and so is the
;; binding in (let ((quote (cons 7 8))) ...).  A quote is recognised as
;; code generation recognises one, by resolve-tag.  Elements are taken
;; in order, so the indices are the same on every host, and a list is
;; walked by iteration, so a long one costs no stack.
(define (number-literals e)
  (cond
   ((not (pair? e)) e)
   ((and (symbol? (car e))
         (eq? (resolve-tag (car e)) 'quote)
         (pair? (cdr e)))
    (let ((d (strip-marks (cadr e))))
      (if (or (pair? d) (vector? d))
          (list (car e) (new-literal! d))
          e)))
   ((and (symbol? (car e)) (eq? (resolve-tag (car e)) 'let)
         (pair? (cdr e)))
    (if (symbol? (cadr e))
        (if (pair? (cddr e))
            (rebuild-list e (list (car e) (cadr e)
                                  (number-bindings (caddr e)))
                          (cdddr e))
            e)
        (rebuild-list e (list (car e) (number-bindings (cadr e)))
                      (cddr e))))
   ((and (symbol? (car e)) (eq? (resolve-tag (car e)) '%loop)
         (pair? (cdr e)) (pair? (cddr e)) (pair? (cdddr e)))
    (rebuild-list e (list (car e) (cadr e) (caddr e)
                          (number-each (cadddr e)))
                  (cdr (cdddr e))))
   ((and (symbol? (car e)) (eq? (resolve-tag (car e)) 'lambda)
         (pair? (cdr e)))
    (rebuild-list e (list (car e) (cadr e)) (cddr e)))
   (else (number-each e))))

;; each element of a list is an expression; the tail is kept
(define (number-each l)
  (let loop ((x l) (acc '()) (changed? #f))
    (if (pair? x)
        (let ((a (number-literals (car x))))
          (loop (cdr x) (cons a acc) (or changed? (not (eq? a (car x))))))
        (if changed? (append-reverse acc x) l))))

;; a let's bindings: only the init of each is an expression
(define (number-bindings bs)
  (let loop ((x bs) (acc '()) (changed? #f))
    (if (pair? x)
        (let* ((b (car x))
               (nb (if (and (pair? b) (pair? (cdr b)))
                       (let ((i (number-literals (cadr b))))
                         (if (eq? i (cadr b))
                             b
                             (cons (car b) (cons i (cddr b)))))
                       b)))
          (loop (cdr x) (cons nb acc) (or changed? (not (eq? nb b)))))
        (if changed? (append-reverse acc x) bs))))

;; e rebuilt from its new head parts (in order) followed by its body
;; forms numbered as expressions, or e itself when nothing changed
(define (rebuild-list e head body)
  (let ((nb (number-each body)))
    (let same? ((h head) (o e))
      (cond
       ((null? h)
        (if (eq? nb body) e (append head nb)))
       ((eq? (car h) (car o)) (same? (cdr h) (cdr o)))
       (else (append head nb))))))

(define (append-reverse rev tail)
  (if (null? rev) tail (append-reverse (cdr rev) (cons (car rev) tail))))

;; The live set is scanned from the forms that will be compiled, and
;; not through form-refs, whose quote arm stops at the datum: here the
;; token IS the datum.  The live tokens come back in occurrence order.
(define (live-literals forms)
  (let ((live (make-vector *literal-n* #f)))
    (let walk ((x forms))
      (cond
       ((pair? x) (walk (car x)) (walk (cdr x)))
       ((literal-token? x) (vector-set! live (literal-index x) #t))))
    (filter (lambda (t) (vector-ref live (literal-index t)))
            (reverse *literals*))))

;; Wasm: one immutable global per live literal, whose initializer
;; builds the datum.  compile-datum emits only constant instructions
;; (i32.const, ref.i31, f64.const, struct.new, array.new_fixed, and
;; global.get of the singletons and of interned strings and symbols),
;; so the engine builds the datum at instantiation, in no function.  A
;; global.get in an initializer must name an earlier global, so every
;; literal is compiled first -- interning the strings and symbols it
;; holds -- and the literal globals are then allocated as one block
;; after those, before code generation interns anything else.
(define (allocate-literal-globals! live)
  (set! *literal-slots* (make-vector *literal-n* #f))
  (let* ((codes (map-in-order (lambda (t) (compile-datum (literal-datum t)))
                              live))
         (first *next-global*))
    (set! *next-global* (+ first (length live)))
    (set! *literal-globals*
          (let number ((ts live) (cs codes) (g first) (acc '()))
            (if (null? ts)
                (reverse acc)
                (begin
                  (vector-set! *literal-slots* (literal-index (car ts)) g)
                  (number (cdr ts) (cdr cs) (+ g 1)
                          (cons (list g
                                      (if (pair? (literal-datum (car ts)))
                                          TY-PAIR
                                          TY-VECTOR)
                                      (car cs))
                                acc))))))))

;; The global section's entries after the variables: the interned
;; globals and the literal block, in index order.  Nothing is interned
;; between the literals' own strings and symbols and the block, so
;; every interned index falls on one side of it.
(define (constant-globals)
  (let ((interned (sort-by cdr *interned*)))
    (if (null? *literal-globals*)
        (map emit-interned interned)
        (let ((first (car (car *literal-globals*))))
          (append
           (map emit-interned
                (filter (lambda (e) (< (cdr e) first)) interned))
           (map (lambda (l) (list #x64 (sleb (cadr l)) #x00 (caddr l) #x0B))
                *literal-globals*)
           (map emit-interned
                (filter (lambda (e) (>= (cdr e) first)) interned)))))))

;; the target-independent front half -- expansion, assignment
;; conversion, inlining, DCE -- shared by every backend; returns
;; (export-names forms fn-defs var-defs main-steps)
(define (prepare-program forms locs)
  (reset-literals!)
  (set! *marks* '())
  (set! *renames* '())
  (set! *macros* '())
  (set! *intro-scope* '())
  (set! *scope-defines* '())
  (set! *defining-scope* #f)
  (set! *collecting-scope* #f)
  (set! *form-locs* (make-eq-hashtable))
  (set! *lib-exports* '())
  (set! *lib-provenance* '())
  (set! *provenance-seen* '())
  (set! *import-specs* '())
  (set! *import-map* '())
  (set! *program-form?* #f)
  (set! *program-clause?* #f)
  (set! *expand-bound* '())
  (set! *expand-renamed* '())
  (set! *body-binders* #f)
  (set! *late-dispatched* '())
  (set! *expanding-prelude?* #f)
  (set! *expand-table* '())
  (set! *program-defines* '())
  (set! *program-forms* '())
  (set! *form-scope* '())
  (set! *splice-scope* #f)
  (set! *judgement-units* '())
  (set! *scope-macro-names* '())
  (set! *record-types* '())
  (set! *expanding-scope* 'the-program)
  (set! *open-rtds* '())
  (set! *record-uids* '())
  (set! *record-uid-counter* 0)
  ;; library privates get their namespace before anything reads the
  ;; forms -- collect-macros! descends into libraries and would
  ;; otherwise register a library's macros under their bare names
  (set! forms (map-in-order namespace-library forms))
  (record-lib-origins! forms locs)
  ;; collect explicit macro definitions first so they can be used
  ;; before their definition -- descend into libraries and begins,
  ;; since a library splices globally and a macro it defines must be
  ;; live before its own body is expanded (382's eager xpand*)
  (for-each collect-macros! forms)
  (let* ((pre-n *prelude-prefix-n*)
         ;; The prefix is expanded and closed on its own, so that a
         ;; written head in it resolves while the user's top-level
         ;; names do not yet exist.
         ;;
         ;; The two halves are sequenced BY LET*, not by argument
         ;; order.  They were arguments to one append, and Chez
         ;; evaluates arguments in whatever order it likes -- measured,
         ;; it took the user's half first, so "the prefix is expanded
         ;; on its own" was a sentence the code did not implement.  A
         ;; pass whose correctness is an ordering must say the ordering
         ;; where the reader can see it.
         ;; The prelude's forms are not the program's and the
         ;; program's are.  That boundary is right here, in the two
         ;; calls below, and it is the only place it has ever been --
         ;; the (%imports) marker used to announce it from the drivers,
         ;; which meant a program with no clause got no announcement
         ;; and was never judged at all.
         (%program-form-off (set! *program-form?* #f))
         ;; the prelude has no clause, so it expands against no table --
         ;; a written head in it must not resolve against the USER's
         ;; renames, the same hazard the prefix split exists for
         (%table-off (set! *expand-table* '()))
         (%prelude-on (begin (set! *expanding-prelude?* #t)
                             (set! *expanding-scope* *prelude-scope*)))
         (expanded-prefix (if (> pre-n 0)
                              (close-scope *prelude-scope*
                                           (expand-forms (first-n forms pre-n)
                                                         (first-n locs pre-n))
                                           '())
                              '()))
         (%prelude-off (begin (set! *expanding-prelude?* #f)
                              (set! *expanding-scope* 'the-program)))
         (%program-form-on (set! *program-form?* #t))
         ;; the program's own scope for the expander, built from the
         ;; clause the program wrote, after collect-macros! has
         ;; registered every inline library's exports and macros
         (%table-on
          (set! *expand-table*
                (build-expand-table
                 (program-clause-specs
                  (if (> pre-n 0) (list-tail forms pre-n) forms)))))
         (expanded (if (> pre-n 0)
                       (append expanded-prefix
                               (expand-forms (list-tail forms pre-n)
                                             (list-tail locs pre-n)))
                       (expand-forms forms locs)))
         ;; The table is an EXPANSION-time fact and dies with the
         ;; expansion.  resolve-tag is called by later passes too, and
         ;; a table still standing there rewrote a renamed keyword's
         ;; spelling long after the expander had correctly decided it
         ;; was a lexically bound variable -- the expander's output was
         ;; right and a downstream pass re-resolved it.  Nothing after
         ;; this point needs it: a renamed variable's references were
         ;; rewritten to their origin during expansion, and a renamed
         ;; keyword was dispatched then too.
         (%table-done (set! *expand-table* '()))
         ;; The clause is read here: expansion has run, so every inline
         ;; library has registered what it exports.  Refusal runs
         ;; before check-duplicate-defines! below, because a program
         ;; that defines an imported name trips BOTH -- and "defined
         ;; twice" names the prelude's definition, which the author did
         ;; not write and cannot act on, while this one names the
         ;; import and the spelling that fixes it.
         (import-map (begin (set! *import-map*
                                  (merge-import-bindings *import-specs*))
                            ;; A program that wrote no clause imports
                            ;; nothing: R6RS says a top-level program
                            ;; begins with an import form, so the empty
                            ;; map is the right answer and every
                            ;; reference in such a program is refused.
                            ;; This was guarded while the tree's own
                            ;; cells were written without a clause --
                            ;; refusing them in the same change that
                            ;; moved the prelude/program boundary would
                            ;; have made a regression here
                            ;; indistinguishable from a cell that
                            ;; genuinely needed one.  They have clauses
                            ;; now, so the guard is gone.
                            (record-judgement-unit! *import-map*
                                                    *program-defines*
                                                    *program-forms*
                                                    'the-program)
                            (judge-scopes!)
                            *import-map*))
         ;; Canonicalisation runs HERE: after the judgement, which has
         ;; to read the spellings the program WROTE, and before every
         ;; pass that keys on a symbol.  Resolving earlier erases the
         ;; distinction the import rule draws -- a rename frees the
         ;; original, and once the alias has been rewritten to it the
         ;; legal program and the illegal one are the same text.
         ;; asked BEFORE the keys move: an export clause names the
         ;; spelling the library wrote, and canonicalisation only
         ;; renames what is already there, so the question is the same
         ;; one either side and only answerable on this side
         (%exports-checked (check-library-exports! expanded))
         (expanded (canonicalise-prelude expanded pre-n))
         ;; top-level (export name ...): keep through DCE, expose as
         ;; wasm exports so the host can call them
         (export-names
          (fold-left (lambda (acc f)
                       (if (and (pair? f) (symbol? (car f))
                                (eq? (unmark (car f)) 'export))
                           (append acc (map (lambda (n) (unmark n)) (cdr f)))
                           acc))
                     '()
                     expanded))
         ;; one definition per name, checked before inlining and DCE
         ;; read the forms -- both of them have their own idea of what
         ;; a name means, and neither should see a name twice
         (checked ((lambda (x) x)
                   (check-duplicate-defines!
                    (filter (lambda (f)
                              (not (and (pair? f) (symbol? (car f))
                                        (eq? (unmark (car f)) 'export))))
                            expanded))))
         ;; The top level is a scope too, and it is the defining scope
         ;; of every macro the program itself writes.  Without an entry
         ;; here, scope-binds? answers "defines nothing" for #f, and a
         ;; head a top-level macro introduced is lowered to the
         ;; primitive even when the program defines that very name --
         ;; so the program's own definition is bypassed by its own
         ;; macro.  This is the point where the top-level name set is
         ;; first complete, which is why the entry is made here.

         (top-level-names (expanded-defined-names checked))
         (ignored (begin
                    (set! *scope-defines*
                          (cons (cons #f top-level-names)
                                (filter (lambda (e) (car e))
                                        *scope-defines*)))
                    #f))
         ;; introduced heads are resolved here, where the top-level
         ;; name set is first complete and before inlining reads the
         ;; forms
         (resolved (map-in-order (lambda (f)
                                   (let ((nf (lower-intrinsics f '())))
                                     (unless (eq? nf f)
                                       (record-loc! nf (form-loc f)))
                                     nf))
                                 checked))
         ;; compound literals get their identity here, before inlining
         ;; can copy them; see number-literals
         (numbered (map-in-order (lambda (f)
                                   (if (macro-def? f)
                                       f
                                       (let ((nf (number-literals f)))
                                         (unless (eq? nf f)
                                           (record-loc! nf (form-loc f)))
                                         nf)))
                                 resolved))
         (forms (prune-dead
                 (map-in-order (lambda (f)
                                 (let ((nf (convert-assignments f)))
                                   (unless (eq? nf f)
                                     (record-loc! nf (form-loc f)))
                                   nf))
                     (inline-forms numbered))
                 ;; $wrong-count is called from code built at emission
                 ;; (every generic entry, and the JS back end's IC), so
                 ;; no reference in the source keeps it (ledger R65)
                 (cons '$wrong-count export-names)))
         (fn-defs (filter fn-define? forms))
         (var-defs (filter var-define? forms))
         (main-steps (map (lambda (f)
                            (if (var-define? f)
                                `(set! ,(cadr f) ,(caddr f))
                                f))
                          (filter (lambda (f) (not (fn-define? f))) forms))))
    (list export-names forms fn-defs var-defs main-steps)))

;; which backend emits the program; the drivers set this from a
;; --js flag or a (%target js) stream directive
(define *target* 'wasm)

;;;; ------------------------------------------------------------------
;;;; embedded programs: (conjure mode body...)
;;
;; A mount point inside a host program (typically a site generator):
;; the body compiles as an INDEPENDENT program -- its own prelude,
;; its own libraries, spliced by the drivers in a fresh import scope
;; -- and the whole form becomes one HTML string constant in the
;; host.  mode is js | wasm | auto, or (mode (wasm-url "url")): js
;; runs the --js module inline, wasm loads the module (a data: URI
;; unless wasm-url points at a file), auto ships both and lets the
;; inlined loadGoeteiaAuto pick by engine support.
;;
;; The drivers mark the prelude/user boundary with (%prelude-end);
;; embed sub-compilations reuse the prelude forms ahead of the body.
;; Sub-compilations run strictly BEFORE the host's own compilation
;; state is built -- compile-program-js/wasm reset all global state
;; on entry, so ordering them first is what makes re-entry safe.
;; Embed units use a constant pseudo-location so both hosts emit
;; identical bytes.

(define *embed-prelude* '())
(define *embed-prelude-locs* '())
(define *conjure-glue* #f)      ; runtime glue text, driver-supplied
(define *conjure-n* 0)          ; per-program section counter (ids)

(define (conjure-glue!)
  (or *conjure-glue*
      (errorf 'goeteia "conjure needs the driver-supplied runtime glue")))
(define (conjure-id!)
  (let ((i *conjure-n*))
    (set! *conjure-n* (+ i 1))
    (string-append "goeteia-conjure-" (number->string i))))

(define $embed-b64
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

;; byte list -> base64 string (the data: URI a wasm section carries)
(define (embed-base64 bytes)
  (let* ((bv (let ((n (length bytes)))
               (let ((v (make-bytevector n 0)))
                 (let fill ((bs bytes) (i 0))
                   (if (null? bs)
                       v
                       (begin (bytevector-u8-set! v i (car bs))
                              (fill (cdr bs) (+ i 1))))))))
         (n (bytevector-length bv))
         (groups (quotient (+ n 2) 3))
         (out (make-string (* groups 4)))
         (enc (lambda (i) (string-ref $embed-b64 i))))
    (let loop ((i 0) (o 0))
      (if (>= i n)
          out
          (let* ((b0 (bytevector-u8-ref bv i))
                 (b1 (if (< (+ i 1) n) (bytevector-u8-ref bv (+ i 1)) 0))
                 (b2 (if (< (+ i 2) n) (bytevector-u8-ref bv (+ i 2)) 0)))
            (string-set! out o (enc (quotient b0 4)))
            (string-set! out (+ o 1)
                         (enc (+ (* (remainder b0 4) 16) (quotient b1 16))))
            (string-set! out (+ o 2)
                         (if (< (+ i 1) n)
                             (enc (+ (* (remainder b1 16) 4) (quotient b2 64)))
                             (integer->char 61)))       ; =
            (string-set! out (+ o 3)
                         (if (< (+ i 2) n)
                             (enc (remainder b2 64))
                             (integer->char 61)))
            (loop (+ i 3) (+ o 4)))))))

(define (embed-bytes->string bytes)
  (let* ((n (length bytes)) (s (make-string n)))
    (let fill ((bs bytes) (i 0))
      (if (null? bs)
          s
          (begin (string-set! s i (integer->char (car bs)))
                 (fill (cdr bs) (+ i 1)))))))

;; the fallback must not close its own tag (the JS emitter escapes
;; `<` in string literals; verify rather than assume)
(define (embed-guard-script! s)
  (let ((n (string-length s)))
    (let scan ((i 0))
      (when (<= (+ i 8) n)
        (when (let cmp ((j 0))
                (cond
                 ((= j 8) #t)
                 ((let* ((c (char->integer (string-ref s (+ i j))))
                         (c (if (and (<= 65 c) (<= c 90)) (+ c 32) c)))
                    (= c (char->integer (string-ref "</script" j))))
                  (cmp (+ j 1)))
                 (else #f)))
          (errorf 'goeteia "embed fallback contains a script terminator"))
        (scan (+ i 1))))))

(define (embed-opt opts key default)
  (let ((e (assq key opts)))
    (if e (cadr e) default)))

(define (embed-wasm-ref bytes wurl)
  (or wurl
      (string-append "data:application/wasm;base64," (embed-base64 bytes))))

(define $embed-hex "0123456789abcdef")
(define (embed-js-string-lit s)
  ;; Single-quoted JavaScript literal safe inside a script element.
  ;; Escaping '<' prevents a URL from spelling an HTML end tag.
  (let ((out (open-output-string)))
    (write-char #\' out)
    (string-for-each
     (lambda (c)
       (let ((b (char->integer c)))
         (if (or (< b 32) (= b 39) (= b 60) (= b 92) (= b 127))
             (begin
               (write-char (integer->char 92) out)       ; backslash
               (write-char #\x out)
               (write-char (string-ref $embed-hex (quotient b 16)) out)
               (write-char (string-ref $embed-hex (remainder b 16)) out))
             (write-char c out))))
     s)
    (write-char #\' out)
    (get-output-string out)))

(define (embed-section-js jstext)
  (embed-guard-script! jstext)
  (string-append "<script type=\"module\">\n" jstext "main();\n</script>\n"))

;; the URL form: the page references the module file, which the
;; generator writes next to its output -- pages sharing one module
;; let the browser cache it across them
;; This URL lands in an HTML attribute, not a JS literal, so it needs
;; the markup escapes rather than embed-js-string-lit's: a quote would
;; close the attribute and a '<' could start a tag.
(define (embed-attr-lit s)
  (let ((out (open-output-string)))
    (string-for-each
     (lambda (c)
       (let ((b (char->integer c)))
         (cond
          ((= b 38) (display "&amp;" out))
          ((= b 34) (display "&quot;" out))
          ((= b 39) (display "&#39;" out))
          ((= b 60) (display "&lt;" out))
          ((= b 62) (display "&gt;" out))
          (else (write-char c out)))))
     s)
    (get-output-string out)))

;; The URL form writes this same string as a filesystem path.  Encode
;; every byte outside an unreserved URL path (preserving '/') so a '#',
;; '?', or '%' in the filename cannot become a fragment, query, or escape.
(define (embed-url-path s)
  (let ((out (open-output-string)))
    (string-for-each
     (lambda (c)
       (let ((b (char->integer c)))
         (if (or (and (<= 48 b) (<= b 57))
                 (and (<= 65 b) (<= b 90))
                 (and (<= 97 b) (<= b 122))
                 (memv b '(45 46 47 95 126)))
             (write-char c out)
             (begin
               (write-char #\% out)
               (write-char (string-ref $embed-hex (quotient b 16)) out)
               (write-char (string-ref $embed-hex (remainder b 16)) out)))))
     s)
    (get-output-string out)))

(define (embed-section-js-url path)
  (string-append "<script type=\"module\" src=\""
                 (embed-attr-lit (embed-url-path path)) "\"></script>\n"))

;; wasm and auto sections carry the runtime glue inline: the page
;; depends on nothing beside itself.  Repeated glue across sections
;; is gzip-friendly; each auto section's fallback tag gets a unique
;; id so several sections coexist on one page.
(define (embed-section-wasm bytes wurl)
  (string-append "<script type=\"module\">\n" (conjure-glue!)
                 "\nloadGoeteia(" (embed-js-string-lit
                                     (embed-wasm-ref bytes wurl)) ");\n"
                 "</script>\n"))

;; the two-external-files shape: the fallback is a .js URL the loader
;; imports lazily -- a WasmGC engine never downloads it, and the file
;; caches independently of the page
(define (embed-section-auto-js-url wurl jurl)
  (string-append "<script type=\"module\">\n" (conjure-glue!)
                 "\nloadGoeteiaAuto("
                 (embed-js-string-lit (embed-url-path wurl))
                 ", " (embed-js-string-lit (embed-url-path jurl)) ");\n"
                 "</script>\n"))

(define (embed-section-auto jstext bytes wurl)
  (embed-guard-script! jstext)
  (let ((id (conjure-id!)))
    (string-append "<script type=\"goeteia/js\" id=\"" id "\">\n"
                   jstext "</script>\n"
                   "<script type=\"module\">\n" (conjure-glue!)
                   "\nloadGoeteiaAuto(" (embed-js-string-lit
                                         (embed-wasm-ref bytes wurl))
                   ", '#" id "');\n"
                   "</script>\n")))

;; drop the (%loc ...) markers the text-level driver leaves inside a
;; resolved embed body (locations inside embeds are a constant, so
;; both hosts emit identical bytes)
(define (embed-strip-locs body)
  (cond
   ((null? body) '())
   ((and (pair? (car body)) (eq? (car (car body)) '%loc))
    (embed-strip-locs (cdr body)))
   (else (cons (car body) (embed-strip-locs (cdr body))))))

;; a wasm interned string initializes with array.new_fixed, whose
;; operand count caps at 10000 -- a mount section easily exceeds
;; that, so long results split into chunked literals rejoined once
;; at runtime
(define (embed-string-form s)
  (let ((n (string-length s)))
    (if (<= n 8000)
        s
        (cons 'string-append
              (let chunk ((i 0) (acc '()))
                (if (>= i n)
                    (reverse acc)
                    (let* ((end (if (< (+ i 8000) n) (+ i 8000) n))
                           (part (substring s i end)))
                      (chunk end (cons part acc)))))))))

;; A body's import map is decided HERE, from the body's own text: a
;; body that writes a clause is governed by that clause alone, and a
;; body that writes none inherits the map of the program it is
;; written inside -- it is written in that program's text, and the
;; manual's examples are written that way.  Deciding it in the
;; compiler is what keeps the hosts in step: a body's meaning must
;; not depend on where a driver's marker fell.  The drivers leave the
;; body's clause exactly as it was written and decide nothing.
;;
;; An enclosing map that is itself empty is inherited as empty, which
;; is the same "unjudged" a clause-less top level gets -- inheriting
;; nothing must not be stricter than having nothing.
(define *enclosing-import-specs* '())

(define (body-import-specs body)
  (cond ((not (pair? body)) #f)
        ((and (pair? (car body))
              (eq? (unmark (car (car body))) 'import))
         (cdr (car body)))
        (else (body-import-specs (cdr body)))))

;; Inner embeds materialize during this expansion, so the enclosing
;; map they see has to be THIS body's for the duration, not the
;; program's -- an embed inside an embed is written inside the embed.
(define (embed-body raw)
  (let ((own (body-import-specs raw))
        (saved *enclosing-import-specs*))
    (set! *enclosing-import-specs* (if own own saved))
    (let ((out (map-in-order embed-expand raw)))
      (set! *enclosing-import-specs* saved)
      (if (or own (null? saved))
          out
          (cons (cons 'import saved) out)))))

(define (embed-compile form)
  ;; the text-level driver's import resolution leaves (%loc ...)
  ;; markers anywhere in the block -- including ahead of the mode
  ;; spec -- so strip before destructuring
  (let* ((rest (embed-strip-locs (cdr form)))
         (spec (car rest))
         (mode (unmark (if (pair? spec) (car spec) spec)))
         (opts (if (pair? spec) (cdr spec) '()))
         (wurl (embed-opt opts 'wasm-url #f))
         ;; inner embeds materialize first, then the body compiles
         ;; as its own program over the shared prelude
         (body (embed-body (embed-strip-locs (cdr rest)))))
    (embed-string-form
     (case mode
       ((js) (embed-section-js (conjure-sub-compile body 'js)))
       ((wasm) (embed-section-wasm (conjure-sub-compile body 'wasm) wurl))
       ((auto)
        (let* ((jstext (conjure-sub-compile body 'js))
               (bytes (conjure-sub-compile body 'wasm)))
          (embed-section-auto jstext bytes wurl)))
       (else (errorf 'goeteia "unknown embed mode:" mode))))))

;; the define- family wraps conjure into named definitions, the
;; head's shape picking the wasm's home (like define itself):
;;   (define-js name body...)               ; the plain-JS module inline
;;   (define-wasm name body...)             ; wasm as a data: URI
;;   (define-wasm (name "app.wasm") body...)  ; wasm by URL + the file
;;   (define-wasm-js name body...)            ; wasm + fallback, inline
;;   (define-wasm-js (name "app.wasm") body...)  ; by URL + the file
;;   (define-wasm-js (name "app.wasm" "app.js") body...)
;;                          ; both artifacts external: the fallback is
;;                          ; imported lazily, cached apart from the page
;; A file-writing form expands to (begin (define name section)
;; (with-output-to-file path (lambda () (display bytes)))) -- the
;; generator writes the .wasm when it runs, next to its page output.
(define (conjure-sub-compile body which)
  (let* ((sub-forms (append *embed-prelude* body))
         (sub-locs (append *embed-prelude-locs*
                           (map (lambda (b) "embed") body)))
         ;; the sub-program's target drives %target-case expansion,
         ;; independent of what the host program compiles to
         (saved *target*))
    (set! *target* (if (eq? which 'js) 'js 'wasm))
    ;; the sub-program is prefixed with the same prelude, so it carries
    ;; the same boundary
    (set! *prelude-prefix-n* (length *embed-prelude*))
    (let ((r (if (eq? which 'js)
                 (embed-bytes->string (compile-program-js sub-forms sub-locs))
                 (compile-program-wasm sub-forms sub-locs))))
      (set! *target* saved)
      r)))

(define (conjure-write-form path bytes)
  (list 'with-output-to-file path
        (list 'lambda '()
              (list 'display
                    (embed-string-form (embed-bytes->string bytes))))))

(define (conjure-define form mode)
  (let* ((rest (embed-strip-locs (cdr form)))
         (head (car rest))
         (name (if (pair? head) (car head) head))
         (path (and (pair? head) (cadr head)))
         (file? (and path #t))
         (jspath (and (pair? head) (pair? (cddr head)) (car (cddr head))))
         (body (embed-body (embed-strip-locs (cdr rest)))))
    (when (and jspath (not (eq? mode 'auto)))
      (errorf 'goeteia "a fallback file needs define-wasm-js:" head))
    (case mode
      ((js)
       (let ((jstext (conjure-sub-compile body 'js)))
         (if file?
             (list 'begin
                   (list 'define name
                         (embed-string-form (embed-section-js-url path)))
                   (list 'with-output-to-file path
                         (list 'lambda '()
                               (list 'display
                                     (embed-string-form
                                      (string-append jstext "main();\n"))))))
             (list 'define name
                   (embed-string-form (embed-section-js jstext))))))
      ((wasm)
       (let ((bytes (conjure-sub-compile body 'wasm)))
         (if file?
             (list 'begin
                   (list 'define name
                         (embed-string-form (embed-section-wasm bytes path)))
                   (conjure-write-form path bytes))
             (list 'define name
                   (embed-string-form (embed-section-wasm bytes #f))))))
      ((auto)
       (let* ((jstext (conjure-sub-compile body 'js))
              (bytes (conjure-sub-compile body 'wasm)))
         (cond
          (jspath
           ;; the loader imports this module and calls m.main() itself,
           ;; so the file keeps its export and no self-running call is
           ;; appended -- the opposite of define-js's URL form
           (list 'begin
                 (list 'define name
                       (embed-string-form
                        (embed-section-auto-js-url path jspath)))
                 (conjure-write-form path bytes)
                 (list 'with-output-to-file jspath
                       (list 'lambda '()
                             (list 'display (embed-string-form jstext))))))
          (file?
           (list 'begin
                 (list 'define name
                       (embed-string-form
                        (embed-section-auto jstext bytes path)))
                 (conjure-write-form path bytes)))
          (else
           (list 'define name
                 (embed-string-form
                  (embed-section-auto jstext bytes #f))))))))))

(define $conjure-forms
  '((conjure . #f)
    (define-js . js)
    (define-wasm . wasm)
    (define-wasm-js . auto)))

;; Mount-shaped DATA is data.  quote suppresses materialization
;; outright; under quasiquote it is suspended by nesting depth and
;; resumes inside unquote, so `(div ,(conjure ...)) still mounts
;; while `(conjure ...) stays a list.
(define (embed-expand form) (embed-expand* form 0))
;; Which arm of embed-expand* a pair takes: literal (quote), quasi
;; (quasiquote), unquoted (unquote or unquote-splicing), mount, or #f
;; for the generic arm.
;; The dispatch and the list walk both ask this, so a tail is read as a
;; form exactly when embed-expand* would read it as one.
(define ($embed-arm form qq)
  (let ((h (and (symbol? (car form)) (unmark (car form))))
        (single? (and (pair? (cdr form)) (null? (cddr form)))))
    (cond
     ((not h) #f)
     ((eq? h 'quote) 'literal)
     ((and (eq? h 'quasiquote) single?) 'quasi)
     ((and (memq h '(unquote unquote-splicing)) single? (> qq 0)) 'unquoted)
     ((and (= qq 0) (assq h $conjure-forms)) 'mount)
     (else #f))))
(define (embed-expand* form qq)
  (if (not (pair? form))
      form
      (case ($embed-arm form qq)
        ((literal) form)
        ((quasi)
         (list (car form) (embed-expand* (cadr form) (+ qq 1))))
        ((unquoted)
         (list (car form) (embed-expand* (cadr form) (- qq 1))))
        ((mount)
         (let ((e (assq (unmark (car form)) $conjure-forms)))
           (if (cdr e)
               (conjure-define form (cdr e))
               (embed-compile form))))
        ;; Along the cdr by iteration, recurring only into the cars: a
        ;; form is as long as its longest list, and one recursion per
        ;; element overflowed the self-hosted compiler's stack at
        ;; 20,000.  A tail that $embed-arm puts in a special arm is
        ;; handed back to embed-expand* whole, because the recursion
        ;; read such a tail as a form; any other tail took this arm, so
        ;; walking it here is the same answer.  The cars are expanded
        ;; first to last.
        (else
         (let loop ((f form) (acc '()))
           (let ((acc (cons (embed-expand* (car f) qq) acc))
                 (d (cdr f)))
             (if (and (pair? d) (not ($embed-arm d qq)))
                 (loop d acc)
                 (append-reverse acc (embed-expand* d qq)))))))))

(define (compile-program forms locs)
  ;; split at the drivers' (%prelude-end) marker, materialize the
  ;; user code's mount points, then hand the whole stream to the
  ;; selected backend
  (set! *conjure-glue* #f)
  (set! *conjure-n* 0)
  (let split ((fs forms) (ls locs) (pf '()) (pl '()))
    (cond
     ((and (pair? fs) (pair? (car fs))
           (eq? (car (car fs)) '%conjure-rt))
      ;; the glue is inlined into a script element, so it is held to
      ;; the same rule as a section's own text
      (embed-guard-script! (cadr (car fs)))
      (set! *conjure-glue* (cadr (car fs)))
      (split (cdr fs) (cdr ls) pf pl))
     ((null? fs)
      ;; no marker (an old stream): no embed support, compile as-is
      (set! *embed-prelude* '())
      (set! *embed-prelude-locs* '())
      (set! *prelude-prefix-n* 0)
      (if (eq? *target* 'js)
          (compile-program-js forms locs)
          (compile-program-wasm forms locs)))
     ((and (pair? (car fs)) (eq? (car (car fs)) '%prelude-end))
      (set! *embed-prelude* (reverse pf))
      (set! *embed-prelude-locs* (reverse pl))
      ;; where the prefix ends in the list the backends are about to
      ;; receive -- the only point at which that is known exactly
      (set! *prelude-prefix-n* (length pf))
      (let* ((user (begin
                     ;; the program's own clause, for any clause-less
                     ;; body written inside it
                     (set! *enclosing-import-specs*
                           (or (body-import-specs (cdr fs)) '()))
                     (map-in-order embed-expand (cdr fs))))
             (all-forms (append (reverse pf) user))
             (all-locs (append (reverse pl) (cdr ls))))
        (if (eq? *target* 'js)
            (compile-program-js all-forms all-locs)
            (compile-program-wasm all-forms all-locs))))
     (else (split (cdr fs) (cdr ls)
                  (cons (car fs) pf) (cons (car ls) pl))))))

;; ---- calls and procedures past the function-type limit -------------
;;
;; A WebAssembly function type takes at most 1000 parameters, and every
;; typed entry here takes one more than the arguments it carries (the
;; closure) or exactly as many (a top-level function).  So a procedure
;; of at most 999 fixed parameters, and a call of at most 999 arguments,
;; is TYPED: compiled as it always was.  Past that the arguments travel
;; as one list into the generic entry, as they do for apply and for a
;; variadic procedure.  This predicate is the only place the limit is
;; written; every site that chooses between the two asks it.
(define (typed-arity? n) (< n 1000))

;; Top-level definitions lowered because their fixed parameters do not
;; fit a function type: (index written-fixed-count has-rest), filled in
;; when the function table is numbered, read by compile-direct.
(define *lowered* '())

;; (define (f a0 ... aN-1 [. r]) body ...) with N untyped becomes
;;   (define (f . args) (apply (lambda (a0 ... aN-1 [. r]) body ...) args))
;; an ordinary variadic definition applying a lambda that compile-lambda
;; lifts generic-only.  It runs after prepare-program, so macro
;; collection, the import rules, the duplicate check, the export list
;; and the name section all saw the definition as written, and the name
;; is kept.  Such a procedure has no positional signature, so exporting
;; it is refused here, by name.  Answers the new form list and the
;; (name written-fixed-count has-rest) records.
(define (lower-wide-definitions forms export-names)
  (let loop ((fs forms) (acc '()) (recs '()))
    (if (null? fs)
        (cons (reverse acc) recs)
        (let ((f (car fs)))
          (if (and (fn-define? f)
                   (not (typed-arity? (length (formals-fixed (cdadr f))))))
              (let* ((name (car (cadr f)))
                     (formals (cdadr f))
                     (n (length (formals-fixed formals)))
                     (args (gensym "args"))
                     (inner (cons 'lambda (cons formals (cddr f))))
                     (new (list (car f) (cons name args)
                                (list 'apply inner args)))
                     (loc (form-loc f)))
                (when (memq name export-names)
                  (errorf 'goeteia
                          (string-append "an exported procedure takes at most"
                                         " 999 fixed parameters:")
                          name n))
                (when loc (hashtable-set! *form-locs* new loc))
                (loop (cdr fs) (cons new acc)
                      (cons (list name n (and (formals-rest formals) #t))
                            recs)))
              (loop (cdr fs) (cons f acc) recs))))))

(define (compile-program-wasm forms locs)
  (let* ((prep (prepare-program forms locs))
         (export-names (car prep))
         (lowered (lower-wide-definitions (cadr prep) export-names))
         (forms (car lowered))
         (fn-defs (if (null? (cdr lowered))
                      (caddr prep)
                      (filter fn-define? forms)))
         (var-defs (cadddr prep))
         (main-steps (cadr (cdddr prep))))
    (set! *fns* '())
    (set! *vars* '())
    (set! *plain-ty* '())
    (set! *clos-ty* '())
    (set! *rec-ty* '())
    (set! *rec-chain* '())
    (set! *lifted* '())
    (set! *wrappers* '())
    (set! *adapters* '())
    (set! *interned* '())
    ;; function index space: imports, top-level functions, main, lifted
    (set! *next-fn* (+ N-IMPORTS (length fn-defs) 1))
    (set! *reg-fn* (alloc-fn!))
    (set! *lowered* '())
    (let number ((ds fn-defs) (i N-IMPORTS))
      (unless (null? ds)
        (let ((formals (cdadr (car ds)))
              (low (assq (car (cadr (car ds))) (cdr lowered))))
          (set! *fns* (cons (list (car (cadr (car ds)))
                                  i
                                  (length (formals-fixed formals))
                                  (and (formals-rest formals) #t))
                            *fns*))
          (when low
            (set! *lowered* (cons (cons i (cdr low)) *lowered*))))
        (number (cdr ds) (+ i 1))))
    (let number ((ds var-defs) (g G-FIRST-VAR))
      (unless (null? ds)
        (set! *vars* (cons (cons (cadr (car ds)) g) *vars*))
        (number (cdr ds) (+ g 1))))
    (set! *next-global* (+ G-FIRST-VAR (length var-defs)))
    ;; the literal globals come first among the constants; see
    ;; allocate-literal-globals!
    (allocate-literal-globals! (live-literals forms))
    ;; which top-level functions take f64 parameters
    (if (> *opt-level* 0)
        (compute-fn-specs! fn-defs main-steps)
        (set! *fn-specs* '()))
    ;; type table
    (let* ((plain-arities (sort-by self-id (fold-left
                                   (lambda (acc d)
                                     (let ((a (length (formals-names (cdadr d)))))
                                       (if (memv a acc) acc (cons a acc))))
                                   '(0)
                                   fn-defs)))
           ;; per FORM: handing the whole top-level LIST to scan-arities
           ;; makes it read that list, and every tail of it, as an
           ;; application, so the arity of each tail (hundreds of them)
           ;; got a closure type pair of its own.
           ;;
           ;; Scanning the source finds the closures the source
           ;; WRITES.  The set is seeded with the primitive arities
           ;; because the compiler also SYNTHESIZES closures: a
           ;; primitive named in value position becomes an eta wrapper
           ;; of that primitive's own arity (compile-prim-value), and
           ;; nothing in the program need be a call of that arity for
           ;; it to be emitted -- `(apply car '((1)))' in a file with
           ;; no other one-argument call is the whole reproduction.
           ;; The over-broad old scan was hiding this by handing out
           ;; types for every arity it mistook a list tail for.
           ;; Variadic wrappers (prim-nary) use TY-CLOSV and need
           ;; nothing here.
           (clos-arities (sort-by self-id
                                  (fold-left (lambda (acc f) (scan-arities f acc))
                                             (fold-left (lambda (acc e)
                                                          (if (memv (cdr e) acc)
                                                              acc
                                                              (cons (cdr e) acc)))
                                                        '()
                                                        prim-arity)
                                             forms)))
           (rec-fields (begin
                         (set! *rec-chain* (record-chain-totals forms))
                         (sort-by self-id
                                  (fold-left (lambda (acc n)
                                               (if (memv n acc) acc (cons n acc)))
                                             ;; 0 is the base, declared
                                             ;; with the fixed types
                                             (filter (lambda (n) (> n 0))
                                                     (scan-recs forms '()))
                                             *rec-chain*))))
           (next (let number ((as plain-arities) (i TY-FIRST-FREE))
                   (if (null? as)
                       i
                       (begin
                         (set! *plain-ty* (cons (cons (car as) i) *plain-ty*))
                         (number (cdr as) (+ i 1)))))))
      (let number ((as clos-arities) (i next))
        (unless (null? as)
          (set! *clos-ty* (cons (cons (car as) (cons i (+ i 1))) *clos-ty*))
          (number (cdr as) (+ i 2))))
      (let number ((ns rec-fields)
                   (i (+ next (* 2 (length clos-arities)))))
        (unless (null? ns)
          (set! *rec-ty* (cons (cons (car ns) i) *rec-ty*))
          (number (cdr ns) (+ i 1))))
      ;; a specialized wasm type per function with an f64 parameter,
      ;; appended after the record types so no existing index shifts
      (set! *fn-spec-ty* '())
      (let number ((ss (reverse *fn-specs*))
                   (i (+ next (* 2 (length clos-arities))
                         (length rec-fields))))
        (unless (null? ss)
          (set! *fn-spec-ty*
                (cons (cons (car (car ss)) i) *fn-spec-ty*))
          (number (cdr ss) (+ i 1))))
      (let* ((fn-entries (map-in-order
                          (lambda (d)
                            ;; loc plus the function's name: library
                            ;; forms splice, so their defines share
                            ;; the library's line -- the name narrows
                            ($with-loc
                             (let ((l (form-loc d)))
                               (and l (string-append
                                       l " (" (symbol->string
                                               (unmark (def-name d))) ")")))
                             (lambda () (compile-toplevel-fn d))))
                          fn-defs))
             (main-entry
              (let ((cell (list 0)))
                (set! *f64-slots* '())
                (let* ((code (compile-body
                              (if (null? main-steps) '((begin)) main-steps)
                              '() cell #t))
                       (f64s *f64-slots*))
                  (set! *f64-slots* '())
                  (list (cdr (assv 0 *plain-ty*))
                        0
                        (cons (car cell) (cons f64s code))))))
             (reg-entry
              ;; the interned-symbol list, now that interning is done
              (record-fn!
               *reg-fn*
               (list (cdr (assv 0 *plain-ty*)) 0 0 '()
                     (fold-left (lambda (acc e)
                                  (if (eq? (caar e) 'sym)
                                      (list (global-get (cdr e)) acc
                                            (struct-new TY-PAIR))
                                      acc))
                                (global-get G-NULL)
                                *interned*))))
             (lifted (sort-by car *lifted*))
             (entries (append
                       (map (lambda (e)
                              (list (car e) (cadr e)
                                    (car (caddr e))       ; extra
                                    (cadr (caddr e))      ; f64 slots
                                    (cddr (caddr e))))    ; code
                            fn-entries)
                       (list (list (car main-entry) (cadr main-entry)
                                   (car (caddr main-entry))
                                   (cadr (caddr main-entry))
                                   (cddr (caddr main-entry))))
                       (map cdr lifted)))
             (declared (map car lifted)))
        (emit-module plain-arities clos-arities rec-fields
                     (length var-defs)
                     entries declared (+ N-IMPORTS (length fn-defs))
                     export-names)))))

(define (emit-module plain-arities clos-arities rec-fields n-vars entries declared main-idx export-names)
  (flatten
   (list
    #x00 #x61 #x73 #x6D  #x01 #x00 #x00 #x00
    ;; type section
    (section 1 (counted
                (append
                 (list
                  ;; $pair
                  (list #x5F (counted (list (list T-EQREF #x01)
                                            (list T-EQREF #x01))))
                  ;; $singleton
                  (list #x5F (counted (list (list T-I32 #x00))))
                  ;; $string
                  (list #x5E T-I8 #x01)
                  ;; $symbol
                  (list #x5F (counted (list (list #x64 (sleb TY-STRING) #x00))))
                  ;; rec { $fnG : (func (ref $closbase) eqref -> eqref)
                  ;;       $closbase : open (struct funcref (ref $fnG)) }
                  (list #x4E (uleb 2)
                        (list #x60
                              (counted (list (list #x64 (sleb TY-CLOSBASE))
                                             T-EQREF))
                              (counted (list T-EQREF)))
                        (list #x50 #x00
                              #x5F (counted
                                    (list (list T-FUNCREF #x00)
                                          (list #x64 (sleb TY-FNG) #x00)))))
                  ;; $closV: variadic closures, base plus environment
                  (list #x4F (counted (list (uleb TY-CLOSBASE)))
                        #x5F (counted
                              (list (list T-FUNCREF #x00)
                                    (list #x64 (sleb TY-FNG) #x00)
                                    (list T-EQREF #x00))))
                  ;; $iofn
                  (list #x60 (counted (list T-I32)) (counted '()))
                  ;; $ioin
                  (list #x60 (counted '()) (counted (list T-I32)))
                  ;; $ktag: the escape-continuation exception tag
                  (list #x60 (counted (list T-EQREF)) (counted '()))
                  ;; $vector
                  (list #x5E T-EQREF #x01)
                  ;; $bytevector: a mutable-field wrapper, structurally
                  ;; distinct from $symbol (whose field is immutable)
                  (list #x5F (counted (list (list #x64 (sleb TY-STRING) #x01))))
                  ;; $recbase: open supertype of all record types
                  (list #x50 #x00
                        #x5F (counted (list (list T-EQREF #x00))))
                  ;; $flonum
                  (list #x5F (counted (list (list #x7C #x00))))
                  ;; $bignum: sign flag and a vector of 14-bit limbs
                  (list #x5F (counted
                              (list (list T-I32 #x00)
                                    (list #x64 (sleb TY-VECTOR) #x00))))
                  ;; $ratio and $complex: structurally identical
                  ;; shapes canonicalize to one type, so the complex
                  ;; imaginary slot is mutable purely to tell them apart
                  (list #x5F (counted (list (list T-EQREF #x00)
                                            (list T-EQREF #x00))))
                  (list #x5F (counted (list (list T-EQREF #x00)
                                            (list T-EQREF #x01))))
                  ;; io types for file ports
                  (list #x60 (counted (list T-I32)) (counted (list T-I32)))
                  (list #x60 (counted (list T-I32 T-I32)) (counted '()))
                  ;; the JS bridge
                  (list #x5F (counted (list (list #x6F #x00)))) ; $jsref
                  (list #x60 (counted '()) (counted '(#x6F)))
                  (list #x60 (counted '(#x6F)) (counted '(#x6F)))
                  (list #x60 (counted '(#x6F #x6F)) (counted '(#x6F)))
                  (list #x60 (counted '(#x6F #x6F)) (counted '()))
                  (list #x60 (counted '(#x6F)) (counted '()))
                  (list #x60 (counted '(#x7C)) (counted '(#x6F)))
                  (list #x60 (counted '(#x6F)) (counted '(#x7C)))
                  (list #x60 (counted '(#x6F)) (counted (list T-I32)))
                  (list #x60 (counted '(#x6F #x6F)) (counted (list T-I32)))
                  (list #x60 (counted (list T-EQREF)) (counted '(#x6F)))
                  (list #x60 (counted (list T-I32)) (counted '(#x6F))))
                 ;; plain function types
                 (map (lambda (a)
                        (list #x60
                              (counted (repeat-n a T-EQREF))
                              (counted (list T-EQREF))))
                      plain-arities)
                 ;; per-arity closure rec groups, each closN <: closbase
                 (map (lambda (a)
                        (let ((tys (clos-ty a)))
                          (list #x4E (uleb 2)
                                (list #x60
                                      (counted
                                       (cons (list #x64 (sleb (cdr tys)))
                                             (repeat-n a T-EQREF)))
                                      (counted (list T-EQREF)))
                                (list #x4F (counted (list (uleb TY-CLOSBASE)))
                                      #x5F
                                      (counted
                                       (list (list #x64 (sleb (car tys)) #x00)
                                             (list #x64 (sleb TY-FNG) #x00)
                                             (list T-EQREF #x00)))))))
                      clos-arities)
                 ;; per-field-count record types: rtd slot + n fields.  A
                 ;; count outside the chain is `sub final' of the base; a
                 ;; count in it is a subtype of the count before it, so an
                 ;; ancestor's accessor casts a descendant's instance, and
                 ;; only the largest is final.
                 (map (lambda (n)
                        (let ((above (memv n *rec-chain*))
                              (below (let find ((c *rec-chain*) (prev #f))
                                       (cond
                                        ((null? c) #f)
                                        ((= (car c) n) prev)
                                        (else (find (cdr c) (car c)))))))
                          (list (if (and above (pair? (cdr above))) #x50 #x4F)
                                (counted (list (uleb (if below
                                                         (rec-ty below)
                                                         TY-RECBASE))))
                                #x5F
                                (counted
                                 (cons (list T-EQREF #x00)
                                       (repeat-n n (list T-EQREF #x01)))))))
                      rec-fields)
                 ;; specialized function types: f64 where a parameter
                 ;; qualified, eqref otherwise; result stays eqref
                 (map (lambda (s)
                        (list #x60
                              (counted
                               (map (lambda (f64?)
                                      (if f64? T-F64 T-EQREF))
                                    (cdr s)))
                              (counted (list T-EQREF))))
                      (reverse *fn-specs*)))))
    ;; import section
    (section 2 (counted
                (list (list (name-bytes "io") (name-bytes "write_byte")
                            #x00 (uleb TY-IOFN))
                      (list (name-bytes "io") (name-bytes "read_byte")
                            #x00 (uleb TY-IOIN))
                      (list (name-bytes "io") (name-bytes "path_byte")
                            #x00 (uleb TY-IOFN))
                      (list (name-bytes "io") (name-bytes "open_read")
                            #x00 (uleb TY-IOIN))
                      (list (name-bytes "io") (name-bytes "open_write")
                            #x00 (uleb TY-IOIN))
                      (list (name-bytes "io") (name-bytes "fread")
                            #x00 (uleb TY-IOIN1))
                      (list (name-bytes "io") (name-bytes "fwrite")
                            #x00 (uleb TY-IOOUT2))
                      (list (name-bytes "io") (name-bytes "fclose")
                            #x00 (uleb TY-IOFN))
                      (list (name-bytes "js") (name-bytes "arg_byte")
                            #x00 (uleb TY-IOFN))
                      (list (name-bytes "js") (name-bytes "global")
                            #x00 (uleb TY-JEXT0))
                      (list (name-bytes "js") (name-bytes "get")
                            #x00 (uleb TY-JEXT1))
                      (list (name-bytes "js") (name-bytes "set")
                            #x00 (uleb TY-JSET2))
                      (list (name-bytes "js") (name-bytes "push")
                            #x00 (uleb TY-JPUSH))
                      (list (name-bytes "js") (name-bytes "call")
                            #x00 (uleb TY-JEXT2))
                      (list (name-bytes "js") (name-bytes "new")
                            #x00 (uleb TY-JEXT1))
                      (list (name-bytes "js") (name-bytes "string")
                            #x00 (uleb TY-JEXT0))
                      (list (name-bytes "js") (name-bytes "str_len")
                            #x00 (uleb TY-JI32))
                      (list (name-bytes "js") (name-bytes "str_byte")
                            #x00 (uleb TY-IOIN1))
                      (list (name-bytes "js") (name-bytes "number")
                            #x00 (uleb TY-JNUM))
                      (list (name-bytes "js") (name-bytes "to_number")
                            #x00 (uleb TY-JTONUM))
                      (list (name-bytes "js") (name-bytes "eq")
                            #x00 (uleb TY-JEQ))
                      (list (name-bytes "js") (name-bytes "bool")
                            #x00 (uleb TY-JI32))
                      (list (name-bytes "js") (name-bytes "undefined")
                            #x00 (uleb TY-JEXT0))
                      (list (name-bytes "js") (name-bytes "fn")
                            #x00 (uleb TY-JFN))
                      (list (name-bytes "js") (name-bytes "cb_argc")
                            #x00 (uleb TY-IOIN))
                      (list (name-bytes "js") (name-bytes "cb_arg")
                            #x00 (uleb TY-JARG))
                      (list (name-bytes "js") (name-bytes "cb_ret")
                            #x00 (uleb TY-JPUSH))
                      (list (name-bytes "js") (name-bytes "await")
                            #x00 (uleb TY-JEXT1)))))
    ;; function section
    (section 3 (counted (map (lambda (e) (uleb (car e))) entries)))
    ;; memory section: one unbounded memory, the staging buffer for
    ;; bulk numeric transfer (%mem-*); exported below as "memory"
    (section 5 (counted (list (list #x00 (uleb 1)))))
    ;; tag section: the escape-continuation tag
    (section 13 (counted (list (list #x00 (uleb TY-KTAG)))))
    ;; global section: singletons, variables, interned constants and
    ;; the compound literals
    (section 6 (counted
                (append
                 (map (lambda (tag)
                        (list #x64 (sleb TY-SINGLETON) #x00
                              (i32const tag)
                              (struct-new TY-SINGLETON)
                              #x0B))
                      '(0 1 2 3 4))
                 (map (lambda (_)
                        (list T-EQREF #x01
                              #xD0 T-EQREF ; ref.null eq
                              #x0B))
                      (nums-below n-vars))
                 (constant-globals))))
    ;; export section
    (section 7 (counted
                (append
                 (list (export-entry "main" #x00 main-idx)
                       (export-entry "memory" #x02 0)
                       (export-entry "false" #x03 G-FALSE)
                       (export-entry "true" #x03 G-TRUE)
                       (export-entry "null" #x03 G-NULL)
                       (export-entry "void" #x03 G-VOID))
                 (map (lambda (n)
                        (let ((f (assq n *fns*)))
                          (unless f
                            (errorf 'goeteia "exported name is not a function:" n))
                          (export-entry (symbol->string n) #x00 (cadr f))))
                      export-names))))
    ;; element section: functions referenced by ref.func
    (if (null? declared)
        '()
        (section 9 (counted
                    (list (list #x03 #x00
                                (counted (map uleb declared)))))))
    ;; code section
    (section 10 (counted
                 (map (lambda (e)
                        (fn-code-entry (cadr e) (caddr e) (cadddr e)
                                       (list-ref e 4)))
                      entries)))
    ;; name section (custom): top-level function names + main, so
    ;; stack traces and profilers read Scheme, not wasm-function[n]
    ;;
    ;; The name is the ORIGIN of the identifier, not the identifier
    ;; itself.  A definition a macro introduced is keyed here by the
    ;; symbol rename-introduced minted, and what that symbol PRINTS as
    ;; is the host's business: Chez shows the bare prefix, this tree's
    ;; own gensym appends a global counter.  Emitting it therefore made
    ;; the two hosts disagree byte for byte on the same program, and
    ;; the counter moved with any unrelated edit that allocated a
    ;; gensym earlier -- a debug name nobody could rely on.  The origin
    ;; is the symbol the programmer wrote, identical on both hosts and
    ;; stable across edits.  Two expansions of one macro then share a
    ;; name, which costs nothing: the index sits beside it and is what
    ;; identifies the function.
    (section 0
             (list (name-bytes "name")
                   1                    ; the function-names subsection
                   (sized (counted
                           (append
                            (map (lambda (f)
                                   (list (uleb (cadr f))
                                         (name-bytes
                                          (symbol->string
                                           (unmark (car f))))))
                                 (sort-by cadr *fns*))
                            (list (list (uleb main-idx)
                                        (name-bytes "main")))))))))))

(define (emit-interned entry)
  ;; ((kind . datum) . global-idx) -> immutable global
  (if (eq? (caar entry) 'fn)
      (emit-fn-global (cdar entry))
      (emit-text-global entry)))

;; The one closure object for a top-level function used as a value.
;; It is built here, in the global's initializer, so that every
;; reference to the name is a `global.get' of the same object -- see
;; compile-fn-value for why that is the semantics and not a saving.
(define (emit-fn-global name)
  (let* ((w (assq name *wrappers*))
         (widx (cadr w))
         (gidx (caddr w))
         (nfixed (cadddr w))
         (variadic? (list-ref w 4))
         (ty (if variadic? TY-CLOSV (cdr (clos-ty nfixed)))))
    (list #x64 (sleb ty) #x00
          (make-closure-code widx gidx nfixed variadic?)
          #x0B)))

(define (emit-text-global entry)
  (let* ((kind (caar entry))
         (datum (cdar entry))
         (str (if (eq? kind 'sym) (symbol->string datum) datum))
         (bytes (map (lambda (c) (char->integer c)) (string->list str)))
         (build-string
          (list (map i32const bytes)
                (gc-op #x08 (uleb TY-STRING) (uleb (length bytes))))))
    (if (eq? kind 'sym)
        (list #x64 (sleb TY-SYMBOL) #x00
              build-string (struct-new TY-SYMBOL) #x0B)
        (list #x64 (sleb TY-STRING) #x00
              build-string #x0B))))

(define (name-bytes s)
  (let ((chars (string->list s)))
    (list (uleb (length chars)) (map (lambda (c) (char->integer c)) chars))))

(define (export-entry name kind idx)
  (list (name-bytes name) kind (uleb idx)))
