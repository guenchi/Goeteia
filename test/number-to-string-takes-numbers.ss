;; expect: 42 -7 1.5 1/3 1267650600228229401496703205376 | number->string number->string number->string number->string | (refused gltf "accessors[#t]")
;; number->string takes a number (ledger R106, batch M63).
;;
;; R6RS 11.7.4.4 wants a number, and Chez raises &assertion with who
;; number->string for anything else.  goeteia's number->string displayed
;; whatever it was given: (number->string 'sym) answered "sym", a string
;; came back as itself, #t as "#t".  The numbers print as before.
;;
;; The third part is gltf's: a refusal names the field it refuses by a
;; path of keys and indices, and the loader puts an index into that path
;; before it has checked it, so an index that is not a number reached
;; number->string there.  It must still be refused in gltf's name, with
;; the path spelled as before, after number->string stops taking it.
;;
;; ON THE TREE BEFORE THE CHANGE (10dca41) the second part reads
;; "accepted accepted accepted accepted" and the rest as above.
(import (rnrs) (gfx gltf))
(define (show x) (display x) (display " "))
(show (number->string 42))
(show (number->string -7))
(show (number->string 1.5))
(show (number->string 1/3))
(display (number->string 1267650600228229401496703205376))
(display " |")
(define (who-of thunk)
  (guard (e ((assertion-violation? e)
             (if (who-condition? e) (condition-who e) 'no-who))
            (#t 'other))
    (thunk)
    'accepted))
(for-each (lambda (x) (display " ") (display (who-of (lambda () (number->string x)))))
          (list 'sym "str" #t '(1)))
(display " | ")

(let ((need (- 400000 (* 65536 (%mem-size)))))
  (when (> need 0) (%mem-grow (quotient (+ need 65535) 65536))))
(define BASE 8192)
(define bin (u8-list->bytevector '(0 0 0 0 0 0 0 0 0 0 0 0 0 0 128 63 0 0 0 0 0 0 0 0 0 0 0 0 0 0 128 63 0 0 0 0 0 0 128 63 0 0 128 63 0 0 0 0 0 0 0 0 0 0 0 0 0 0 128 63 0 0 0 0 0 0 0 0 0 0 128 63 0 0 0 0 0 0 0 0 0 0 128 63 0 0 0 0 0 0 0 0 0 0 128 63 0 0 1 0 2 0 2 0 1 0 3 0)))
(define (put-u8! at v) (%mem-u8-set! at v))
(define (put-u32! at v)
  (put-u8! at (bitwise-and v 255))
  (put-u8! (+ at 1) (bitwise-and (bitwise-arithmetic-shift-right v 8) 255))
  (put-u8! (+ at 2) (bitwise-and (bitwise-arithmetic-shift-right v 16) 255))
  (put-u8! (+ at 3) (bitwise-and (bitwise-arithmetic-shift-right v 24) 255)))
(define (put-bytes! at bv)
  (let loop ((i 0))
    (when (< i (bytevector-length bv))
      (put-u8! (+ at i) (bytevector-u8-ref bv i))
      (loop (+ i 1)))))
;; a GLB of json and the fixture's BIN chunk (the one-quad GLB of
;; tools/mutation/fixtures.py), written at BASE: its length
(define (glb! json)
  (let* ((jb (string->utf8 json))
         (jl (* 4 (div (+ (bytevector-length jb) 3) 4)))
         (bl (bytevector-length bin))
         (total (+ 12 8 jl 8 bl)))
    (put-bytes! BASE (u8-list->bytevector '(103 108 84 70)))
    (put-u32! (+ BASE 4) 2)
    (put-u32! (+ BASE 8) total)
    (put-u32! (+ BASE 12) jl)
    (put-bytes! (+ BASE 16) (u8-list->bytevector '(74 83 79 78)))
    (put-bytes! (+ BASE 20) jb)
    (let pad ((i (bytevector-length jb)))
      (when (< i jl) (put-u8! (+ BASE 20 i) 32) (pad (+ i 1))))
    (put-u32! (+ BASE 20 jl) bl)
    (put-bytes! (+ BASE 24 jl) (u8-list->bytevector '(66 73 78 0)))
    (put-bytes! (+ BASE 28 jl) bin)
    total))
;; the fixture with its POSITION accessor index written as true
(define bad-index "{\"asset\":{\"version\":\"2.0\"},\"scene\":0,\"scenes\":[{\"nodes\":[0]}],\"nodes\":[{\"mesh\":0}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":true,\"NORMAL\":1},\"indices\":2}]}],\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\",\"min\":[0,0,0],\"max\":[1,1,0]},{\"bufferView\":1,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"},{\"bufferView\":2,\"componentType\":5123,\"count\":6,\"type\":\"SCALAR\"}],\"bufferViews\":[{\"buffer\":0,\"byteOffset\":0,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":48,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":96,\"byteLength\":12}],\"buffers\":[{\"byteLength\":108}]}")
(write
 (let ((n (glb! bad-index)))
   (guard (e ((and (who-condition? e) (irritants-condition? e)
                   (pair? (condition-irritants e)))
              (list 'refused (condition-who e) (car (condition-irritants e))))
             ((who-condition? e) (list 'refused (condition-who e)))
             (#t (list 'raised)))
     (length (gltf-prims (gltf-parse BASE n))))))
