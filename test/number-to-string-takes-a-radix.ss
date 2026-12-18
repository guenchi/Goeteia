;; expect: #t
;; number->string takes a radix (ledger R113), and a complex number's
;; imaginary part carries one sign (ledger R116).
;;
;; THE CONTRACT, as these rows state it:
;;   (number->string z radix): radix is an exact 2, 8, 10 or 16.  Any
;;     other value is refused, &assertion, who number->string, with the
;;     radix as the first irritant.  A z that is not a number is refused
;;     first, as before.
;;   Digits 10 to 15 are written in upper case.
;;   An exact number is written in its radix, "-" for a negative and n/d
;;     in lowest terms.  In radix 10 every number is written as before.
;;   An inexact real in radix 2, 8 or 16 is "#i" followed by the digits
;;     of its exact value; -0.0 is "#i-0"; +inf.0, -inf.0 and +nan.0 are
;;     written as in radix 10.  R6RS has a decimal point and an exponent
;;     in radix 10 only, and every finite double is a dyadic rational, so
;;     this text always reads back.
;;   A complex number is its real part, then its imaginary part with a
;;     "+" in front only when the part's own text does not begin with a
;;     sign, then "i".  In radix 2, 8 or 16 an inexact one gets one "#i"
;;     in front when some part is written in digits.  The sign rule holds
;;     in radix 10 as well, so display and write give "1.5-0.0i" where
;;     they gave "1.5+-0.0i" (R116).
;;   A third argument, the precision, is refused, &implementation-
;;     restriction, who number->string, with the precision as the first
;;     irritant, once the number and the radix have been checked.
;;   number->string used as a value -- through apply or map -- takes the
;;     same one, two or three arguments; a fourth is refused, &assertion,
;;     who number->string.
;; Every radix text below was derived from that contract in Chez 10.1.0
;; and reads back eqv? there (cells-r1/derive.out in the M65 archive).
;; The finite reals are also read back here, through this reader with
;; the radix prefix put in front.  The reader does not yet read a
;; prefixed infinity, NaN or complex number (ledger R115), so those are
;; checked by their text alone.
;;
;; The radix rows call number->string through apply.  On the tree before
;; the change, where it takes one argument, they then fail one by one
;; with a wrong number of arguments instead of failing this cell's
;; compile.  number-to-string-radix-call-compiles.ss writes such calls
;; out.
;;
;; The CONTROL rows are one-argument calls whose text must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (ab79458) every row but the CONTROL rows
;; fails: the radix rows raise a wrong number of arguments, and the R116
;; rows show "+-0.0i", "++inf.0i" or "++nan.0i"; the cell is red.
(import (rnrs))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
(define (try thunk)
  (guard (e (#t (list 'raised
                      (cond ((assertion-violation? e) 'assertion)
                            ((implementation-restriction-violation? e) 'restriction)
                            (else 'other))
                      (and (who-condition? e) (condition-who e))
                      (let ((irr (if (irritants-condition? e)
                                     (condition-irritants e)
                                     '())))
                        (if (pair? irr) (car irr) 'no-irritant)))))
    (thunk)))
(define (ns . args) (try (lambda () (apply number->string args))))
(define (prefix r) (cdr (assv r '((2 . "#b") (8 . "#o") (16 . "#x")))))
(define (read-back text r)
  (guard (e (#t 'refused))
    (read (open-string-input-port (string-append (prefix r) text)))))
(define (written-by proc z)
  (call-with-string-output-port (lambda (p) (proc z p))))

;; ---- one-argument calls: the text is as before ----
(want "CONTROL an exact integer" (try (lambda () (number->string 255))) "255")
(want "CONTROL a negative ratio" (try (lambda () (number->string -255/16))) "-255/16")
(want "CONTROL a bignum"
      (try (lambda () (number->string 1180591620717411303424)))
      "1180591620717411303424")
(want "CONTROL a flonum" (try (lambda () (number->string 1.5))) "1.5")
(want "CONTROL 0.1" (try (lambda () (number->string 0.1))) "0.1")
(want "CONTROL -0.0" (try (lambda () (number->string -0.0))) "-0.0")
(want "CONTROL +inf.0" (try (lambda () (number->string +inf.0))) "+inf.0")
(want "CONTROL an exact complex"
      (try (lambda () (number->string (make-rectangular 1/2 -3))))
      "1/2-3i")
(want "CONTROL an inexact complex"
      (try (lambda () (number->string (make-rectangular 1.5 2.0))))
      "1.5+2.0i")
(want "CONTROL an imaginary part of -inf.0"
      (try (lambda () (number->string (make-rectangular 1.0 -inf.0))))
      "1.0-inf.0i")
(want "CONTROL a real part of -0.0"
      (try (lambda () (number->string (make-rectangular -0.0 1.0))))
      "-0.0+1.0i")

;; ---- radix 10, given: the text is the one-argument text ----
(want "radix 10 given, a flonum" (ns 1.5 10) "1.5")
(want "radix 10 given, -0.0" (ns -0.0 10) "-0.0")
(want "radix 10 given, 0.1" (ns 0.1 10) "0.1")
(want "radix 10 given, +nan.0" (ns +nan.0 10) "+nan.0")
(want "radix 10 given, an exact complex" (ns (make-rectangular 1/2 -3) 10) "1/2-3i")
(want "CONTROL apply with one argument writes as the one-argument call does" (ns 255) "255")

;; ---- the radix texts, derived in Chez 10.1.0 (derive.out) ----
(for-each
 (lambda (row)
   (want (car row) (ns (cadr row) (caddr row)) (cadddr row)))
 (list
  (list "255 in radix 16" 255 16 "FF")
  (list "255 in radix 2" 255 2 "11111111")
  (list "255 in radix 8" 255 8 "377")
  (list "255 in radix 10" 255 10 "255")
  (list "-255 in radix 2" -255 2 "-11111111")
  (list "0 in radix 2" 0 2 "0")
  (list "0 in radix 16" 0 16 "0")
  (list "1/3 in radix 2" 1/3 2 "1/11")
  (list "-255/16 in radix 16" -255/16 16 "-FF/10")
  (list "the greatest fixnum in radix 16" 536870911 16 "1FFFFFFF")
  (list "one past it, a bignum, in radix 16" 536870912 16 "20000000")
  (list "the least fixnum in radix 2" -536870912 2 "-100000000000000000000000000000")
  (list "one below it, a bignum, in radix 2" -536870913 2 "-100000000000000000000000000001")
  (list "2^70 in radix 16" 1180591620717411303424 16 "400000000000000000")
  (list "2^100-1 in radix 16, upper case on every leg" 1267650600228229401496703205375 16 "FFFFFFFFFFFFFFFFFFFFFFFFF")
  (list "minus 2^64 in radix 8" -18446744073709551616 8 "-2000000000000000000000")
  (list "a ratio of bignums in radix 16" 1180591620717411303424/3 16 "400000000000000000/3")
  (list "1.5 in radix 2" 1.5 2 "#i11/10")
  (list "0.1 in radix 16" 0.1 16 "#iCCCCCCCCCCCCD/80000000000000")
  (list "0.1 in radix 2" 0.1 2
        (string-append "#i1100110011001100110011001100110011001100110011001101"
                       "/10000000000000000000000000000000000000000000000000000000"))
  (list "-2.5 in radix 8" -2.5 8 "#i-5/2")
  (list "4.0 in radix 2" 4.0 2 "#i100")
  (list "0.0 in radix 16" 0.0 16 "#i0")
  (list "-0.0 in radix 2" -0.0 2 "#i-0")
  (list "+inf.0 in radix 2" +inf.0 2 "+inf.0")
  (list "-inf.0 in radix 16" -inf.0 16 "-inf.0")
  (list "+nan.0 in radix 8" +nan.0 8 "+nan.0")
  (list "an exact complex in radix 2" (make-rectangular 1 2) 2 "1+10i")
  (list "an exact complex with a ratio in radix 16" (make-rectangular 1/2 -3) 16 "1/2-3i")
  (list "an exact complex 0-1i in radix 8" (make-rectangular 0 -1) 8 "0-1i")
  (list "an inexact complex in radix 16" (make-rectangular 1.5 2.5) 16 "#i3/2+5/2i")
  (list "an inexact complex with -0.0 imaginary in radix 2" (make-rectangular 1.5 -0.0) 2 "#i11/10-0i")
  (list "an inexact complex with +inf.0 imaginary in radix 2" (make-rectangular 1.0 +inf.0) 2 "#i1+inf.0i")
  (list "an inexact complex with -0.0 real in radix 2" (make-rectangular -0.0 1.0) 2 "#i-0+1i")
  (list "an inexact complex with no part in digits in radix 16" (make-rectangular +inf.0 +nan.0) 16 "+inf.0+nan.0i")
  (list "an inexact complex with a NaN real in radix 8" (make-rectangular +nan.0 1.0) 8 "#i+nan.0+1i")
  (list "an inexact complex 0.1-2.0i in radix 16" (make-rectangular 0.1 -2.0) 16 "#iCCCCCCCCCCCCD/80000000000000-2i")
  ))

;; ---- the finite reals read back through this reader ----
(for-each
 (lambda (row)
   (want (string-append (car row) ", read back")
         (let ((t (ns (cadr row) (caddr row))))
           (if (string? t) (eqv? (read-back t (caddr row)) (cadr row)) t))
         #t))
 (list
  (list "255 in radix 16" 255 16)
  (list "255 in radix 2" 255 2)
  (list "255 in radix 8" 255 8)
  (list "-255 in radix 2" -255 2)
  (list "0 in radix 2" 0 2)
  (list "0 in radix 16" 0 16)
  (list "1/3 in radix 2" 1/3 2)
  (list "-255/16 in radix 16" -255/16 16)
  (list "the greatest fixnum in radix 16" 536870911 16)
  (list "one past it, a bignum, in radix 16" 536870912 16)
  (list "the least fixnum in radix 2" -536870912 2)
  (list "one below it, a bignum, in radix 2" -536870913 2)
  (list "2^70 in radix 16" 1180591620717411303424 16)
  (list "2^100-1 in radix 16, upper case on every leg" 1267650600228229401496703205375 16)
  (list "minus 2^64 in radix 8" -18446744073709551616 8)
  (list "a ratio of bignums in radix 16" 1180591620717411303424/3 16)
  (list "1.5 in radix 2" 1.5 2)
  (list "0.1 in radix 16" 0.1 16)
  (list "0.1 in radix 2" 0.1 2)
  (list "-2.5 in radix 8" -2.5 8)
  (list "4.0 in radix 2" 4.0 2)
  (list "0.0 in radix 16" 0.0 16)
  (list "-0.0 in radix 2" -0.0 2)
  ))

;; ---- two long texts, checked by their head, their length and a read-back ----
(want "1e300 in radix 16: #i and an integer of 250 digits, read back"
      (let ((t (ns 1e300 16)))
        (if (string? t) (list (substring t 0 4) (string-length t) (eqv? (read-back t 16) 1e300)) t))
      (list "#i17" 252 #t))
(want "5e-324 in radix 2: #i1/1 and 1074 zeros, read back"
      (let ((t (ns 5e-324 2)))
        (if (string? t) (list (substring t 0 5) (string-length t) (eqv? (read-back t 2) 5e-324)) t))
      (list "#i1/1" 1079 #t))

;; ---- number->string as a value takes a radix too ----
(want "map passes a radix to number->string"
      (try (lambda () (map number->string (list 255 1/2) (list 16 2))))
      (list "FF" "1/10"))

;; ---- R116: the imaginary part's sign, in radix 10, by every writer ----
(want "an imaginary part of -0.0 carries its own sign"
      (try (lambda () (number->string (make-rectangular 1.5 -0.0))))
      "1.5-0.0i")
(want "an imaginary part of +inf.0 is not given a second plus"
      (try (lambda () (number->string (make-rectangular 1.0 +inf.0))))
      "1.0+inf.0i")
(want "an imaginary part of +nan.0 is not given a second plus"
      (try (lambda () (number->string (make-rectangular 0.0 +nan.0))))
      "0.0+nan.0i")
(want "no part in digits, decimal"
      (try (lambda () (number->string (make-rectangular +inf.0 +nan.0))))
      "+inf.0+nan.0i")
(want "write gives the same text for -0.0 imaginary"
      (written-by write (make-rectangular 1.5 -0.0)) "1.5-0.0i")
(want "display gives the same text for -0.0 imaginary"
      (written-by display (make-rectangular 1.5 -0.0)) "1.5-0.0i")
(want "the decimal text of 1.5-0.0i reads back"
      (let ((z (make-rectangular 1.5 -0.0)))
        (guard (e (#t 'refused))
          (eqv? (read (open-string-input-port (number->string z))) z)))
      #t)

;; ---- refusals: the radix, a non-number, the precision ----
(for-each
 (lambda (row)
   (want (string-append "the radix is refused: " (car row))
         (ns 255 (cadr row))
         (list 'raised 'assertion 'number->string (cadr row))))
 (list
  (list "3" 3)
  (list "1" 1)
  (list "36" 36)
  (list "0" 0)
  (list "-16" -16)
  (list "16.0, inexact" 16.0)
  (list "a symbol" 'x)
  (list "a string" "16")
  ))
(want "a non-number is refused before the radix is looked at"
      (ns 'n 16)
      (list 'raised 'assertion 'number->string 'n))
(want "a non-number is refused before a bad radix"
      (ns 'n 3)
      (list 'raised 'assertion 'number->string 'n))
(want "the precision is refused, inexact in radix 10"
      (ns 1.5 10 5)
      (list 'raised 'restriction 'number->string 5))
(want "the precision is refused, exact in radix 16"
      (ns 255 16 4)
      (list 'raised 'restriction 'number->string 4))
(want "a bad radix is refused before the precision"
      (ns 1.5 3 5)
      (list 'raised 'assertion 'number->string 3))
(want "a non-number is refused before the precision"
      (ns 'n 10 5)
      (list 'raised 'assertion 'number->string 'n))
(want "a fourth argument is refused, &assertion, who number->string"
      (let ((r (ns 255 16 4 5)))
        (if (and (pair? r) (eq? (car r) 'raised)) (list (car r) (cadr r) (caddr r)) r))
      (list 'raised 'assertion 'number->string))

(display (if (null? fails) #t (reverse fails)))
