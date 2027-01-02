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
;; Sunlight made visible by the air: single scattering in a medium that
;; thins with height, marched through the sun's shadow maps.
;;
;;   (define air (make-shafts 640 360 48))        ; a third of the image
;;   ... after opaque lighting, with blending off:
;;   (shafts-run! air depth w h inverse eye jx jy frame
;;                shadow shadow-vp far-shadow far-vp
;;                sun-direction sun-color sky-color medium)
;;   (fx-bind-target! lit) (cmd-blend! 'premul)
;;   (shafts-apply! air depth w h)
;;
;; medium is #(extinction base height anisotropy range): extinction per
;; world unit at height base; the scale height over which it falls by e;
;; the Henyey-Greenstein g of the droplets, 0 even and toward 1 strongly
;; forward; and how far to march.  With metres, extinction follows from
;; meteorological visibility V as 3.912 / V (Koschmieder), so a medium can
;; be stated as weather: (shafts-extinction 5000.0) is a five kilometre
;; haze.  Nothing here exaggerates it; light beams appear where the sun is
;; ahead and something shades part of the ray, and hardly anywhere else.
;;
;; The two shadow maps are orthographic depth textures with their
;; world-to-clip matrices.  The second is read where the first does not
;; reach, and beyond both the sun is unobstructed.  With one map, pass it
;; twice.
;;
;; The result holds scattered light in rgb and 1 - transmittance in
;; alpha, which is what cmd-blend! 'premul expects.
;;
(library (gfx shafts)
  (export make-shafts shafts? shafts-run! shafts-apply! shafts-texture
          shafts-extinction shafts-shaders)
  (import (rnrs) (gfx gl) (gfx glsl) (gfx fx))

  (define (shafts-extinction visibility)
    (unless (> visibility 0) (error 'shafts-extinction "visibility must be positive" visibility))
    (/ 3.912 visibility))

  (define ($shafts-march-fs steps)
    `((precision highp float) (precision highp sampler2D)
      (uniform sampler2D u_depth) (uniform sampler2D u_shadow) (uniform sampler2D u_farshadow)
      (uniform mat4 u_inverse) (uniform mat4 u_shadowvp) (uniform mat4 u_farvp)
      (uniform vec3 u_eye) (uniform vec2 u_jitter) (uniform vec2 u_size) (uniform vec2 u_source)
      (uniform vec3 u_sun) (uniform vec3 u_suncolor) (uniform vec3 u_skycolor)
      (uniform vec4 u_medium) (uniform float u_range) (uniform float u_frame)
      (define (map_visible (sampler2D map) (vec4 clip)) float
        (local vec3 s (+ (* clip.xyz (fl 0 5)) (fl 0 5)))
        (local vec4 d (texture2D map s.xy))
        (return (step (- s.z "0.0005") d.r)))
      (define (sun_visible (vec3 p)) float
        (local vec4 near_clip (* u_shadowvp (vec4 p (fl 1))))
        (local vec3 a (abs near_clip.xyz))
        (if (< (max a.x (max a.y a.z)) "0.98") (return (map_visible u_shadow near_clip)))
        (local vec4 far_clip (* u_farvp (vec4 p (fl 1))))
        (local vec3 b (abs far_clip.xyz))
        (if (< (max b.x (max b.y b.z)) "0.98") (return (map_visible u_farshadow far_clip)))
        (return (fl 1)))
      (define (main) void
        (local vec2 uv (/ (+ (floor (* (/ gl_FragCoord.xy u_size) u_source)) (fl 0 5)) u_source))
        (local vec4 d (texture2D u_depth uv))
        (local vec2 clip (- (* (- uv (* u_jitter (fl 0 5))) (fl 2)) (fl 1)))
        (local vec4 h (* u_inverse (vec4 clip (- (* d.r (fl 2)) (fl 1)) (fl 1))))
        (local vec3 ray (- (/ h.xyz h.w) u_eye))
        (local float far (length ray))
        (set! ray (/ ray (max far "0.0001")))
        (local float end (min far u_range))
        (local float g u_medium.w)
        (local float turn (- (+ (fl 1) (* g g)) (* (fl 2) g (dot ray u_sun))))
        (local float phase (/ (* "0.0795775" (- (fl 1) (* g g))) (max (* turn (sqrt turn)) "0.0001")))
        (local vec2 cell (+ (floor gl_FragCoord.xy) (* "5.588238" u_frame)))
        (local float shift (fract (* "52.9829189" (fract (dot cell (vec2 "0.06711056" "0.00583715"))))))
        (local vec3 light (vec3 (fl 0))) (local float through (fl 1))
        (local float before (fl 0))
        (for (int i 0 (< i ,steps) (+ i 1))
          ;; steps grow with distance: near air is what the eye resolves
          (local float e (/ (+ (float i) (fl 1)) ,(string-append (number->string steps) ".0")))
          (local float after (* end e e))
          (local float size (- after before))
          (local vec3 p (+ u_eye (* ray (+ before (* size shift)))))
          (local float density (* u_medium.x (exp (- (/ (max (- p.y u_medium.y) (fl 0)) u_medium.z)))))
          ;; integrate the source over the step exactly, so a dense
          ;; medium cannot scatter more light than it removes
          (local float pass (exp (- (* density size))))
          (local vec3 source (+ (* u_suncolor (* phase (sun_visible p))) u_skycolor))
          (set! light (+ light (* source (* through (- (fl 1) pass)))))
          (set! through (* through pass))
          (set! before after))
        (set! gl_FragColor (vec4 light (- (fl 1) through))))))

  (define $shafts-apply-fs
    '((precision highp float) (precision highp sampler2D)
      (uniform sampler2D u_air) (uniform sampler2D u_depth)
      (uniform vec2 u_size) (uniform vec2 u_source) (uniform vec2 u_linear)
      (define (view_depth (vec2 uv)) float
        (local vec4 d (texture2D u_depth (/ (+ (floor (* uv u_source)) (fl 0 5)) u_source)))
        (return (/ (fl 1) (max (+ (* u_linear.x d.r) u_linear.y) "0.0000001"))))
      (define (main) void
        ;; a tent over 3 x 3 coarse texels, each weighted by how close
        ;; its depth is: the march is noisy and its texels are large
        (local vec2 uv (/ gl_FragCoord.xy u_source))
        (local float here (view_depth uv))
        (local vec2 at (* uv u_size))
        (local vec2 base (floor at))
        (local vec4 sum (vec4 (fl 0))) (local float total (fl 0))
        (for (int y -1 (< y 2) (+ y 1))
          (for (int x -1 (< x 2) (+ x 1))
            (local vec2 centre (+ base (vec2 (float x) (float y)) (fl 0 5)))
            (local vec2 w (max (- (fl 1 5) (abs (- centre at))) (vec2 (fl 0))))
            (local vec2 tap_uv (/ centre u_size))
            (local float gap (/ (abs (- (view_depth tap_uv) here)) (* here "0.1")))
            (local float k (* (+ (* w.x w.y) "0.001") (max (exp (- (* gap gap))) "0.0001")))
            (set! sum (+ sum (* (texture2D u_air tap_uv) k)))
            (set! total (+ total k))))
        (set! gl_FragColor (/ sum total)))))

  (define-record-type ($shafts $make-shafts shafts?)
    (fields (immutable march $shafts-march) (immutable apply $shafts-apply)
            (immutable target $shafts-target)
            (mutable linear $shafts-linear $shafts-linear!)))

  (define (make-shafts width height . steps)
    (let ((n (if (null? steps) 32 (car steps))))
      (unless (and (integer? n) (exact? n) (> n 0))
        (error 'make-shafts "steps must be a positive integer" n))
      ($make-shafts (fx-fullscreen! ($shafts-march-fs n)) (fx-fullscreen! $shafts-apply-fs)
                    (fx-target-hdr! width height) #f)))
  (define (shafts-texture s) (fx-target-texture ($shafts-target s)))

  (define ($shafts-sampler! program name unit texture)
    (cmd-bind-texture! unit texture)
    (fx-uniform! program name unit))
  (define ($shafts-vec3! program name v)
    (fx-uniform! program name (vector-ref v 0) (vector-ref v 1) (vector-ref v 2)))

  ;; w and h are the size of the depth texture.  sun-direction points
  ;; toward the sun and is a unit vector; sun-color is the irradiance the
  ;; scene is lit with; sky-color is the mean radiance of the sky.
  ;; Leaves its own target bound, texture units 0 to 2 used, unit 0 free.
  (define (shafts-run! s depth w h inverse eye jx jy frame shadow shadow-vp
                       far-shadow far-vp sun-direction sun-color sky-color medium)
    (unless (and (vector? medium) (= (vector-length medium) 5)
                 (>= (vector-ref medium 0) 0) (> (vector-ref medium 2) 0)
                 (< (abs (vector-ref medium 3)) 1) (> (vector-ref medium 4) 0))
      (error 'shafts-run! "medium is #(extinction base height anisotropy range)" medium))
    (let ((x (vector-ref inverse 11)) (y (vector-ref inverse 15)))
      ($shafts-linear! s (cons (* 2.0 x) (- y x))))
    (cmd-unbind-texture! 0)
    (fx-bind-target! ($shafts-target s))
    (fx-fullscreen-use! ($shafts-march s) 0.0)
    (let ((p (fx-quad-program ($shafts-march s))))
      ($shafts-sampler! p 'u_depth 0 depth)
      ($shafts-sampler! p 'u_shadow 1 shadow)
      ($shafts-sampler! p 'u_farshadow 2 far-shadow)
      (fx-uniform! p 'u_inverse inverse)
      (fx-uniform! p 'u_shadowvp shadow-vp) (fx-uniform! p 'u_farvp far-vp)
      ($shafts-vec3! p 'u_eye eye) (fx-uniform! p 'u_jitter jx jy)
      (fx-uniform! p 'u_size (fx-target-width ($shafts-target s)) (fx-target-height ($shafts-target s)))
      (fx-uniform! p 'u_source w h)
      ($shafts-vec3! p 'u_sun sun-direction)
      ($shafts-vec3! p 'u_suncolor sun-color) ($shafts-vec3! p 'u_skycolor sky-color)
      (fx-uniform! p 'u_medium (vector-ref medium 0) (vector-ref medium 1)
                   (vector-ref medium 2) (vector-ref medium 3))
      (fx-uniform! p 'u_range (vector-ref medium 4))
      (fx-uniform! p 'u_frame (mod frame 64)))
    (fx-fullscreen-draw! ($shafts-march s))
    (cmd-unbind-texture! 0))

  (define (shafts-apply! s depth w h)
    (unless ($shafts-linear s) (error 'shafts-apply! "call shafts-run! first"))
    (fx-fullscreen-use! ($shafts-apply s) 0.0)
    (let ((p (fx-quad-program ($shafts-apply s))))
      ($shafts-sampler! p 'u_air 0 (shafts-texture s))
      ($shafts-sampler! p 'u_depth 1 depth)
      (fx-uniform! p 'u_size (fx-target-width ($shafts-target s)) (fx-target-height ($shafts-target s)))
      (fx-uniform! p 'u_source w h)
      (fx-uniform! p 'u_linear (car ($shafts-linear s)) (cdr ($shafts-linear s))))
    (fx-fullscreen-draw! ($shafts-apply s))
    (cmd-unbind-texture! 0))

  (define (shafts-shaders)
    (list (list 'march 'es100 #f ($shafts-march-fs 32))
          (list 'apply 'es100 #f $shafts-apply-fs))))
