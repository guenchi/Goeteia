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

;; EXT_meshopt_compression, decoded from the meshoptimizer sources --
;; the vertex and index codecs gltfpack emits, and the octahedral /
;; quaternion / exponential filters, all in pure Scheme over staging
;; memory.  A compressed bufferView's bytes come in, the decoded
;; interleaved data goes out, and (gfx gltf) can then read it like any
;; uncompressed asset.
;;
;;   (meshopt-vertex! src slen dst count stride)   ; ATTRIBUTES
;;   (meshopt-index! src slen dst count stride)     ; TRIANGLES
;;   (meshopt-filter-oct! dst count stride)         ; then, in place
;;
;; Verified byte-for-byte against the reference meshopt_decoder on
;; gltfpack output (test/meshopt.ss).
;;
;; Note: gltfpack always also emits KHR_mesh_quantization (integer
;; vertex formats -- normalized shorts/bytes for positions, uvs and
;; normals).  That is a SEPARATE extension: this decoder unpacks the
;; meshopt streams faithfully, but the (gfx gltf) mesh pipeline still
;; reads floats, so a fully quantized asset needs that extension too
;; before it renders correctly end-to-end.  The codec here is complete;
;; quantization dequant is the follow-up.
;;
(library (gfx meshopt)
  (export meshopt-vertex! meshopt-index! meshopt-index-sequence!
          meshopt-filter-oct! meshopt-filter-quat! meshopt-filter-exp!)
  (import (rnrs))

  (define ($u8 at) (%mem-u8-ref at))
  (define ($u8! at v) (%mem-u8-set! at (bitwise-and v 255)))

  ;; ---- the source window ----
  ;;
  ;; Every entry point is handed `slen`, the number of bytes the caller
  ;; actually has.  Threading that bound down through the group and
  ;; plane readers would mean changing every signature between here and
  ;; there, so it is set once at the entry point and checked in the one
  ;; place every source byte passes through.
  ;;
  ;; The check happens BEFORE the read.  Checking afterwards would be
  ;; too late in the way that matters: in linear memory, reading past
  ;; the end of a buffer does not trap, it returns whatever the next
  ;; buffer holds, so the decode would carry on and produce a mesh made
  ;; of someone else's data.  The observable failure is not a crash, it
  ;; is a plausible result.
  ;;
  ;; Module state rather than a parameter because these decoders are
  ;; already non-reentrant -- the plane vectors below are shared the
  ;; same way -- so one decode runs at a time.
  ;;
  ;; Destination reads (the filters, and the previous vertex a block
  ;; reads back out of dst) deliberately do NOT go through here: dst is
  ;; the caller's own output buffer, and its size is a different fact
  ;; from slen.
  (define $mo-lo 0)
  (define $mo-hi 0)                     ; exclusive

  (define ($src-window! src slen)
    (set! $mo-lo src)
    (set! $mo-hi (+ src slen)))

  (define ($src-u8 at)
    (when (or (< at $mo-lo) (>= at $mo-hi))
      (error 'meshopt "source read out of bounds" at $mo-lo $mo-hi))
    (%mem-u8-ref at))

  (define ($mo-need who slen n)
    (when (< slen n)
      (error who "source is shorter than the format requires" slen n)))
  ;; (-(v&1)) ^ (v>>1), with the negation written as a choice of 0 or -1
  ;; so that the whole form is a machine integer.  The fixnum mask makes
  ;; v one, and is the identity on what every caller passes, a
  ;; non-negative fixnum: a plane byte and a sum of two plane bytes
  ;; ($mo-deltas), and a varint built by ior of shifted 7-bit groups,
  ;; which meshopt-index! and meshopt-index-sequence! check with
  ;; fixnum? before they call this (the second passes it shifted right
  ;; once).
  (define ($unzig v)
    (let ((v (bitwise-and v #x1FFFFFFF)))
      (bitwise-xor (if (= (bitwise-and v 1) 0) 0 -1)
                   (bitwise-arithmetic-shift-right v 1))))

  ;; ---- the vertex codec (ATTRIBUTES) ----
  ;; version 0: no control bytes, every byte-plane a type-0 zigzag
  ;; delta; version 1 adds per-column control bytes and channels.
  ;; We decode both; the golden exercises version 0
  (define $bits-v0 '#(0 2 4 8))
  (define $bits-v1 '#(0 1 2 4 8))
  ;; 2^n - 1 for n 0 to 8, read under a literal mask so that the read
  ;; is a machine integer where a computed mask would not be
  (define $low-mask '#(0 1 3 7 15 31 63 127 255))

  ;; decode one 16-value byte group into out[0..15] from src; returns
  ;; the advanced source pointer.  bits in {0,1,2,4,8}
  (define ($mo-group src out bits)
    (cond
     ((= bits 0)
      (let z ((i 0)) (when (< i 16) (vector-set! out i 0) (z (+ i 1))))
      src)
     ((= bits 8)
      (let c ((i 0))
        (when (< i 16)
          (vector-set! out i ($src-u8 (+ src i))) (c (+ i 1))))
      (+ src 16))
     (else
      ;; Two passes.  The first places the 16 fields: the fixed bytes'
      ;; range is checked once for all of them, each is read once, and
      ;; its fields are taken from the low end of a register shifted
      ;; right by bits.  A 1-bit group is stored bit-reversed, so its
      ;; fields come from the low end in order; a 2- or 4-bit group's
      ;; come from the high end, so they land in reverse.  The second
      ;; pass, in field order, gives each field that holds the sentinel
      ;; the next byte after the fixed ones.
      ;;
      ;; bs, sentinel and r are machine-integer slots.  The masks change
      ;; nothing: bits is 1, 2 or 4 here, so the table read is its mask
      ;; exactly.
      (let* ((fixed (quotient (* bits 16) 8))
             (bs (bitwise-and bits 7))
             (sentinel (bitwise-and (vector-ref $low-mask bits) 255))
             (per (quotient 8 bits)))
        (when (or (< src $mo-lo) (> (+ src fixed) $mo-hi))
          (error 'meshopt "source read out of bounds" src $mo-lo $mo-hi))
        (let byte ((j 0))
          (when (< j fixed)
            (let field ((k 0) (r (%mem-u8-ref (+ src j))))
              (when (< k per)
                (vector-set! out (+ (* j per) (if (= bits 1) k (- per 1 k)))
                             (bitwise-and r sentinel))
                (field (+ k 1) (bitwise-arithmetic-shift-right r bs))))
            (byte (+ j 1))))
        (let val ((i 0) (ov (+ src fixed)))
          (if (= i 16)
              ov
              (if (= (vector-ref out i) sentinel)
                  (begin (vector-set! out i ($src-u8 ov))
                         (val (+ i 1) (+ ov 1)))
                  (val (+ i 1) ov))))))))

  ;; decode one byte-plane of `va` values (va a multiple of 16) into
  ;; plane[0..va-1]; header selects each group's bit width.  Returns
  ;; the advanced source pointer
  (define ($mo-bytes src plane va bits-table)
    (let* ((ngroups (quotient va 16))
           (hsize (quotient (+ ngroups 3) 4))
           (grp (make-vector 16 0)))
      (let g ((gi 0) (data (+ src hsize)))
        (if (= gi ngroups)
            data
            (let* ((hb ($src-u8 (+ src (quotient gi 4))))
                   (sel (bitwise-and
                         (bitwise-arithmetic-shift-right
                          hb (* (remainder gi 4) 2))
                         3))
                   (bits (vector-ref bits-table sel))
                   (data2 ($mo-group data grp bits)))
              (let put ((i 0))
                (when (< i 16)
                  (vector-set! plane (+ (* gi 16) i) (vector-ref grp i))
                  (put (+ i 1))))
              (g (+ gi 1) data2))))))

  (define (meshopt-vertex! src slen dst count stride)
    (unless (and (> stride 0) (= 0 (remainder stride 4)) (<= stride 256))
      (error 'meshopt-vertex! "stride must be a positive multiple of 4, at most 256" stride))
    (when (< count 0) (error 'meshopt-vertex! "negative count" count))
    ($mo-need 'meshopt-vertex! slen 1)
    ($src-window! src slen)
    (let* ((header ($src-u8 src))
           (version (bitwise-and header 15)))
      (unless (= (bitwise-and header #xF0) #xA0)
        (error 'meshopt "bad vertex header"))
      (unless (<= version 1) (error 'meshopt "vertex version" version))
      (let* ((tail-size (+ stride (if (= version 0) 0 (quotient stride 4))))
             (ignore ($mo-need 'meshopt-vertex! slen (+ 1 tail-size)))
             (tail (+ src slen tail-size (- 0 tail-size) (- slen slen)))
             (tail-at (+ src (- slen tail-size)))
             (last (make-vector stride 0))
             (chans (make-vector (quotient stride 4) 0))
             (blk (min (bitwise-and (quotient 8192 stride) -16) 256)))
        ;; seed the last vertex (and channels for v1) from the tail
        (let s ((i 0)) (when (< i stride)
                         (vector-set! last i ($src-u8 (+ tail-at i)))
                         (s (+ i 1))))
        (when (= version 1)
          (let c ((i 0)) (when (< i (quotient stride 4))
                           (vector-set! chans i
                                        ($src-u8 (+ tail-at stride i)))
                           (c (+ i 1)))))
        ;; The tail has been read; from here the data region is all the
        ;; decoder may touch.  Narrowing the window to end where the
        ;; tail begins is what makes a truncated stream fail: with one
        ;; byte missing the tail simply sits one byte earlier, every
        ;; read stays inside the buffer, and only the data's own extent
        ;; is wrong.
        ($src-window! (+ src 1) (- tail-at src 1))
        ;; What is NOT checked, and cannot be: that the data ends
        ;; exactly where the tail begins.  These streams carry slack --
        ;; the suite's canonical vertex stream decodes correctly with
        ;; its data ending 24 bytes before the tail -- so requiring
        ;; exact consumption refuses streams that are known good.  The
        ;; half that can be enforced is the window: no read reaches the
        ;; tail.  A stream whose slen is merely LARGER than it needs is
        ;; therefore indistinguishable from a correct one here.
        (let block ((voff 0) (data (+ src 1)))
          (if (>= voff count)
              #t
              (let* ((bs (min blk (- count voff)))
                     (va (bitwise-and (+ bs 15) -16))
                     (obase (+ dst (* voff stride))))
                (block (+ voff blk)
                       ($mo-block data dst obase bs va stride last chans
                                  version))))))))

  ;; a plane buffer reused across columns (max va = 256)
  (define $mo-plane (make-vector 256 0))
  (define $mo-plane2 (make-vector 256 0))
  (define $mo-plane3 (make-vector 256 0))
  (define $mo-plane4 (make-vector 256 0))

  (define ($mo-block data dst obase bs va stride last chans version)
    (let* ((csize (if (= version 0) 0 (quotient stride 4)))
           (ctrl-at data))
      (let col ((k 0) (data (+ data csize)))
        (if (>= k stride)
            (begin
              ;; refresh last vertex = the block's final decoded one
              (let r ((b 0))
                (when (< b stride)
                  (vector-set! last b ($u8 (+ obase (* (- bs 1) stride) b)))
                  (r (+ b 1))))
              data)
            ;; version 0: four independent byte-planes, each type 0.
            ;; version 1: a control byte per column drives the four
            ;; planes, then the column's channel type reconstitutes
            (let* ((cb (if (= version 0) 0 ($src-u8 (+ ctrl-at (quotient k 4))))))
              (let plane ((j 0) (data data))
                (if (= j 4)
                    ;; the four planes are filled; delta-decode them
                    (begin
                      ($mo-deltas dst obase bs va stride k last
                                  (if (= version 0) 0
                                      (vector-ref chans (quotient k 4))))
                      (col (+ k 4) data))
                    (let ((ctrl (if (= version 0) 0
                                    (bitwise-and
                                     (bitwise-arithmetic-shift-right cb (* j 2))
                                     3)))
                          (pl (vector-ref (vector $mo-plane $mo-plane2
                                                  $mo-plane3 $mo-plane4)
                                          j)))
                      (cond
                       ((and (= version 1) (= ctrl 2)) ; zero
                        (let z ((i 0)) (when (< i va)
                                         (vector-set! pl i 0) (z (+ i 1))))
                        (plane (+ j 1) data))
                       ((and (= version 1) (= ctrl 3)) ; literal
                        (let c ((i 0)) (when (< i bs)
                                         (vector-set! pl i ($src-u8 (+ data i)))
                                         (c (+ i 1))))
                        (plane (+ j 1) (+ data bs)))
                       (else
                        (let* ((tbl (if (= version 0) $bits-v0
                                        (list->vector
                                         (let sub ((v (vector->list $bits-v1))
                                                   (n ctrl))
                                           (if (= n 0) v (sub (cdr v) (- n 1)))))))
                               (data2 ($mo-bytes data pl va tbl)))
                          (plane (+ j 1) data2))))))))))))

  ;; reconstitute AoS bytes for the 4-byte column at k from the four
  ;; SoA planes; channel type 0 = per-byte zigzag delta (v0 and the
  ;; common v1 case)
  (define ($mo-deltas dst obase bs va stride k last chan)
    (let ((ctype (bitwise-and chan 3)))
      (cond
       ((= ctype 0)
        ;; each of the four bytes is its own type-0 stream
        (let byte ((j 0))
          (when (< j 4)
            (let ((pl (vector-ref (vector $mo-plane $mo-plane2
                                          $mo-plane3 $mo-plane4) j)))
              (let d ((i 0) (p (vector-ref last (+ k j))))
                (if (= i bs)
                    #f
                    (let ((np (bitwise-and
                               (+ p ($unzig (vector-ref pl i))) 255)))
                      ($u8! (+ obase (* i stride) k j) np)
                      (d (+ i 1) np)))))
            (byte (+ j 1)))))
       ((= ctype 1)
        ;; two 16-bit little-endian streams (bytes 0..1 and 2..3)
        (let pair ((h 0))
          (when (< h 2)
            (let* ((lo (vector-ref (vector $mo-plane $mo-plane3)
                                   h))
                   (hi (vector-ref (vector $mo-plane2 $mo-plane4)
                                   h))
                   (b0 (+ k (* h 2))))
              (let d ((i 0)
                      (p (+ (vector-ref last b0)
                            (* 256 (vector-ref last (+ b0 1))))))
                (if (= i bs)
                    #f
                    (let* ((v (+ (vector-ref lo i)
                                 (* 256 (vector-ref hi i))))
                           (np (bitwise-and (+ p ($unzig v)) 65535)))
                      ($u8! (+ obase (* i stride) b0) np)
                      ($u8! (+ obase (* i stride) b0 1)
                            (bitwise-arithmetic-shift-right np 8))
                      (d (+ i 1) np)))))
            (pair (+ h 1)))))
       (else
        ;; type 2: one 32-bit XOR-rotate stream over the whole column.
        ;; The word never exists as one number: assembled 32-bit
        ;; values pass the fixnum range (real float columns carry
        ;; high bytes).  The bitwise operators take them
        ;; (docs/limits.md), but as bignums, off the machine path --
        ;; the same reason the image CRC keeps 16-bit halves -- so the
        ;; bytewise form is still the faster one.  So rot splits
        ;; into a byte rotation s and a bit shift r, and each output
        ;; byte of rotl32 is cut from the two source bytes that land
        ;; on it; the xor then runs bytewise too.
        (let* ((rot (bitwise-and (- 32 (bitwise-arithmetic-shift-right chan 4))
                                 31))
               (s (bitwise-arithmetic-shift-right rot 3))
               (r (bitwise-and rot 7)))
          (let d ((i 0)
                  (p0 (vector-ref last k))
                  (p1 (vector-ref last (+ k 1)))
                  (p2 (vector-ref last (+ k 2)))
                  (p3 (vector-ref last (+ k 3))))
            (unless (= i bs)
              (let* ((b (vector (vector-ref $mo-plane i)
                                (vector-ref $mo-plane2 i)
                                (vector-ref $mo-plane3 i)
                                (vector-ref $mo-plane4 i)))
                     ;; byte j of rotl32(v, 8s+r): the high r bits of
                     ;; source byte (j-s-1) slide under byte (j-s)
                     (rb (lambda (j)
                           (let ((hi (vector-ref b (bitwise-and (- j s) 3)))
                                 (lo (vector-ref b (bitwise-and (- j s 1) 3))))
                             (bitwise-and
                              (bitwise-arithmetic-shift-right
                               (+ lo (* 256 hi))
                               (- 8 r))
                              255))))
                     (n0 (bitwise-xor p0 (rb 0)))
                     (n1 (bitwise-xor p1 (rb 1)))
                     (n2 (bitwise-xor p2 (rb 2)))
                     (n3 (bitwise-xor p3 (rb 3))))
                ($u8! (+ obase (* i stride) k) n0)
                ($u8! (+ obase (* i stride) k 1) n1)
                ($u8! (+ obase (* i stride) k 2) n2)
                ($u8! (+ obase (* i stride) k 3) n3)
                (d (+ i 1) n0 n1 n2 n3)))))))))

  ;; ---- the index codec (TRIANGLES) ----
  (define (meshopt-index! src slen dst count stride)
    (unless (or (= stride 2) (= stride 4))
      (error 'meshopt-index! "stride must be 2 or 4" stride))
    (when (< count 0) (error 'meshopt-index! "negative count" count))
    ;; one header byte, one code byte per triangle, and the sixteen-byte
    ;; aux block the codes index into
    ($mo-need 'meshopt-index! slen (+ 1 (quotient count 3) 16))
    ($src-window! src slen)
    (let* ((header ($src-u8 src))
           (version (bitwise-and header 15)))
      (unless (= (bitwise-and header #xF0) #xE0)
        (error 'meshopt "bad index header"))
      (let* ((fecmax (if (>= version 1) 13 15))
             (efifo (make-vector 32 0))   ; 16 edges * 2
             (vfifo (make-vector 16 0))
             (eoff (vector 0)) (voff (vector 0))
             (code (+ src 1))
             (code-end (+ src 1 (quotient count 3)))
             (data (vector code-end))
             (aux (- (+ src slen) 16))
             (state (vector 0 0))         ; next, last
             (out (vector 0)))            ; output write cursor (index #)
        (letrec ((emit (lambda (a b c)
          (let ((o (vector-ref out 0)))
            (if (= stride 2)
                (begin ($mo-w16 (+ dst (* o 2)) a)
                       ($mo-w16 (+ dst (* (+ o 1) 2)) b)
                       ($mo-w16 (+ dst (* (+ o 2) 2)) c))
                (begin ($mo-w32 (+ dst (* o 4)) a)
                       ($mo-w32 (+ dst (* (+ o 1) 4)) b)
                       ($mo-w32 (+ dst (* (+ o 2) 4)) c)))
            (vector-set! out 0 (+ o 3)))))
                 (pushe (lambda (a b)
          (let ((o (vector-ref eoff 0)))
            (vector-set! efifo (* o 2) a)
            (vector-set! efifo (+ (* o 2) 1) b)
            (vector-set! eoff 0 (bitwise-and (+ o 1) 15)))))
                 (pushv (lambda (v)
          (let ((o (vector-ref voff 0)))
            (vector-set! vfifo o v)
            (vector-set! voff 0 (bitwise-and (+ o 1) 15)))))
                 (rdv (lambda (i)
          (vector-ref vfifo (bitwise-and (- (vector-ref voff 0) 1 i) 15))))
                 (decodev (lambda ()                 ; LEB128 + zigzag delta
          (let loop ((v 0) (sh 0))
            ;; a LEB128 value wider than 32 bits cannot be an index, and
            ;; without this an all-0x80 run walks the whole window while
            ;; the shift grows without limit
            (when (>= sh 35) (error 'meshopt "varint too long"))
            (let ((b ($src-u8 (vector-ref data 0))))
              (vector-set! data 0 (+ (vector-ref data 0) 1))
              (let ((v (bitwise-ior
                        v (bitwise-arithmetic-shift-left
                           (bitwise-and b 127) sh))))
                ;; the shift takes any exact integer (ledger R76), so a
                ;; varint past the fixnum range arrives here as a bignum;
                ;; it cannot be an index, and refusing it keeps a
                ;; malformed stream a condition rather than a trap
                (unless (fixnum? v) (error 'meshopt "varint past the fixnum range" v))
                (if (< b 128)
                    (let ((nl (+ (vector-ref state 1) ($unzig v))))
                      (vector-set! state 1 nl) nl)
                    (loop v (+ sh 7))))))))) ; close decodev lambda+binding
        (let tri ((t 0))
          (when (< t (quotient count 3))
            (let ((ct ($src-u8 (+ code t))))
              (cond
               ((< ct #xF0)
                (let* ((fe (bitwise-arithmetic-shift-right ct 4))
                       (fec (bitwise-and ct 15))
                       (ei (bitwise-and (- (vector-ref eoff 0) 1 fe) 15))
                       (a (vector-ref efifo (* ei 2)))
                       (b (vector-ref efifo (+ (* ei 2) 1))))
                  (let ((c (cond
                            ((< fec fecmax)
                             ;; the edge-FIFO path reads vertexfifo at
                             ;; (voff-1-fec), i.e. rdv fec -- unlike
                             ;; the codeaux/reset paths' (voff-feb)
                             (if (= fec 0)
                                 (let ((n (vector-ref state 0)))
                                   (vector-set! state 0 (+ n 1))
                                   (pushv n) n)
                                 (rdv fec)))
                            ((= fec 13)
                             (let ((c (- (vector-ref state 1) 1)))
                               (vector-set! state 1 c) (pushv c) c))
                            ((= fec 14)
                             (let ((c (+ (vector-ref state 1) 1)))
                               (vector-set! state 1 c) (pushv c) c))
                            (else
                             (let ((c (decodev))) (pushv c) c)))))
                    (pushe c b) (pushe a c) (emit a b c))))
               ((< ct #xFE)
                (let* ((codeaux ($src-u8 (+ aux (bitwise-and ct 15))))
                       (feb (bitwise-arithmetic-shift-right codeaux 4))
                       (fec (bitwise-and codeaux 15))
                       (a (vector-ref state 0)))
                  (vector-set! state 0 (+ a 1))
                  (let* ((b (if (= feb 0)
                                (let ((n (vector-ref state 0)))
                                  (vector-set! state 0 (+ n 1)) n)
                                (rdv (- feb 1))))
                         (c (if (= fec 0)
                                (let ((n (vector-ref state 0)))
                                  (vector-set! state 0 (+ n 1)) n)
                                (rdv (- fec 1)))))
                    (emit a b c)
                    (pushv a)
                    (when (= feb 0) (pushv b))
                    (when (= fec 0) (pushv c))
                    (pushe b a) (pushe c b) (pushe a c))))
               (else
                (let ((codeaux ($src-u8 (vector-ref data 0))))
                  (vector-set! data 0 (+ (vector-ref data 0) 1))
                  (when (= codeaux 0)
                    (vector-set! state 0 0)
                    (let z ((i 0)) (when (< i 16)
                                     (vector-set! vfifo i 0) (z (+ i 1)))))
                  (let* ((fea (if (= ct #xFE) 0 15))
                         (feb (bitwise-arithmetic-shift-right codeaux 4))
                         (fec (bitwise-and codeaux 15))
                         (a (if (= fea 0)
                                (let ((n (vector-ref state 0)))
                                  (vector-set! state 0 (+ n 1)) n)
                                0))
                         (b (if (= feb 0)
                                (let ((n (vector-ref state 0)))
                                  (vector-set! state 0 (+ n 1)) n)
                                (rdv (- feb 1))))
                         (c (if (= fec 0)
                                (let ((n (vector-ref state 0)))
                                  (vector-set! state 0 (+ n 1)) n)
                                (rdv (- fec 1)))))
                    (let ((a (if (= fea 15) (decodev) a))
                          (b (if (= feb 15) (decodev) b))
                          (c (if (= fec 15) (decodev) c)))
                      (emit a b c)
                      (pushv a)
                      (when (or (= feb 0) (= feb 15)) (pushv b))
                      (when (or (= fec 0) (= fec 15)) (pushv c))
                      (pushe b a) (pushe c b) (pushe a c)))))))
            (tri (+ t 1))))))))

  (define ($mo-w16 at v)
    ($u8! at v) ($u8! (+ at 1) (bitwise-arithmetic-shift-right v 8)))
  (define ($mo-w32 at v)
    ($u8! at v) ($u8! (+ at 1) (bitwise-arithmetic-shift-right v 8))
    ($u8! (+ at 2) (bitwise-arithmetic-shift-right v 16))
    ($u8! (+ at 3) (bitwise-arithmetic-shift-right v 24)))

  ;; the dual-baseline index sequence (INDICES)
  (define (meshopt-index-sequence! src slen dst count stride)
    (unless (or (= stride 2) (= stride 4))
      (error 'meshopt-index-sequence! "stride must be 2 or 4" stride))
    (when (< count 0) (error 'meshopt-index-sequence! "negative count" count))
    ($mo-need 'meshopt-index-sequence! slen 2)
    ($src-window! src slen)
    (let ((last (vector 0 0))
          (data (vector (+ src 1))))
      (let each ((i 0))
        (when (< i count)
          (let loop ((v 0) (sh 0))
            ;; a LEB128 value wider than 32 bits cannot be an index, and
            ;; without this an all-0x80 run walks the whole window while
            ;; the shift grows without limit
            (when (>= sh 35) (error 'meshopt "varint too long"))
            (let ((b ($src-u8 (vector-ref data 0))))
              (vector-set! data 0 (+ (vector-ref data 0) 1))
              (let ((v (bitwise-ior v (bitwise-arithmetic-shift-left
                                       (bitwise-and b 127) sh))))
                ;; as in meshopt-index!: refused, not decoded as a bignum
                (unless (fixnum? v) (error 'meshopt "varint past the fixnum range" v))
                (if (< b 128)
                    (let* ((base (bitwise-and v 1))
                           (vv (bitwise-arithmetic-shift-right v 1))
                           (nl (+ (vector-ref last base) ($unzig vv))))
                      (vector-set! last base nl)
                      (if (= stride 2)
                          ($mo-w16 (+ dst (* i 2)) nl)
                          ($mo-w32 (+ dst (* i 4)) nl)))
                    (loop v (+ sh 7))))))
          (each (+ i 1))))))

  ;; ---- the filters, in place after vertex decode ----
  (define ($s16 at)                     ; signed 16-bit LE
    (let ((v (+ ($u8 at) (* 256 ($u8 (+ at 1))))))
      (if (>= v 32768) (- v 65536) v)))
  (define ($s8 v) (if (>= v 128) (- v 256) v))
  (define ($iround x)
    (if (fl<? x 0.0)
        (- 0 (%fl->fx (fl+ (fl- 0.0 x) 0.5)))
        (%fl->fx (fl+ x 0.5))))

  ;; octahedral normals/tangents: stride 4 (int8) or 8 (int16)
  (define (meshopt-filter-oct! dst count stride)
    ;; the filter is defined for 4 and 8 bytes a vertex; any other
    ;; stride made the maximum below a bignum, which the shift used to
    ;; refuse and now answers (ledger R76)
    (unless (or (= stride 4) (= stride 8))
      (error 'meshopt-filter-oct! "stride must be 4 or 8" stride))
    (let* ((bytes (quotient stride 4))    ; 1 or 2 per component
           (maxv (fixnum->flonum
                  (- (bitwise-arithmetic-shift-left 1 (- (* bytes 8) 1)) 1))))
      (let each ((i 0))
        (when (< i count)
          (let* ((at (+ dst (* i stride)))
                 (rd (lambda (c) (if (= bytes 1)
                                     (fixnum->flonum
                                      ($s8 ($u8 (+ at c))))
                                     (fixnum->flonum ($s16 (+ at (* c 2)))))))
                 (x (rd 0)) (y (rd 1))
                 (z (fl- (fl- (rd 2) (flabs x)) (flabs y)))
                 (tt (if (fl<? z 0.0) z 0.0))
                 (x (fl+ x (if (fl<? x 0.0) (fl- 0.0 tt) tt)))
                 (y (fl+ y (if (fl<? y 0.0) (fl- 0.0 tt) tt)))
                 (l (flsqrt (fl+ (fl+ (fl* x x) (fl* y y)) (fl* z z))))
                 ;; an encoder stores z as the vector's one, so a vector of
                 ;; length zero is malformed: its scale would be infinite,
                 ;; and 0 times that is NaN, which no rounding to an
                 ;; integer can take (ledger R98)
                 (s (if (fl=? l 0.0)
                        (error 'meshopt "octahedral vector of length zero" i)
                        (fl/ maxv l)))
                 (wr (lambda (c v)
                       (if (= bytes 1)
                           ($u8! (+ at c) ($iround (fl* v s)))
                           ($mo-w16 (+ at (* c 2)) ($iround (fl* v s)))))))
            (wr 0 x) (wr 1 y) (wr 2 z))
          (each (+ i 1))))))

  ;; quaternions: stride 8, max-component reconstruction
  (define (meshopt-filter-quat! dst count stride)
    (let ((scale (fl/ 32767.0 (flsqrt 2.0))))
      (let each ((i 0))
        (when (< i count)
          (let* ((at (+ dst (* i 8)))
                 (i3 ($s16 (+ at 6)))
                 (sf (bitwise-ior i3 3))
                 (s (fixnum->flonum sf))
                 (x (fixnum->flonum ($s16 at)))
                 (y (fixnum->flonum ($s16 (+ at 2))))
                 (z (fixnum->flonum ($s16 (+ at 4))))
                 (ww (fl- (fl* (fl* s s) 2.0)
                          (fl+ (fl+ (fl* x x) (fl* y y)) (fl* z z))))
                 (w (flsqrt (if (fl<? ww 0.0) 0.0 ww)))
                 (ss (fl/ scale s))
                 (qc (bitwise-and i3 3))
                 (put (lambda (slot v)
                        ($mo-w16 (+ at (* (bitwise-and slot 3) 2))
                                 (let ((n ($iround (fl* v ss))))
                                   (if (< n 0) (+ n 65536) n))))))
            (put (+ qc 1) x) (put (+ qc 2) y) (put (+ qc 3) z)
            (put qc w))
          (each (+ i 1))))))

  ;; exponential: an independent exponent (high byte) + signed
  ;; 24-bit mantissa per 32-bit component -- read as separate bytes
  ;; so the mantissa (< 2^24) stays inside fixnum range
  (define (meshopt-filter-exp! dst count stride)
    (let ((n (quotient (* count stride) 4)))
      (let each ((i 0))
        (when (< i n)
          (let* ((at (+ dst (* i 4)))
                 (mm (+ ($u8 at) (* 256 ($u8 (+ at 1)))
                        (* 65536 ($u8 (+ at 2)))))
                 (m (if (>= mm #x800000) (- mm #x1000000) mm))
                 (e ($s8 ($u8 (+ at 3))))
                 (r (fl* (fixnum->flonum m) (flexpt 2.0 (fixnum->flonum e)))))
            (%mem-f32-set! at r))
          (each (+ i 1))))))

  (define (flexpt b e)                  ; 2^e for integer e via squaring
    (if (fl<? e 0.0)
        (fl/ 1.0 (flexpt b (fl- 0.0 e)))
        (let loop ((k (%fl->fx e)) (acc 1.0))
          (if (= k 0) acc (loop (- k 1) (fl* acc b)))))))
