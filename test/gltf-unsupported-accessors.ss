;; expect: #t
;; What (gfx gltf) does not read is refused as not supported, in gltf's
;; name, rather than as a malformed file or silently (ledger R98, batch
;; M55b amendment 1).  glTF 2.0 lets an accessor have no bufferView (its
;; elements are zeros, which sparse may then override) and lets any
;; accessor carry a sparse part that replaces some of its elements.
;; Neither is read here: without a bufferView the accessor used to be
;; indexed with #f, and a sparse part was ignored, so the geometry came out
;; as if the overrides were not there.
;;
;; The file is the one-quad GLB of tools/mutation/fixtures.py, with its
;; JSON chunk rewritten per row and its BIN chunk unchanged.
;;
;; ON THE TREE BEFORE THE CHANGE (e08ad4e) the sparse row decodes, and the
;; last row traps (the program ends there).
(import (rnrs) (gfx gltf))
(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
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
;; a GLB of json and the fixture's BIN chunk, written at BASE: its length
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
(define (outcome json)
  (let ((n (glb! json)))
    (guard (e ((and (who-condition? e) (message-condition? e))
               (list 'refused (condition-who e) (condition-message e)))
              (#t (list 'raised)))
      (length (gltf-prims (gltf-parse BASE n))))))
(define base "{\"asset\":{\"version\":\"2.0\"},\"scene\":0,\"scenes\":[{\"nodes\":[0]}],\"nodes\":[{\"mesh\":0}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0,\"NORMAL\":1},\"indices\":2}]}],\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\",\"min\":[0,0,0],\"max\":[1,1,0]},{\"bufferView\":1,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"},{\"bufferView\":2,\"componentType\":5123,\"count\":6,\"type\":\"SCALAR\"}],\"bufferViews\":[{\"buffer\":0,\"byteOffset\":0,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":48,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":96,\"byteLength\":12}],\"buffers\":[{\"byteLength\":108}]}")
(define sparse "{\"asset\":{\"version\":\"2.0\"},\"scene\":0,\"scenes\":[{\"nodes\":[0]}],\"nodes\":[{\"mesh\":0}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0,\"NORMAL\":1},\"indices\":2}]}],\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\",\"min\":[0,0,0],\"max\":[1,1,0],\"sparse\":{\"count\":1,\"indices\":{\"bufferView\":2,\"componentType\":5123},\"values\":{\"bufferView\":0}}},{\"bufferView\":1,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"},{\"bufferView\":2,\"componentType\":5123,\"count\":6,\"type\":\"SCALAR\"}],\"bufferViews\":[{\"buffer\":0,\"byteOffset\":0,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":48,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":96,\"byteLength\":12}],\"buffers\":[{\"byteLength\":108}]}")
(define no-buffer-view "{\"asset\":{\"version\":\"2.0\"},\"scene\":0,\"scenes\":[{\"nodes\":[0]}],\"nodes\":[{\"mesh\":0}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0,\"NORMAL\":1},\"indices\":2}]}],\"accessors\":[{\"componentType\":5126,\"count\":4,\"type\":\"VEC3\",\"min\":[0,0,0],\"max\":[1,1,0]},{\"bufferView\":1,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"},{\"bufferView\":2,\"componentType\":5123,\"count\":6,\"type\":\"SCALAR\"}],\"bufferViews\":[{\"buffer\":0,\"byteOffset\":0,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":48,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":96,\"byteLength\":12}],\"buffers\":[{\"byteLength\":108}]}")
(want 'the-fixture-decodes (outcome base) 1)
(want 'a-sparse-accessor-is-refused (outcome sparse)
      '(refused gltf "sparse accessor is not supported"))
(want 'an-accessor-without-a-buffer-view-is-refused (outcome no-buffer-view)
      '(refused gltf "accessor without a bufferView is not supported"))
(display (if (null? fails) #t (reverse fails)))
