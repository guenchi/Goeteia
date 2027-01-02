;; expect: #t
;; sqrt of a non-real argument (ledger R135), at run time.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m73-2027-01-02.md, the ruling):
;;   An exact complex that is the square of an exact complex has that root, exact, with a positive real part.
;;   Any other exact complex has an inexact root.  Each part is within 86/100 of a unit of the true part, or 93/100
;;     for a part at or below 2^-1022.  A part is +inf.0 only when the true part is past the largest double or
;;     within a unit of it.
;;   An inexact complex with finite parts has a root computed in IEEE operations only.  The part taken first, the
;;     real one unless the argument's real part is below 0.0, is within 3 units of the true part and the other
;;     within 4.  No part overflows.
;;   For an argument with no NaN part, the real part never has its sign bit set, and the imaginary part has the
;;     sign bit of the argument's imaginary part, a negative zero included.
;;   Zeros, infinities and NaNs follow C99 G.6.4.2.
;;   A "unit" of a flonum is the distance between the doubles of its binade, and 2^-1074 for a subnormal or a zero.
;;
;; WHERE THE EXPECTED ANSWERS COME FROM.  A row named OURS expects the ruled method's answer, or this tree's
;; refusal, where Chez 10.1.0 answers something else; the comment above it gives Chez's.  Every other row expects
;; what Chez answers too.  Both readings are in the M73 archive: with sqrt bound to the method's prototype Chez
;; prints #t, and with its own sqrt Chez fails the OURS rows and no other.
;;
;; An expected answer is built as a number and written by the host.  A NaN part is compared as number->string
;; writes it, never by its bits.  The smallest and the largest doubles are built from exact powers of two.
;;
;; The "within" rows test accuracy with no reference root.  For g >= 0 the true real part of sqrt(X+Yi) is below g
;; exactly when 4g^4 - 4Xg^2 - Y^2 > 0, and the true imaginary part's magnitude likewise with +4X.  So "within n
;; units of the part c" is two sign tests, at |c| less n units and at |c| plus n units, taken in integers after the
;; denominators are cleared.  These rows check the contract on the arguments chosen; the bounds for every argument
;; are the proofs of the design, not the rows.
;;
;; The CONTROL rows are answers that master 93bf4b4 already gives and that must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (93bf4b4) every row but the CONTROL rows fails: sqrt refuses a non-real argument.
(import (rnrs))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
(define (kind e)
  (cond ((implementation-restriction-violation? e) 'restriction)
        ((lexical-violation? e) 'lexical)
        ((assertion-violation? e) 'assertion)
        (else 'other)))
(define (t x)
  (string-append (number->string x) (if (exact? x) " exact" " inexact")))
(define (raised e)
  (list 'raised (kind e)
        (and (who-condition? e) (condition-who e))
        (and (irritants-condition? e)
             (pair? (condition-irritants e))
             (car (condition-irritants e)))))
;; what (thunk) answers, written by t, or what it raises
(define (r thunk) (guard (e (#t (raised e))) (t (thunk))))
;; what (thunk) answers, or what it raises
(define (v thunk) (guard (e (#t (raised e))) (thunk)))

(define (rect x y) (make-rectangular x y))
(define (neg x) (fl* -1.0 x))
;; exact powers: 2^n for any integer n, and 10^n for n >= 0
(define (pow2 n)
  (if (< n 0)
      (/ 1 (bitwise-arithmetic-shift 1 (- 0 n)))
      (bitwise-arithmetic-shift 1 n)))
(define (pow10 n)
  (let loop ((i 0) (acc 1))
    (if (= i n) acc (loop (+ i 1) (* acc 10)))))
;; the exact square of a+bi, taken by parts
(define (square-of a b) (rect (- (* a a) (* b b)) (* 2 a b)))
(define fl-max (inexact (- (pow2 1024) (pow2 971))))
(define fl-min (inexact (pow2 -1074)))
(define fl-min-normal (inexact (pow2 -1022)))

;; ---- the accuracy test ----
;; the unit of the finite flonum c
(define (unit-of c)
  (if (fl=? c 0.0)
      (pow2 -1074)
      (let* ((E (abs (exact c))) (p (numerator E)) (q (denominator E))
             (L (- (bitwise-length p) (bitwise-length q)))
             (e (if (>= E (pow2 L)) L (- L 1))))
        (pow2 (- (max e -1022) 52)))))
;; the sign, -1, 0 or 1, of 4G^4 - 4 sx X G^2 - Y^2 at an exact G >= 0, with X = xn/xd and Y = yn/yd
(define (poly-sign xn xd yn yd sx G)
  (let* ((gn (numerator G)) (gd (denominator G))
         (gn2 (* gn gn)) (gd2 (* gd gd)) (yd2 (* yd yd))
         (p (- (* 4 gn2 gn2 xd yd2)
               (* sx 4 xn gn2 gd2 yd2)
               (* yn yn gd2 gd2 xd))))
    (cond ((< p 0) -1) ((> p 0) 1) (else 0))))
;; Is the true magnitude of a part of sqrt(X+Yi) strictly within n units of the part c?  sx is 1 for the real part
;; and -1 for the imaginary one.  An infinite c is right when the true part is above the largest double less one
;; unit.  A NaN is never right.
(define (part-within? X Y sx c n)
  (let ((xn (numerator X)) (xd (denominator X)) (yn (numerator Y)) (yd (denominator Y)))
    (cond ((not (fl=? c c)) #f)
          ((fl=? (flabs c) +inf.0)
           (eqv? (poly-sign xn xd yn yd sx (- (exact fl-max) (unit-of fl-max))) -1))
          (else
           (let* ((C (abs (exact c))) (d (* n (unit-of c))) (lo (- C d)) (hi (+ C d)))
             (and (or (< lo 0) (eqv? (poly-sign xn xd yn yd sx lo) -1))
                  (eqv? (poly-sign xn xd yn yd sx hi) 1)))))))
;; the sign bit of a flonum that is not a NaN: 1/-inf.0 is -0.0, so an infinity is compared directly
(define (sign-bit? c)
  (if (fl=? (flabs c) +inf.0) (fl<? c 0.0) (fl<? (fl/ 1.0 c) 0.0)))
;; Is w an inexact root of X+Yi, Y not 0, with the right signs and its parts within nr and ni units?
(define (root-within? X Y w nr ni)
  (let ((u (real-part w)) (v (imag-part w)))
    (and (flonum? u) (flonum? v)
         (not (sign-bit? u))
         (eq? (sign-bit? v) (< Y 0))
         (part-within? X Y 1 u nr)
         (part-within? X Y -1 v ni))))
;; the bound on a part of an exact argument's inexact root
(define (n-exact c) (if (and (flonum? c) (fl<? fl-min-normal (flabs c))) 86/100 93/100))
(define (within-exact? a b w)
  (root-within? a b w (n-exact (real-part w)) (n-exact (imag-part w))))
(define (within-inexact? x y w)
  (if (fl<? x 0.0)
      (root-within? (exact x) (exact y) w 4 3)
      (root-within? (exact x) (exact y) w 3 4)))

;; ---- A. exact roots ----
(want "A an exact root: +2i" (r (lambda () (sqrt (rect 0 2)))) (t (rect 1 1)))
(want "A an exact root: -2i" (r (lambda () (sqrt (rect 0 -2)))) (t (rect 1 -1)))
(want "A an exact root: +8i" (r (lambda () (sqrt (rect 0 8)))) (t (rect 2 2)))
(want "A an exact root: 3+4i" (r (lambda () (sqrt (rect 3 4)))) (t (rect 2 1)))
(want "A an exact root: 3-4i" (r (lambda () (sqrt (rect 3 -4)))) (t (rect 2 -1)))
(want "A an exact root: -3+4i" (r (lambda () (sqrt (rect -3 4)))) (t (rect 1 2)))
(want "A an exact root: -3-4i" (r (lambda () (sqrt (rect -3 -4)))) (t (rect 1 -2)))
(want "A an exact root: 5/4+3i" (r (lambda () (sqrt (rect 5/4 3)))) (t (rect 3/2 1)))
(want "A an exact root: -416/225-14/15i" (r (lambda () (sqrt (rect -416/225 -14/15)))) (t (rect 1/3 -7/5)))
(want "A an exact root: +1/2i" (r (lambda () (sqrt (rect 0 1/2)))) (t (rect 1/2 1/2)))
(want "A an exact root, past the double range: the square of 10^200+i"
      (r (lambda () (sqrt (square-of (pow10 200) 1)))) (t (rect (pow10 200) 1)))
(want "A an exact root, past the double range: the square of 1-10^200i"
      (r (lambda () (sqrt (square-of 1 (- 0 (pow10 200)))))) (t (rect 1 (- 0 (pow10 200)))))
(want "A an exact root: the square of (2^600+3i)/7"
      (r (lambda () (sqrt (square-of (/ (pow2 600) 7) 3/7)))) (t (rect (/ (pow2 600) 7) 3/7)))

;; ---- B. exact arguments with no exact root ----
;; Chez: 0.7071067811865476+0.7071067811865475i
(want "OURS B +i" (r (lambda () (sqrt (rect 0 1)))) (t (rect 0.7071067811865476 0.7071067811865476)))
(want "B within a unit: +i" (v (lambda () (within-exact? 0 1 (sqrt (rect 0 1))))) #t)
(want "B 1+i" (r (lambda () (sqrt (rect 1 1)))) (t (rect 1.09868411346781 0.45508986056222733)))
(want "B within a unit: 1+i" (v (lambda () (within-exact? 1 1 (sqrt (rect 1 1))))) #t)
(want "B -1-i" (r (lambda () (sqrt (rect -1 -1)))) (t (rect 0.45508986056222733 -1.09868411346781)))
(want "B within a unit: -1-i" (v (lambda () (within-exact? -1 -1 (sqrt (rect -1 -1))))) #t)
;; Chez: 1.67414922803554+0.8959774761298382i
(want "OURS B 2+3i" (r (lambda () (sqrt (rect 2 3)))) (t (rect 1.6741492280355401 0.8959774761298381)))
;; Chez's answer is over 86/100 of a unit from the true root in a part
(want "OURS B within a unit: 2+3i" (v (lambda () (within-exact? 2 3 (sqrt (rect 2 3))))) #t)
;; Chez: 0.600859159727283+0.166428352436847i
(want "OURS B 1/3+1/5i" (r (lambda () (sqrt (rect 1/3 1/5)))) (t (rect 0.6008591597272831 0.16642835243684698)))
;; Chez's answer is over 86/100 of a unit from the true root in a part
(want "OURS B within a unit: 1/3+1/5i" (v (lambda () (within-exact? 1/3 1/5 (sqrt (rect 1/3 1/5))))) #t)
;; the modulus 5 is exact and the half sum 9/2 is not a square
(want "B 4+3i" (r (lambda () (sqrt (rect 4 3)))) (t (rect 2.1213203435596424 0.7071067811865476)))
(want "B within a unit: 4+3i" (v (lambda () (within-exact? 4 3 (sqrt (rect 4 3))))) #t)
(want "B -4-3i" (r (lambda () (sqrt (rect -4 -3)))) (t (rect 0.7071067811865476 -2.1213203435596424)))
(want "B within a unit: -4-3i" (v (lambda () (within-exact? -4 -3 (sqrt (rect -4 -3))))) #t)
;; Chez: 1.09868411346781e200+4.550898605622274e199i
(want "OURS B past the double range: 10^400+10^400i"
      (r (lambda () (sqrt (rect (pow10 400) (pow10 400))))) (t (rect 1.09868411346781e200 4.550898605622273e199)))
(want "B within a unit: 10^400+10^400i"
      (v (lambda () (within-exact? (pow10 400) (pow10 400) (sqrt (rect (pow10 400) (pow10 400)))))) #t)
;; Chez: 0.0+1e200i, the real part lost
(want "OURS B parts far apart: -10^400+i"
      (r (lambda () (sqrt (rect (- 0 (pow10 400)) 1)))) (t (rect 5e-201 1e200)))
(want "OURS B within a unit: -10^400+i"
      (v (lambda () (within-exact? (- 0 (pow10 400)) 1 (sqrt (rect (- 0 (pow10 400)) 1))))) #t)
(want "B below the double range: 10^-400+10^-400i"
      (r (lambda () (sqrt (rect (/ 1 (pow10 400)) (/ 1 (pow10 400))))))
      (t (rect 1.0986841134678099e-200 4.550898605622274e-201)))
(want "B within a unit: 10^-400+10^-400i"
      (v (lambda () (within-exact? (/ 1 (pow10 400)) (/ 1 (pow10 400))
                                   (sqrt (rect (/ 1 (pow10 400)) (/ 1 (pow10 400))))))) #t)
(want "B a root past the largest double: 2^2200+i"
      (r (lambda () (sqrt (rect (pow2 2200) 1)))) (t (rect +inf.0 0.0)))
(want "B within a unit: 2^2200+i" (v (lambda () (within-exact? (pow2 2200) 1 (sqrt (rect (pow2 2200) 1))))) #t)
;; the true imaginary part, about -2^-1101, is below the smallest double: a zero, and it keeps the sign
(want "B a root past the largest double, the imaginary part a negative zero: 2^2200-i"
      (r (lambda () (sqrt (rect (pow2 2200) -1)))) (t (rect +inf.0 -0.0)))
(want "B within a unit: 2^2200-i" (v (lambda () (within-exact? (pow2 2200) -1 (sqrt (rect (pow2 2200) -1))))) #t)
(want "B a root past the largest double: -2^2200-i"
      (r (lambda () (sqrt (rect (- 0 (pow2 2200)) -1)))) (t (rect 0.0 -inf.0)))
(want "B within a unit: -2^2200-i"
      (v (lambda () (within-exact? (- 0 (pow2 2200)) -1 (sqrt (rect (- 0 (pow2 2200)) -1))))) #t)
;; A rational just below the modulus is 1 here, and the half sum it gives is the square of 759250125/2^30, yet the
;; argument is no square: the root is inexact.
(want "B no exact root, though a half sum is a square: 9092137/2^59+i"
      (r (lambda () (sqrt (rect (/ 9092137 (pow2 59)) 1)))) (t (rect 0.7071067811921239 0.7071067811809711)))
(want "B within a unit: 9092137/2^59+i"
      (v (lambda () (within-exact? (/ 9092137 (pow2 59)) 1 (sqrt (rect (/ 9092137 (pow2 59)) 1))))) #t)
(want "B a square moved by 2^-200: 3+2^-200+4i"
      (r (lambda () (sqrt (rect (+ 3 (pow2 -200)) 4)))) (t (rect 2.0 1.0)))
(want "B within a unit: 3+2^-200+4i"
      (v (lambda () (within-exact? (+ 3 (pow2 -200)) 4 (sqrt (rect (+ 3 (pow2 -200)) 4))))) #t)
;; The rational taken for the modulus is an integer root of at least 64 bits over a power of two.  With one bit
;; less the smaller part here ends in 248.
;; Chez: 12.601400549896537+10.236957351622248i, and the same two parts exchanged
(want "OURS B the modulus to 64 bits: 54+258i"
      (r (lambda () (sqrt (rect 54 258)))) (t (rect 12.601400549896539 10.236957351622246)))
(want "B within a unit: 54+258i" (v (lambda () (within-exact? 54 258 (sqrt (rect 54 258))))) #t)
(want "OURS B the modulus to 64 bits: -54+258i"
      (r (lambda () (sqrt (rect -54 258)))) (t (rect 10.236957351622246 12.601400549896539)))
(want "B within a unit: -54+258i" (v (lambda () (within-exact? -54 258 (sqrt (rect -54 258))))) #t)
;; The same argument times 2^56: the power of two is then 2^0, where the count of bits is rounded the other way.
;; With one bit less the smaller part ends in 7352705.
;; Chez: 3382662702.8501277+2747962314.7352705i, and the same two parts exchanged
(want "OURS B the modulus to 64 bits, a larger argument: 2^56 (54+258i)"
      (r (lambda () (sqrt (rect (* 54 (pow2 56)) (* 258 (pow2 56))))))
      (t (rect 3382662702.850128 2747962314.73527)))
(want "B within a unit: 2^56 (54+258i)"
      (v (lambda () (within-exact? (* 54 (pow2 56)) (* 258 (pow2 56))
                                   (sqrt (rect (* 54 (pow2 56)) (* 258 (pow2 56))))))) #t)
(want "OURS B the modulus to 64 bits, a larger argument: 2^56 (-54+258i)"
      (r (lambda () (sqrt (rect (* -54 (pow2 56)) (* 258 (pow2 56))))))
      (t (rect 2747962314.73527 3382662702.850128)))
(want "B within a unit: 2^56 (-54+258i)"
      (v (lambda () (within-exact? (* -54 (pow2 56)) (* 258 (pow2 56))
                                   (sqrt (rect (* -54 (pow2 56)) (* 258 (pow2 56))))))) #t)
;; Both parts of this root are subnormal, 3377699737305090 units of 2^-1074, and 0.875 of a unit from the true
;; part: over the 86/100 of a normal part and under the 93/100 of a subnormal one.
;; Chez: 3377699737305089 units in each part.
(define subnormal-root-arg
  (let* ((e (pow2 -52)) (n (+ (pow2 25) 3)))
    (* 2 (+ 9/4 (* (- (* 3 n) 2) e) (* e e)) (pow2 -2046))))
(want "OURS B a subnormal root: +2(9/4 + (3(2^25+3)-2)2^-52 + 2^-104)2^-2046i"
      (r (lambda () (sqrt (rect 0 subnormal-root-arg))))
      (t (rect (inexact (* 3377699737305090 (pow2 -1074))) (inexact (* 3377699737305090 (pow2 -1074))))))
(want "B within 93/100 of a unit: the subnormal root"
      (v (lambda () (within-exact? 0 subnormal-root-arg (sqrt (rect 0 subnormal-root-arg))))) #t)

;; ---- C. inexact arguments ----
(want "C 3.0+4.0i" (r (lambda () (sqrt (rect 3.0 4.0)))) (t (rect 2.0 1.0)))
(want "C within 3 and 4 units: 3.0+4.0i" (v (lambda () (within-inexact? 3.0 4.0 (sqrt (rect 3.0 4.0))))) #t)
(want "C -3.0-4.0i" (r (lambda () (sqrt (rect -3.0 -4.0)))) (t (rect 1.0 -2.0)))
(want "C within 3 and 4 units: -3.0-4.0i" (v (lambda () (within-inexact? -3.0 -4.0 (sqrt (rect -3.0 -4.0))))) #t)
;; Chez: 1.0000000000000002+0.9999999999999998i
(want "OURS C +2.0i" (r (lambda () (sqrt (rect 0.0 2.0)))) (t (rect 1.0 1.0)))
(want "C within 3 and 4 units: +2.0i" (v (lambda () (within-inexact? 0.0 2.0 (sqrt (rect 0.0 2.0))))) #t)
(want "C +1.0i" (r (lambda () (sqrt (rect 0.0 1.0)))) (t (rect 0.7071067811865476 0.7071067811865475)))
(want "C within 3 and 4 units: +1.0i" (v (lambda () (within-inexact? 0.0 1.0 (sqrt (rect 0.0 1.0))))) #t)
(want "C 1.0+1.0i" (r (lambda () (sqrt (rect 1.0 1.0)))) (t (rect 1.09868411346781 0.45508986056222733)))
(want "C within 3 and 4 units: 1.0+1.0i" (v (lambda () (within-inexact? 1.0 1.0 (sqrt (rect 1.0 1.0))))) #t)
;; Chez: 1.0986841134678101e154+4.550898605622273e153i
(want "OURS C no overflow on the way: 1e308+1e308i"
      (r (lambda () (sqrt (rect 1e308 1e308)))) (t (rect 1.09868411346781e154 4.5508986056222734e153)))
(want "C within 3 and 4 units: 1e308+1e308i"
      (v (lambda () (within-inexact? 1e308 1e308 (sqrt (rect 1e308 1e308))))) #t)
;; Chez: 1.4730945569055652e154 and 6.1017574412827024e153, in the same places and with the same signs
(want "OURS C the largest double in both parts"
      (r (lambda () (sqrt (rect fl-max fl-max)))) (t (rect 1.4730945569055655e154 6.101757441282702e153)))
(want "C within 3 and 4 units: the largest double in both parts"
      (v (lambda () (within-inexact? fl-max fl-max (sqrt (rect fl-max fl-max))))) #t)
(want "OURS C the largest double, the imaginary part negative"
      (r (lambda () (sqrt (rect fl-max (neg fl-max))))) (t (rect 1.4730945569055655e154 -6.101757441282702e153)))
(want "C within 3 and 4 units: the largest double, the imaginary part negative"
      (v (lambda () (within-inexact? fl-max (neg fl-max) (sqrt (rect fl-max (neg fl-max)))))) #t)
(want "OURS C the largest double, the real part negative"
      (r (lambda () (sqrt (rect (neg fl-max) fl-max)))) (t (rect 6.101757441282702e153 1.4730945569055655e154)))
(want "C within 3 and 4 units: the largest double, the real part negative"
      (v (lambda () (within-inexact? (neg fl-max) fl-max (sqrt (rect (neg fl-max) fl-max))))) #t)
(want "OURS C the largest double, both parts negative"
      (r (lambda () (sqrt (rect (neg fl-max) (neg fl-max)))))
      (t (rect 6.101757441282702e153 -1.4730945569055655e154)))
(want "C within 3 and 4 units: the largest double, both parts negative"
      (v (lambda () (within-inexact? (neg fl-max) (neg fl-max) (sqrt (rect (neg fl-max) (neg fl-max)))))) #t)
(want "C the smallest double in both parts"
      (r (lambda () (sqrt (rect fl-min fl-min)))) (t (rect 2.4421097261308304e-162 1.0115549693666347e-162)))
(want "C within 3 and 4 units: the smallest double in both parts"
      (v (lambda () (within-inexact? fl-min fl-min (sqrt (rect fl-min fl-min))))) #t)
(want "C the smallest double, the real part negative"
      (r (lambda () (sqrt (rect (neg fl-min) fl-min)))) (t (rect 1.0115549693666347e-162 2.4421097261308304e-162)))
(want "C within 3 and 4 units: the smallest double, the real part negative"
      (v (lambda () (within-inexact? (neg fl-min) fl-min (sqrt (rect (neg fl-min) fl-min))))) #t)
(want "C parts far apart: 1e308+1e-10i" (r (lambda () (sqrt (rect 1e308 1e-10)))) (t (rect 1e154 5e-165)))
(want "C within 3 and 4 units: 1e308+1e-10i"
      (v (lambda () (within-inexact? 1e308 1e-10 (sqrt (rect 1e308 1e-10))))) #t)
;; the true real part, 5e-451, is below the smallest double
(want "C a part below the smallest double: -1e300+1e-300i"
      (r (lambda () (sqrt (rect -1e300 1e-300)))) (t (rect 0.0 1e150)))
(want "C within 3 and 4 units: -1e300+1e-300i"
      (v (lambda () (within-inexact? -1e300 1e-300 (sqrt (rect -1e300 1e-300))))) #t)
(want "C parts far apart: -1.0+1e-300i" (r (lambda () (sqrt (rect -1.0 1e-300)))) (t (rect 5e-301 1.0)))
(want "C within 3 and 4 units: -1.0+1e-300i"
      (v (lambda () (within-inexact? -1.0 1e-300 (sqrt (rect -1.0 1e-300))))) #t)
(want "C subnormal parts: 1e-310-3e-320i"
      (r (lambda () (sqrt (rect 1e-310 -3e-320)))) (t (rect 9.999999999999986e-156 -1.4999833007740267e-165)))
(want "C within 3 and 4 units: 1e-310-3e-320i"
      (v (lambda () (within-inexact? 1e-310 -3e-320 (sqrt (rect 1e-310 -3e-320))))) #t)
;; The arguments are scaled when the larger part is above 2^500 or below 2^-500.  at-500 is 2^500 and above-500
;; the double after it; at-m500 is 2^-500 and below-m500 the double before it.
(define at-500 (inexact (pow2 500)))
(define above-500 (inexact (+ (pow2 500) (pow2 448))))
(define at-m500 (inexact (pow2 -500)))
(define below-m500 (inexact (- (pow2 -500) (pow2 -553))))
(want "C at the upper threshold: 2^500 + 3/4 2^500 i"
      (r (lambda () (sqrt (rect at-500 (fl* 0.75 at-500))))) (t (rect 1.9190008947061903e75 6.396669649020635e74)))
(want "C within 3 and 4 units: at the upper threshold"
      (v (lambda () (within-inexact? at-500 (fl* 0.75 at-500) (sqrt (rect at-500 (fl* 0.75 at-500)))))) #t)
;; Chez: 1.9190008947061903e75+6.396669649020635e74i
(want "OURS C above the upper threshold"
      (r (lambda () (sqrt (rect above-500 (fl* 0.75 at-500))))) (t (rect 1.9190008947061907e75 6.396669649020634e74)))
(want "C within 3 and 4 units: above the upper threshold"
      (v (lambda () (within-inexact? above-500 (fl* 0.75 at-500) (sqrt (rect above-500 (fl* 0.75 at-500)))))) #t)
(want "C above the upper threshold, both parts negative"
      (r (lambda () (sqrt (rect (fl* -0.75 at-500) (neg above-500)))))
      (t (rect 9.04625697166533e74 -1.8092513943330656e75)))
(want "C within 3 and 4 units: above the upper threshold, both parts negative"
      (v (lambda () (within-inexact? (fl* -0.75 at-500) (neg above-500)
                                     (sqrt (rect (fl* -0.75 at-500) (neg above-500)))))) #t)
(want "C at the lower threshold: 2^-500 + 3/4 2^-500 i"
      (r (lambda () (sqrt (rect at-m500 (fl* 0.75 at-m500)))))
      (t (rect 5.862425614826217e-76 1.9541418716087393e-76)))
(want "C within 3 and 4 units: at the lower threshold"
      (v (lambda () (within-inexact? at-m500 (fl* 0.75 at-m500) (sqrt (rect at-m500 (fl* 0.75 at-m500)))))) #t)
;; Chez: 5.862425614826216e-76+1.9541418716087396e-76i
(want "OURS C below the lower threshold"
      (r (lambda () (sqrt (rect below-m500 (fl* 0.75 at-m500)))))
      (t (rect 5.862425614826217e-76 1.9541418716087393e-76)))
(want "C within 3 and 4 units: below the lower threshold"
      (v (lambda () (within-inexact? below-m500 (fl* 0.75 at-m500) (sqrt (rect below-m500 (fl* 0.75 at-m500)))))) #t)
;; Chez: 2.7635739376302223e-76-5.527147875260444e-76i
(want "OURS C below the lower threshold, both parts negative"
      (r (lambda () (sqrt (rect (fl* -0.75 at-m500) (neg below-m500)))))
      (t (rect 2.763573937630222e-76 -5.527147875260445e-76)))
(want "C within 3 and 4 units: below the lower threshold, both parts negative"
      (v (lambda () (within-inexact? (fl* -0.75 at-m500) (neg below-m500)
                                     (sqrt (rect (fl* -0.75 at-m500) (neg below-m500)))))) #t)
;; the square of the imaginary part is 9 units of 2^-1076 and is computed as 8
(want "C a square that rounds in the subnormal range: 2^-500 + 3 2^-538 i"
      (r (lambda () (sqrt (rect at-m500 (inexact (* 3 (pow2 -538)))))))
      (t (rect 5.527147875260445e-76 3.016147025078923e-87)))
(want "C within 3 and 4 units: 2^-500 + 3 2^-538 i"
      (v (lambda () (within-inexact? at-m500 (inexact (* 3 (pow2 -538)))
                                     (sqrt (rect at-m500 (inexact (* 3 (pow2 -538)))))))) #t)

;; The scaled t is multiplied back, and the other part divides the unscaled b by it: scaled, a small b is subnormal
;; or a zero and bits are lost, though the true part is a normal double.
(want "C a small part beside a scaled one: 1e308+1e-130i"
      (r (lambda () (sqrt (rect 1e308 1e-130)))) (t (rect 1e154 5e-285)))
(want "C within 3 and 4 units: 1e308+1e-130i"
      (v (lambda () (within-inexact? 1e308 1e-130 (sqrt (rect 1e308 1e-130))))) #t)
(want "C a small part beside a scaled one: -1e308-1e-130i"
      (r (lambda () (sqrt (rect -1e308 -1e-130)))) (t (rect 5e-285 -1e154)))
(want "C within 3 and 4 units: -1e308-1e-130i"
      (v (lambda () (within-inexact? -1e308 -1e-130 (sqrt (rect -1e308 -1e-130))))) #t)
(want "C a small part beside a scaled one: 1e200+1.2345678901234567e-200i"
      (r (lambda () (sqrt (rect 1e200 1.2345678901234567e-200)))) (t (rect 1e100 6.172839450617284e-301)))
(want "C within 3 and 4 units: 1e200+1.2345678901234567e-200i"
      (v (lambda () (within-inexact? 1e200 1.2345678901234567e-200 (sqrt (rect 1e200 1.2345678901234567e-200))))) #t)
;; scaled by 2^-600 the imaginary part here is 2^-1075, which rounds to a zero
(want "C a small part beside a scaled one: 2^502 + 2^-475 i"
      (r (lambda () (sqrt (rect (inexact (pow2 502)) (inexact (pow2 -475))))))
      (t (rect (inexact (pow2 251)) (inexact (pow2 -727)))))
(want "C within 3 and 4 units: 2^502 + 2^-475 i"
      (v (lambda () (within-inexact? (inexact (pow2 502)) (inexact (pow2 -475))
                                     (sqrt (rect (inexact (pow2 502)) (inexact (pow2 -475))))))) #t)
;; Well inside the thresholds the arguments must still be scaled.  At 1.3e154 each square fits and their sum
;; overflows; at 2e-155 a square is subnormal.
(want "C a sum of squares that would overflow: 1.3e154+1.3e154i"
      (r (lambda () (sqrt (rect 1.3e154 1.3e154)))) (t (rect 1.2526926261228298e77 5.1888227522484497e76)))
(want "C within 3 and 4 units: 1.3e154+1.3e154i"
      (v (lambda () (within-inexact? 1.3e154 1.3e154 (sqrt (rect 1.3e154 1.3e154))))) #t)
(want "C a sum of squares that would overflow: -1.3e154+1.1e154i"
      (r (lambda () (sqrt (rect -1.3e154 1.1e154)))) (t (rect 4.4885333717854887e76 1.2253445712518254e77)))
(want "C within 3 and 4 units: -1.3e154+1.1e154i"
      (v (lambda () (within-inexact? -1.3e154 1.1e154 (sqrt (rect -1.3e154 1.1e154))))) #t)
(want "C a square that would be subnormal: 2e-155+1.3e-155i"
      (r (lambda () (sqrt (rect 2e-155 1.3e-155)))) (t (rect 4.682612565852162e-78 1.3881139873499447e-78)))
(want "C within 3 and 4 units: 2e-155+1.3e-155i"
      (v (lambda () (within-inexact? 2e-155 1.3e-155 (sqrt (rect 2e-155 1.3e-155))))) #t)
(want "C a square that would be subnormal: -2e-155+1.3e-155i"
      (r (lambda () (sqrt (rect -2e-155 1.3e-155)))) (t (rect 1.3881139873499447e-78 4.682612565852162e-78)))
(want "C within 3 and 4 units: -2e-155+1.3e-155i"
      (v (lambda () (within-inexact? -2e-155 1.3e-155 (sqrt (rect -2e-155 1.3e-155))))) #t)

;; ---- D. signs, and the real axis ----
(want "D above the cut: -4.0+0.0i" (r (lambda () (sqrt (rect -4.0 0.0)))) (t (rect 0.0 2.0)))
(want "D below the cut: -4.0-0.0i" (r (lambda () (sqrt (rect -4.0 -0.0)))) (t (rect 0.0 -2.0)))
(want "D 4.0+0.0i" (r (lambda () (sqrt (rect 4.0 0.0)))) (t (rect 2.0 0.0)))
(want "D 4.0-0.0i" (r (lambda () (sqrt (rect 4.0 -0.0)))) (t (rect 2.0 -0.0)))
(want "D -0.0+1.0i" (r (lambda () (sqrt (rect -0.0 1.0)))) (t (rect 0.7071067811865476 0.7071067811865475)))
(want "D a zero: 0.0+0.0i" (r (lambda () (sqrt (rect 0.0 0.0)))) (t (rect 0.0 0.0)))
(want "D a zero: -0.0+0.0i" (r (lambda () (sqrt (rect -0.0 0.0)))) (t (rect 0.0 0.0)))
(want "D a zero: 0.0-0.0i" (r (lambda () (sqrt (rect 0.0 -0.0)))) (t (rect 0.0 -0.0)))
(want "D a zero: -0.0-0.0i" (r (lambda () (sqrt (rect -0.0 -0.0)))) (t (rect 0.0 -0.0)))
(want "D the smallest double, negative, above the cut"
      (r (lambda () (sqrt (rect (neg fl-min) 0.0)))) (t (rect 0.0 (inexact (pow2 -537)))))
(want "D the smallest double, negative, below the cut"
      (r (lambda () (sqrt (rect (neg fl-min) -0.0)))) (t (rect 0.0 (neg (inexact (pow2 -537))))))
;; an exact part beside an inexact one makes an inexact complex
(want "D (make-rectangular -4 0.0) is inexact" (r (lambda () (sqrt (make-rectangular -4 0.0)))) (t (rect 0.0 2.0)))
(want "D (make-rectangular 0 -4.0) is inexact"
      (r (lambda () (sqrt (make-rectangular 0 -4.0)))) (t (rect 1.4142135623730951 -1.414213562373095)))

;; ---- E. infinities and NaNs ----
(want "E an infinite imaginary part: 1.0+inf.0i" (r (lambda () (sqrt (rect 1.0 +inf.0)))) (t (rect +inf.0 +inf.0)))
(want "E an infinite imaginary part: 1.0-inf.0i" (r (lambda () (sqrt (rect 1.0 -inf.0)))) (t (rect +inf.0 -inf.0)))
(want "E an infinite imaginary part: -0.0-inf.0i" (r (lambda () (sqrt (rect -0.0 -inf.0)))) (t (rect +inf.0 -inf.0)))
(want "E an infinite imaginary part: +inf.0+inf.0i"
      (r (lambda () (sqrt (rect +inf.0 +inf.0)))) (t (rect +inf.0 +inf.0)))
(want "E an infinite imaginary part: -inf.0+inf.0i"
      (r (lambda () (sqrt (rect -inf.0 +inf.0)))) (t (rect +inf.0 +inf.0)))
(want "E an infinite imaginary part: -inf.0-inf.0i"
      (r (lambda () (sqrt (rect -inf.0 -inf.0)))) (t (rect +inf.0 -inf.0)))
(want "E an infinite imaginary part before a NaN: +nan.0+inf.0i"
      (r (lambda () (sqrt (rect +nan.0 +inf.0)))) (t (rect +inf.0 +inf.0)))
(want "E an infinite imaginary part before a NaN: +nan.0-inf.0i"
      (r (lambda () (sqrt (rect +nan.0 -inf.0)))) (t (rect +inf.0 -inf.0)))
(want "E a NaN real part: +nan.0+1.0i" (r (lambda () (sqrt (rect +nan.0 1.0)))) (t (rect +nan.0 +nan.0)))
(want "E a NaN real part: +nan.0-1.0i" (r (lambda () (sqrt (rect +nan.0 -1.0)))) (t (rect +nan.0 +nan.0)))
(want "E a NaN real part, negated: -(+nan.0)+1.0i"
      (r (lambda () (sqrt (rect (neg +nan.0) 1.0)))) (t (rect +nan.0 +nan.0)))
(want "E a NaN real part: +nan.0+0.0i" (r (lambda () (sqrt (rect +nan.0 0.0)))) (t (rect +nan.0 +nan.0)))
(want "E two NaNs" (r (lambda () (sqrt (rect +nan.0 +nan.0)))) (t (rect +nan.0 +nan.0)))
(want "E +inf.0+1.0i" (r (lambda () (sqrt (rect +inf.0 1.0)))) (t (rect +inf.0 0.0)))
(want "E +inf.0-1.0i" (r (lambda () (sqrt (rect +inf.0 -1.0)))) (t (rect +inf.0 -0.0)))
(want "E +inf.0+0.0i" (r (lambda () (sqrt (rect +inf.0 0.0)))) (t (rect +inf.0 0.0)))
(want "E +inf.0-0.0i" (r (lambda () (sqrt (rect +inf.0 -0.0)))) (t (rect +inf.0 -0.0)))
(want "E +inf.0 with a NaN" (r (lambda () (sqrt (rect +inf.0 +nan.0)))) (t (rect +inf.0 +nan.0)))
(want "E -inf.0+1.0i" (r (lambda () (sqrt (rect -inf.0 1.0)))) (t (rect 0.0 +inf.0)))
(want "E -inf.0-1.0i" (r (lambda () (sqrt (rect -inf.0 -1.0)))) (t (rect 0.0 -inf.0)))
(want "E -inf.0+0.0i" (r (lambda () (sqrt (rect -inf.0 0.0)))) (t (rect 0.0 +inf.0)))
(want "E -inf.0-0.0i" (r (lambda () (sqrt (rect -inf.0 -0.0)))) (t (rect 0.0 -inf.0)))
(want "E -inf.0 with a NaN" (r (lambda () (sqrt (rect -inf.0 +nan.0)))) (t (rect +nan.0 +inf.0)))
(want "E -inf.0 with that NaN negated" (r (lambda () (sqrt (rect -inf.0 (neg +nan.0))))) (t (rect +nan.0 +inf.0)))
(want "E a NaN imaginary part: 1.0 with a NaN" (r (lambda () (sqrt (rect 1.0 +nan.0)))) (t (rect +nan.0 +nan.0)))
(want "E a NaN imaginary part: -1.0 with a NaN" (r (lambda () (sqrt (rect -1.0 +nan.0)))) (t (rect +nan.0 +nan.0)))

;; ---- conjugation, and the real axis ----
;; The arguments (x . y) for which the root of x-yi is not the root of x+yi with its imaginary part negated.  A
;; root whose imaginary part is not a flonum counts as one: fl* given anything else would end the program here.
(define (not-conjugate args)
  (let loop ((l args) (acc '()))
    (if (null? l)
        (reverse acc)
        (let* ((x (car (car l))) (y (cdr (car l)))
               (w (sqrt (rect x y)))
               (wc (sqrt (rect x (neg y)))))
          (loop (cdr l)
                (if (and (flonum? (imag-part w))
                         (equal? (t wc) (t (rect (real-part w) (neg (imag-part w))))))
                    acc
                    (cons (car l) acc)))))))
(want "D conjugating the argument conjugates the root: the arguments of C"
      (v (lambda ()
           (not-conjugate
            (list (cons 3.0 4.0) (cons -3.0 4.0) (cons 0.0 2.0) (cons 0.0 1.0) (cons 1.0 1.0) (cons 1e308 1e308)
                  (cons fl-max fl-max) (cons (neg fl-max) fl-max) (cons fl-min fl-min) (cons (neg fl-min) fl-min)
                  (cons 1e308 1e-10) (cons -1e300 1e-300) (cons -1.0 1e-300) (cons 1e-310 3e-320)
                  (cons -1e-310 3e-320) (cons at-500 (fl* 0.75 at-500)) (cons above-500 (fl* 0.75 at-500))
                  (cons (fl* -0.75 at-500) above-500) (cons at-m500 (fl* 0.75 at-m500))
                  (cons below-m500 (fl* 0.75 at-m500)) (cons (fl* -0.75 at-m500) below-m500)
                  (cons at-m500 (inexact (* 3 (pow2 -538)))) (cons 1e308 1e-130) (cons -1e308 1e-130)
                  (cons 1e200 1.2345678901234567e-200) (cons (inexact (pow2 502)) (inexact (pow2 -475)))
                  (cons 1.3e154 1.3e154) (cons -1.3e154 1.1e154) (cons 2e-155 1.3e-155)
                  (cons -2e-155 1.3e-155)))))
      '())
(want "D conjugating the argument conjugates the root: zeros and infinities"
      (v (lambda ()
           (not-conjugate
            (list (cons -4.0 0.0) (cons 4.0 0.0) (cons 0.0 0.0) (cons -0.0 0.0) (cons (neg fl-min) 0.0)
                  (cons 1.0 +inf.0) (cons -0.0 +inf.0) (cons +inf.0 +inf.0) (cons -inf.0 +inf.0)
                  (cons +inf.0 1.0) (cons +inf.0 0.0) (cons -inf.0 1.0) (cons -inf.0 0.0)))))
      '())
;; the flonums x for which (sqrt (make-rectangular x 0.0)) has not the parts (flsqrt |x|) and 0.0, in the order
;; the sign of x gives
(define (off-the-real-rule xs)
  (let loop ((l xs) (acc '()))
    (if (null? l)
        (reverse acc)
        (let* ((x (car l)) (s (flsqrt (flabs x))))
          (loop (cdr l)
                (if (equal? (t (sqrt (rect x 0.0))) (t (if (fl<? x 0.0) (rect 0.0 s) (rect s 0.0))))
                    acc
                    (cons x acc)))))))
(want "D on the real axis the root is the real one's"
      (v (lambda ()
           (off-the-real-rule
            (list fl-min (neg fl-min) fl-min-normal (neg fl-min-normal) 1e-310 -1e-310 1e-300 -1e-300 0.1 -0.1
                  1.0 -1.0 2.0 -2.0 3.0 -3.0 1e10 -1e10 at-500 above-500 (neg above-500) at-m500 below-m500
                  (neg below-m500) 1e300 -1e300 fl-max (neg fl-max) +inf.0 -inf.0))))
      '())

;; ---- F. generated inexact arguments, each within 3 and 4 units ----
(define lcg-state 424242424242)
(define two^64 (pow2 64))
(define (lcg!)
  (set! lcg-state (mod (+ (* lcg-state 6364136223846793005) 1442695040888963407) two^64))
  (bitwise-arithmetic-shift lcg-state -11))
(define (rnd n) (mod (lcg!) n))
;; a flonum with 53 random bits, a random sign, and its exponent drawn from emin to emax
(define (rand-fl emin emax)
  (let* ((mant (+ (pow2 52) (rnd (pow2 52))))
         (e (+ emin (rnd (+ 1 (- emax emin)))))
         (negative? (eqv? 0 (rnd 2)))
         (x (inexact (* mant (pow2 (- e 52))))))
    (if negative? (neg x) x)))
;; the arguments (x . y), among n that (gen) makes, whose root is not within the bounds
(define (outside n gen)
  (let loop ((i 0) (acc '()))
    (if (= i n)
        (reverse acc)
        (let* ((z (gen)) (x (car z)) (y (cdr z)))
          (loop (+ i 1)
                (if (within-inexact? x y (sqrt (rect x y))) acc (cons z acc)))))))
(want "F generated: exponents from -30 to 30"
      (v (lambda () (outside 8 (lambda () (let* ((x (rand-fl -30 30)) (y (rand-fl -30 30))) (cons x y)))))) '())
(want "F generated: exponents over the whole range"
      (v (lambda () (outside 8 (lambda () (let* ((x (rand-fl -1074 1023)) (y (rand-fl -1074 1023))) (cons x y))))))
      '())
(want "F generated: the imaginary part 1 to 60 binades smaller"
      (v (lambda ()
           (outside 8 (lambda ()
                        (let* ((e (- (rnd 1800) 900)) (x (rand-fl e e)) (y (rand-fl (- e 60) (- e 1))))
                          (cons x y))))))
      '())
(want "F generated: the top of the range"
      (v (lambda () (outside 8 (lambda () (let* ((x (rand-fl 1000 1023)) (y (rand-fl 1000 1023))) (cons x y))))))
      '())
(want "F generated: the bottom of the range"
      (v (lambda () (outside 8 (lambda () (let* ((x (rand-fl -1074 -1000)) (y (rand-fl -1074 -1000))) (cons x y))))))
      '())

;; ---- CONTROL ----
(want "CONTROL a negative flonum: -4.0" (r (lambda () (sqrt -4.0))) (t (rect 0.0 2.0)))
(want "CONTROL an exact negative square: -4" (r (lambda () (sqrt -4))) (t (rect 0 2)))
(want "CONTROL a flonum: 2.0" (r (lambda () (sqrt 2.0))) "1.4142135623730951 inexact")
(want "CONTROL not a number: 'a" (v (lambda () (sqrt 'a))) '(raised assertion sqrt a))
;; The whole refusal: its message and all its irritants.  Chez's message is "~s is not a number".
(want "OURS CONTROL not a number: the message and the irritants"
      (guard (e (#t (list (kind e)
                          (and (who-condition? e) (condition-who e))
                          (and (message-condition? e) (condition-message e))
                          (and (irritants-condition? e) (condition-irritants e)))))
        (sqrt 'a))
      '(assertion sqrt "not a number" (a)))

(display (if (null? fails) #t (reverse fails)))
