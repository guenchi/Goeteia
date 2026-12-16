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

;; JavaScript interop for Goeteia.
(library (web js)
  (export js-ref? js-global js-undefined js-eq? js-truthy?
          js-get js-set! js-call js-method js-new js-index
          string->js js->string number->js js->number ->js js-eval
          js-await js-callback-error!)
  (import (rnrs))

  (define (js-ref? x) (%js-ref? x))
  (define (js-global) (%js-global))
  (define (js-undefined) (%js-undefined))
  (define (js-eq? a b) (%js-eq a b))
  (define (js-truthy? a) (%js-bool a))

  (define ($send-name s)
    (string-for-each (lambda (c) (%js-arg-byte (char->integer c))) s))

  (define (string->js s)
    ($send-name s)
    (%js-string))
  (define (js->string r)
    (let* ((n (%js-str-len r))
           (s (%make-string n)))
      (let loop ((i 0))
        (if (= i n)
            s
            (begin
              (string-set! s i (integer->char (%js-str-byte i)))
              (loop (+ i 1)))))))
  (define (number->js x) (%js-number (exact->inexact x)))
  (define (js->number r)
    (let ((f (%js-to-number r)))
      ;; The fixnum range is CLOSED: -536870912 .. 536870911, one tag
      ;; bit short of 31 and asymmetric because the tag costs a value
      ;; at the top.  Two strict comparisons excluded both endpoints,
      ;; so the two numbers most likely to be at a boundary in the
      ;; caller's own arithmetic arrived as flonums -- and nothing
      ;; downstream refuses a flonum, so the wrong representation just
      ;; travelled.  Stated as refusals of what is OUTSIDE, so the
      ;; endpoints are in by construction rather than by an off-by-one
      ;; that has to be read twice.
      ;;
      ;; A JavaScript -0 is integral and in range too, but the exact 0
      ;; would lose its sign, so it stays the flonum -0.0.
      (if (and (integer? f)
               (not (fl<? f (fixnum->flonum -536870912)))
               (not (fl<? (fixnum->flonum 536870911) f))
               (not (and (fl=? f 0.0) (fl<? (fl/ 1.0 f) 0.0))))
          (%fl->fx f)
          f)))

  ;; The value a procedure returns when it returns nothing in
  ;; particular -- what `set!`, `for-each` and a `when` with a false
  ;; test all answer.  R6RS gives it no predicate and no name, so the
  ;; only way to recognise it is to make one and compare.
  (define $unspecified (if #f #f))

  ;; A name for what a value IS, for a message that has to say why a
  ;; conversion failed without carrying the value itself: values can be
  ;; large, and they can be the user's.
  (define ($type-name v)
    (cond ((pair? v) "pair")
          ((vector? v) "vector")
          ((null? v) "empty list")
          ((char? v) "char")
          ((bytevector? v) "bytevector")
          ((eq? v $unspecified) "unspecified value")
          (else "value of an unconvertible type")))

  ;; Scheme value -> JS value; closures become callable JS functions
  (define (->js v)
    (cond
     ((js-ref? v) v)
     ((number? v) (number->js v))
     ((string? v) (string->js v))
     ((symbol? v) (string->js (symbol->string v)))
     ((eq? v #t) js-true)
     ((eq? v #f) js-false)
     ((procedure? v) (%js-fn v))
     ;; A callback that ends in a side effect returns this, which is
     ;; the ordinary shape for an event handler -- and the host is
     ;; given `undefined` in that case anyway, so refusing it reported
     ;; a failure on every call while nothing was actually wrong.
     ;; It is mapped, not accepted-in-general: a value of a type
     ;; that genuinely cannot cross still raises below, which is what
     ;; keeps this a conversion and not a silence.
     ((eq? v $unspecified) (js-undefined))
     (else (error '->js
                  (string-append "cannot convert a " ($type-name v)
                                 " to a JS value")))))

  ;; A raise inside a callback cannot cross back into the host --
  ;; the callback answers undefined so the host's event loop stays
  ;; alive -- but it must not be silent either: an error raised on
  ;; every animation frame is otherwise invisible.  The report goes
  ;; through a replaceable hook; the default writes the host console.
  (define ($cb-report e)
    (js-method (js-get (js-global) "console") "error"
               (cond ((message-condition? e)
                      (let ((w (and (who-condition? e) (condition-who e))))
                        (string-append
                         "callback error: "
                         (cond ((symbol? w) (symbol->string w))
                               ((string? w) w)
                               (else "?"))
                         ": "
                         ;; make-message-condition does not police its
                         ;; argument; a non-string here must not cost the
                         ;; report
                         (let ((m (condition-message e)))
                           (if (string? m) m "(non-string message)")))))
                     ((symbol? e)
                      (string-append "callback raise: "
                                     (symbol->string e)))
                     (else "callback raise: (non-condition)"))))
  (define $cb-error $cb-report)
  (define (js-callback-error! f)
    (set! $cb-error (if f f $cb-report)))

  ;; the host calls this with the closure when a wrapped JS function
  ;; is invoked; arguments arrive through the cb imports
  (define ($jscb f)
    (let ((n (%js-cb-argc)))
      (let gather ((i (- n 1)) (args '()))
        (if (< i 0)
            (%js-cb-ret
             (guard (e (#t
                        ;; a failing hook must not mask the answer
                        (guard (e2 (#t #f)) ($cb-error e))
                        (js-undefined)))
               (->js ($apply-from-js f args))))
            (gather (- i 1) (cons (%js-cb-arg i) args))))))

  ;; A procedure called from JS takes the arguments it accepts, and the
  ;; rest are dropped, as a JS function drops them: an event handler is
  ;; handed the event, requestAnimationFrame a timestamp, forEach three
  ;; arguments.  Too few still fail.  Calls between Scheme procedures
  ;; are counted exactly (ledger R65).
  ;;
  ;; The count is learnt from the refusal itself: $wrong-count names the
  ;; procedure, the arguments and what it takes.  A refusal naming f with
  ;; an argument list as long as the one passed here is the entry's own --
  ;; whether a procedure takes a count depends on the count alone, so a
  ;; body that had started would not be refused a list of that length --
  ;; and the body has not run.  Then f is applied once more, to as many as
  ;; it takes.  Any other condition, and a refusal for too few, go on to
  ;; the callback error hook as before.  No body runs twice.
  (define $apply-again (list 'apply-again))
  (define ($apply-from-js f args)
    (let ((v (guard (e ((fewer-for-js e f args)
                        => (lambda (l) (cons $apply-again l))))
               (apply f args))))
      (if (and (pair? v) (eq? (car v) $apply-again))
          (apply f (cdr v))
          v)))
  ;; the first n of args when e is f's own refusal of more than the n it
  ;; takes exactly, else #f
  (define (fewer-for-js e f args)
    (and (assertion-violation? e)
         (message-condition? e)
         (equal? (condition-message e) "wrong number of arguments")
         (irritants-condition? e)
         (let ((irr (condition-irritants e)))
           (and (= (length irr) 3)
                (eq? (car irr) f)
                (list? (cadr irr))
                (= (length (cadr irr)) (length args))
                (fixnum? (caddr irr))
                (< (caddr irr) (length args))
                ($first-n args (caddr irr))))))
  (define ($first-n l n)
    (if (= n 0) '() (cons (car l) ($first-n (cdr l) (- n 1)))))
  (export $jscb)

  (define (js-get obj name)
    ($send-name name)
    (%js-get obj))
  (define (js-set! obj name v)
    ;; convert first: a string value passes through the same name
    ;; buffer and would swallow a name already staged
    (let ((jv (->js v)))
      ($send-name name)
      (%js-set! obj jv)))
  ;; Convert every argument BEFORE staging any of them.
  ;;
  ;; ->js raises on a value that cannot cross, and %js-push writes a
  ;; stack the NEXT call through the FFI reads.  Converting as we push
  ;; therefore leaves the arguments already pushed behind for whoever
  ;; calls next, and the damage lands on a call that did nothing wrong:
  ;; a JS function reading arguments.length, or one with optional
  ;; parameters, silently takes another branch.  js-set! above has
  ;; converted first since it was written, for this reason spelled out
  ;; in its own comment; these three pushed as they went.
  ;;
  ;; Conversion stays left to right -- ->js is not pure (a procedure
  ;; argument registers a callback), so the order arguments are
  ;; converted in is observable, and it must be the order they were
  ;; written in whether or not one of them fails.
  (define ($stage-args args)
    (let convert ((as args) (out '()))
      (if (pair? as)
          (convert (cdr as) (cons (->js (car as)) out))
          (let push ((vs (reverse out)))
            (when (pair? vs)
              (%js-push (car vs))
              (push (cdr vs)))))))
  (define (js-call f thisv . args)
    ($stage-args args)
    (%js-call f thisv))
  (define (js-method obj name . args)
    ;; the method is fetched first: js-get consumes the name buffer, so
    ;; a conversion that raises below leaves no name staged either
    (let ((m (js-get obj name)))
      ($stage-args args)
      (%js-call m obj)))
  (define (js-new ctor . args)
    ($stage-args args)
    (%js-new ctor))
  (define (js-index obj i)
    (js-get obj (number->string i)))
  (define (js-eval code)
    (js-call (js-get (js-global) "eval") (js-global) code))

  ;; suspend the whole wasm stack on a promise and return its value
  ;; (JSPI). Only legal on the main stack -- not inside a $jscb
  ;; callback re-entered from JS. Without engine support (host fell
  ;; back to the identity import) the promise comes back unawaited.
  ;;
  ;; A main suspended here does not resume after an exit: a callback
  ;; runs in the dynamic state main left, so an exit there has already
  ;; run main's after thunks.  Once the exit's code is published,
  ;; js-await throws as the exit throws, to a token no call/cc holds,
  ;; and main ends quietly at its entry point.
  (define (js-await p)
    (let ((v (%js-await p)))
      (if (js-eq? (js-get (js-global) "__goeteia_exit") (js-undefined))
          v
          (%throw-k (cons 'exit '()) 0))))

  ;; JS true/false are immutable primitives with no handle lifecycle,
  ;; so we materialize them once here at library init -- when the
  ;; shared argStack is quiescent -- and hand ->js the cached refs.
  ;; Doing it lazily inside ->js would nest a js-eval (itself a
  ;; js-call) in the middle of an outer arg-marshalling loop, pushing
  ;; onto and draining the same argStack and shifting the caller's
  ;; earlier arguments: (js-method cl "toggle" "active" #f) collapsed
  ;; into eval("active"). These defines run after every procedure
  ;; above is initialized, so the bridge is ready when they evaluate.
  ;; They call the global Boolean rather than evaluating text, so loading
  ;; this library needs no code made from strings.
  (define js-true (js-call (js-get (js-global) "Boolean") (js-global) 1))
  (define js-false (js-call (js-get (js-global) "Boolean") (js-global) 0)))
