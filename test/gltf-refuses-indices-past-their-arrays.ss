;; expect: #t
;; An index the glTF loader keeps for later -- an animation channel's
;; target node, a skin's joints, a node's skin and camera, a texture's
;; image and sampler -- is checked at parse against the array it indexes,
;; and one past its array, or a node's skin that is not an index at all,
;; is refused there in gltf's name (ledger R98, batch M55b amendment 2).
;; Kept unchecked, the index traps where it is used: an animation aimed at
;; node 99 of one parses, and gltf-animate! then fails with "array element
;; access out of bounds" on both targets.  Each refused file has a twin
;; that differs only in that the index is in range, which must parse (the
;; animation's twin is also played).
;;
;; The file is the one-quad GLB of tools/mutation/fixtures.py, with its
;; JSON chunk written per row and its BIN chunk unchanged.
;;
;; ON THE TREE BEFORE THE CHANGE (07db9a0, and the M55b tree of 19:27)
;; every one of the seven files with an index out of range parses.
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

;; the fixture's document, with the nodes and anything else spliced in;
;; accessor 3 reads the first four floats of the positions as times
(define (doc nodes extra)
  (string-append
   "{\"asset\":{\"version\":\"2.0\"},\"scene\":0,\"scenes\":[{\"nodes\":[0]}],\"nodes\":" nodes ","
   "\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0,\"NORMAL\":1},\"indices\":2}]}],"
   "\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\",\"min\":[0,0,0],\"max\":[1,1,0]},"
   "{\"bufferView\":1,\"componentType\":5126,\"count\":4,\"type\":\"VEC3\"},"
   "{\"bufferView\":2,\"componentType\":5123,\"count\":6,\"type\":\"SCALAR\"},"
   "{\"bufferView\":0,\"componentType\":5126,\"count\":4,\"type\":\"SCALAR\"}],"
   extra
   "\"bufferViews\":[{\"buffer\":0,\"byteOffset\":0,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":48,\"byteLength\":48},{\"buffer\":0,\"byteOffset\":96,\"byteLength\":12}],"
   "\"buffers\":[{\"byteLength\":108}]}"))
(define (anim node)
  (string-append
   "\"animations\":[{\"samplers\":[{\"input\":3,\"output\":0}],"
   "\"channels\":[{\"sampler\":0,\"target\":{\"node\":" node ",\"path\":\"translation\"}}]}],"))
(define camera "\"cameras\":[{\"type\":\"perspective\",\"perspective\":{\"yfov\":1.0,\"znear\":0.1}}],")
(define (textures source sampler)
  (string-append
   "\"images\":[{\"bufferView\":2,\"mimeType\":\"image/png\"}],\"samplers\":[{}],"
   "\"textures\":[{\"source\":" source ",\"sampler\":" sampler "}],"))
(define plain "[{\"mesh\":0}]")
;; 'parsed, or (refused who); after runs on the parsed file
(define (outcome json after)
  (let ((n (glb! json)))
    (guard (e ((and (who-condition? e) (message-condition? e))
               (list 'refused (condition-who e)))
              (#t (list 'raised)))
      (let ((g (gltf-parse BASE n)))
        (after g)
        'parsed))))
(define (nothing g) #t)
(define (play g) (gltf-animate! g 0 0.5))

(want 'animation-target-node-in-range (outcome (doc plain (anim "0")) play) 'parsed)
(want 'animation-target-node-past-the-nodes (outcome (doc plain (anim "99")) nothing) '(refused gltf))
(want 'skin-joint-in-range (outcome (doc plain "\"skins\":[{\"joints\":[0]}],") nothing) 'parsed)
(want 'skin-joint-past-the-nodes (outcome (doc plain "\"skins\":[{\"joints\":[99]}],") nothing) '(refused gltf))
(want 'node-skin-in-range
      (outcome (doc "[{\"mesh\":0,\"skin\":0}]" "\"skins\":[{\"joints\":[0]}],") nothing) 'parsed)
(want 'node-skin-past-the-skins
      (outcome (doc "[{\"mesh\":0,\"skin\":5}]" "\"skins\":[{\"joints\":[0]}],") nothing) '(refused gltf))
(want 'node-skin-not-an-index
      (outcome (doc "[{\"mesh\":0,\"skin\":\"x\"}]" "\"skins\":[{\"joints\":[0]}],") nothing) '(refused gltf))
(want 'node-camera-in-range (outcome (doc "[{\"mesh\":0,\"camera\":0}]" camera) nothing) 'parsed)
(want 'node-camera-past-the-cameras (outcome (doc "[{\"mesh\":0,\"camera\":9}]" camera) nothing) '(refused gltf))
(want 'texture-in-range (outcome (doc plain (textures "0" "0")) nothing) 'parsed)
(want 'texture-source-past-the-images (outcome (doc plain (textures "7" "0")) nothing) '(refused gltf))
(want 'texture-sampler-past-the-samplers (outcome (doc plain (textures "0" "4")) nothing) '(refused gltf))

(display (if (null? fails) #t (reverse fails)))
