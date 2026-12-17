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

;; Express GLSL in Scheme: render a shader form list to GLSL source.
;;
;; The (web css) of shaders -- a pure function from s-expressions to a
;; GLSL string, so shaders compose with Scheme's own abstraction
;; (append, map, helper functions) and verify headlessly.
;;
;;   (glsl->string
;;     '((attribute vec2 p)
;;       (uniform float u_time)
;;       (define (main) void
;;         (local float w (+ (* p.x (fl 0 50)) u_time))
;;         (set! gl_Position (vec4 p (fl 0) (fl 1)))
;;         (set! gl_PointSize (fl 2)))))
;;
;; Top-level forms:
;;   (attribute T name) (uniform T name) (varying T name)
;;   (array T N)           -- in place of T in those three and in a
;;                            uniform-block member: "T name[N];".  N is
;;                            an exact positive integer, or a symbol,
;;                            which is a name and is written as it
;;                            stands, so a const declared first can
;;                            size an array, as GLSL allows:
;;                            (const int N 4) (uniform (array vec4 N) u)
;;                            -> "const int N = 4; uniform vec4 u[N];"
;;                            That the name is an integral const is
;;                            GLSL's compiler's to judge, as for every
;;                            other name in the forms
;;   (precision P T)
;;   (out loc T name)      -- a fragment output at an explicit
;;                            location, an exact non-negative integer;
;;                            ESSL 3.00 only (MRT), and it
;;                            replaces gl_FragColor in that shader
;;   (const T name expr)   -> "const T name = expr;"
;;   (define (name param ...) RET stmt ...)
;;                         -- a param is (T arg), or (Q T arg) with
;;                            Q one of in out inout
;; Statements:
;;   (local T name expr)   -> "T name = expr;"
;;   (set! lhs expr)       -> "lhs = expr;"
;;   (return expr) (return)
;;   (if c stmt ...)       / (if-else c (stmt ...) (stmt ...))
;;   (for (T name init cond step) stmt ...)
;;                         -> "for (T name = init; cond; name += k)"
;;                            (step (+ name k) / (- name k) becomes
;;                            += / -= as ESSL 1.00 loops require)
;;   (discard)
;;   (break) (continue)    -- only inside a (for ...) of the same
;;                            function, as GLSL requires, and only
;;                            as statements
;;   (call f arg ...)      -> "f(arg, ...);" -- a function called for
;;                            its effect: a void function, or one
;;                            whose out or inout arguments are the
;;                            point
;; Expressions:
;;   symbols pass through verbatim (p, gl_Position, v.xy);
;;   exact integers as themselves; (fl W F [width]) is a float literal
;;   -- (fl 2)="2.0", (fl 0 5)="0.5", (fl 1 2345)="1.2345".  `width` is
;;   a MINIMUM, left-padded with zeros, and defaults to F's own digit
;;   count; give it when you want a leading zero Scheme would drop:
;;   (fl 0 5 2)="0.05", (fl 0 2037 5)="0.02037".  No Scheme flonums, so
;;   no printer noise;
;;   (+ - * /) are infix, (- x) negates; (< > <= >= ==) compare;
;;   (?: c a b) is the conditional EXPRESSION "c ? a : b" -- (if ...)
;;   above is a statement, and some choices have to be made inside an
;;   expression (a sign that must not be sign(), whose zero case is
;;   wrong);
;;   anything else (vec4 sin dot mix ...) is a call.
;;
;; Every position that introduces a name is checked against the GLSL
;; ES reserved words (glsl-check runs it alone), so an identifier the
;; driver would reject is an error here instead of a shader that
;; silently fails to compile and draws nothing.  The same check refuses
;; a loop exit outside a for, a loop exit with operands or in an
;; expression, a call with no function name, and a parameter qualifier
;; other than in, out and inout -- all of them shaders the driver would
;; refuse, said here at the form instead.
;;
(library (gfx glsl)
  (export glsl->string glsl-attributes glsl-uniforms glsl-varyings
          glsl-uniform-blocks glsl-check
          glsl300-vs->string glsl300-fs->string
          fl-literal->string)          ; (gfx wgsl) renders (fl ...) with it
  (import (rnrs) (web frac))

  (define (join parts sep)
    (cond
     ((null? parts) "")
     ((null? (cdr parts)) (car parts))
     (else (string-append (car parts) sep (join (cdr parts) sep)))))

  ;; the fraction digits come from (web frac) -- the same rule (web css)
  ;; renders a unit with.  This file had its own copy, and the two
  ;; drifted: this one took a width, css always padded to two, so (fl 3 4)
  ;; and (em 3 4) meant different numbers in the two languages.

  ;; ONE renderer for (fl W F [width]), and both backends call it.
  ;; There used to be a second copy in (gfx wgsl), which ignored the
  ;; width argument entirely: `(fl 0 2037 5)` rendered 0.02037 through
  ;; GLSL and 0.2037 through WGSL -- the same shader source, a factor
  ;; of ten apart, on two devices.  Two implementations of one notation
  ;; is the thing that made that possible, so there is now one.
  ;;
  ;; The width is a MINIMUM, padded on the left with zeros, and it
  ;; defaults to however many digits F itself has.  So (fl 0 5) is 0.5
  ;; and (fl 0 05) cannot be written -- Scheme has already dropped that
  ;; leading zero before this code sees it -- which is what the third
  ;; argument is for: (fl 0 5 2) is 0.05.
  ;;
  ;; It used to default to 2, and that rule was wrong in exactly one
  ;; shape: a single-digit fraction.  (fl 0 5) meaning 0.05 reads
  ;; backwards to everyone who has not memorised the rule, and the
  ;; evidence that it read backwards is that three documents carried a
  ;; warning about it.  A notation that needs to be warned about in
  ;; three places is arguing with itself.
  ;; (web frac) hands back the digits and stops there, because the two
  ;; consumers disagree about what no digits means: CSS drops the point
  ;; and writes 1em, GLSL cannot -- "1." is not a float literal there --
  ;; so it writes the zero back.  That disagreement is the reason the
  ;; helper does not decide it.
  (define (fl-literal->string e)
    (let ((digits
           (if (null? (cddr e)) ""
               (frac-digits (caddr e)
                            (if (pair? (cdddr e))
                                (cadddr e)
                                (string-length
                                 (number->string (caddr e))))))))
      (string-append (number->string (cadr e)) "."
                     (if (string=? digits "") "0" digits))))

  ;; a comparison's text without the outer parentheses -- one
  ;; implementation, wrapped by the comparison case and used bare by
  ;; the conditional expression
  (define ($glsl-infix e)
    (string-append (expr->glsl (cadr e)) " " (symbol->string (car e))
                   " " (expr->glsl (caddr e))))

  (define (expr->glsl e)
    (cond
     ((symbol? e) (symbol->string e))
     ((and (integer? e) (exact? e)) (number->string e))
     ((string? e) e)
     ((pair? e)
      (let ((h (car e)))
        (cond
         ;; float literal -- see fl-literal->string
         ((eq? h 'fl) (fl-literal->string e))
         ;; Unary minus.  A separator goes in only when the operand's
         ;; text already starts with a minus, because "--" is the
         ;; decrement operator rather than two negations: (- (fl -1 0))
         ;; emitted "(--1.0)", which is not valid GLSL and which
         ;; nothing downstream reads -- the page verifier's GL is a
         ;; stub whose compileShader does nothing.  The separator is
         ;; conditional and not unconditional so that every ordinary
         ;; negation in the tree keeps emitting the bytes it always
         ;; did; widening it would rewrite them all for two cases.
         ((and (eq? h '-) (null? (cddr e)))
          (let ((operand (expr->glsl (cadr e))))
            (string-append "(-"
                           (if (and (> (string-length operand) 0)
                                    (char=? (string-ref operand 0) #\-))
                               " "
                               "")
                           operand ")")))
         ;; array indexing: (at u_joints i) -> u_joints[i]
         ((eq? h 'at)
          (string-append (expr->glsl (cadr e)) "["
                         (expr->glsl (caddr e)) "]"))
         ;; infix operators, left-folded, parenthesized
         ((memq h '(+ - * /))
          (string-append "(" (join (map expr->glsl (cdr e))
                                   (string-append " " (symbol->string h) " "))
                         ")"))
         ((memq h '(< > <= >= ==))
          (string-append "(" ($glsl-infix e) ")"))
         ;; the conditional expression.  Its condition prints WITHOUT
         ;; the parentheses a bare comparison gets, because "a < b ?
         ;; x : y" is how the ternary reads and "(a < b) ? x : y"
         ;; is the same thing said twice.
         ((eq? h '?:)
          (string-append "("
                         (let ((c (cadr e)))
                           (if (and (pair? c)
                                    (memq (car c) '(< > <= >= ==)))
                               ($glsl-infix c)
                               (expr->glsl c)))
                         " ? " (expr->glsl (caddr e))
                         " : " (expr->glsl (cadddr e)) ")"))
         ;; a call: vec4(...), sin(...), dot(...), user functions
         (else ($glsl-call h (cdr e))))))
     (else (error 'glsl "bad expression" e))))

  ;; f(arg, ...): a call expression, and with "; " after it, the call
  ;; statement -- one spelling for both
  (define ($glsl-call f args)
    (string-append (symbol->string f) "("
                   (join (map expr->glsl args) ", ") ")"))

  (define (stmt->glsl s)
    (let ((h (car s)))
      (case h
        ((local)
         (string-append (symbol->string (cadr s)) " "
                        (symbol->string (caddr s)) " = "
                        (expr->glsl (cadddr s)) "; "))
        ((set!)
         (string-append (expr->glsl (cadr s)) " = "
                        (expr->glsl (caddr s)) "; "))
        ((return)
         (if (null? (cdr s)) "return; "
             (string-append "return " (expr->glsl (cadr s)) "; ")))
        ((discard) "discard; ")
        ((break) "break; ")
        ((continue) "continue; ")
        ;; (call f arg ...): spelt out, not read off any head the
        ;; statements do not know, so a misspelt keyword is still a bad
        ;; statement rather than a call to a function of that name
        ((call) (string-append ($glsl-call (cadr s) (cddr s)) "; "))
        ((if)
         (string-append "if (" (expr->glsl (cadr s)) ") { "
                        (apply string-append (map stmt->glsl (cddr s)))
                        "} "))
        ((if-else)
         (string-append "if (" (expr->glsl (cadr s)) ") { "
                        (apply string-append (map stmt->glsl (caddr s)))
                        "} else { "
                        (apply string-append (map stmt->glsl (cadddr s)))
                        "} "))
        ((for)
         ;; (for (T name init cond step) stmt ...) -- step is an
         ;; expression assigned back to name each iteration.  ESSL
         ;; 1.00 (Appendix A) only allows the loop index to advance
         ;; by ++/--/+=/-=, so (+ name e) and (- name e) render as
         ;; compound assignment; anything else is on the caller.
         (let* ((h (cadr s))
                (ty (car h)) (name (cadr h)) (init (caddr h))
                (c (cadddr h)) (step (list-ref h 4)))
           (string-append "for (" (symbol->string ty) " "
                          (symbol->string name) " = " (expr->glsl init)
                          "; " (expr->glsl c) "; "
                          (if (and (pair? step) (pair? (cdr step))
                                   (pair? (cddr step)) (null? (cdddr step))
                                   (memq (car step) '(+ -))
                                   (eq? (cadr step) name))
                              (string-append (symbol->string name)
                                             (if (eq? (car step) '+) " += " " -= ")
                                             (expr->glsl (caddr step)))
                              (string-append (symbol->string name) " = "
                                             (expr->glsl step)))
                          ") { "
                          (apply string-append (map stmt->glsl (cddr s)))
                          "} ")))
        (else (error 'glsl "bad statement" s)))))

  ;; (T name) or (Q T name); glsl-check has already refused a
  ;; qualifier that is not in, out or inout
  (define (param->glsl p)
    (if (pair? (cddr p))
        (string-append (symbol->string (car p)) " "
                       (symbol->string (cadr p)) " "
                       (symbol->string (caddr p)))
        (string-append (symbol->string (car p)) " "
                       (symbol->string (cadr p)))))

  ;; The size N of an (array T N) type, wherever one is declared: in
  ;; attribute, uniform and varying, on the ES 3.00 in and out path,
  ;; and as a uniform-block member.  One rule for all of them, which
  ;; glsl-check applies before any text exists: an exact positive
  ;; integer, or a symbol.  A symbol is a name, written as it stands
  ;; like every other name in the forms, so a const declared first
  ;; can size an array; the forms track no declarations, and GLSL's
  ;; compiler refuses a name that is not an integral const.  An
  ;; expression is not taken: a const declared with it is the way to
  ;; write one.
  (define ($glsl-array-size? n)
    (or (symbol? n) (and (integer? n) (exact? n) (> n 0))))

  (define ($glsl-array-size->string n)
    (if (symbol? n) (symbol->string n) (number->string n)))

  (define (form->glsl f)
    (case (car f)
      ((attribute uniform varying)
       (if (pair? (cadr f))              ; (array T N) declarations
           (string-append (symbol->string (car f)) " "
                          (symbol->string (cadr (cadr f))) " "
                          (symbol->string (caddr f))
                          "[" ($glsl-array-size->string (caddr (cadr f)))
                          "]; ")
           (string-append (symbol->string (car f)) " "
                          (symbol->string (cadr f)) " "
                          (symbol->string (caddr f)) "; ")))
      ((precision)
       (string-append "precision " (symbol->string (cadr f)) " "
                      (symbol->string (caddr f)) "; "))
      ((out)
       (error 'glsl "out needs the ESSL 3.00 dialect (fx-program3!)" f))
      ((const)
       ;; (const T name expr): the same in both dialects
       (string-append "const " (symbol->string (cadr f)) " "
                      (symbol->string (caddr f)) " = "
                      (expr->glsl (cadddr f)) "; "))
      ((define)
       ;; (define (name param ...) RET stmt ...)
       (let* ((head (cadr f))
              (name (car head))
              (params (cdr head))
              (ret (caddr f))
              (body (cdddr f)))
         (string-append (symbol->string ret) " " (symbol->string name) "("
                        (join (map param->glsl params) ", ") ") { "
                        (apply string-append (map stmt->glsl body))
                        "} ")))
      (else (error 'glsl "bad top-level form" f))))

  ;; ---- reserved words, rejected where a name is introduced ----
  ;;
  ;; Identifiers pass through verbatim, so a local named `out' used
  ;; to reach the driver as syntactically invalid GLSL: the shader
  ;; failed to compile at runtime, the draw produced nothing, and
  ;; nothing on the Scheme side said a word.  The check below turns
  ;; that into a generation-time error, raised at the *declaration*
  ;; -- the place the user wrote the name -- rather than at one of
  ;; its uses.
  ;;
  ;; The tables are data, one row per spec clause:
  ;;   (dialect kind word ...)
  ;; Sources: "The OpenGL ES Shading Language" 1.00.17 sections 3.6
  ;; (Keywords) and 3.7 (Reserved Keywords), and 3.00.6 sections 3.6
  ;; and 3.7.  A word is listed in the first row that reserves it and
  ;; not repeated, so the row it is found in names the clause the
  ;; error can cite.
  ;;
  ;; Both dialects reject the *union* of the two sets, whichever one
  ;; is being emitted.  A word that 3.00 reserves and 1.00 does not
  ;; (`sample', `filter', `layout', `smooth') would otherwise compile
  ;; today and break the day the same forms are handed to
  ;; glsl300-vs->string -- which is the point of a dialect-neutral
  ;; form language, and one call away.  The dialect tag stays so the
  ;; message can say which spec reserves the name.
  (define $glsl-reserved
    '((es100 keyword
             attribute const bool float int break continue do else for
             if discard return bvec2 bvec3 bvec4 ivec2 ivec3 ivec4
             vec2 vec3 vec4 mat2 mat3 mat4 in out inout uniform
             varying sampler2D samplerCube struct void while lowp
             mediump highp precision invariant)
      (es100 future
             asm class union enum typedef template this packed goto
             switch default inline noinline volatile public static
             extern external interface flat long short double half
             fixed unsigned superp input output hvec2 hvec3 hvec4
             dvec2 dvec3 dvec4 fvec2 fvec3 fvec4 sampler1D sampler3D
             sampler1DShadow sampler2DShadow sampler2DRect
             sampler3DRect sampler2DRectShadow sizeof cast namespace
             using)
      ;; 3.00 keywords the 1.00 rows above do not already cover
      (es300 keyword
             layout centroid smooth case true false uint uvec2 uvec3
             uvec4 mat2x2 mat2x3 mat2x4 mat3x2 mat3x3 mat3x4 mat4x2
             mat4x3 mat4x4 samplerCubeShadow sampler2DArray
             sampler2DArrayShadow isampler2D isampler3D isamplerCube
             isampler2DArray usampler2D usampler3D usamplerCube
             usampler2DArray)
      (es300 future
             coherent restrict readonly writeonly resource atomic_uint
             noperspective patch sample subroutine common partition
             active filter image1D image2D image3D imageCube iimage1D
             iimage2D iimage3D iimageCube uimage1D uimage2D uimage3D
             uimageCube image1DArray image2DArray iimage1DArray
             iimage2DArray uimage1DArray uimage2DArray image1DShadow
             image2DShadow image1DArrayShadow image2DArrayShadow
             imageBuffer iimageBuffer uimageBuffer sampler1DArray
             sampler1DArrayShadow isampler1D isampler1DArray usampler1D
             usampler1DArray samplerBuffer isamplerBuffer
             usamplerBuffer sampler2DMS isampler2DMS usampler2DMS
             sampler2DMSArray isampler2DMSArray usampler2DMSArray)))

  (define ($glsl-reserved-by w)         ; (dialect kind), or #f
    (let loop ((rows $glsl-reserved))
      (cond
       ((null? rows) #f)
       ((memq w (cddr (car rows))) (list (caar rows) (cadar rows)))
       (else (loop (cdr rows))))))

  (define ($glsl-prefix? s p)
    (and (>= (string-length s) (string-length p))
         (string=? (substring s 0 (string-length p)) p)))

  ;; both specs reserve identifiers containing two consecutive
  ;; underscores anywhere, not only at the front
  (define ($glsl-dunder? s)
    (let loop ((i 1))
      (and (< i (string-length s))
           (or (and (char=? (string-ref s (- i 1)) #\_)
                    (char=? (string-ref s i) #\_))
               (loop (+ i 1))))))

  ;; why this name may not be declared, or #f if it may be
  (define ($glsl-name-fault name)
    (let ((s (symbol->string name)))
      (cond
       ;; "gl_" is reserved for built-ins; a *reference* to
       ;; gl_Position or gl_FragColor is fine, this is about
       ;; introducing the name
       (($glsl-prefix? s "gl_") "names beginning gl_ are reserved")
       (($glsl-dunder? s) "names containing __ are reserved")
       (else
        (let ((row ($glsl-reserved-by name)))
          (and row
               (string-append "reserved in GLSL ES "
                              (if (eq? (car row) 'es100) "1.00" "3.00")
                              " ("
                              (symbol->string (cadr row))
                              ")")))))))

  ;; kind names the binding form, so the message points at the
  ;; declaration and not at some use of it far downstream
  (define ($glsl-check-name kind name)
    (if (symbol? name)
        (let ((fault ($glsl-name-fault name)))
          (if fault
              (error 'glsl
                     (string-append "illegal " kind " name: "
                                    (symbol->string name) " -- " fault)
                     name)
              #t))
        #t))

  ;; tolerant accessors: a malformed form is the renderer's error to
  ;; report, so the check skips what it cannot read rather than
  ;; failing first with a worse message
  (define ($glsl-nth x n)
    (cond ((not (pair? x)) #f)
          ((= n 0) (car x))
          (else ($glsl-nth (cdr x) (- n 1)))))

  (define ($glsl-drop x n)
    (if (or (= n 0) (not (pair? x))) x ($glsl-drop (cdr x) (- n 1))))

  (define ($glsl-check-each kind xs field)
    (let loop ((xs xs))
      (if (pair? xs)
          (begin ($glsl-check-name kind ($glsl-nth (car xs) field))
                 (loop (cdr xs)))
          #t)))

  ;; A loop exit is a statement.  In an expression the printer took it
  ;; for a call, and (set! x (break)) rendered "x = break();", which the
  ;; GLSL compiler refuses.  So the expression parts of every statement
  ;; are walked for one, inside a for or not.  Only elements are nodes,
  ;; as in $glsl-check-literals.
  (define ($glsl-check-no-exit e)
    (when (pair? e)
      (when (memq (car e) '(break continue))
        (error 'glsl
               (string-append (symbol->string (car e))
                              " is a statement, not an expression")
               e))
      (let loop ((y e))
        (when (pair? y)
          ($glsl-check-no-exit (car y))
          (loop (cdr y))))))

  (define ($glsl-check-no-exits es)
    (let loop ((es es))
      (when (pair? es)
        ($glsl-check-no-exit (car es))
        (loop (cdr es)))))

  ;; in-for? says whether the statement sits inside a (for ...) of
  ;; the function being checked.  It is an argument, passed down, and
  ;; not a variable the walk sets and clears: a refusal raised inside a
  ;; for would skip the clearing, and the next forms checked would be
  ;; read as inside a loop they are not in.
  (define ($glsl-check-stmt s in-for?)
    (if (pair? s)
        (case (car s)
          ((local)
           (begin ($glsl-check-name "local variable" ($glsl-nth s 2))
                  ($glsl-check-no-exit ($glsl-nth s 3))))
          ((set!) ($glsl-check-no-exits ($glsl-drop s 1)))
          ((return) ($glsl-check-no-exit ($glsl-nth s 1)))
          ((call)
           (if (and (pair? (cdr s)) (symbol? (cadr s)))
               ($glsl-check-no-exits ($glsl-drop s 2))
               (error 'glsl "a call names its function: (call f arg ...)"
                      s)))
          ((if)
           (begin ($glsl-check-no-exit ($glsl-nth s 1))
                  ($glsl-check-stmts ($glsl-drop s 2) in-for?)))
          ((if-else)
           (begin ($glsl-check-no-exit ($glsl-nth s 1))
                  ($glsl-check-stmts ($glsl-nth s 2) in-for?)
                  ($glsl-check-stmts ($glsl-nth s 3) in-for?)))
          ((for)
           (begin ($glsl-check-name "loop index"
                                    ($glsl-nth ($glsl-nth s 1) 1))
                  ($glsl-check-no-exits ($glsl-drop ($glsl-nth s 1) 2))
                  ($glsl-check-stmts ($glsl-drop s 2) #t)))
          ((break continue)
           (cond
            ((not in-for?)
             (error 'glsl
                    (string-append (symbol->string (car s))
                                   " outside a for of the same function")
                    s))
            ((not (null? (cdr s)))
             (error 'glsl
                    (string-append (symbol->string (car s))
                                   " takes no operands")
                    s))
            (else #t)))
          (else #t))
        #t))

  (define ($glsl-check-stmts ss in-for?)
    (let loop ((ss ss))
      (if (pair? ss)
          (begin ($glsl-check-stmt (car ss) in-for?) (loop (cdr ss)))
          #t)))

  ;; a parameter is (T name) or (Q T name): its name is the last part,
  ;; and a qualifier, when there is one, must be in, out or inout
  (define ($glsl-check-param p)
    (if (and (pair? p) (pair? (cdr p)) (pair? (cddr p)))
        (begin
          (unless (memq (car p) '(in out inout))
            (error 'glsl "a parameter qualifier is in, out or inout" p))
          ($glsl-check-name "function parameter" (caddr p)))
        ($glsl-check-name "function parameter" ($glsl-nth p 1))))

  ;; The payload of (fl ...) is printed without being looked at
  ;; (fl-literal->string just concatenates), so a negative digit count
  ;; emitted "1.-2" -- a token that is not a number, and one nothing
  ;; downstream would reject.  The three arities the printer accepts
  ;; all stay accepted: (fl i), (fl i d), (fl i d w).
  ;;
  ;; Checked here rather than at print time because the error belongs
  ;; to the forms, not to the dialect that happens to render them --
  ;; the same reason glsl-check runs before every emission path.
  (define ($glsl-proper-length x)       ; -1 when it is not a proper list
    (let loop ((x x) (n 0))
      (cond ((null? x) n)
            ((pair? x) (loop (cdr x) (+ n 1)))
            (else -1))))

  (define ($glsl-count? x) (and (integer? x) (exact? x) (>= x 0)))

  (define ($glsl-check-fl e)
    (let ((n ($glsl-proper-length e)))
      (unless (and (>= n 2) (<= n 4)
                   (integer? (cadr e)) (exact? (cadr e))
                   (or (< n 3) ($glsl-count? (caddr e)))
                   (or (< n 4) ($glsl-count? (cadddr e))))
        (error 'glsl
               (string-append
                "bad fl literal: (fl i), (fl i d) or (fl i d w), where i "
                "is an exact integer and d and w are non-negative counts")
               e))))

  ;; fl can appear at any expression depth, so this walks the form
  ;; rather than enumerating the expression slots of each statement --
  ;; a list of slots is one more thing to keep in step with the
  ;; printer, and missing an entry there would be silent.
  ;; Only ELEMENTS are nodes; a tail is not one.  Recursing into the
  ;; cdr as though it were a node made every suffix of every form look
  ;; like a form: the tail of (uniform float fl) is (fl), whose car is
  ;; the symbol fl, so a uniform NAMED fl was refused as a malformed
  ;; literal.  Nothing in the suite said so, because nothing in the
  ;; tree is called fl -- the gate was green on it.
  (define ($glsl-check-literals x)
    (when (pair? x)
      (when (eq? (car x) 'fl) ($glsl-check-fl x))
      (let loop ((y x))
        (when (pair? y)
          ($glsl-check-literals (car y))
          (loop (cdr y))))))

  ;; A declared type T, or (array T N): the size is spelled into the
  ;; shader, so it is checked here, by the one rule above
  ;; $glsl-array-size? states, and not left to number->string to
  ;; refuse in its own name or to print whatever it is given.
  (define ($glsl-check-type t)
    (when (pair? t)
      (let ((n ($glsl-nth t 2)))
        (unless ($glsl-array-size? n)
          (error 'glsl
                 (string-append
                  "an array size is an exact positive integer, or the "
                  "name of a const declared before the array")
                 n)))))

  ;; The location of (out loc T name) is spelled into the shader as a
  ;; layout location.  It is not bounded above: how many draw buffers
  ;; there are is the device's to say, and the GL refuses past it.
  (define ($glsl-check-location loc)
    (unless ($glsl-count? loc)
      (error 'glsl
             "a fragment output's location is an exact non-negative integer"
             loc)))

  ;; Only names the *user* introduces are checked.  The DSL's own
  ;; structure words sit in head position -- attribute, varying, out
  ;; in (out 0 vec4 name), uniform-block -- and type names sit in
  ;; type position; neither is a declared identifier, so neither is
  ;; matched against the tables.  The counts a form spells into the
  ;; shader, an array's size and an output's location, are checked
  ;; with it.
  (define ($glsl-check-form f)
    ($glsl-check-literals f)
    (if (pair? f)
        (case (car f)
          ((attribute uniform varying)
           (begin ($glsl-check-type ($glsl-nth f 1))
                  ($glsl-check-name (symbol->string (car f))
                                    ($glsl-nth f 2))))
          ((out)                        ; (out loc T name)
           (begin ($glsl-check-location ($glsl-nth f 1))
                  ($glsl-check-name "fragment output" ($glsl-nth f 3))))
          ((uniform-block)              ; (uniform-block Name (T m) ...)
           (begin ($glsl-check-name "uniform block" ($glsl-nth f 1))
                  (let loop ((ms ($glsl-drop f 2)))
                    (when (pair? ms)
                      ($glsl-check-type ($glsl-nth (car ms) 0))
                      (loop (cdr ms))))
                  ($glsl-check-each "uniform block member"
                                    ($glsl-drop f 2) 1)))
          ;; (const T name expr): its initializer is an expression, so
          ;; a loop exit there is refused as in a statement's
          ((const)
           (begin ($glsl-check-name "constant" ($glsl-nth f 2))
                  ($glsl-check-no-exit ($glsl-nth f 3))))
          ;; (define (name param ...) RET stmt ...)
          ((define)
           (let ((head ($glsl-nth f 1)))
             (begin ($glsl-check-name "function" ($glsl-nth head 0))
                    (let loop ((ps ($glsl-drop head 1)))
                      (when (pair? ps)
                        ($glsl-check-param (car ps))
                        (loop (cdr ps))))
                    ($glsl-check-stmts ($glsl-drop f 3) #f))))
          (else #t))
        #t))

  ;; every emission path runs this first: the error belongs to the
  ;; forms, not to the dialect that happens to render them
  (define (glsl-check forms)
    (let loop ((fs forms))
      (if (pair? fs)
          (begin ($glsl-check-form (car fs)) (loop (cdr fs)))
          #t)))

  (define (glsl->string forms)
    (glsl-check forms)
    (apply string-append (map form->glsl forms)))

  ;; ---- the ES 3.00 dialect: the same forms, respelled ----
  ;; The form language is dialect-neutral; these render it as
  ;; "#version 300 es" source: attribute -> in, varying -> out (VS)
  ;; / in (FS), gl_FragColor -> a declared output, texture2D and
  ;; textureCube -> the unified texture().  (uniform-block Name
  ;; (T field) ...) becomes a std140 uniform block -- the syntax
  ;; UBOs need, which 1.00 does not have.
  (define ($glsl-subst x alist)
    (cond
     ((symbol? x) (let ((hit (assq x alist))) (if hit (cdr hit) x)))
     ((pair? x) (cons ($glsl-subst (car x) alist)
                      ($glsl-subst (cdr x) alist)))
     (else x)))

  (define $glsl300-renames
    '((texture2D . texture) (textureCube . texture)
      (gl_FragColor . goe_FragColor)))

  (define ($form300->glsl f stage)
    (case (car f)
      ((attribute varying)
       (let ((kw (if (eq? (car f) 'attribute)
                     "in"
                     (if (eq? stage 'vertex) "out" "in"))))
         (if (pair? (cadr f))
             (string-append kw " " (symbol->string (cadr (cadr f))) " "
                            (symbol->string (caddr f))
                            "[" ($glsl-array-size->string (caddr (cadr f)))
                            "]; ")
             (string-append kw " " (symbol->string (cadr f)) " "
                            (symbol->string (caddr f)) "; "))))
      ((out)
       ;; (out loc T name): one of several fragment outputs -- MRT.
       ;; The location is explicit because with more than one output
       ;; ESSL 3.00 wants them all pinned anyway
       (string-append "layout(location = " (number->string (cadr f))
                      ") out highp " (symbol->string (caddr f)) " "
                      (symbol->string (cadddr f)) "; "))
      ((uniform-block)
       ;; members carry explicit highp: the vertex default is highp,
       ;; a mediump fragment default would otherwise disagree, and
       ;; block layouts must match exactly across stages.  A member
       ;; may be an array -- ((array T N) name) -- which is how a
       ;; block carries a palette; std140 gives a mat4 array the
       ;; tight 64-byte stride, so such a block maps one to one onto
       ;; a run of matrices in staging memory
       (string-append
        "layout(std140) uniform " (symbol->string (cadr f)) " { "
        (apply string-append
               (map (lambda (m)
                      (if (pair? (car m))
                          (string-append
                           "highp " (symbol->string (cadr (car m))) " "
                           (symbol->string (cadr m))
                           "[" ($glsl-array-size->string (caddr (car m)))
                           "]; ")
                          (string-append "highp "
                                         (symbol->string (car m)) " "
                                         (symbol->string (cadr m)) "; ")))
                    (cddr f)))
        "}; "))
      (else (form->glsl f))))

  (define ($glsl300 forms stage head)
    ;; the names checked are the ones the caller wrote, before the
    ;; 3.00 renames rewrite references
    (glsl-check forms)
    (string-append
     "#version 300 es\n" head
     (apply string-append
            (map (lambda (f) ($form300->glsl f stage))
                 ($glsl-subst forms $glsl300-renames)))))

  (define (glsl300-vs->string forms)
    ($glsl300 forms 'vertex ""))
  ;; a shader that declares its own (out ...) forms replaces the
  ;; default output entirely -- an implicit goe_FragColor would
  ;; collide with an explicit location 0
  (define ($glsl-has-out? forms)
    (let loop ((fs forms))
      (cond ((null? fs) #f)
            ((eq? (caar fs) 'out) #t)
            (else (loop (cdr fs))))))

  (define (glsl300-fs->string forms)
    ($glsl300 forms 'fragment
              (if ($glsl-has-out? forms)
                  ""
                  "out highp vec4 goe_FragColor; ")))

  ;; the interface, extracted: shader forms are data, so the
  ;; attribute/uniform declarations that (gfx fx) wires up come from
  ;; the same list that rendered the source -- one source of truth
  (define ($glsl-components t)          ; f32 components per attribute
    (case t
      ((float) 1) ((vec2) 2) ((vec3) 3) ((vec4) 4)
      (else (error 'glsl "no component count for attribute type" t))))

  (define (glsl-attributes forms)       ; ((name type count) ...) in order
    (let loop ((fs forms))
      (cond
       ((null? fs) '())
       ((eq? (caar fs) 'attribute)
        (let ((ty (cadar fs)) (name (caddr (car fs))))
          (cons (list name ty ($glsl-components ty)) (loop (cdr fs)))))
       (else (loop (cdr fs))))))

  (define (glsl-uniforms forms)         ; ((name type) ...) in order
    (let loop ((fs forms))
      (cond
       ((null? fs) '())
       ((eq? (caar fs) 'uniform)
        (cons (list (caddr (car fs)) (cadar fs)) (loop (cdr fs))))
       (else (loop (cdr fs))))))

  (define (glsl-varyings forms)         ; names in order -- what a
    (let loop ((fs forms))              ; transform feedback captures
      (cond
       ((null? fs) '())
       ((eq? (caar fs) 'varying)
        (cons (caddr (car fs)) (loop (cdr fs))))
       (else (loop (cdr fs))))))

  ;; ((Name member ...) ...) in order -- the blocks a program must
  ;; wire to binding points (gl-uniform-block!).  Members come along
  ;; unchanged, so a caller can read a block's shape as well as its
  ;; name
  (define (glsl-uniform-blocks forms)
    (let loop ((fs forms))
      (cond
       ((null? fs) '())
       ((eq? (caar fs) 'uniform-block)
        (cons (cdr (car fs)) (loop (cdr fs))))
       (else (loop (cdr fs)))))))
