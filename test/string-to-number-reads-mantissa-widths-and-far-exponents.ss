;; expect: #t
;; The mantissa width and the exponent limit (ledger R121, R122), through string->number and through read on a string
;; port, at run time, so stage0 and stage1 compile the same source.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m67-2026-12-18.md, the ruling as amended):
;;   A width |p (decimal digits) may follow any decimal the reader takes, in either part of a complex number; not a
;;     ratio, and not empty.  A nonempty width makes the number inexact; #e still gives the exact decimal.
;;   x|p is the exact value rounded to p significant bits, ties to even, and then to the nearest double; p = 0 is
;;     0.0; #e on all-zero digits is exact 0 past the limit too -- all as Chez 10.1.0,
;;     because stage0 reads source with Chez's reader and the two compilers must build the same program.
;;   A bar that does not make the token a number keeps the meaning it has today: "1.5|53|53" stays the symbol 1.55353,
;;     "1|x|" the symbol 1x, and "1.5|", "1.5|5x", "1/2|53", "1.5|+53" and "1.5|53i" stay lexical errors.
;;   A width above 10000 is refused, as the exponent limit is: &implementation-restriction from string->number, a
;;     lexical error from read (Chez has no bound).  #e keeps the width (Chez): "#e0.1|24" is 13421773/134217728.
;;   An inexact text whose magnitude is surely outside a double's range answers +-inf.0 or +-0.0 without exact
;;     arithmetic, past the exponent limit too; all digits zero answers +-0.0.  #e past the limit stays refused:
;;     &implementation-restriction from string->number, a lexical error from read.
;;
;; Every expected answer is Chez's (cells-r1/derive.out), printed by goeteia's number->string, which writes no width
;; where Chez writes one for a subnormal ("5e-324|1"), except the kept bars above (master's own answers,
;; probes/master-p2.out) and the #e refusals.
;;
;; The CONTROL rows are answers that master 0f6f68a already gives and that must not change: the exponent edges
;; within the limit, the kept bars, and the refusals.
;;
;; ON THE TREE BEFORE THE CHANGE (0f6f68a) every row but the CONTROL rows fails: no width is read, and every text past
;; the exponent limit is refused.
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
(define (text x)
  (if (number? x)
      (string-append (number->string x) (if (exact? x) " exact" " inexact"))
      x))
(define (s1 t)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (car (condition-irritants e))))))
    (text (string->number t))))
(define (rd t)
  (guard (e (#t (list 'raised (kind e))))
    (text (read (open-string-input-port t)))))
;; the constructed long texts: a refusal is answered by its kind, who, and whether the irritant is the text itself
(define (s1-long t)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (equal? (car (condition-irritants e)) t)))))
    (text (string->number t))))
