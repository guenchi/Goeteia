;; expect: #t
;; a direct call of an n-ary primitive with three or more arguments
;; evaluates every argument before it combines any (R6RS 9.1, ledger R99,
;; batch M57): when the first combination raises, the later arguments'
;; effects have still happened.  Chez evaluates right to left, so a row
;; compares the sorted list of the arguments evaluated, not their order.
;; The answers of the same calls when nothing raises are pinned too.
;;
;; Each row is an expression and the answer Chez 10 gives for it, compared
;; as a value; a row that raises answers `raised'.  A row marked OWN pins
;; goeteia's answer where R6RS leaves the matter open and Chez differs.
;;
;; ON THE TREE BEFORE THE CHANGE (07db9a0) the three bitwise operations
;; combine as they evaluate, and the first raise skips the later arguments.
(import (rnrs))

(define trail '())
(define (note x v) (set! trail (cons x trail)) v)
(define sym (string->symbol "x"))
(define (evaluated thunk)
  (set! trail '())
  (guard (e (#t #t)) (thunk))
  (list-sort (lambda (a b) (string<? (symbol->string a) (symbol->string b))) trail))

(define fails '())
(define (want row got expect)
  (unless (equal? got expect)
    (set! fails (cons (list row 'got got 'want expect) fails))))

(want 'and-three-first-raises
      (guard (c (#t 'raised))
        (evaluated (lambda () (bitwise-and (note 'a sym) (note 'b 1) (note 'c 2)))))
      '(a b c))
(want 'ior-three-first-raises
      (guard (c (#t 'raised))
        (evaluated (lambda () (bitwise-ior (note 'a sym) (note 'b 1) (note 'c 2)))))
      '(a b c))
(want 'xor-three-first-raises
      (guard (c (#t 'raised))
        (evaluated (lambda () (bitwise-xor (note 'a sym) (note 'b 1) (note 'c 2)))))
      '(a b c))
(want 'and-four-second-raises
      (guard (c (#t 'raised))
        (evaluated (lambda () (bitwise-and (note 'a 1) (note 'b sym) (note 'c 2) (note 'd 3)))))
      '(a b c d))
(want 'plus-three-first-raises
      (guard (c (#t 'raised))
        (evaluated (lambda () (+ (note 'a sym) (note 'b 1) (note 'c 2)))))
      '(a b c))
(want 'times-three-first-raises
      (guard (c (#t 'raised))
        (evaluated (lambda () (* (note 'a sym) (note 'b 1) (note 'c 2)))))
      '(a b c))
(want 'minus-three-first-raises
      (guard (c (#t 'raised))
        (evaluated (lambda () (- (note 'a sym) (note 'b 1) (note 'c 2)))))
      '(a b c))
(want 'plus-four-third-raises
      (guard (c (#t 'raised))
        (evaluated (lambda () (+ (note 'a 1) (note 'b 2) (note 'c sym) (note 'd 3)))))
      '(a b c d))
(want 'and-three
      (guard (c (#t 'raised))
        (bitwise-and (note 'a 12) (note 'b 10) (note 'c 8)))
      '8)
(want 'ior-three
      (guard (c (#t 'raised))
        (bitwise-ior (note 'a 1) (note 'b 2) (note 'c 4)))
      '7)
(want 'xor-three
      (guard (c (#t 'raised))
        (bitwise-xor (note 'a 1) (note 'b 3) (note 'c 7)))
      '5)
(want 'plus-three
      (guard (c (#t 'raised))
        (+ (note 'a 1) (note 'b 2) (note 'c 3)))
      '6)
(want 'times-three
      (guard (c (#t 'raised))
        (* (note 'a 2) (note 'b 3) (note 'c 4)))
      '24)
(want 'minus-three
      (guard (c (#t 'raised))
        (- (note 'a 10) (note 'b 3) (note 'c 2)))
      '5)
(want 'all-evaluated-when-nothing-raises
      (guard (c (#t 'raised))
        (evaluated (lambda () (bitwise-ior (note 'a 1) (note 'b 2) (note 'c 4)))))
      '(a b c))

;; OWN rows (amendment 1): goeteia evaluates the arguments in source
;; order, where R6RS leaves the order open and Chez, right to left, reads
;; the variable after the later argument assigns it (13, 30 and 13).  A
;; variable argument after the second is read before a later argument
;; assigns it, local or top-level -- whichever arguments the compiler
;; keeps in place and whichever it evaluates first.
(define g 1)
(want 'local-read-before-a-later-assignment
      (guard (c (#t 'raised))
        (let ((x 1))
          (+ 1 2 x (begin (set! x 9) 1))))
      '5)
(want 'local-read-before-a-later-assignment-bitwise
      (guard (c (#t 'raised))
        (let ((x 1))
          (bitwise-ior 2 4 x (begin (set! x 8) 16))))
      '23)
(want 'top-level-read-before-a-later-assignment
      (guard (c (#t 'raised))
        (begin
          (set! g 1)
          (+ 1 2 g (begin (set! g 9) 1))))
      '5)

(display (if (null? fails) #t (reverse fails)))
