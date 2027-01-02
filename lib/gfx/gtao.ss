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
;; Ground-truth ambient occlusion and near-field bounce light, from a
;; depth buffer and a normal buffer.
;;
;;   (define ao (make-gtao 960 540))              ; usually half size
;;   ... after the G-buffer is resolved, with blending off:
;;   (gtao-run! ao depth normals color w h inverse eye jx jy frame)
;;   (fx-bind-target! lit) (cmd-blend! 'premul)
;;   (gtao-apply! ao depth albedo 'overlay)
;;
;; For each pixel a few slices through the view ray are searched for
;; the highest horizon on either side, and the cosine-weighted arc left
;; open between the two horizons is integrated in closed form (Jimenez
;; et al., "Practical Real-Time Strategies for Accurate Indirect
;; Occlusion", 2016).  A sample that raises a horizon closes a known
;; part of that arc; the light it sends back is its color times exactly
;; that part, so occlusion and bounce come from one accounting and a
;; blocked direction is never counted twice.
;;
;; Inputs are texture slots:
;;   depth    hardware depth in [0,1], 1 meaning nothing was drawn
;;   normals  world-space normals stored as n * 0.5 + 0.5
;;   color    linear radiance of the scene
;;   albedo   linear diffuse reflectance (rgb) and metalness (alpha);
;;            a negative alpha marks a surface that takes no diffuse light
;; w and h are the size of those buffers.  inverse is the inverse of the
;; UNJITTERED view-projection matrix, a 16-vector; jx jy is the clip
;; space jitter the frame was drawn with (0 0 without temporal
;; anti-aliasing); frame advances the sampling pattern, so a temporal
;; filter averages it -- pass a constant when there is none.
;;
;; (gtao-texture ao) holds bounce in rgb and visibility in alpha at the
;; reduced size.  gtao-apply! rebuilds full resolution, weighting by
;; depth so that light does not cross a silhouette:
;;   'overlay  rgb = bounce, alpha = 1 - visibility: under cmd-blend!
;;             'premul this darkens a finished image and adds the bounce;
;;   'buffer   rgb = bounce, alpha = visibility: for a deferred renderer
;;             that keeps visibility and applies it to ambient light only,
;;             which is the correct use.
;;
(library (gfx gtao)
  (export make-gtao gtao? gtao-run! gtao-apply! gtao-texture
          gtao-width gtao-height gtao-shaders)
  (import (rnrs) (gfx gl) (gfx glsl) (gfx fx))

  ;; Positions come back from depth in world space.  The jitter moved
  ;; the image, not the matrix, so it is taken out here.
  (define $gtao-reconstruct
    '((define (point_at (vec2 uv) (float depth)) vec3
        (local vec2 clip (- (* (- uv (* u_jitter (fl 0 5))) (fl 2)) (fl 1)))
        (local vec4 p (* u_inverse (vec4 clip (- (* depth (fl 2)) (fl 1)) (fl 1))))
        (return (/ p.xyz p.w)))))

  ;; Distance along the view axis.  The last row of an inverse
  ;; perspective matrix is affine in depth whatever the camera's pose,
  ;; so two numbers replace a matrix product per tap.
  (define $gtao-view-depth
    '((define (view_depth (float depth)) float
        (return (/ (fl 1) (max (+ (* u_linear.x depth) u_linear.y) "0.0000001"))))))

  (define ($gtao-gather-fs slices steps)
    `((precision highp float) (precision highp sampler2D)
      (uniform sampler2D u_depth) (uniform sampler2D u_normal) (uniform sampler2D u_color)
      (uniform mat4 u_inverse) (uniform vec3 u_eye) (uniform vec2 u_jitter)
      (uniform vec2 u_size) (uniform vec2 u_source)
      (uniform float u_radius) (uniform float u_reach) (uniform float u_thin) (uniform float u_frame)
      ,@$gtao-reconstruct
      ;; the open arc between the view ray and a horizon at angle h, for
      ;; a normal at angle g in the slice
      (define (arc (float h) (float g) (float c) (float s)) float
        (return (* (fl 0 25) (- (+ c (* (fl 2) h s)) (cos (- (* (fl 2) h) g))))))
      ;; one tap: xyz the offset from the pixel, w its weight
      (define (tap (vec2 at) (vec3 p) (vec3 view)) vec4
        (local vec2 inside (* (step (vec2 (fl 0)) at) (step at (vec2 (fl 1)))))
        (local vec4 d (texture2D u_depth at))
        (local vec3 delta (- (point_at at d.r) p))
        ;; Depth says nothing about thickness.  Stretching the part of the
        ;; offset that rises toward the eye lets a thin blade in front of a
        ;; distant surface fall out of range instead of shading all of it.
        (local vec3 far (+ delta (* view (* u_thin (max (dot delta view) (fl 0))))))
        ;; full weight over the inner part of the radius, then a fade
        (local float reach (* (- (fl 1) (/ (length far) u_radius)) "1.6"))
        (return (vec4 delta (* inside.x inside.y (- (fl 1) (step "0.999999" d.r))
                               (clamp reach (fl 0) (fl 1))))))
      (define (light_from (vec2 at) (vec3 direction)) vec3
        (local vec4 c (texture2D u_color at))
        (local vec4 m (texture2D u_normal at))
        (local vec3 n (- (* m.xyz (fl 2)) (fl 1)))
        (return (* (min (max c.rgb (vec3 (fl 0))) (vec3 (fl 4)))
                   (smoothstep (fl 0) "0.25" (- (dot n direction))))))
      (define (main) void
        ;; read depth at a real texel centre: between texels, nearest
        ;; filtering may pick a different one for depth and for normal
        (local vec2 uv (/ (+ (floor (* (/ gl_FragCoord.xy u_size) u_source)) (fl 0 5)) u_source))
        (local vec4 d (texture2D u_depth uv))
        (if (>= d.r "0.999999")
          (set! gl_FragColor (vec4 (fl 0) (fl 0) (fl 0) (fl 1)))
          (return))
        (local vec3 p (point_at uv d.r))
        (local vec3 view (normalize (- u_eye p)))
        (local vec4 m (texture2D u_normal uv))
        (local vec3 n (normalize (- (* m.xyz (fl 2)) (fl 1))))
        ;; world size of one source texel at this depth, along each axis
        (local vec3 right (- (point_at (+ uv (vec2 (/ (fl 1) u_source.x) (fl 0))) d.r) p))
        (local vec3 up (- (point_at (+ uv (vec2 (fl 0) (/ (fl 1) u_source.y))) d.r) p))
        (local vec2 texels (vec2 (/ u_radius (length right)) (/ u_radius (length up))))
        (local vec2 span (/ (min texels (vec2 (* u_reach u_source.y))) u_source))
        (local vec3 xaxis (normalize right)) (local vec3 yaxis (normalize up))
        (set! p (+ p (* n (* "0.75" (length right)))))
        (local vec2 cell (+ (floor gl_FragCoord.xy) (* "5.588238" u_frame)))
        (local float turn (fract (* "52.9829189" (fract (dot cell (vec2 "0.06711056" "0.00583715"))))))
        (local float shift (fract (+ (* turn "7.0") (* u_frame "0.61803399"))))
        (local float open (fl 0)) (local vec3 bounce (vec3 (fl 0)))
        (for (int i 0 (< i ,slices) (+ i 1))
          (local float phi (* (+ (float i) turn) ,(number->string (/ 3.14159265 slices))))
          (local vec2 ray (vec2 (cos phi) (sin phi)))
          (local vec3 plane (normalize (cross (+ (* xaxis ray.x) (* yaxis ray.y)) view)))
          (local vec3 side (cross view plane))
          (local vec3 flat_n (- n (* plane (dot n plane))))
          (local float size (max (length flat_n) "0.0001"))
          (local float c (clamp (/ (dot flat_n view) size) (fl -1) (fl 1)))
          (local float s (/ (dot flat_n side) size))
          (local float g (* (?: (< s (fl 0)) (fl -1) (fl 1)) (acos c)))
          ;; start at the edge of the surface's own hemisphere
          (local float low_a (- (sin g))) (local float low_b (sin g))
          (local float cos_a low_a) (local float cos_b low_b)
          (local float arc_a (arc (min (+ g "1.5707963") "3.1415927") g c (sin g)))
          (local float arc_b (arc (max (- g "1.5707963") "-3.1415927") g c (sin g)))
          (for (int j 0 (< j ,steps) (+ j 1))
            (local float at (/ (+ (float j) shift) ,(string-append (number->string steps) ".0")))
            (local vec2 step_uv (+ (* ray span at at) (* ray (/ "1.5" u_source))))
            (local vec4 a (tap (+ uv step_uv) p view))
            (local vec3 dir_a (/ a.xyz (max (length a.xyz) "0.0001")))
            (local float raised_a (mix cos_a (dot dir_a view) a.w))
            (if (> raised_a cos_a)
              (set! cos_a raised_a)
              (local float next_a (arc (acos (clamp cos_a (fl -1) (fl 1))) g c (sin g)))
              (set! bounce (+ bounce (* (light_from (+ uv step_uv) dir_a) (* size (max (- arc_a next_a) (fl 0))))))
              (set! arc_a next_a))
            (local vec4 b (tap (- uv step_uv) p view))
            (local vec3 dir_b (/ b.xyz (max (length b.xyz) "0.0001")))
            (local float raised_b (mix cos_b (dot dir_b view) b.w))
            (if (> raised_b cos_b)
              (set! cos_b raised_b)
              (local float next_b (arc (- (acos (clamp cos_b (fl -1) (fl 1)))) g c (sin g)))
              (set! bounce (+ bounce (* (light_from (- uv step_uv) dir_b) (* size (max (- arc_b next_b) (fl 0))))))
              (set! arc_b next_b)))
          (set! open (+ open (* size (+ arc_a arc_b)))))
        (set! gl_FragColor (vec4 (/ bounce ,(string-append (number->string slices) ".0"))
                                 (clamp (/ open ,(string-append (number->string slices) ".0")) (fl 0) (fl 1)))))))

  ;; one direction of a depth-aware tent filter; two runs make the kernel
  (define $gtao-blur-fs
    `((precision highp float) (precision highp sampler2D)
      (uniform sampler2D u_gather) (uniform sampler2D u_depth)
      (uniform vec2 u_size) (uniform vec2 u_source) (uniform vec2 u_axis) (uniform vec2 u_linear)
      ,@$gtao-view-depth
      (define (depth_near (vec2 uv)) float
        (local vec4 d (texture2D u_depth (/ (+ (floor (* uv u_source)) (fl 0 5)) u_source)))
        (return (view_depth d.r)))
      (define (main) void
        (local vec2 uv (/ gl_FragCoord.xy u_size))
        (local float here (depth_near uv))
        (local vec4 sum (vec4 (fl 0))) (local float total (fl 0))
        (for (int i -2 (< i 3) (+ i 1))
          (local float x (float i))
          (local vec2 at (+ uv (* u_axis (/ x u_size))))
          (local float gap (/ (abs (- (depth_near at) here)) (* here "0.02")))
          (local float w (* (- (fl 1) (/ (abs x) (fl 3))) (exp (- (* gap gap)))))
          (set! sum (+ sum (* (texture2D u_gather at) w)))
          (set! total (+ total w)))
        (set! gl_FragColor (/ sum (max total "0.0001"))))))

  (define $gtao-apply-fs
    `((precision highp float) (precision highp sampler2D)
      (uniform sampler2D u_gather) (uniform sampler2D u_depth) (uniform sampler2D u_albedo)
      (uniform vec2 u_size) (uniform vec2 u_source) (uniform vec2 u_linear) (uniform float u_overlay)
      ,@$gtao-view-depth
      (define (main) void
        (local vec2 uv (/ gl_FragCoord.xy u_source))
        (local vec4 d (texture2D u_depth uv))
        (local float here (view_depth d.r))
        (local vec2 at (- (* uv u_size) (fl 0 5)))
        (local vec2 base (floor at)) (local vec2 f (- at base))
        (local vec4 sum (vec4 (fl 0))) (local float total (fl 0))
        (for (int y 0 (< y 2) (+ y 1))
          (for (int x 0 (< x 2) (+ x 1))
            (local vec2 o (vec2 (float x) (float y)))
            (local vec2 tap_uv (/ (+ base o (fl 0 5)) u_size))
            (local vec4 q (texture2D u_depth (/ (+ (floor (* tap_uv u_source)) (fl 0 5)) u_source)))
            (local float gap (/ (abs (- (view_depth q.r) here)) (* here "0.02")))
            (local vec2 w (mix (- (fl 1) f) f o))
            (local float k (* (+ (* w.x w.y) "0.001") (max (exp (- (* gap gap))) "0.0001")))
            (set! sum (+ sum (* (texture2D u_gather tap_uv) k)))
            (set! total (+ total k))))
        (set! sum (/ sum total))
        (local vec4 albedo (texture2D u_albedo uv))
        (local float diffuse (* (step (fl 0) albedo.a) (- (fl 1) (clamp albedo.a (fl 0) (fl 1)))))
        (local float open (mix sum.a (- (fl 1) sum.a) u_overlay))
        (set! gl_FragColor (vec4 (* sum.rgb albedo.rgb diffuse) open)))))

  (define-record-type ($gtao $make-gtao gtao?)
    (fields (immutable gather $gtao-gather) (immutable blur $gtao-blur) (immutable apply $gtao-apply)
            (immutable a $gtao-a) (immutable b $gtao-b)
            (immutable radius $gtao-radius) (immutable reach $gtao-reach) (immutable thin $gtao-thin)
            ;; what the last run used, so that apply! cannot disagree with it
            (mutable w $gtao-w $gtao-w!) (mutable h $gtao-h $gtao-h!)
            (mutable linear $gtao-linear $gtao-linear!)))

  ;; Options, in order: radius in world units (1.5); reach, the largest
  ;; search radius as a fraction of the image height (0.12), which bounds
  ;; the cost close to the eye; thin, how strongly thin occluders are
  ;; discounted (0.6); slices per pixel (2); steps per side (4).
  (define (make-gtao width height . options)
    (define (option k default) (if (> (length options) k) (list-ref options k) default))
    (let ((radius (option 0 1.5)) (reach (option 1 0.12)) (thin (option 2 0.6))
          (slices (option 3 2)) (steps (option 4 4)))
      (unless (and (> radius 0) (> reach 0) (>= thin 0)
                   (integer? slices) (exact? slices) (> slices 0)
                   (integer? steps) (exact? steps) (> steps 0))
        (error 'make-gtao "radius, reach, slices and steps must be positive, thin not negative" options))
      ($make-gtao (fx-fullscreen! ($gtao-gather-fs slices steps))
                  (fx-fullscreen! $gtao-blur-fs) (fx-fullscreen! $gtao-apply-fs)
                  (fx-target-hdr! width height) (fx-target-hdr! width height)
                  radius reach thin 0 0 #f)))

  (define (gtao-texture g) (fx-target-texture ($gtao-a g)))
  (define (gtao-width g) (fx-target-width ($gtao-a g)))
  (define (gtao-height g) (fx-target-height ($gtao-a g)))

  (define ($gtao-sampler! program name unit texture)
    (cmd-bind-texture! unit texture)
    (fx-uniform! program name unit))
  (define ($gtao-sizes! program g)
    (fx-uniform! program 'u_size (gtao-width g) (gtao-height g))
    (fx-uniform! program 'u_source ($gtao-w g) ($gtao-h g)))

  ;; Leaves one of its own targets bound.  Texture units 0 to 2 are used
  ;; and unit 0 is released, so the result may be drawn into again.
  (define (gtao-run! g depth normals color w h inverse eye jx jy frame)
    (let ((x (vector-ref inverse 11)) (y (vector-ref inverse 15)))
      ($gtao-w! g w) ($gtao-h! g h)
      ($gtao-linear! g (cons (* 2.0 x) (- y x))))
    (cmd-unbind-texture! 0)
    (fx-bind-target! ($gtao-a g))
    (fx-fullscreen-use! ($gtao-gather g) 0.0)
    (let ((p (fx-quad-program ($gtao-gather g))))
      ($gtao-sampler! p 'u_depth 0 depth)
      ($gtao-sampler! p 'u_normal 1 normals)
      ($gtao-sampler! p 'u_color 2 color)
      ($gtao-sizes! p g)
      (fx-uniform! p 'u_inverse inverse)
      (fx-uniform! p 'u_eye (vector-ref eye 0) (vector-ref eye 1) (vector-ref eye 2))
      (fx-uniform! p 'u_jitter jx jy)
      (fx-uniform! p 'u_radius ($gtao-radius g))
      (fx-uniform! p 'u_reach ($gtao-reach g))
      (fx-uniform! p 'u_thin ($gtao-thin g))
      (fx-uniform! p 'u_frame (mod frame 64)))
    (fx-fullscreen-draw! ($gtao-gather g))
    ($gtao-blur! g ($gtao-a g) ($gtao-b g) depth 1.0 0.0)
    ($gtao-blur! g ($gtao-b g) ($gtao-a g) depth 0.0 1.0)
    (cmd-unbind-texture! 0))

  (define ($gtao-blur! g from to depth x y)
    (cmd-unbind-texture! 0)
    (fx-bind-target! to)
    (fx-fullscreen-use! ($gtao-blur g) 0.0)
    (let ((p (fx-quad-program ($gtao-blur g))))
      ($gtao-sampler! p 'u_gather 0 (fx-target-texture from))
      ($gtao-sampler! p 'u_depth 1 depth)
      ($gtao-sizes! p g)
      (fx-uniform! p 'u_axis x y)
      (fx-uniform! p 'u_linear (car ($gtao-linear g)) (cdr ($gtao-linear g))))
    (fx-fullscreen-draw! ($gtao-blur g)))

  ;; Draws over the bound framebuffer, which must be w by h and must not
  ;; hold the depth or albedo texture as an attachment being written.
  (define (gtao-apply! g depth albedo mode)
    (unless ($gtao-linear g) (error 'gtao-apply! "call gtao-run! first"))
    (unless (memq mode '(overlay buffer)) (error 'gtao-apply! "mode is 'overlay or 'buffer" mode))
    (fx-fullscreen-use! ($gtao-apply g) 0.0)
    (let ((p (fx-quad-program ($gtao-apply g))))
      ($gtao-sampler! p 'u_gather 0 (gtao-texture g))
      ($gtao-sampler! p 'u_depth 1 depth)
      ($gtao-sampler! p 'u_albedo 2 albedo)
      ($gtao-sizes! p g)
      (fx-uniform! p 'u_linear (car ($gtao-linear g)) (cdr ($gtao-linear g)))
      (fx-uniform! p 'u_overlay (if (eq? mode 'overlay) 1.0 0.0)))
    (fx-fullscreen-draw! ($gtao-apply g))
    (cmd-unbind-texture! 0))

  ;; every shader this library compiles, as (name dialect vertex fragment)
  (define (gtao-shaders)
    (list (list 'gather 'es100 #f ($gtao-gather-fs 2 4))
          (list 'blur 'es100 #f $gtao-blur-fs)
          (list 'apply 'es100 #f $gtao-apply-fs))))