;; m is the leading digit's place after the exponent: 10320 ones then e-10010 put it at 10319 - 10010 = 309
(define big309 (string-append (make-string 10320 #\1) "e-10010"))
(define big308 (string-append (make-string 10320 #\1) "e-10011"))
;; 324 zeros after the point then a 1 put it at -325; 9700 more digits make the scale past the limit
(define small325 (string-append "0." (make-string 324 #\0) "1" (make-string 9700 #\1)))
(define small324 (string-append "0." (make-string 323 #\0) "1" (make-string 9700 #\1)))
;; 10300 hex digits f then s-273b (10043) put it at 10299 - 10043 = 256; s-273c at 255
(define hex256 (string-append "#x" (make-string 10300 #\f) "s-273b"))
(define hex255 (string-append "#x" (make-string 10300 #\f) "s-273c"))

(want "s2n: width after a point"
      (s1 "1.5|53")
      "1.5 inexact")
(want "read: width after a point"
      (rd "1.5|53")
      "1.5 inexact")
(want "s2n: width after an integer"
      (s1 "1|53")
      "1.0 inexact")
(want "read: width after an integer"
      (rd "1|53")
      "1.0 inexact")
(want "s2n: width after an exponent"
      (s1 "1e3|53")
      "1000.0 inexact")
(want "read: width after an exponent"
      (rd "1e3|53")
      "1000.0 inexact")
(want "s2n: width 24 on 1.5"
      (s1 "1.5|24")
      "1.5 inexact")
(want "read: width 24 on 1.5"
      (rd "1.5|24")
      "1.5 inexact")
(want "s2n: width 24 on 0.1"
      (s1 "0.1|24")
      "0.10000000149011612 inexact")
(want "read: width 24 on 0.1"
      (rd "0.1|24")
      "0.10000000149011612 inexact")
(want "s2n: width 0"
      (s1 "1.5|0")
      "0.0 inexact")
(want "read: width 0"
      (rd "1.5|0")
      "0.0 inexact")
(want "s2n: width 64"
      (s1 "0.1|64")
      "0.1 inexact")
(want "read: width 64"
      (rd "0.1|64")
      "0.1 inexact")
(want "s2n: hex width"
      (s1 "#x1.8|11")
      "1.5 inexact")
(want "read: hex width"
      (rd "#x1.8|11")
      "1.5 inexact")
(want "s2n: binary width"
      (s1 "#b1.1|53")
      "1.5 inexact")
(want "read: binary width"
      (rd "#b1.1|53")
      "1.5 inexact")
(want "s2n: negative with a width"
      (s1 "-2.5|53")
      "-2.5 inexact")
(want "read: negative with a width"
      (rd "-2.5|53")
      "-2.5 inexact")
(want "s2n: exact with a width"
      (s1 "#e1.5|53")
      "3/2 exact")
(want "read: exact with a width"
      (rd "#e1.5|53")
      "3/2 exact")
(want "s2n: inexact with a width"
      (s1 "#i1|53")
      "1.0 inexact")
(want "read: inexact with a width"
      (rd "#i1|53")
      "1.0 inexact")
(want "CONTROL s2n: width after a ratio"
      (s1 "1/2|53")
      #f)
(want "CONTROL read: width after a ratio"
      (rd "1/2|53")
      '(raised lexical))
(want "CONTROL s2n: empty width"
      (s1 "1.5|")
      #f)
(want "CONTROL read: empty width"
      (rd "1.5|")
      '(raised lexical))
(want "CONTROL s2n: width then junk"
      (s1 "1.5|5x")
      #f)
(want "CONTROL read: width then junk"
      (rd "1.5|5x")
      '(raised lexical))
(want "CONTROL s2n: two widths"
      (s1 "1.5|53|53")
      #f)
(want "CONTROL read: two widths"
      (rd "1.5|53|53")
      (string->symbol "1.55353"))
(want "CONTROL s2n: width with a sign"
      (s1 "1.5|+53")
      #f)
(want "CONTROL read: width with a sign"
      (rd "1.5|+53")
      '(raised lexical))
(want "s2n: pure imaginary width"
      (s1 "+1.5|53i")
      "0.0+1.5i inexact")
(want "read: pure imaginary width"
      (rd "+1.5|53i")
      "0.0+1.5i inexact")
(want "s2n: complex width"
      (s1 "1+1.5|53i")
      "1.0+1.5i inexact")
(want "read: complex width"
      (rd "1+1.5|53i")
      "1.0+1.5i inexact")
(want "s2n: complex width on both"
      (s1 "1.5|53+2|53i")
      "1.5+2.0i inexact")
(want "read: complex width on both"
      (rd "1.5|53+2|53i")
      "1.5+2.0i inexact")
(want "CONTROL s2n: width before i without sign"
      (s1 "1.5|53i")
      #f)
(want "CONTROL read: width before i without sign"
      (rd "1.5|53i")
      '(raised lexical))
(want "CONTROL s2n: 1e308"
      (s1 "1e308")
      "1e308 inexact")
(want "CONTROL read: 1e308"
      (rd "1e308")
      "1e308 inexact")
(want "CONTROL s2n: 1e309"
      (s1 "1e309")
      "+inf.0 inexact")
(want "CONTROL read: 1e309"
      (rd "1e309")
      "+inf.0 inexact")
(want "CONTROL s2n: largest double"
      (s1 "1.7976931348623157e308")
      "1.7976931348623157e308 inexact")
(want "CONTROL read: largest double"
      (rd "1.7976931348623157e308")
      "1.7976931348623157e308 inexact")
(want "CONTROL s2n: past the largest"
      (s1 "1.7976931348623159e308")
      "+inf.0 inexact")
(want "CONTROL read: past the largest"
      (rd "1.7976931348623159e308")
      "+inf.0 inexact")
(want "CONTROL s2n: 0.0001e313"
      (s1 "0.0001e313")
      "+inf.0 inexact")
(want "CONTROL read: 0.0001e313"
      (rd "0.0001e313")
      "+inf.0 inexact")
(want "CONTROL s2n: 0.0001e312"
      (s1 "0.0001e312")
      "1e308 inexact")
(want "CONTROL read: 0.0001e312"
      (rd "0.0001e312")
      "1e308 inexact")
(want "CONTROL s2n: least subnormal"
      (s1 "5e-324")
      "5e-324 inexact")
(want "CONTROL read: least subnormal"
      (rd "5e-324")
      "5e-324 inexact")
(want "CONTROL s2n: just above half"
      (s1 "2.4703282292062328e-324")
      "5e-324 inexact")
(want "CONTROL read: just above half"
      (rd "2.4703282292062328e-324")
      "5e-324 inexact")
(want "CONTROL s2n: just below half"
      (s1 "2.4703282292062327e-324")
      "0.0 inexact")
(want "CONTROL read: just below half"
      (rd "2.4703282292062327e-324")
      "0.0 inexact")
(want "CONTROL s2n: 1e-324"
      (s1 "1e-324")
      "0.0 inexact")
(want "CONTROL read: 1e-324"
      (rd "1e-324")
      "0.0 inexact")
(want "CONTROL s2n: 1e-400"
      (s1 "1e-400")
      "0.0 inexact")
(want "CONTROL read: 1e-400"
      (rd "1e-400")
      "0.0 inexact")
(want "s2n: past the limit"
      (s1 "1e99999")
      "+inf.0 inexact")
(want "read: past the limit"
      (rd "1e99999")
      "+inf.0 inexact")
(want "s2n: past the limit, small"
      (s1 "1e-99999")
      "0.0 inexact")
(want "read: past the limit, small"
      (rd "1e-99999")
      "0.0 inexact")
(want "s2n: zero past the limit"
      (s1 "0e99999")
      "0.0 inexact")
(want "read: zero past the limit"
      (rd "0e99999")
      "0.0 inexact")
(want "s2n: negative zero past the limit"
      (s1 "-0e99999")
      "-0.0 inexact")
(want "read: negative zero past the limit"
      (rd "-0e99999")
      "-0.0 inexact")
(want "s2n: negative past the limit"
      (s1 "-1e99999")
      "-inf.0 inexact")
(want "read: negative past the limit"
      (rd "-1e99999")
      "-inf.0 inexact")
(want "s2n: negative small past the limit"
      (s1 "-1e-99999")
      "-0.0 inexact")
(want "read: negative small past the limit"
      (rd "-1e-99999")
      "-0.0 inexact")
(want "s2n: inexact past the limit"
      (s1 "#i1e99999")
      "+inf.0 inexact")
(want "read: inexact past the limit"
      (rd "#i1e99999")
      "+inf.0 inexact")
(want "s2n: point past the limit"
      (s1 "1.5e99999")
      "+inf.0 inexact")
(want "read: point past the limit"
      (rd "1.5e99999")
      "+inf.0 inexact")
(want "s2n: 10001"
      (s1 "1e10001")
      "+inf.0 inexact")
(want "read: 10001"
      (rd "1e10001")
      "+inf.0 inexact")
(want "s2n: -10001"
      (s1 "1e-10001")
      "0.0 inexact")
(want "read: -10001"
      (rd "1e-10001")
      "0.0 inexact")
(want "CONTROL s2n: binary past the limit"
      (s1 "#b1e99999")
      #f)
(want "CONTROL read: binary past the limit"
      (rd "#b1e99999")
      '(raised lexical))
(want "s2n: hex past the limit"
      (s1 "#x1s99999")
      "+inf.0 inexact")
(want "read: hex past the limit"
      (rd "#x1s99999")
      "+inf.0 inexact")
(want "CONTROL s2n: octal past the limit"
      (s1 "#o1e99999")
      #f)
(want "CONTROL read: octal past the limit"
      (rd "#o1e99999")
      '(raised lexical))
(want "CONTROL s2n: binary at the overflow bound"
      (s1 "#b1e1024")
      #f)
(want "CONTROL read: binary at the overflow bound"
      (rd "#b1e1024")
      '(raised lexical))
(want "CONTROL s2n: binary below it"
      (s1 "#b1e1023")
      #f)
(want "CONTROL read: binary below it"
      (rd "#b1e1023")
      '(raised lexical))
(want "CONTROL s2n: binary underflow bound"
      (s1 "#b1e-1076")
      #f)
(want "CONTROL read: binary underflow bound"
      (rd "#b1e-1076")
      '(raised lexical))
(want "CONTROL s2n: binary above it"
      (s1 "#b1e-1075")
      #f)
(want "CONTROL read: binary above it"
      (rd "#b1e-1075")
      '(raised lexical))
(want "CONTROL s2n: binary least subnormal"
      (s1 "#b1e-1074")
      #f)
(want "CONTROL read: binary least subnormal"
      (rd "#b1e-1074")
      '(raised lexical))
(want "s2n: complex past the limit"
      (s1 "1e99999+1e-99999i")
      "+inf.0+0.0i inexact")
(want "read: complex past the limit"
      (rd "1e99999+1e-99999i")
      "+inf.0+0.0i inexact")
(want "s2n: width past the limit"
      (s1 "1e99999|53")
      "+inf.0 inexact")
(want "read: width past the limit"
      (rd "1e99999|53")
      "+inf.0 inexact")
(want "CONTROL s2n: binary 2^1024"
      (s1 "#b1e10000000000")
      "+inf.0 inexact")
(want "CONTROL read: binary 2^1024"
      (rd "#b1e10000000000")
      "+inf.0 inexact")
(want "CONTROL s2n: binary 2^1023"
      (s1 "#b1e1111111111")
      "8.98846567431158e307 inexact")
(want "CONTROL read: binary 2^1023"
      (rd "#b1e1111111111")
      "8.98846567431158e307 inexact")
(want "CONTROL s2n: binary 2^-1076"
      (s1 "#b1e-10000110100")
      "0.0 inexact")
(want "CONTROL read: binary 2^-1076"
      (rd "#b1e-10000110100")
      "0.0 inexact")
(want "CONTROL s2n: binary 2^-1075"
      (s1 "#b1e-10000110011")
      "0.0 inexact")
(want "CONTROL read: binary 2^-1075"
      (rd "#b1e-10000110011")
      "0.0 inexact")
(want "CONTROL s2n: binary 2^-1074"
      (s1 "#b1e-10000110010")
      "5e-324 inexact")
(want "CONTROL read: binary 2^-1074"
      (rd "#b1e-10000110010")
      "5e-324 inexact")
(want "CONTROL s2n: octal 8^342"
      (s1 "#o1e526")
      "+inf.0 inexact")
(want "CONTROL read: octal 8^342"
      (rd "#o1e526")
      "+inf.0 inexact")
(want "CONTROL s2n: octal 8^341"
      (s1 "#o1e525")
      "8.98846567431158e307 inexact")
(want "CONTROL read: octal 8^341"
      (rd "#o1e525")
      "8.98846567431158e307 inexact")
(want "CONTROL s2n: octal 8^-360"
      (s1 "#o1e-550")
      "0.0 inexact")
(want "CONTROL read: octal 8^-360"
      (rd "#o1e-550")
      "0.0 inexact")
(want "CONTROL s2n: octal 8^-359"
      (s1 "#o1e-547")
      "0.0 inexact")
(want "CONTROL read: octal 8^-359"
      (rd "#o1e-547")
      "0.0 inexact")
(want "CONTROL s2n: hex 16^256"
      (s1 "#x1s100")
      "+inf.0 inexact")
(want "CONTROL read: hex 16^256"
      (rd "#x1s100")
      "+inf.0 inexact")
(want "CONTROL s2n: hex 16^255"
      (s1 "#x1sff")
      "1.1235582092889474e307 inexact")
(want "CONTROL read: hex 16^255"
      (rd "#x1sff")
      "1.1235582092889474e307 inexact")
(want "CONTROL s2n: hex 16^-270"
      (s1 "#x1s-10e")
      "0.0 inexact")
(want "CONTROL read: hex 16^-270"
      (rd "#x1s-10e")
      "0.0 inexact")
(want "CONTROL s2n: hex 16^-269"
      (s1 "#x1s-10d")
      "0.0 inexact")
(want "CONTROL read: hex 16^-269"
      (rd "#x1s-10d")
      "0.0 inexact")
(want "CONTROL s2n: hex 16^-268"
      (s1 "#x1s-10c")
      "2e-323 inexact")
(want "CONTROL read: hex 16^-268"
      (rd "#x1s-10c")
      "2e-323 inexact")
(want "CONTROL s2n: decimal m=-325"
      (s1 "1e-325")
      "0.0 inexact")
(want "CONTROL read: decimal m=-325"
      (rd "1e-325")
      "0.0 inexact")
(want "CONTROL s2n: decimal m=-324 tie side"
      (s1 "2.5e-324")
      "5e-324 inexact")
(want "CONTROL read: decimal m=-324 tie side"
      (rd "2.5e-324")
      "5e-324 inexact")
(want "s2n: hex far"
      (s1 "#x1s99999")
      "+inf.0 inexact")
(want "read: hex far"
      (rd "#x1s99999")
      "+inf.0 inexact")
(want "s2n: hex far small"
      (s1 "#x1s-99999")
      "0.0 inexact")
(want "read: hex far small"
      (rd "#x1s-99999")
      "0.0 inexact")
(want "s2n: binary far"
      (s1 "#b1e1111111111111111")
      "+inf.0 inexact")
(want "read: binary far"
      (rd "#b1e1111111111111111")
      "+inf.0 inexact")
(want "s2n: binary far small"
      (s1 "#b1e-1111111111111111")
      "0.0 inexact")
(want "read: binary far small"
      (rd "#b1e-1111111111111111")
      "0.0 inexact")
(want "s2n: width 1 on 1.5"
      (s1 "1.5|1")
      "2.0 inexact")
(want "read: width 1 on 1.5"
      (rd "1.5|1")
      "2.0 inexact")
(want "s2n: width 1 on 1.25"
      (s1 "1.25|1")
      "1.0 inexact")
(want "read: width 1 on 1.25"
      (rd "1.25|1")
      "1.0 inexact")
(want "s2n: width 1 on 3"
      (s1 "3|1")
      "4.0 inexact")
(want "read: width 1 on 3"
      (rd "3|1")
      "4.0 inexact")
(want "s2n: width 1 on 0.1"
      (s1 "0.1|1")
      "0.125 inexact")
(want "read: width 1 on 0.1"
      (rd "0.1|1")
      "0.125 inexact")
(want "s2n: width 2 on 0.1"
      (s1 "0.1|2")
      "0.09375 inexact")
(want "read: width 2 on 0.1"
      (rd "0.1|2")
      "0.09375 inexact")
(want "s2n: width 0 on 2"
      (s1 "2|0")
      "0.0 inexact")
(want "read: width 0 on 2"
      (rd "2|0")
      "0.0 inexact")
(want "s2n: subnormal width 24"
      (s1 "1e-320|24")
      "1e-320 inexact")
(want "read: subnormal width 24"
      (rd "1e-320|24")
      "1e-320 inexact")
(want "s2n: subnormal width 1"
      (s1 "4.9e-324|1")
      "5e-324 inexact")
(want "read: subnormal width 1"
      (rd "4.9e-324|1")
      "5e-324 inexact")
(want "s2n: one rounding, not two"
      (s1 "1.00000005960464477539062582718061255302767487140869206996285356581211090087890625|24")
      "1.0000001192092896 inexact")
(want "read: one rounding, not two"
      (rd "1.00000005960464477539062582718061255302767487140869206996285356581211090087890625|24")
      "1.0000001192092896 inexact")
(want "s2n: #e keeps a width of 0"
      (s1 "#e1.5|0")
      "0 exact")
(want "read: #e keeps a width of 0"
      (rd "#e1.5|0")
      "0 exact")
(want "s2n: #e keeps a width of 1"
      (s1 "#e1.5|1")
      "2 exact")
(want "read: #e keeps a width of 1"
      (rd "#e1.5|1")
      "2 exact")
(want "s2n: #e keeps a width of 24"
      (s1 "#e0.1|24")
      "13421773/134217728 exact")
(want "read: #e keeps a width of 24"
      (rd "#e0.1|24")
      "13421773/134217728 exact")
(want "s2n: #e keeps a width of 60"
      (s1 "#e0.1|60")
      "922337203685477581/9223372036854775808 exact")
(want "read: #e keeps a width of 60"
      (rd "#e0.1|60")
      "922337203685477581/9223372036854775808 exact")
(want "s2n: a subnormal, two roundings"
      (s1 "7.36e-324|2")
      "1e-323 inexact")
(want "read: a subnormal, two roundings"
      (rd "7.36e-324|2")
      "1e-323 inexact")
(want "s2n: a subnormal tie, width 1"
      (s1 "2.5e-324|1")
      "0.0 inexact")
(want "read: a subnormal tie, width 1"
      (rd "2.5e-324|1")
      "0.0 inexact")
(want "s2n: two roundings at 54"
      (s1 "1.00000000000000016653345286659286851051707534221435480503714643418788909912109375|54")
      "1.0 inexact")
(want "read: two roundings at 54"
      (rd "1.00000000000000016653345286659286851051707534221435480503714643418788909912109375|54")
      "1.0 inexact")
(want "s2n: the same at 53"
      (s1 "1.00000000000000016653345286659286851051707534221435480503714643418788909912109375|53")
      "1.0000000000000002 inexact")
(want "read: the same at 53"
      (rd "1.00000000000000016653345286659286851051707534221435480503714643418788909912109375|53")
      "1.0000000000000002 inexact")
(want "s2n: a width at the bound"
      (s1 "0.1|10000")
      "0.1 inexact")
(want "read: a width at the bound"
      (rd "0.1|10000")
      "0.1 inexact")
(want "s2n: #e zero past the limit"
      (s1 "#e0e99999")
      "0 exact")
(want "read: #e zero past the limit"
      (rd "#e0e99999")
      "0 exact")
(want "s2n: #e negative zero past the limit"
      (s1 "#e-0e99999")
      "0 exact")
(want "read: #e negative zero past the limit"
      (rd "#e-0e99999")
      "0 exact")
(want "s2n: a width of 0 on 1e2000"
      (s1 "1e2000|0")
      "0.0 inexact")
(want "read: a width of 0 on 1e2000"
      (rd "1e2000|0")
      "0.0 inexact")
(want "CONTROL s2n: an exact text past the limit is refused"
      (s1 "#e1e99999")
      (list 'raised 'restriction 'string->number "#e1e99999"))
(want "CONTROL read: an exact text past the limit is refused, a lexical error as before"
      (rd "#e1e99999")
      '(raised lexical))
(want "CONTROL s2n: an exact small text past the limit is refused"
      (s1 "#e1e-99999")
      (list 'raised 'restriction 'string->number "#e1e-99999"))
(want "CONTROL read: an exact small text past the limit is refused, a lexical error as before"
      (rd "#e1e-99999")
      '(raised lexical))
(want "s2n: a width past the bound (10000) is refused"
      (s1 "0.1|10001")
      (list 'raised 'restriction 'string->number "0.1|10001"))
(want "CONTROL read: a width past the bound (10000) is refused, a lexical error"
      (rd "0.1|10001")
      '(raised lexical))
(want "s2n, a long mantissa past the limit: decimal overflow bound m = 309"
      (s1-long big309)
      "+inf.0 inexact")
(want "CONTROL s2n, a long mantissa past the limit: one inside it, m = 308, stays refused"
      (s1-long big308)
      (list 'raised 'restriction 'string->number #t))
(want "s2n, a long mantissa past the limit: decimal underflow bound m = -325"
      (s1-long small325)
      "0.0 inexact")
(want "CONTROL s2n, a long mantissa past the limit: one inside it, m = -324, stays refused"
      (s1-long small324)
      (list 'raised 'restriction 'string->number #t))
(want "s2n, a long mantissa past the limit: hex overflow bound m = 256"
      (s1-long hex256)
      "+inf.0 inexact")
(want "CONTROL s2n, a long mantissa past the limit: one inside it, m = 255, stays refused"
      (s1-long hex255)
      (list 'raised 'restriction 'string->number #t))
(want "CONTROL read: 1|x| stays the symbol 1x"
      (rd "1|x|")
      (string->symbol "1x"))
(want "CONTROL s2n: 1|x| is not a number"
      (s1 "1|x|")
      #f)
(want "CONTROL read: |1x| stays the symbol 1x"
      (rd "|1x|")
      (string->symbol "1x"))
(want "CONTROL s2n: |1x| is not a number"
      (s1 "|1x|")
      #f)

(display (if (null? fails) #t (reverse fails)))
