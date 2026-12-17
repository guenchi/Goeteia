;; expect: #t
;; The counts (gfx glsl), (gfx wgsl) and (web component) spell into
;; their output are checked by each library, in its own name, before
;; any text is built (ledger R114).
;;
;; THE CONTRACT, as these rows state it:
;;   GLSL (array T N), in attribute/uniform/varying, on the ES 3.00 in
;;     and out path and as a uniform-block member: N is an exact
;;     positive integer, or a symbol, which is a name and is written as
;;     it stands, as every name in the forms is -- so a const declared
;;     first can size an array, as GLSL allows;
;;   GLSL (out loc T name): loc is an exact non-negative integer;
;;   WGSL (workgroup W): W is an exact positive integer (a name would
;;     name nothing: a top-level const does not travel to WGSL);
;;   (@media N ...) in a component's style: N is an exact non-negative
;;     integer or a finite non-negative flonum, in em; 0 and -0.0, which
;;     equals 0, are accepted and spelled as number->string spells them.
;; Anything else is refused with who glsl, wgsl or styled and the value
;; as the first irritant -- by glsl-check and wgsl-check themselves,
;; so before any shader text exists, and by styled at the call, before
;; the style is registered (its text is built later, by styled-css).
;; Until M63, number->string printed whatever it was given, so a zero,
;; a negative, a ratio, a flonum or a string reached the shader or the
;; style sheet as written; since M63 some of them are refused, but in
;; number->string's name, and a const's name as an array size, which is
;; valid GLSL, is refused with them.
;;
;; The CONTROL rows are shapes that emitted correctly before and must
;; emit the same bytes after.
;;
;; ON THE TREE BEFORE THE CHANGE (aa758e9) the const-name rows are
;; refused by number->string, the zero, negative, ratio and flonum rows
;; are emitted unrefused, the string and name rows of glsl and wgsl are
;; refused in number->string's name, styled registers every width and
;; the style sheet then fails in number->string's name, and the direct
;; glsl-check and wgsl-check rows return normally; the cell is red.
(import (rnrs) (gfx glsl) (gfx wgsl) (web css) (web component))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
(define (try thunk)
  (guard (e (#t (list 'raised
                      (and (who-condition? e) (condition-who e))
                      (let ((irr (if (irritants-condition? e)
                                     (condition-irritants e)
                                     '())))
                        (if (pair? irr) (car irr) 'no-irritant)))))
    (thunk)
    'returned))
(define (contains? s sub)
  (let ((n (string-length s)) (m (string-length sub)))
    (let loop ((i 0))
      (cond ((> (+ i m) n) #f)
            ((string=? (substring s i (+ i m)) sub) #t)
            (else (loop (+ i 1)))))))
(define (has form-text sub)
  (and (string? form-text) (contains? form-text sub)))

;; ---- GLSL 1.00: glsl->string ----
(want "CONTROL a uniform array with an integer size"
      (glsl->string '((uniform (array vec4 4) u)))
      "uniform vec4 u[4]; ")
(want "a const declared first sizes a uniform array"
      (try (lambda () (glsl->string '((const int N 4) (uniform (array vec4 N) u)))))
      'returned)
(want "the const's name is written as it stands"
      (guard (e (#t 'raised))
        (glsl->string '((const int N 4) (uniform (array vec4 N) u))))
      "const int N = 4; uniform vec4 u[N]; ")
(want "a varying array takes the same rule"
      (guard (e (#t 'raised))
        (glsl->string '((varying (array vec4 2) v))))
      "varying vec4 v[2]; ")
(for-each
 (lambda (row)
   (want (string-append "glsl refuses the array size " (car row))
         (try (lambda () (glsl->string `((uniform (array vec4 ,(cadr row)) u)))))
         (list 'raised 'glsl (cadr row))))
 '(("zero" 0) ("negative" -1) ("flonum" 4.0) ("ratio" 9/2) ("string" "4")))
(want "glsl-check itself refuses the size, before any text"
      (try (lambda () (glsl-check '((uniform (array vec4 0) u)))))
      '(raised glsl 0))

;; ---- GLSL ES 3.00: in/out arrays, block members, out locations ----
(want "a const sizes an ES 3.00 out array"
      (let ((s (guard (e (#t 'raised))
                 (glsl300-vs->string '((const int N 4) (varying (array vec4 N) v))))))
        (and (has s "const int N = 4; ") (has s "out vec4 v[N]; ")))
      #t)
(want "glsl refuses a string size on the ES 3.00 path"
      (try (lambda () (glsl300-vs->string '((varying (array vec4 "2") v)))))
      '(raised glsl "2"))
(want "a const sizes a uniform-block member"
      (let ((s (guard (e (#t 'raised))
                 (glsl300-vs->string
                  '((const int N 4) (uniform-block Skin ((array mat4 N) u_joints)))))))
        (has s "layout(std140) uniform Skin { highp mat4 u_joints[N]; }; "))
      #t)
(want "glsl refuses a zero block-member size"
      (try (lambda () (glsl300-vs->string '((uniform-block Skin ((array mat4 0) u_joints))))))
      '(raised glsl 0))
(want "CONTROL an output at location 0"
      (has (glsl300-fs->string '((out 0 vec4 o))) "layout(location = 0) out highp vec4 o; ")
      #t)
(for-each
 (lambda (row)
   (want (string-append "glsl refuses the output location " (car row))
         (try (lambda () (glsl300-fs->string `((out ,(cadr row) vec4 o)))))
         (list 'raised 'glsl (cadr row))))
 '(("negative" -1) ("string" "0") ("name" L) ("flonum" 0.0)))

;; ---- WGSL: the compute workgroup ----
(define (compute wg)
  (wgsl-compute->string `((workgroup ,wg) (define (main) void (return)))))
(want "CONTROL a workgroup of 64"
      (has (compute 64) "@compute @workgroup_size(64) ")
      #t)
(for-each
 (lambda (row)
   (want (string-append "wgsl refuses the workgroup " (car row))
         (try (lambda () (compute (cadr row))))
         (list 'raised 'wgsl (cadr row))))
 '(("zero" 0) ("string" "64") ("name" N) ("flonum" 64.0)))
(want "wgsl-check itself refuses the workgroup, before any text"
      (try (lambda () (wgsl-check '((workgroup 0) (define (main) void (return))))))
      '(raised wgsl 0))

;; ---- (@media N ...) in a component's style ----
(want "CONTROL a media query of 42em"
      (begin (styled 'div 'mq '((@media 42 (padding (em 1)))))
             (has (css->string (styled-css)) "@media (max-width: 42em)"))
      #t)
(want "a media query of 42.5em, as before"
      (begin (styled 'div 'mqf '((@media 42.5 (padding (em 1)))))
             (has (css->string (styled-css)) "@media (max-width: 42.5em)"))
      #t)
;; The least widths: exact 0, and -0.0, which equals 0.  Both emitted
;; before and are accepted; -0.0 is spelled as number->string spells it.
(want "a media query of 0em, the least width"
      (let ((r (try (lambda () (styled 'div 'mqz '((@media 0 (padding (em 1)))))))))
        (if (eq? r 'returned)
            (has (css->string (styled-css)) "@media (max-width: 0em)")
            r))
      #t)
(want "a media query of -0.0em: it equals 0 and is accepted"
      (let ((r (try (lambda () (styled 'div 'mqn '((@media -0.0 (padding (em 1)))))))))
        (if (eq? r 'returned)
            (has (css->string (styled-css))
                 (string-append "@media (max-width: " (number->string -0.0) "em)"))
            r))
      #t)
(for-each
 (lambda (row)
   (want (string-append "styled refuses the media width " (car row))
         (try (lambda () (styled 'div 'bad `((@media ,(cadr row) (padding (em 1)))))))
         (list 'raised 'styled (cadr row))))
 '(("ratio" 85/2) ("string" "42") ("negative" -1)))
;; styled only registers a style; its text is built later, by
;; styled-css, for every style registered so far.  A width refused at
;; the call must therefore not be registered: one that was would make
;; every later styled-css fail, far from the call that wrote it.
(want "a refused width leaves the style sheet buildable"
      (try (lambda () (css->string (styled-css))))
      'returned)

(display (if (null? fails) #t (reverse fails)))
