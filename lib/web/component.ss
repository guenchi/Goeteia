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

;; Components: css attached at the element, compiled to classes.
;;
;; The React lesson, taken at build time: the author writes styles ON
;; the element -- values are ordinary bindings, so changing one
;; changes every use -- and the library interns each distinct style
;; set to one generated class, so nine identical cards cost one rule.
;;
;;   (define-component (card title . body)
;;     (style (background (var bg2))
;;            (:hover (border-color (var lapis)))   ; pseudo-class
;;            ("h3" (margin 0))                     ; descendant
;;            (@media 42 (padding (em 1))))         ; max-width, em
;;     (div (h3 ,title) (p ,@body)))
;;
;; The template is implicitly quasiquoted -- an unquote is a hole --
;; the tag comes off its head, and the component's name doubles as
;; the class prefix.  (styled tag name style-set kid ...) is the
;; procedural form underneath; a leading (@ ...) kid contributes the
;; element's other attributes.  (styled-css) returns every interned
;; rule, in registration order, as a (web css) rule list -- append it
;; to the page's stylesheet before rendering.
;;
;; (@media N decl ...) is a max-width query of N em.  N is an exact
;; non-negative integer or a finite non-negative flonum, spelled as
;; number->string spells it (42 -> "42em", 42.5 -> "42.5em");
;; anything else, an exact ratio or a string among them, is refused by
;; styled at the call, before the style is registered.
;;
;; Discipline: interned classes are static and self-contained.
;; Runtime-dynamic styling belongs to signals and CSS variables, not
;; here -- the registry fills while the page is BUILT and renders
;; once, which is what keeps this free of the css-in-js runtime tax.
;;
(library (web component)
  (export styled styled-css define-component)
  (import (rnrs))

  (define $styled '())                  ; ((style-set . class) ...), newest first

  (define (intern-style! name sty)
    (cond
     ((assoc sty $styled) => cdr)       ; equal? style set -> same class
     (else
      (let ((cls (string-append (symbol->string name) "-"
                                (number->string (length $styled)))))
        (set! $styled (cons (cons sty cls) $styled))
        cls))))

  ;; Fold a caller's class attribute into the one styled emits.
  ;;
  ;; Emitting both is not merely invalid markup: a duplicate attribute
  ;; is a parse error and every browser keeps the FIRST, so the class
  ;; the author wrote is discarded and their styling does nothing on an
  ;; element that reads correctly in the source.
  ;;
  ;; #f is how this renderer spells an absent attribute, so a caller
  ;; who wrote (class #f) asked for no class of their own and gets
  ;; styled's alone.  Anything that is not a string, a symbol or #f is
  ;; refused by name -- #t would mean a boolean `class`, which is not a
  ;; thing -- because the two silent alternatives are the defect being
  ;; fixed and dropping the caller's class instead.
  (define ($class-join acc v)
    (cond
     ((eq? v #f) acc)
     ((string? v) (if (string=? v "") acc (string-append acc " " v)))
     ((symbol? v) ($class-join acc (symbol->string v)))
     (else (error 'styled "a class attribute must be a string" v))))

  ;; The width of each (@media N decl ...) in a style set, checked at
  ;; the call.  styled only registers a style; its text is built later,
  ;; by styled-css, for every style registered so far, so a width
  ;; registered unchecked would make every later styled-css fail, far
  ;; from the call that wrote it.  A ratio would print as "85/2em" and
  ;; a string is not a number of em: unlike a (web css) scalar, where a
  ;; string is the whole value, N here is only the number.
  (define ($media-widths-check sty)
    (let loop ((ds sty))
      (when (pair? ds)
        (let ((d (car ds)))
          (when (and (pair? d) (eq? (car d) '@media))
            (let ((n (if (pair? (cdr d)) (cadr d) #f)))
              (unless (or (and (integer? n) (exact? n) (>= n 0))
                          (and (flonum? n) (finite? n) (>= n 0.0)))
                (error 'styled
                       (string-append
                        "a media width is a non-negative number of em: "
                        "an exact integer or a finite flonum")
                       n)))))
        (loop (cdr ds)))))

  (define (styled tag name sty . kids)
    ($media-widths-check sty)
    (let ((cls (intern-style! name sty)))
      (if (and (pair? kids) (pair? (car kids)) (eq? (car (car kids)) '@))
          (let ((attrs (cdr (car kids))))
            ;; every class the caller wrote folds in, in the order they
            ;; wrote them, after styled's own.  That order is not a
            ;; contract: attribute-internal order does not affect CSS,
            ;; and pinning it would refuse a correct fix that ordered
            ;; them the other way.  What IS a contract is that there is
            ;; one class attribute and every name is in it.
            `(,tag (@ (class ,(fold-left (lambda (acc a) ($class-join acc (cadr a)))
                                         cls
                                         (filter (lambda (a) (eq? (car a) 'class))
                                                 attrs)))
                      ,@(filter (lambda (a) (not (eq? (car a) 'class))) attrs))
                   ,@(cdr kids)))
          `(,tag (@ (class ,cls)) ,@kids))))

  ;; every interned rule, in registration order, ready for css->string
  (define (styled-css)
    (apply append
           (map (lambda (e) ($styled-rules (cdr e) (car e)))
                (reverse $styled))))

  ;; split a declaration list into (base-decls . sub-rules): a decl
  ;; heads with a property symbol; a sub-rule heads with a string
  ;; ("h3" -> descendant) or a :pseudo symbol, and carries its own
  ;; full selector
  (define ($classify base ds)
    (let loop ((ds ds) (plain '()) (subs '()))
      (if (null? ds)
          (cons (reverse plain) (reverse subs))
          (let ((d (car ds)))
            (cond
             ((string? (car d))         ; ("h3" decls...): descendant
              (loop (cdr ds) plain
                    (cons (cons (string-append base " " (car d)) (cdr d))
                          subs)))
             ((and (symbol? (car d))    ; (:hover decls...): pseudo
                   (char=? (string-ref (symbol->string (car d)) 0) #\:))
              (loop (cdr ds) plain
                    (cons (cons (string-append base (symbol->string (car d)))
                                (cdr d))
                          subs)))
             (else (loop (cdr ds) (cons d plain) subs)))))))

  (define ($styled-rules cls sty)
    (let ((base (string-append "." cls)))
      (let loop ((ds sty) (plain '()) (extra '()))
        (if (null? ds)
            (cons (cons base (reverse plain)) (reverse extra))
            (let ((d (car ds)))
              (cond
               ((eq? (car d) '@media)   ; (@media 42 decls... ("sel" ...) ...)
                ;; the query block holds base declarations AND its own
                ;; descendant/pseudo sub-rules, so a component's
                ;; responsive shape travels with it
                (let* ((c ($classify base (cddr d)))
                       (mbase (if (null? (car c))
                                  '()
                                  (list (cons base (car c))))))
                  (loop (cdr ds) plain
                        (cons `(@media ,(string-append "(max-width: "
                                                       (number->string (cadr d))
                                                       "em)")
                                ,@mbase ,@(cdr c))
                              extra))))
               ((string? (car d))       ; ("h3" decls...): descendant
                (loop (cdr ds) plain
                      (cons (cons (string-append base " " (car d)) (cdr d))
                            extra)))
               ((and (symbol? (car d))  ; (:hover decls...): pseudo
                     (char=? (string-ref (symbol->string (car d)) 0) #\:))
                (loop (cdr ds) plain
                      (cons (cons (string-append base (symbol->string (car d)))
                                  (cdr d))
                            extra)))
               (else (loop (cdr ds) (cons d plain) extra))))))))

  ;; the markup and its css, one form.  The kids quasiquote as ONE
  ;; list, so a splicing hole may stand alone as a child --
  ;; (div (b "r") ,@cells) -- then apply spreads them.
  (define-syntax define-component
    (syntax-rules (style)
      ((_ (name . args) (style decl ...) (tag kid ...))
       (define (name . args)
         (apply styled 'tag 'name
                (quasiquote (decl ...))
                (quasiquote (kid ...))))))))
