# Goeteia Graphics Stack

The rendering and asset code lives in `lib/gfx/`. Every backend, shader
dialect, math routine, and decoder is pure Scheme compiled to Wasm GC —
no C++, no host-side helpers beyond the JS bridge that replays a command
buffer. This guide walks the stack from the two backends up through
declarative scenes and the compressed-asset pipeline.

## Contents

1. [Rendering backends](#1-rendering-backends)
2. [Shaders as s-expressions](#2-shaders-as-s-expressions)
3. [Declarative scenes](#3-declarative-scenes)
4. [Math](#4-math)
5. [The compressed-asset pipeline](#5-the-compressed-asset-pipeline)
6. [Effects and games toolkit](#6-effects-and-games-toolkit)
7. [How much of a reflection needs drawing](#7-how-much-of-a-reflection-needs-drawing)
8. [CPU rasterization](#8-cpu-rasterization)
9. [Images without a host](#9-images-without-a-host)
10. [Retargeting and CPU skinning](#10-retargeting-and-cpu-skinning)

---

## 1. Rendering backends

Both backends share one architecture: Scheme encodes a frame of API
commands as words into the shared linear (staging) memory, and **one**
bridge call per frame hands the region to a JS replayer that walks the
words and issues the real calls. Resources — programs, buffers, textures
— are JS objects that cannot cross as bytes, so they are created once at
init over the normal FFI and kept in a slot table; commands refer to
slot numbers. Vertex data lives in the same staging memory, so uploads
are zero-copy.

### `(gfx gl)` — WebGL command buffer

The context is WebGL 2 with a WebGL 1 fallback. The `gl-*!` procedures
create resources; the `cmd-*!` procedures encode a frame between
`cmd-begin!` and `cmd-flush!` (the one bridge call). The replayer skips
nothing it is given: a uniform set the stream carries is applied every
time the frame is replayed.

```scheme
(gl-attach! canvas)                      ; once
(gl-program! 0 vs-src fs-src)            ; slot 0, once
(gl-buffer! 1)
(gl-uniform! 2 0 "u_time")
;; ... per frame:
(cmd-begin!)
(cmd-clear! 0.1 0.1 0.15 1.0)
(cmd-use-program! 0)
(cmd-bind-buffer! 1)
(cmd-buffer-data! vertex-base byte-len)  ; from staging memory
(cmd-vertex-attrib! 0 2 0 0)
(cmd-draw-arrays! GL-POINTS 0 n)
(cmd-flush!)                             ; the one bridge call
```

Beyond the basics the module exports offscreen render targets
(`gl-target!`, `gl-target-hdr!`, `gl-target-msaa!`, `gl-target-mrt!`,
`gl-cube-target!` with `cmd-bind-target!` / `cmd-resolve!`), indexed
draws (`cmd-bind-index!`, `cmd-index-data!`, `cmd-draw-elements!`, plus
the 32-bit variants), instancing (`cmd-attrib-divisor!`,
`cmd-draw-elements-instanced!`, `cmd-uniform-matrices!`), cube maps
(`gl-cubemap!`, `cmd-bind-cubemap!`), texture arrays
(`gl-texture-array!`, `cmd-bind-texture-array!`), UBOs (`gl-ubo!`,
`gl-uniform-block!`, `cmd-ubo-data!`), transform feedback
(`gl-tf-program!`, `cmd-tf-begin!` / `cmd-tf-end!`), half-float vertex
attributes (`cmd-vertex-attrib-h!`), rasterizer state (`cmd-depth!`,
`cmd-depth-write!`, `cmd-depth-func!`, `cmd-polygon-offset!`,
`cmd-color-mask!`, `cmd-cull-face!`, `cmd-blend!`), a GPU frame timer
(`gl-gpu-timer!` / `gl-gpu-ms`), and pixel readback. A state command
applies to the draws that follow it in the stream, whenever and however
often the stream is replayed, not at the moment of a JS call; a name or
number it does not accept is refused when the command is encoded, before
any word of it is written. Readback is the
upload path run backwards, and stays a command like any other:
`cmd-read-pixels!` encodes a rectangle plus a staging address, and the
replayer hands `gl.readPixels` a view aimed straight at that address —
so once the frame's one `cmd-flush!` returns, the `w*h*4` RGBA8 bytes
are simply there for `%mem-u8-ref`, with no copy and nothing to await.
It reads whichever framebuffer is bound where the command sits in the
stream, and rows arrive bottom-up as GL delivers them. Picking under
the cursor, saving a screenshot and reading back a compute-style pass
all go through it — at the price documented under "Pixel readback
stalls the frame" in `docs/limits.md`. The `cmd-pos` and `cmd-draws`
counters
make instrumentation free — the frame's byte size is the write cursor
and draws are counted as they encode (see `(gfx stats)`). Example:
`examples/gl-particles.html` (10,000 particles, one call per frame).

### `(gfx gpu)` — WebGPU

The same command-buffer architecture carried to WebGPU: resources in a
slot table, one bridge call per frame replaying staged words into a
render pass and one `queue.submit`. Attach is async (the adapter/device
handshake calls you back), and a `depth24plus` buffer sized to the
canvas comes up with it.

```scheme
(gpu-attach! canvas (lambda () ...ready...))
(gpu-pipeline! 0 wgsl 24 "float32x3,float32x3")
(gpu-buffer! 1 vbytes) (gpu-index! 2 ibytes)
(gpu-uniforms! 3 64) (gpu-bindgroup! 4 0 3)
;; ... per frame:
(gpu-begin!)
(gpu-clear! 0.02 0.02 0.05 1.0)
(gpu-use-pipeline! 0) (gpu-set-group! 4)
(gpu-bind-vbuf! 1) (gpu-bind-ibuf! 2)
(gpu-buffer-data! 3 ubase 64)            ; the whole uniform struct, one write
(gpu-draw-indexed! icount)
(gpu-flush!)                             ; one submit
```

The words go into a region of the staging memory, as in `(gfx gl)`:
`(gpu-region! base limit)` sets where they start and the first byte they
may not reach, and `(gpu-pos)` reads the cursor. `(gfx gpu)` sets no
limit of its own -- place your staging data above the words, or set a
region -- while `sgpu-init!` sets `[0, 64 KiB)`, below everything
`fx-alloc!` hands out. A command that does not fit raises before any of
its words is written past the limit; see "Capacity limits in the graphics
stack" in `docs/limits.md`.

WebGPU has no per-name uniforms, so the shader's entire uniform struct
is one buffer written by a single `gpu-buffer-data!` and bound at
`@group(0) @binding(0)`. Additional capabilities: textures and samplers
(`gpu-texture!`, `gpu-sampler!`, `gpu-texgroup!`), render bundles
(`gpu-bundle!` / `gpu-execute!` — a static scene recorded once, replayed
with no decode), compute passes (`gpu-dispatch!`, `gpu-storage!` — a
storage buffer doubling as the render pass's instance stream), GPU-driven
indirect draws (`gpu-indirect!`, `gpu-draw-indexed-indirect!`), an
HZB occlusion pyramid (`gpu-hzb-init!`, `gpu-end-pass!`, `gpu-hzb!`),
and the frame timer (`gpu-gpu-timer!` / `gpu-gpu-ms`). Examples:
`examples/gpu-torus.html`, `examples/gpu-compute.html` (100,000 particles
on the GPU), `examples/gpu-cull.html`, `examples/gpu-hzb.html`.

A page drives one backend or the other, not both at once.

## 2. Shaders as s-expressions

Both backends consume the *same* shader forms. `(gfx glsl)` renders a
shader form list to GLSL; `(gfx wgsl)` renders the same forms to WGSL.
One source of truth, three dialects (ESSL 1.00, ESSL 3.00, WGSL).

### `(gfx glsl)`

`glsl->string` is a pure function from a form list to a GLSL string — the
`(web css)` of shaders — so shaders compose with `append`, `map`, and
helper functions, and verify headlessly.

```scheme
(glsl->string
  '((attribute vec2 p)
    (uniform float u_time)
    (define (main) void
      (local float w (+ (* p.x (fl 0 50)) u_time))
      (set! gl_Position (vec4 p (fl 0) (fl 1)))
      (set! gl_PointSize (fl 2)))))
```

Top-level forms: `(attribute T name)`, `(uniform T name)`,
`(varying T name)`, `(precision P T)`, `(out loc T name)` (an ESSL 3.00
MRT output), `(const T name expr)`, and
`(define (name param ...) RET stmt ...)`, where a parameter is `(T arg)`
or, qualified, `(in T arg)`, `(out T arg)` or `(inout T arg)`.
Statements include `local`, `set!`, `return`, `if` / `if-else`, `for`,
`discard`, the loop exits `(break)` and `(continue)`, and the call statement
`(call f arg ...)`, which renders `f(arg, ...);` — a function called for
its effect, a `void` one or one whose `out` and `inout` arguments are the
point. In expressions, symbols pass through verbatim (`p`,
`gl_Position`, `v.xy`); exact integers are themselves; `(fl W [F [width]])`
is a float literal with the digits after the point as written (`(fl 2)` →
`"2.0"`, `(fl 0 50)` → `"0.5"`, `(fl 0 5 2)` → `"0.05"`, the third operand
being the fraction's minimum width) so there are no Scheme flonums and no printer
noise; `+ - * /` are infix and `< > <= >= ==` compare; `(?: c a b)` is
the conditional **expression** `c ? a : b` — `if` above is a statement,
and some choices have to be made inside an expression (a sign that must
not be `sign()`, whose zero case is wrong); anything else is
a function call. `glsl300-vs->string` / `glsl300-fs->string` emit
`#version 300 es`, where `uniform-block` becomes a std140 block and
`out` forms declare pinned MRT outputs. A block member may itself be an
array — `((array mat4 256) u_joints)` — which is how a block carries a
palette; std140 gives a `mat4` array the tight 64-byte stride, so such a
block maps one to one onto a run of matrices in staging memory.
An array's size, there and in `attribute`, `uniform` and `varying`, is an
exact positive integer or a symbol, the name of an integral `const`
declared before it, which is written as it stands; anything else, and an
`out` location that is not an exact non-negative integer, is refused by
`glsl-check` before any text is built.
Every position that *introduces* a name — the three global
declarations, `out`, a `const`, uniform-block names and members, function
names and parameters (the last part of a qualified one), `local`, and a
`for` index — is checked against the GLSL ES
1.00 and 3.00 keyword and reserved lists (plus the `gl_` prefix and any
`__`), and a hit is an error from `glsl->string` naming the identifier
and the declaration that introduced it. Both dialects refuse the union
of the two lists, so `sample`, `filter`, `layout` and `smooth` are
refused even when emitting 1.00: the forms are dialect-neutral and one
call away from `glsl300-vs->string`. *References* to built-ins
(`gl_Position`, `gl_FragColor`, `gl_FrontFacing`) are untouched — the
check is about declarations. The same check refuses what the GLSL
compiler would: a `(break)` or `(continue)` that is not inside a `for` of
the same function, a loop exit with anything after it, a loop exit in an
expression (`(set! x (break))`), a `(call)` with no function name, and a
parameter qualifier other than `in`, `out` and `inout`. `glsl-check` runs it alone,
without rendering.

`glsl-attributes`, `glsl-uniforms`, `glsl-varyings` and
`glsl-uniform-blocks` read the interface back out of the forms — how
`(gfx fx)` wires programs automatically, and what
`fx-program-blocks` reports for a built program (block members never
reach the uniform table, so that is the only place to ask whether a
program carries one).

### `(gfx wgsl)`

`wgsl->string` takes the vertex and fragment form lists **together**,
because WebGPU wants one module:

```scheme
(wgsl->string vs-forms fs-forms)   ; -> "struct U {...} ... fn vs..."
(wgsl-layout vs-forms)             ; -> (stride . "float32x3,...") for gpu-pipeline!
```

The two stages' uniforms merge into one struct at `@group(0) @binding(0)`;
varyings become the `VOut` struct the vertex stage returns and the
fragment stage receives; `gl_Position` / `gl_FragColor` / `gl_FragCoord`
respell themselves; and a `sampler2D` uniform splits into a sampler +
texture binding pair (matching `gpu-texgroup!` on the other side).
`wgsl-layout` derives the pipeline's vertex formats from the same
attribute declarations. Two spelling rules WGSL forces: constructors do
not truncate (go through a `local` and swizzle instead of
`(vec3 some-vec4)`), and order uniform members mat4 / vec4 / vec3+pad /
f32 for the std140-like alignment. `(break)`, `(continue)`, the call
statement `(call f arg ...)` and an `in` parameter travel; a top-level `(const ...)` and an `out` or `inout`
parameter do not (WGSL could express the last two only through a
pointer), and `wgsl-check` refuses them rather than leaving them out of
the module, as it refuses a loop exit outside a `for`.
`examples/gpu-tex.html` runs a shader from forms with a texture from
staging bytes.

Every position that *introduces* a name — the three global declarations,
`struct` names and members, `storage` bindings, function names and
parameters, `local`, and a `for` index — is checked against WGSL's own
keyword and reserved lists, so a name the browser would reject is an
error here instead of a pipeline that silently fails to build.
`wgsl-check` runs it alone. The table is WGSL's, not the GLSL one
respelled: `in`, `out`, `inout` and `void` are GLSL keywords that WGSL
leaves free, `fn` / `let` / `var` / `loop` / `alias` / `override` go the
other way, and WGSL reserves `__` as a prefix only where GLSL reserves it
anywhere. Each renderer is held to its own specification.

## 3. Declarative scenes

### `(gfx scene)` — `sgl`, raw-GL

`sgl` is to the GL stack what `sx` is to the DOM. The template splits at
expansion time: geometry from `(gfx mesh)` builds and uploads once, and
a signal-bearing attribute becomes a hole whose effect copies its
signal's value into the node — so a frame is pure arithmetic over
current fields, and only changed values move.

Which attributes take a signal: the per-component ones, read fresh every
frame — `position-x/-y/-z`, `rotation-x/-y/-z`, `scale`,
`color-r/-g/-b/-a`, `fov`, `near`, `far`, `ambient`, `metallic`,
`roughness`. The three- and four-argument shorthands — `(position x y z)`,
`(rotation x y z)`, `(color r g b [a])` — do **not**, nor do a `lod`'s
`(switch d1 d2 ...)` distances: they take numbers, and say so if given
anything else. A `probe`'s `sky`/`lut`/`mips` and a mesh's `texture` do
take an unquote, but it is evaluated **once**, when the scene is built —
as is `(geometry ,m)`, which injects that mesh rather than following it.

```scheme
(define spin (signal 0.0))
(define bob  (signal 0.4))

(define sc
  (sgl (camera (@ (fov 0.9) (position 0.0 3.5 9.0) (look-at 0.0 0.5 0.0)
                  (near 0.1) (far 40.0)))
       (light (@ (direction 0.5 0.8 0.4) (ambient 0.25)))
       (probe (@ (sky ,env) (lut ,lut) (mips 3)))
       (mesh (@ (geometry (plane 14.0 14.0))
                (position 0.0 -1.6 0.0)
                (texture ,tex)))
       (mesh (@ (geometry (torus 1.6 0.55))
                (position -1.8 0.6 0.0)
                (rotation-y ,(signal-ref spin))
                (color 0.95 0.45 0.35)))
       (mesh (@ (geometry (sphere 1.0))
                (position-x 2.2)
                (position-y ,(signal-ref bob))
                (color 0.85 0.88 0.92)
                (metallic 1.0) (roughness 0.15)))
       ;; alpha < 1 -> the translucent pass, drawn last, back to front
       (mesh (@ (geometry (box 3.0 2.4 0.1))
                (position 0.0 1.2 3.2)
                (color 0.5 0.75 0.95 0.35)))))

(fx-loop!
 (lambda (t dt)
   (cmd-clear! 0.05 0.06 0.10 1.0)
   (signal-set! spin t)
   (signal-set! bob (fl+ 0.4 (fl* 0.8 (flsin (fl* 1.5 t)))))
   (sgl-draw! sc)))
```

Tags are `camera`, `light`, `probe` (the `(gfx ibl)` pair PBR meshes
reflect), `group` (children inherit the parent transform, so one signal
swings a whole assembly), `lod`, and `mesh`. Geometry specs are the
`(gfx mesh)` generators — `(plane w d)`, `(box w h d)`,
`(sphere r [segs rings])`, `(cylinder r h [segs])`,
`(torus R r [segs rings])` — or a lone unquote yielding a `(gfx mesh)`
mesh. `$sgl-build` and `sgl-scene?` round out the exports; `sgl-draw!`
renders a frame.

The projection takes its aspect from the viewport the frame set last
(`cmd-stream-viewport`): `fx-bind-target!`, `fx-bind-canvas!` and the
frame loops each set one, so a scene drawn into an offscreen target, or
into a part of the canvas through `cmd-viewport!` (a split screen), keeps
its proportions rather than taking the canvas's. Where no viewport was
set in the stream, the canvas's aspect is used, as before; and
`(sgl-draw! sc aspect)` gives the aspect outright.

What the scene does with those declarations:

- **Materials** are declarative per mesh: the default is
  `mesh-lit-vs`/`-fs` (one directional light, ambient floor, solid
  color); `(texture slot)` switches to the UV program with the color
  multiplied in; `(metallic m)` or `(roughness r)` switch to PBR against
  the scene's `probe`.
- **Culling**: a mesh whose bounding sphere (`mesh-bounds`, scaled and
  placed by its fields) falls outside the camera frustum uploads no
  geometry, emits no per-mesh uniform, and issues no draw. What it does
  not save is the per-group setup — selecting the program and setting
  the material's own uniforms happens before any of that group's nodes
  are tested, so a frame in which every node is culled still switches
  programs and, for textured and PBR groups, still sets the sampler and
  probe uniforms.
  Two cull paths, and which one runs is not the author's choice:
  instanced groups test four spheres at a time (centers and radii SoA
  in staging, each frustum plane testing all four in five SIMD
  instructions); everything else is tested one sphere at a time. An
  instanced group whose camera, transforms, colors and LOD membership
  all stood still since the last frame does not cull at all — it
  redraws the set it packed before.
- **Instancing**: two or more meshes with the same literal geometry
  share one upload and draw as ONE instanced call — provided they are
  all in the default lit material (a `(texture ...)`, `(metallic ...)`
  or `(roughness ...)` mesh is never instanced), all opaque, and none
  of their alphas is signal-driven. Otherwise they still share the
  geometry upload, but draw one call each. Each visible instance's
  model matrix composes in closed form (`m4s-trs!` / `m4s-mul!`, SIMD,
  no boxed matrix) straight into the instance buffer with its color
  beside it; culled instances simply don't join the buffer.
- **Static welding**: same-color lit meshes of *different* geometry bake
  their model matrices into fresh vertex data at build and draw as ONE
  mesh under one bounding sphere. "Static" means nothing about the mesh
  can change after the bake: no signal drives its transform, no signal
  drives its color, and it is not a level of a `lod`. A signal-driven
  color is enough on its own to keep a mesh out of the weld, because
  welding discards the original nodes and the baked vertex data would
  hold that color forever.
- **LOD**: `(lod (@ (switch d1 d2 ...)) mesh1 mesh2 ...)` holds detail
  levels of one thing; the eye's distance picks which child draws.
  `n` distances describe `n+1` levels, so a `lod` must hold exactly one
  more mesh than it has switch distances, and says so at build time if
  it does not — a short list would make the object vanish past the last
  distance rather than fall back to its coarsest mesh, and a long one
  would leave meshes that nothing can select.
- **Signal-driven transforms**: matrices cache against a transform
  generation the signals bump. A fully static mesh composes its model
  matrix, world center, and radius exactly once; a frame recomputes only
  what moved.
- **Translucency**: a mesh whose color alpha is below one skips the
  opaque pass and joins a final blended pass drawn back to front with
  depth writes off, so glass reads correctly through glass.
- Frame globals (view-projection, light, ambient, eye) live in one
  std140 Env block every scene program reads from binding 0: 96 bytes
  uploaded once per frame.

Example: `examples/fx-scene.html` (all three materials, a pane of glass,
and a culled straggler).

### `(gfx sgpu)` — `sgl-gpu`, GPU-driven

The same `sgl` notation, culled and drawn entirely GPU-side. Every mesh
joins a geometry group (WebGPU has no cheap per-draw uniforms, so a
"single" is a group of one); each group's instances live in a storage
buffer as matrix + color + bounding sphere; a **compute kernel** culls
them against the frustum and compacts survivors straight into the render
pass's instance stream; and one `drawIndexedIndirect` per group draws
exactly the visible count. The CPU recomposes only matrices whose signals
moved and never inspects an instance.

```scheme
(define angle (signal 0.0))

(define sc
  (sgl-gpu
   (camera (@ (fov 0.9) (position 0.0 6.0 16.0)
              (look-at 0.0 0.0 0.0) (near 0.1) (far 120.0)))
   (light (@ (direction 0.5 0.8 0.4) (ambient 0.3)))
   (group (@ (rotation-y ,(signal-ref angle)))
     (mesh (@ (geometry (torus 2.0 0.6 24 16))
              (position 0.0 1.5 0.0) (color 0.9 0.5 0.3)))
     (mesh (@ (geometry (box 1.2 1.2 1.2))
              (position 4.0 1.5 0.0) (color 0.4 0.7 0.9))))
   (mesh (@ (geometry (plane 40.0 40.0))
            (color 1.0 1.0 1.0) (texture 40)))
   ;; alpha < 1 -> the src-over blend pipeline, depth writes off, last
   (mesh (@ (geometry (box 6.0 4.0 0.2))
            (position 0.0 3.0 6.0) (color 0.5 0.75 0.95 0.35)))))

(gpu-attach!
 (get-element-by-id "c")
 (lambda ()
   (gpu-texture! 40 64 64)
   (gpu-texture-data! 40 check-base 64 64)
   (sgpu-init! sc (get-element-by-id "c"))
   (fx-ticks!
    (lambda (t dt)
      (signal-set! angle (fl* 0.7 t))
      (gpu-begin!)
      (gpu-clear! 0.04 0.05 0.09 1.0)
      (sgpu-draw! sc)
      (gpu-flush!)))))
```

Exports: `sgl-gpu`, `$sgpu-build`, `sgpu-init!`, `sgpu-draw!`,
`sgpu-scene?`. Materials are lit solid color, `(texture slot)`, and
translucency (alpha below one draws last on a src-over blend pipeline
with depth writes off). Grouping keys on geometry AND texture. PBR
probes, `lod` containers, static welding, and HZB occlusion remain the GL
backend's for now. Example: `examples/sgpu-scene.html`.

## 4. Math

`(gfx mat)` is scalar arithmetic, vec3, and column-major mat4 over
plain flonum vectors — pure, verifies headlessly. Its `flsin`, `flcos`
and `fltan` bind the prelude's range-reduced trig (the flonum layer
under `sin`/`cos`/`tan`, one implementation for the whole system) so
both compiler hosts emit identical bytes.

The inverses come the same way — `flasin`, `flacos`, `flatan`,
`flatan2`, each a reduction onto one series, accurate to 1e-7 across
its whole domain (measured within a few ulps of a host `Math`).
`flasin` / `flacos` **clamp** arguments outside [-1, 1] instead of
answering NaN, because a dot product of two unit vectors leaves that
interval by an ulp as a matter of course; `flatan2` follows
`Math.atan2`'s signs, answers 0 at the origin, and does not
distinguish negative zero.

**Quaternions** are 4-element vectors `#(x y z w)` — the shape
`(gfx gltf)` stores node rotations in, and the shape `m4-from-quat`
reads. The algebra is `q-mul`, `q-conj`, `q-neg`, `q-dot` and
`q-normalize`:

- `q-mul` is the Hamilton product in the composition order the
  matrices use: `R(q-mul a b)` = `R(a)` · `R(b)`, so
  `(q-mul q r)` turns `q` by `r` expressed in **q's own frame** —
  which is what posing a joint by a local twist means. It does not
  commute; the operands the other way round give the other frame's
  answer.
- `q-conj` negates the vector part and keeps the scalar one. On a
  **unit** quaternion that is the inverse rotation and
  `(q-mul q (q-conj q))` is `#(0 0 0 1)`; on a non-unit one the
  product is the squared norm, so normalize a long-composed chain
  first.
- `q-neg` negates *every* lane. `q` and `(q-neg q)` are the **same**
  rotation (the double cover) — which is why a track that must not
  take the long way round flips a key whose dot with the previous
  one is negative. That makes it a different operation from
  `q-conj`, which is a different *rotation*.
- `q-normalize` divides by the norm, answering the identity rather
  than four NaNs for the zero quaternion, which is not a rotation
  and has no direction to keep.
- `q-slerp` interpolates two unit quaternions along the shortest arc
  at a constant angular rate (`t` unclamped, near-parallel pairs
  falling back to a normalized lerp) — the rate is what separates it
  from the nlerp `gltf-animate!` samples with.

Like the rest of the file these assume flonum components; they are
the per-frame hot path, and a rotation read out of the node table is
flonum in every lane. `test/mat-quat.ss` judges them by their laws
(associativity, the norm law, the anti-homomorphism, the double
cover) against the rotation matrices they have to agree with.

```scheme
(define proj (m4-perspective 0.9 (/ 800.0 600.0) 0.1 100.0))
(define view (m4-look-at (v3 0 0 6) (v3 0 0 0) (v3 0 1 0)))
(fx-uniform! p 'u_mvp (m4-mul proj (m4-mul view (m4-rotate-y t))))
```

A mat4 is a 16-element vector, column-major (what `uniformMatrix4fv`
expects). `m4-mul` runs ~3.5× faster through the Wasm SIMD primitives
once `fx-init!` hands it scratch: each result column is one
`%f32x4-scale!` plus three `%f32x4-axpy!`. Constructors and camera
matrices (`m4-perspective`, `m4-ortho`, `m4-look-at`, `m4-rotate-x/-y/-z`,
`m4-translate`, `m4-scale`, `m4-from-quat`, `m4-inverse`,
`m4-unproject`) coerce their arguments; the operations assume flonums,
being the per-frame hot path.

The **`m4s` family** refunds the copy tax entirely. A matrix is a staging
*address*, not a boxed vector:

- `m4s-mul!` chains matrices in pure SIMD with no boxed read in or vector
  out.
- `m4s-trs!` composes a whole T·Ry·Rx·Rz·S in closed form;
  `m4s-tqs!` composes T·quat·S (the glTF skeleton path).
- `m4s-write!` / `m4s-read` / `m4s-identity!` move between addresses and
  boxed vectors when needed.
- `cmd-uniform-matrix4s!` (in `(gfx gl)`) uploads by carrying the address
  in three words — the replayer reads the floats in place.

This is the zero-boxing composition the scene backends use: instance
matrices, welded transforms, and joint palettes all compose into staging
memory with no allocation. The `v3-*!` destructive spellings (`v3-add!`
… `v3-normalize!`) land results in a caller-owned vector so per-frame
loops allocate once. Culling helpers: `m4-frustum-planes`,
`sphere-in-frustum?`, and the unboxed `sphere-in-frustum-xyz?`.

### Scalars: `fl-clamp` `fl-lerp` `fl-damp` `fl-turn` `fl-smooth`

Underneath the vectors, and the reason `(gfx mat)` is worth importing
into a headless simulation that owns no matrices: it has no GL in it at
all. `fl-clamp` and `fl-lerp` are what they sound like — `fl-lerp`
deliberately does **not** clamp, since extrapolation past either end is
half of what it is for, and the bounded version is `fl-clamp` composed
onto it rather than the other way round. `fl-smooth` is the usual
smoothstep, `t*t*(3-2t)` over a clamped `t`.

`fl-damp` and `fl-turn` are the two that are worth having written down,
because they are the two that get rewritten wrong.

**`fl-damp` is frame-rate independent, and that is a statement about
composition.** `(fl-damp x target rate dt)` retains a fraction
`exp(-rate*dt)` of the distance to the target, and that fraction
multiplies over a subdivision of the interval — so sixty steps of 1/60
and six steps of 1/6 land in the same place. The version that moves a
fixed fraction of the distance each frame does not: it converges twice
as fast at 120 fps as at 60, which is the same code and the same
numbers producing a different simulation on a faster machine.

The result is formed as `target + (x - target) * r` rather than as an
interpolation by `1 - r`. Since `r` never leaves `[0,1]`, the answer
never leaves the segment between `x` and the target, no matter how large
`rate*dt` grows; the `lerp`-by-`rate*dt` form sails past the target as
soon as `rate*dt` exceeds 1. A `dt` of zero answers `x` itself, not a
rounding away from it, so a paused simulation does not drift.

**`fl-turn` takes the short way round.** Heading arithmetic that ignores
the seam turns 350 degrees left to reach a target 10 degrees right;
`fl-turn` folds the difference into `[-pi, pi)` before damping it, so
the turn is always the short one. Its **answer** is not folded — it
stays beside the angle handed in, so a caller integrating it sees a
continuous quantity instead of a jump every time it crosses the seam. A
caller who wants a canonical angle folds it once, where that matters.

Both refuse a negative rate and a negative `dt` by name. `fl-clamp`
refuses ends that are the wrong way round, and `fl-smooth` refuses ends
that are equal or reversed rather than dividing by zero and returning a
plausible `0.0` — the argument being that a caller who computed those
ends has a bug upstream, and a swapped or invented answer hides it.

**The exponential is this library's own.** The prelude has none, and
nothing weaker will do: frame-rate independence *is* the identity
`r(a+b) = r(a)·r(b)`, and only an exponential satisfies it. The
implementation reduces `x = k·ln2 + f` with `|f| <= ln2/2`, evaluates
`exp(-f)` by fourteen Horner terms, and takes `2^-k` by halving, which
is exact. Past `rate*dt = 40` it answers zero, where the true value is
under 5e-18 and every use here multiplies it by a difference before
adding it to a target.

Measured against `math.exp` over `rate*dt` in `[0.0001, 39.9]`: within
**8 ulps**, and the error grows with `k` because the reduction rounds
`k·ln2` once — the same shape of bound, and the same cause, as the
prelude's trig (see `docs/limits.md`). Both targets produce identical
bits, since every step of it is flonum arithmetic and an integer loop.

## 5. The compressed-asset pipeline

The highlight of the stack. Every decoder is written **from spec in pure
Scheme, zero C++**, each **golden-verified byte-for-byte** against its
reference tool, and each **DCEs to a few KB** inside a module — where the
official C++ equivalents are hundreds of KB of Wasm all their own.

### `(gfx gltf)` — GLB assets

GLB (binary glTF 2.0) files land in staging memory; the JSON chunk parses
through `(web json)` and accessors read f32/u16 straight out of the
binary chunk — the Wasm float loads *are* the decoder, no float decoding
pass.

```scheme
(gltf-fetch! "duck.glb" (lambda (g) (set! duck g)))   ; browser: fetch + parse
;; ...
(define p (fx-program! mesh-lit-vs mesh-lit-fs))
(fx-loop! (lambda (t dt)
            ;; ...
            (gltf-draw! g p vp)))                       ; all primitives, lit
```

What loads: every primitive's POSITION (+ NORMAL, or +y when absent),
u8/u16/u32 indices, node TRS/matrix transforms accumulated through the
scene graph, `baseColorFactor` and metallic/roughness factors, the
material's texture slots as references (below), embedded image data
(`gltf-load-textures!`), cameras, skins, and animations; which of the
material's maps `gltf-draw!` actually binds is in `docs/limits.md`
("Maps `gltf-draw!` loads but does not draw"). Two kinds of accessor
glTF allows are not read, and an asset holding one is refused: an
accessor with no `bufferView` ("accessor without a bufferView is not
supported") and a sparse accessor ("sparse accessor is not supported").
A malformed asset -- a JSON field of the wrong type, an index or an
extent past what it refers to, a GLB with no JSON chunk -- is refused
with who `gltf`, the field named ("accessors[2].componentType"), never
read past. Untextured
the stride follows the ATTRIBUTES the asset carries, never the
material: position+normal alone is 24 bytes, a `TEXCOORD_0` (or
anything past it) adds the 8-byte uv slot, `TANGENT`, `COLOR_0`
and the skin inputs add 16, 16 and 32, and a `TEXCOORD_1` adds a
further 8 at the very END of the vertex.

### A material's texture slots are references, not image indices

`gprim-base-tex`, `gprim-mr-tex`, `gprim-normal-tex`,
`gprim-emissive-tex` and `gprim-occlusion-tex` each answer a `gtexref`
or `#f`. A reference names five things: `gtexref-texture` (the index
into the file's `textures[]`), `gtexref-image`, `gtexref-sampler`,
`gtexref-texcoord` (0 or 1 — which UV set the slot reads) and
`gtexref-factor` (`normalTexture.scale`, `occlusionTexture.strength`,
or 1.0 for the slots that carry no scalar).

The distinction that matters is texture versus image: two textures may
share one image and differ only in sampler, and naming the image alone
collapses them into one. `gltf-textures` hands back the file's array as
`(image . sampler)` pairs and `gltf-samplers` the sampler records
(`gsampler-mag`, `-min`, `-wrap-s`, `-wrap-t`; the filters stay `#f`
when the file omits them, the wrap modes default to `10497`/REPEAT).
`gltf-load-textures!` builds one GL texture per distinct
`(image . sampler)` pair and applies the sampler state; a texture with
no sampler keeps the parameters every texture is created with, so an
asset without a `samplers[]` array behaves exactly as it did.

The older `gprim-normal-img` / `-emissive-img` / `-occlusion-img`
accessors still answer an image index. They are projections of the
references now rather than separate fields, so the two cannot disagree. `gprim-layout` names what is
present, in interleave order — that, not `gprim-textured?`, is the
contract `gltf-draw!` matches a program against: it compares name AND
component count per attribute, because wrong widths can cancel out in
the total (a `vec2` position beside a `vec4` normal spans the same 24
bytes as two `vec3`s while every offset past the first is wrong). A
program declaring per-instance `i_*` attributes is refused too — this
entry point binds no instance buffer, so the shader would read zeros.
Skinning is a dimension rather than a shader variant:
`(gltf-skin-shader vs)` turns any static vertex shader into its skinned
form — padding the slots the interleave always carries, rewriting
`a_pos` and `a_tangent.xyz` through the blended joint matrix and
`a_normal` through that matrix's **cofactor**, and leaving the varyings
alone so the same fragment shader still pairs. A normal is a covector:
the cofactor is the determinant times the inverse transpose, so it
points where an inverse transpose would without an inversion, and it
stays finite where a collapsed joint has no inverse at all. The sign of
the determinant is folded into the normal and into `a_tangent.w`, so a
mirroring joint turns the surface's normal round and its handedness
with it; a determinant of exactly zero counts as positive, because
`sign()` answers zero there and would erase the result. `gltf-skin-
normals!` computes the identical expression on the CPU, so the two
sides agree. Skinned normals and tangents come out of the vertex stage
normalized (guarded, so a zero-length result stays zero) — the static
path in `(gfx mesh)` does not normalize, which is a residual rather
than a decision. The palette it
declares is `uniform mat4 u_joints[32]`, which is all ESSL 1.00 can
carry; `(gltf-skin-shader3 vs)` is the same combinator with the other
carrier — a std140 block `Skin { mat4 u_joints[256]; }` — for rigs with
fingers and a face. The two differ in nothing but that declaration: the
shader body reads `u_joints[i]` either way, and the built-in
`gltf-skin-vs` / `gltf-skin-vs3` are both derived from `mesh-tex-vs`
rather than written out. `(gltf-skin-program3! vs fs)` builds the big
one and wires its block to `gltf-skin-binding` (1, leaving 0 to the
`(gfx scene)` frame-globals block) in one call. `gltf-draw!` then picks
the upload from the *program*: a `u_joints` uniform means the
three-word `cmd-uniform-matrices4s!` path, a `Skin` block means
`cmd-ubo-data!` + `cmd-bind-ubo!`. The two are mutually exclusive by
construction — a block member has no uniform location of its own — so
nothing depends on declaration order, a small skin draws on either, and
the one combination that cannot work, a skin past 32 on a 32-slot
program, is refused by name instead of truncated. A renderer
driving its own shaders reads `gltf-prim-world` for a primitive's
current model matrix — the identity for a skinned one, since glTF has
a skinned mesh ignore its node transform and the palette already
carries the pose (`gprim-world` is the bind pose, and neither follows
the optional root). `gprim-textured?` says whether there is a base
color image to sample, which is a different question from what layout
a program must declare. Animation is sampled and blended:
`gltf-animate!` poses a clip completely each frame (looping, nlerp
rotations; the nodes a clip touches return to bind first, so a channel
the clip does not drive reads as bind rather than as whatever ran
before), `gltf-animate-blend!` crossfades two clips posed
independently — which is what lets clips with different channel sets
fade correctly — `gltf-weights!` /
`gprim-morph` drive morph targets, and `anim-machine` / `anim-goto!` /
`anim-update!` package named states over clips with per-transition
fades. Interrupting a live fade does not jump: the machine freezes
the pose on screen — a blend no clip can reproduce, so the blend
itself is saved — and fades from there to the incoming clip, easing
any node the incoming clip does not drive from its frozen value to
bind over the same transition. Interrupting again refreezes whatever
is displayed at that moment, so the second slot holds either a clip
or a saved pose and the machine still carries exactly one transition. `gltf-animation-names` and `gltf-animation-duration` report a
clip's name and its length in seconds — the period `gltf-animate!`
wraps its clock into.

Clip time comes in both flavours, and the difference is a contract
rather than a detail. `gltf-animate!` **wraps**: its clock is
`t - dur*floor(t/dur)`, the half-open interval `[0, dur)`, which is
what a playing clip wants and which makes `t = dur` read as `t = 0` —
the *first* keyframe, not the last. `gltf-pose-at!` is the same
sampling with the clock **held** at both ends, `[0, dur]` inclusive:
past the end it stays on the last keyframe, before the start it stays
on the first, and inside the clip the two are the same function.

```scheme
(gltf-pose-at! g ai (gltf-animation-duration g ai))   ; the END pose
(gltf-animate! g ai (gltf-animation-duration g ai))   ; the START pose
```

Reach for `gltf-pose-at!` when scrubbing a timeline, seeking, reading
a clip's final pose, sampling `N+1` evenly spaced times inclusive of
both ends, or holding the last frame of a one-shot instead of
restarting it; `gltf-animate!` is the loop. Both clamp the clock to
the clip's own domain, so a clip carrying keyframes at negative
timestamps reaches them through neither. `test/gltf-pose.ss` pins the
pair apart at `t = dur`.

A pose does not have to come from a clip at all.
`gltf-node-translation`, `gltf-node-rotation` and `gltf-node-scale`
read one node's local transform (as a fresh 3-, 4- and 3-vector), and
their `-set!` forms write it — loose components, one vector or one
list, whichever the caller already has, widened to flonums on the way
in because a pose parsed out of JSON carries an exact `0` wherever a
lane is exactly zero. Writing a local **is** the pose:
`gltf-joint-palette!` recomposes every global from exactly those slots
on every call, and `gltf-draw!` / `gltf-skin-positions!` /
`gltf-skin-normals!` call it, so an IK solve, a motion-capture
retarget or a ragdoll poses the skeleton with no library code
involved, no dirty flag and nothing to invalidate. What *does*
overwrite a hand write is a clip — `gltf-animate!`, `gltf-pose-at!`
and `gltf-animate-blend!` reset the nodes their clip touches to bind
and then write these same slots — so pose by hand after sampling, or
on nodes no clip touches.

```scheme
(gltf-node-rotation-set! g joint (q-mul (gltf-node-rotation g joint) dq))
(gltf-node-translation-set! g root 0.0 1.5 0.0)
(gltf-joint-palette! g 0)               ; already reflects both
```

`gltf-node-count` is how many nodes the table holds — the bound every
index above is checked against, and the loop bound for walking the
whole skeleton without reaching for the raw table.
`gltf-node-parent` gives a node's parent index (`-1` at a root) for
walking the chain. `gltf-node-matrix?` says whether the node carries
glTF's *matrix* form of a transform rather than TRS: such a node
ignores its TRS slots entirely — `$node-local` and the palette both
read the matrix in preference — so the three setters **refuse it by
name** instead of writing slots that pose nothing, and they check
before writing, so a refused call leaves the node exactly as it was.
An importer that wants the TRS path on such an asset has to decompose
the matrix itself.

The skeleton composes without a boxed matrix anywhere: each node's local
is `m4s-tqs!` in closed form, parent chains multiply in SIMD
parents-first into a resident staging arena, and `gltf-joint-palette!`
hands back the palette's address for a three-word upload. `gltf-parse`
works on any GLB bytes already in staging, so parsing verifies headlessly
(`test/gltf.ss`). Examples: `examples/fx-gltf.html` (lit Box),
`fx-gltf-tex.html` (textured), `fx-fox.html` (the rigged Fox, Survey /
Walk / Run crossfade on keys 1-3).

### `(gfx glb)` — writing GLB

The other direction: a mesh built or edited in staging memory leaves as
a file any glTF tool reads. `glb-write!` wraps an interleaved vertex
block and an index block that are *already there* — nothing is repacked
— and hands back `(base . length)`, the same pair `gltf-parse` takes, so
a round trip is one expression.

```scheme
(define loc (glb-write!
              (list (list '(position normal uv) vbase vcount ibase icount
                          'color (vector 0.8 0.2 0.2 1.0)))))
(gltf-parse (car loc) (cdr loc))       ; read it straight back, or
                                       ; copy the range out to a Blob
```

A primitive is a plain list — `(layout vbase vcount ibase icount
. options)` — not a record only this library can build, so a mesh
generator, a decoder or a parsed asset can all feed it. `layout` names
the attributes present in the order they occupy the interleave, from
the same vocabulary `gprim-layout` reports: `position` `normal` `uv`
`tangent` `color` `joints` `weights` `uv1`, each float32 at
12/12/8/16/16/16/16/8 bytes. A second UV set sits at the END, so a
layout that gains one moves nothing before it. `glb-stride`
and `glb-offset` give a layout's byte stride and an attribute's place
inside it, which is what a generator writing the vertices needs anyway.
The options are a key/value tail: `color` for a `baseColorFactor`
material (absent means no material, and the loader's own default
answers), `index-u32?` for the index width — defaulting to `#t` past
65536 vertices, where `(gfx gltf)` switches too — `stride` for a
padded interleave, and `joints-u16?` for the `JOINTS_0` element width.
`icount` 0 writes a non-indexed primitive.

What comes out is one buffer, a bufferView per vertex block (with a
`byteStride`), per index block and per joint block, one accessor per
attribute plus one per index array, a mesh per node that carries
primitives (one mesh holding all of them when none names a node),
the node array and one scene — with the JSON chunk space-padded and the
BIN chunk zero-padded
to the 4-byte alignment the container specification requires, and with
POSITION's mandatory `min`/`max` computed from the data rather than
guessed. Indices are checked against the vertex count as they are
written: an index that names a vertex the primitive does not own is
refused here rather than drawing garbage in a viewer that never says
why.

`JOINTS_0` is the one attribute that does not stay where it lies. glTF
stores joint indices as unsigned bytes or shorts while the interleave
`(gfx gltf)` builds carries them as floats, so the writer narrows them
into a block of their own and leaves the interleave's 16 bytes
unreferenced; `WEIGHTS_0`, which glTF is happy to take as float32, is
described in place like everything else. A joint index that is not a
whole number the skin owns is refused rather than narrowed, and a
layout naming only one of `joints`/`weights` is refused too — half a
skin binding is a primitive no reader can pose.

Round trip: for a layout in the canonical interleave order (`position
normal`, then `uv`, then `tangent`, then `color`, then `joints` and
`weights`, then `uv1`) `gltf-parse`
reproduces the vertex bytes exactly — `test/glb.ss` compares them byte
for byte. Other layouts are written faithfully but come back
canonicalized, because the loader always gives a primitive a normal
(`+y` when the file has none) and always carries a uv slot once
anything past normal is present. Exporting a parsed asset therefore
needs no adapter beyond the accessors `(gfx gltf)` already exports:

```scheme
(glb-write!
 (map (lambda (p)
        (list (gprim-layout p) (gprim-vbase p)
              (quotient (gprim-vbytes p) (gprim-stride p))
              (gprim-ibase p) (gprim-icount p)
              'color (gprim-color p)
              'index-u32? (gprim-index-u32? p)))
      (gltf-prims g)))
```

Of each primitive's material this carries only the colour, as
`retarget-write-glb!` does: `'color (gprim-color p)` writes the current
rendering colour as `baseColorFactor` and nothing else, so metallic,
roughness, emissive and every texture slot read back as glTF's
defaults, and a primitive whose source wrote no `baseColorFactor` comes
back with an explicit white `(1 1 1 1)`, which glTF defines as the same
colour.

#### Skeletons and clips

`glb-write!` takes a key/value tail of its own for everything that is
not one primitive's vertices — `nodes`, `mesh-node`, `skin`, `anims` —
and each of the four is optional, so the call above stays exactly what
it was.

```scheme
(glb-write!
 (list (list '(position normal uv joints weights) vbase vcount ibase icount))
 'nodes (list (list "mesh" -1)                    ; (name parent T R S)
              (list "j0" -1 (vector 1.0 0.0 0.0))
              (list "j1"  1 (vector 2.0 0.0 0.0)))
 'mesh-node 0
 'skin (list '(1 2) ibm-base)                     ; joint nodes, inverse binds
 'anims (list (list "walk"
                    ;; (node path times values keys interpolation)
                    (list (list 1 'rotation t-base r-base 3 'linear)
                          (list 2 'scale    t-base s-base 3 'step)))))
```

`nodes` is the whole node array in file order. A node is `(name parent
translation rotation scale)`, or `(name parent . options)` with the
same three as keys — a transform is a vector or list of numbers and an
option key is a symbol, so the two spellings never collide. `parent` is
an index, or `-1`/`#f` for a root; children and the scene's roots are
*derived* from it, so a parent that does not exist, a node that is its
own parent, and a parent chain that closes on itself are all refused at
the call. Omit `nodes` and you get the single node the writer emitted
before, carrying the mesh. `mesh-node` says which node carries the mesh
(default 0); that node is also the one that gets the skin, and it gets
it only when some primitive really has `JOINTS_0` — a skinned node
whose mesh has no joint inputs is a file `gltf-parse` cannot pose.

`skin` is `(joint-node-indices inverse-bind-matrices)`. The second
element may be a staging base of `njoints` tightly packed mat4s, a
sequence of 16-number matrices, or `#f` for identity binds.

`anims` is a list of clips, each `(name channels)`; a channel is
`(node path times values keys interpolation)`. `path` is
`translation`, `rotation`, `scale` or `weights`; `interpolation` is
`linear`, `step` or `cubic` (glTF's own `"LINEAR"`/`"STEP"`/
`"CUBICSPLINE"` also work), defaults to `linear`, and may equally ride
in a key/value tail as `'interpolation`. Under `cubic` the values
source holds the specification's in-tangent/value/out-tangent triples —
`3 × keys` elements, in that order — and a morph-`weights` channel
takes `'components` for how many targets a key carries, since glTF
writes those as loose scalars rather than as vectors. Every animation
input accessor gets the `min`/`max` the specification demands, scanned
out of the times themselves; times that go backwards are refused,
because no sampler has a reading for them.

`times`, `values` and the inverse binds are **sources**, and a source
is deliberately wider than staging memory: either a base (tightly
packed float32) or a Scheme sequence of elements, each element a
sequence of `ncomp` numbers — or a bare number when `ncomp` is 1. That
is what makes a parsed asset re-exportable without a staging round
trip, because `(gfx gltf)` hands its skeleton and its clips back as
vectors. `gltf-nodes` gives the runtime node table (`tx ty tz`, `qx qy
qz qw`, `sx sy sz`, matrix, parent), `gltf-skins` gives `#(joint-nodes
inverse-binds)`, and `gltf-anims` gives `#(name channels duration
touched)` with each channel `#(node path times values cursor
interpolation in-tangents out-tangents)`. The one shape that needs
rebuilding is `CUBICSPLINE`: the parser splits the triples into three
vectors and the writer wants them whole again.

```scheme
(define (node->desc i v)                   ; a runtime node -> a descriptor
  (append (list #f (vector-ref v 11)
                (vector (vector-ref v 0) (vector-ref v 1) (vector-ref v 2))
                (vector (vector-ref v 3) (vector-ref v 4)
                        (vector-ref v 5) (vector-ref v 6))
                (vector (vector-ref v 7) (vector-ref v 8) (vector-ref v 9)))
          ;; the camera a node carries rides in the option tail after
          ;; the three transforms
          (let ((c (gltf-node-camera g i)))
            (if c (list 'camera c) '()))))

;; a camera comes back as #(kind p0 p1 p2 p3), which is the writer's
;; own shape as a list
(define (camera->desc c) (vector->list c))

(define (chan->desc ch)
  (let* ((times (vector-ref ch 2)) (vals (vector-ref ch 3))
         (interp (vector-ref ch 5)) (n (vector-length times))
         (out (if (eq? interp 'cubic)
                  (let ((o (make-vector (* 3 n) #f)))   ; in, value, out
                    (let loop ((i 0))
                      (if (= i n)
                          o
                          (begin
                            (vector-set! o (* 3 i) (vector-ref (vector-ref ch 6) i))
                            (vector-set! o (+ (* 3 i) 1) (vector-ref vals i))
                            (vector-set! o (+ (* 3 i) 2) (vector-ref (vector-ref ch 7) i))
                            (loop (+ i 1))))))
                  vals)))
    (append (list (vector-ref ch 0) (vector-ref ch 1) times out n interp)
            (if (eq? (vector-ref ch 1) 'weights)
                (list 'components (vector-length (vector-ref vals 0)))
                '()))))

(glb-write!
 (map (lambda (p) ...) (gltf-prims g))     ; as above
 ;; node->desc needs the index as well as the node, for the camera
 'nodes (let loop ((i 0) (acc '()))
          (if (= i (gltf-node-count g))
              (reverse acc)
              (loop (+ i 1)
                    (cons (node->desc i (vector-ref (gltf-nodes g) i))
                          acc))))
 'mesh-node 0
 ;; a primitive re-exported from a parsed asset names the node and
 ;; skin it came from -- pass 'node (gprim-node p) and 'skin
 ;; (gprim-skin p) in its option tail and the meshes come back split
 ;; the way they were read
 'cameras (map camera->desc (vector->list (gltf-cameras g)))
 'skins (map (lambda (sk) (list (vector-ref sk 0) (vector-ref sk 1)))
             (vector->list (gltf-skins g)))
 'anims (map (lambda (a)
               (list (vector-ref a 0)
                     (map chan->desc (vector->list (vector-ref a 1)))))
             (vector->list (gltf-anims g))))
```

`test/glb-skin.ss` runs exactly this on a four-joint chain carrying a
skinned mesh and three clips, then compares the two generations
accessor by accessor and pose by pose. Read the skeleton back *before*
posing it, though: `gltf-nodes` is the runtime table, which
`gltf-animate!` writes into.

Materials, textures, samplers, embedded images, cameras, several skins
and morph targets all go out through options of their own — the shapes
`(gfx gltf)` reads back, so a parsed asset feeds the writer directly:

```scheme
(glb-write! (list (list layout vbase vcount ibase icount 'material 0
                        'node 0 'skin 0
                        'targets (list (list dpos dnrm #f))
                        'weights '(0.5)))
            'nodes ns
            'images   (list (list png-bytes "image/png"))
            'samplers '((9729 9987 10497 10497))   ; #f = key omitted
            'textures '((0 . 0))                   ; (image . sampler)
            'materials (list (list base-color (cons metallic roughness)
                                   emissive
                                   '(0 0 1.0) #f '(0 0 0.6) #f #f))
            'cameras  '((perspective 0.8 #f 0.1 #f))
            'skins    (list (list joints ibms)))
```

Each material texture slot is `(texture texcoord factor)` or `#f`, where
`factor` is the normal scale or the occlusion strength; `texCoord` 0 and
a factor of 1 are the spec's defaults and are left out of the file. A
material's base colour may be `#f`, which omits `baseColorFactor`
entirely — use `gprim-base-color-factor` rather than `gprim-color` when
re-exporting, because the latter substitutes the glTF default of 1
for a material that never wrote one, and an omitted key and an
explicit 1 are the same value there.

A primitive naming a `node` puts its mesh on that node; primitives
sharing a node share one mesh, and a file where none names a node is one
mesh on `mesh-node`, exactly as before. `skin` and `skins` are the same
option — a one-element `skins` writes the bytes the old `skin` wrote.

Not written: images behind a `uri` (this writer embeds); names on
materials, meshes, skins and cameras — nodes and animation clips do
carry theirs; `alphaMode` / `alphaCutoff` / `doubleSided` and the
`KHR_materials_*` extensions (the reader does not read them either);
`extras` of any kind, which is where a tool keeps morph target names;
and one mesh instanced by several nodes — the reader flattens that
sharing away, so two nodes on one mesh come back as two meshes with the
same contents.

### `(gfx ktx)` — KTX2 decode/transcode

The KTX2 container plus the Basis Universal ETC1S/BasisLZ decoder and the
UASTC path, all from the Khronos specifications.

```scheme
(define k (ktx-parse base len))
(ktx-width k) (ktx-height k) (ktx-level-count k)
(ktx-transcode! k level dst 'rgba)      ; ETC1S -> 'etc1 | 'bc1 | 'rgba
(ktx-uastc-level! k level dst)          ; UASTC -> RGBA
```

The ETC1S decoder reconstructs canonical Huffman codebooks, DPCM endpoint
palettes, the selector history buffer, and the whole slice state machine
in Scheme, then transcodes any level to what the GPU speaks: **ETC1** (a
bit-identical block repack), **BC1** (the table-free path), or **RGBA8**
(the universal fallback needing no extension, and the one carrying alpha
— an RGBA file's alpha is a second grayscale ETC1S slice).
`gl-compressed-family` answers which target the context supports, and
`gl-compressed-level!` uploads the mip chain from staging.
`ktx-stream!` exploits the container layout (smallest mip first) to load
big textures progressively via ranged requests, with `TEXTURE_BASE_LEVEL`
walking down as levels land. UASTC LDR 4x4 blocks (DFD color model 166),
raw or zstd-supercompressed, decode to RGBA through `(gfx zstd)` +
`(gfx uastc)`; `ktx-upload!` picks the path and `ktx-alpha?` reports
alpha. Verified block-for-block against the reference transcoder's unpack
(`test/ktx.ss` for ETC1S, `test/ktx-uastc.ss` for UASTC raw + zstd).

What stays in the bump heap: `ktx-uastc-level!` and `ktx-upload!` take
their staging from it (the inflated blocks, the zstd scratch, the buffer
an upload is transcoded into) and put the water level back before they
return, and also when they raise -- so a loop that uploads leaves
`(fx-mark)` where it was.  The file itself is another matter:
`ktx-parse` reads it in place and every later call reads it again, so
its bytes live as long as the handle; `ktx-fetch!` and `ktx-stream!`
copy the file into the heap themselves and keep it.  `ktx-stream!` also
keeps the staging it transcodes into, one buffer per phase.
Example: `examples/fx-ktx.html`.

### `(gfx zstd)` — Zstandard, RFC 8878

A single-frame Zstandard decompressor over staging memory, no libzstd:
the frame, all three block types (raw / RLE / compressed), Huffman
literals (direct and FSE-described weights, single- and four-stream), and
the three interleaved FSE sequence streams.

```scheme
(zstd-decode! src slen dst scratch)   ; -> bytes written at dst
```

`scratch` is a spare region (≥ one block's literal size) where decoded
literals stage before the sequence stage interleaves them with
back-references. Two bitstreams live in one decoder: FSE table
descriptions read forward from a byte, Huffman and FSE payloads read
backward from a sentinel bit at the end. KTX2 wraps its UASTC payload in
one zstd frame (supercompressionScheme 2) and this unwraps it. Verified
byte-for-byte against the `zstd` CLI over four inputs — a raw block, RLE
literals, Huffman + FSE, and a large four-stream blob with FSE-described
weights (`test/zstd.ss`).

### `(gfx uastc)` — UASTC LDR 4x4 → RGBA

From the Basis Universal transcoder. A UASTC block is 128 bits of
ASTC-like data: a 7-bit mode code (19 modes) selects 1/2/3 subsets, one
or two weight planes, and RGB / RGBA / LA / solid layout; endpoints and
per-texel weights unpack and interpolate to 16 texels.

```scheme
(uastc-block! src dst)          ; one 16-byte block -> 64 bytes RGBA
(uastc-decode! src dst w h)     ; a whole level
```

UASTC packs its BISE trits/quints as plain base-3/5 bundles (its
simplification over ASTC), so endpoints decode without the ASTC bit
interleave, and the 2/3-subset partitions come from precomputed pattern
tables rather than a 32-bit hash. Ported via a reference Python decoder
validated against basisu's RGBA32 unpack, then to Scheme; the golden
covers the 13 modes the basisu encoder emits across solid / gradient /
noise / partitioned / dual-plane / LA inputs, byte-for-byte
(`test/uastc.ss`).

### `(gfx meshopt)` — EXT_meshopt_compression

The vertex and index codecs gltfpack emits, plus the filters, from the
meshoptimizer sources.

```scheme
(meshopt-vertex! src slen dst count stride)   ; ATTRIBUTES
(meshopt-index!  src slen dst count stride)    ; TRIANGLES
(meshopt-filter-oct! dst count stride)         ; then, in place
```

The vertex codec is an SoA byte-plane transpose with 2-bit group
selectors over {0,2,4,8}/{0,1,2,4,8} bit widths and zigzag-delta with a
tail-seeded last vertex; the index codec uses edge/vertex FIFOs, the
codeaux table, and LEB128 zigzag free indices
(`meshopt-index-sequence!` handles the sequence variant). Filters:
`meshopt-filter-oct!` (octahedral normals), `meshopt-filter-quat!`
(quaternions), `meshopt-filter-exp!` (exponential). `(gfx gltf)` reads a
compressed bufferView through this as if it were uncompressed. Verified
byte-for-byte against the reference `meshopt_decoder` on gltfpack output —
a plain Box and a rigged Fox exercising free indices, the FIFOs, reset,
and the exp/quat filters (`test/meshopt.ss`).

> Note: gltfpack also emits KHR_mesh_quantization (integer vertex
> formats). That is a separate extension; the meshopt codec here is
> complete, but a fully quantized asset needs quantization dequant before
> it renders correctly end-to-end.

## 6. Effects and games toolkit

### `(gfx fx)` — the effects harness

`(gfx fx)` sits over `(gfx gl)` and wires programs from their own
declarations: a shader authored as `(gfx glsl)` forms already declares
its interface, so `fx-program!` reads the attribute/uniform declarations
back out and does the bookkeeping — locations, interleaved offsets,
uniform slots, staging-memory layout, the rAF loop. A shadertoy-style
fullscreen effect is a handful of lines:

```scheme
(fx-init! canvas)
(define q (fx-fullscreen! fragment-forms))     ; a shadertoy in ~15 lines
(fx-loop! (lambda (t dt)
            (fx-fullscreen-use! q t)
            (fx-fullscreen-draw! q)))
```

`fx-init!` owns staging-memory slots from then on: create resources
through `fx-program!` / `fx-buffer!` / `fx-texture!` / `fx-alloc!`, not
hand-numbered `gl-*!` calls. Attribute setup rides VAOs automatically
(the first `fx-use!` of a program/buffer pair records the pointers, each
later one is a single-word rebind), and scalar/vector uniforms skip a
re-send of the value the same stream (one `cmd-begin!` to the next)
already set for that program, once the stream has used the program; the
first set in each stream is sent. Records like these -- uploads, VAO
setups, uniform values -- are believed only while the words that made
them are known to come before the commands that rely on them: earlier in
the same stream, so every replay runs them first, or already run by a
completed flush (a uniform value only the first way); see "Cached GPU
state and dropped
commands" in `docs/limits.md`. `fx-program3!` targets
ESSL 3.00, `fx-tf-program!` transform feedback, `fx-ubo!` a uniform
block. `fx-loop!` frames commands around a t/dt callback; `fx-loop-fixed!`
splits physics (fixed cadence) from render (once per frame with a blend
alpha). `fx-ticks!` (the timing pump) and `fx-init-input!` (polled keys /
pointer, with `key-down?`, `pointer-x`, `pointer-lock!`) have no GL
dependency, so a Three.js or WebGPU scene uses them directly. Render
targets: `fx-target!`, `fx-target-hdr!`, `fx-target-mrt!` (a G-buffer,
n half-float attachments one shader fills in one pass, with a 24-bit depth
texture, `(fx-target-depth-texture t)`, that a later pass can sample),
`fx-target-mrt-msaa!` (the same G-buffer multisampled: `fx-resolve!` blits
every attachment and the depth into the textures that are sampled),
`fx-cube-target!`. `fx-target-mrt-msaa!` needs WebGL 2 and
`EXT_color_buffer_float` or `EXT_color_buffer_half_float`, and takes the
largest sample count that RGBA16F and 24-bit depth both offer up to the
one asked for — `(fx-target-samples t)` says which — or refuses, having
allocated nothing. What a resolve gives along a silhouette is up to the
implementation (some blend of the pixel's samples, not the nearest
surface), so normals, materials and depth can disagree on an edge; and a
depth texture is sampled only after drawing has moved to another target.
The depth texture comes with `fx-target-mrt!`; `gl-target-mrt!` called
directly makes one only when given a depth slot.
`(fx-read-target! t base)` copies a whole target back into staging
memory at `base` (`w*h*4` RGBA8 bytes from `fx-alloc!`); like
`fx-bind-target!` it leaves the framebuffer bound, and on a
multisampled target it reads the resolve framebuffer, so
`fx-resolve!` has to run first.

Staging memory itself is a bump heap, and `(fx-mark)` / `(fx-release! m)`
are the way back down it: `fx-mark` reads the current water level,
`fx-release!` drops it to `m`, and the next `fx-alloc!` hands those bytes
out again. Bracket a rebuild with the pair and a loader loop stays
bounded instead of leaking the previous scene:

```scheme
(define m (fx-mark))
(define asset (gltf-fetch! url))
;; …tearing the whole asset down again:
(fx-release! m)
```

The bookkeeping stops there: there is no per-object free, and
**everything** allocated after the mark dies at the release, silently and
at once — pose arenas, palettes, resident mesh bases, readback buffers,
any staging address a record still holds. Release whole build phases
only, and drop the handles with them. `fx-release!` refuses a mark below
the 64 KiB command region or above the current level (the error names
both numbers), but nothing can tell it who still holds a pointer. Wasm
memory never shrinks; only the pointer moves, so peak occupancy is the
highest level ever reached. See `docs/limits.md`.

Examples: `examples/fx-plasma.html`, `examples/fx-deferred.html`,
`examples/fx-fps.html`, `examples/arena.html`.

#### Loop retirement, and the `__goeteia_*` namespace rule

A long-lived page runs a program more than once — a live editor
recompiles on Run, a demo switcher launches the next demo. Each run
starts its own `requestAnimationFrame` chain, and nothing in the DOM
tells the old chain to stop, so without a retirement protocol the
loops stack up forever and the page gets slower with every Run.

`fx-init!` bumps a generation counter; `fx-ticks!` captures the value
it saw and stops rescheduling itself as soon as the counter moves
past it. `(gfx fx)` handles this for you — the trap is in *where the
counter lives*.

The counter key is deliberately **outside** the `__goeteia_`
namespace. The JS bridge shadows `globalThis.__goeteia_*` per module
instance: a write under that prefix lands in the instance's own map,
never on the real global, and `__goeteia_mem` is answered from the
instance's own exports. That isolation is the point of the prefix —
and it means a counter stored under such a key could never be seen
by a *different* module instance, which is precisely the case this
counter exists for, since the previous run is a different instance.
(Reads still fall through to the real global for keys the instance
has not written, which is how host-planted values like
`__goeteia_canvas` and the loader handles arrive.) The general rule:
`__goeteia_*` is per-instance state a module writes for itself, and
anything that must cross module instances needs a key outside that
prefix.

`fx-init!` takes an optional second argument, the **owner** object
the counter is stored on:

```scheme
(fx-init! canvas)          ; owner defaults to the JS global
(fx-init! canvas mount)    ; scoped to a node you keep
```

The default is the global scope, and that default is deliberate.
Scoping looks tidier, but on a live page every run builds a fresh
subtree, so scoping the counter to anything the run itself created —
the canvas, its parent — hands each run a private counter that
starts at zero, and no run can ever retire the one before it. That
is the leak the counter exists to prevent, reintroduced.

Pass an owner only for the case it is for: one page running two
independent widgets that must not retire each other. Then the owner
must be a node that **outlives the runs** — a container you keep,
never one a run creates.

`(web glyphs)` runs the same protocol for its pointer-tracking
lifecycle, on its own key outside the same prefix, but it can afford
a narrower default: the owner defaults to the **first glyph root**,
which is an element the page already had (that is what the text was
exploded from), not something the run built — so two glyph sets on
one page keep independent lifecycles by default, and the global is
used only when the group list is empty. Both `glyphs-track!` and
`glyphs-dodge!` take the optional owner and return an idempotent
disposer, and a `MutationObserver` calls that disposer when every
tracked root has left the document — so switching to non-glyph UI
drops the listeners without the page having to know it should. A
stale disposer removes its own listeners but leaves the counter and
the cleanup slot alone if a newer run has already claimed them.

### Ambient light, sunlit air and water

Three passes for a renderer that already has depth, normals and a sun
shadow map.  Each is independent, and none needs WebGL 2 shader syntax.

```scheme
(define ao (make-gtao (quotient w 2) (quotient h 2)))
(define air (make-shafts (quotient w 3) (quotient h 3)))
;; per frame, with the scene resolved into textures and no longer bound:
(cmd-blend! 'off) (cmd-depth! #f)
(gtao-run! ao depth normals color w h (m4-inverse vp) eye 0.0 0.0 0)
(shafts-run! air depth w h (m4-inverse vp) eye 0.0 0.0 0
             shadow shadow-vp shadow shadow-vp sun-dir sun-color sky-color
             (vector (shafts-extinction 6000.0) 0.0 14.0 0.7 110.0))
(fx-bind-target! lit)
(cmd-blend! 'premul)
(gtao-apply! ao depth albedo 'overlay)
(shafts-apply! air depth w h)
```

`lit` must not have the depth or albedo texture attached.  `'overlay`
darkens everything in the image, direct sunlight included; a deferred
renderer should use `'buffer` and multiply only its ambient term.

`(gfx gtao)` integrates the open arc between two horizons per slice, and
the light a blocked direction sends back is weighted by exactly the part
of the arc it closed, so visibility and bounce never add up to more than
an open sky.  Beside a wall it agrees with a cosine-weighted ray
integration to within 0.02 at four slices and twelve steps; the defaults
are two and four, meant to be averaged by a temporal filter through the
frame number.  Depth holds no thickness: hidden surfaces neither occlude
nor bounce.

`(gfx shafts)` is single scattering, stated as weather and not
exaggerated: beams show where the sun is ahead and something shades part
of the ray.  `(gfx waves)` gives water normals and the caustic net they
cast from one spectrum, so the two move together; the caustic follows one
light path per point, so where paths cross, past the focus, it is an
approximation.  Focus grows with curvature, and every wave has the same
slope, so the shortest three or four decide the caustic: a wide band of
lengths draws a regular honeycomb, many waves of similar length do not.

### Temporal anti-aliasing and upsampling

`(gfx temporal)` draws each frame a fraction of a pixel aside and keeps
what earlier frames saw.  With equal sizes that is anti-aliasing; with a
smaller input it recovers detail no single input frame holds.

```scheme
(define ta (make-temporal w h (quotient (* w 2) 3) (quotient (* h 2) 3)))
;; per frame
(define j (temporal-jitter ta))
(define vp (jitter-projection still-vp (car j) (cdr j)))
;; draw the scene with vp into color, depth and motion, then
(cmd-blend! 'off) (cmd-depth! #f)
(temporal-run! ta color depth motion (m4-inverse still-vp))
(grade-run! grade (temporal-texture ta) #f 'aces 1.0 w h)
;; and keep vp: the next frame's vertex shader needs it as the previous one
```

The scene writes `motion_vector` (from `motion-shader-functions`) to a
float texture.  Its two clip positions are this frame's vertex under
`vp`, and the same vertex where it was under the last frame's `vp`; for
a surface that does not move, only the matrix differs.

Three things decide whether it looks right:

- **The vector must follow what the eye follows.**  Through clear water
  that is the bed, and in a mirror it is the image, not the surface.
- **Flowing content without a vector needs a negative reactivity.**
  Otherwise the input grid appears in it.
- **Post-processing comes after.**  The filter expects linear radiance,
  and film grain or a vignette would be accumulated with the scene.

Background keeps no history, so silhouettes against an undrawn sky are
smoothed within one frame only.

### `(gfx post)` — two ACES curves

`grade-run!` offers two tone curves under the ACES name, and they are
different fits.  `'aces` is Krzysztof Narkowicz's: one rational curve
applied to each channel.  `'aces-hill` is Stephen Hill's fit of the
ACES reference rendering and output transforms: the colour is taken
from sRGB primaries into AP1 with the reference transform's saturation
folded in, the curve is applied there, and the result is taken back
and clamped to [0, 1].  Its coefficients are Hill's as published,
unscaled.

They do not give the same image at the same exposure.  Worked out in
double precision, mid-grey 0.18 comes out 0.267 under Narkowicz's fit
and 0.106 under Hill's, and between 0.05 and 2.0 Hill's needs about
twice the exposure to give the same grey.  Switching between them is a
change of exposure as well as of curve.  Hill's output matrix can also
take a saturated colour past 1 before the clamp -- (4, 0.1, 0.05) gives
a red of 1.18 -- so such a colour is cut at white rather than rolled
off.  The curves are exported as `tonemap-shader-functions`.

### `(gfx sprite)` — 2D games

`(gfx sprite)` sits over `(gfx fx)` and `(web typeset)`. A glyph atlas
rasterizes each distinct code point once (hidden 2D canvas, one texture
upload), and its measurer doubles as the `measure` for typeset's
`prepare`, so layout and rendering agree glyph for glyph.

```scheme
(fx-init! canvas)
(define at (make-atlas "20px system-ui" 20))
(define bt (make-batch at))
(define lay (layout (prepare "SCORE 42" (atlas-measurer at))
                    800.0 (atlas-line-height at)))
;; ... per frame:
(batch-begin! bt)
(rect! bt 10.0 550.0 120.0 16.0  0.2 0.6 1.0 1.0)   ; a paddle
(draw-text! bt lay 10.0 10.0  1.0 1.0 1.0 1.0)
(batch-draw! bt)                                     ; one draw call
```

Sprites, solid rects (`rect!`, backed by a 2x2 white block at the atlas
origin — solid fills are tinted sprites), and text ride one quad batch:
one buffer upload, one TRIANGLES draw per frame. Coordinates are pixels,
top-left origin. Image sprite sheets ride a separate premultiplied path:
`load-image!` → `make-sheet` → `make-sheet-batch`, with `sheet!` drawing
source rectangles under `'premul` blending. Example:
`examples/breakout.html` (bricks, ball, paddle, and the score text in a
single draw).

### `(gfx collide)` — intersection, sweeping and resolution

Three kinds of question, and they are not variations on one another.
*Does this overlap that* is a predicate over pairs (`sphere-sphere?`,
`aabb-aabb?`, `sphere-aabb?`, the three capsule forms) and answers a
boolean, which is what a trigger volume or a damage check wants. *What
does this ray meet* returns a distance (`ray-sphere`, `ray-aabb`,
`ray-plane`, `ray-triangle`, `ray-mesh`), which is what a picker or a
line of sight wants. *Where does this end up* resolves a movement
against the world (`sphere-aabb-push`, `sweep-sphere-aabb`,
`move-and-slide`, and the `character-*` group over them), which is what
a body being walked around a level wants. Mixing them up is the usual
source of collision bugs: a predicate cannot tell you how far to back
out, and a ray distance cannot tell you whether the swing reached.

`make-aabb-grid` and `grid-near` are the broad phase — a uniform grid
keyed by cell, returning each candidate box once — so the narrow-phase
pairs above run over a handful of neighbours rather than the level.

**The 2D circle group is not a convenience wrapper over the 3D one.**
`circle-circle?`, `segment-circle?` and `move-circle` exist because the
three-dimensional pieces answer a *different question* for a top-down
game, and answer it wrongly:

* `ray-sphere` reports a distance along an **infinite** ray. A sword
  swing is a segment: the arc has an end, and a circle beyond that end
  is not hit. Used as a swing test, `ray-sphere` connects with enemies
  standing behind the target, in the right direction and out of reach.
  `segment-circle?` clamps the parameter to the segment, which is the
  whole difference; a degenerate segment (both ends equal) becomes a
  point-in-circle test rather than a division by zero.
* `move-and-slide` resolves against an **AABB**, and pushes along an
  axis. A circle is pushed along the line of centres, which is a
  different direction and a different resting position — visible as a
  body that slides along an invisible square corner when it should be
  rounding a pillar.
* `sphere-sphere?` is three-dimensional, so using it per pair per frame
  in a plane builds two `v3`s for every test on the hottest path there
  is.

The coordinates are a **pair of numbers**, `(x, y)`. This library does
not say which two world axes they are: a top-down game passes `(x, z)`
and reads the answers the same way. They are deliberately not named
`x`/`z`, because that would burn one game's convention into the API and
leave every other caller translating.

**What `move-circle` guarantees, and where that stops.** It takes the
move in `ceil(|d| / (r/2))` steps and resolves every solid at each one,
so a displacement within an integer number of half-radius hops cannot
pass through a solid it should have hit. That is the guarantee, and it
has an edge: **the step length comes from the moving circle's radius,
not from the radii of what it might hit**, so a large displacement past
a *small* solid can still step over it. This is not general continuous
collision detection, and a "cannot tunnel" with no stated boundary is
the next incident rather than a feature.

Two more properties worth knowing before they surprise someone. Solids
are resolved **in order**, so with two overlapping solids the final
position depends on the order of the vector — doing better means
solving the constraints jointly, and the trade is recorded rather than
hidden; a caller (or a test) may depend on ending up outside both, but
not on *where*. And when two centres coincide there is no line of
centres to push along, so the direction is `+x`: arbitrary, but fixed,
because normalising a zero vector answers NaN and choosing by iteration
order would make the result depend on how the solids happened to be
listed.

## 7. How much of a reflection needs drawing

`(gfx reflect)` is the arithmetic in front of a planar reflection pass.
The world is re-rendered into an offscreen target with a mirrored
camera — the targets of chapter 6 — and almost always only a small
part of that target can ever be sampled, because the reflector covers
a small part of the screen. Rendering all of it wastes fragments in
exact proportion to how small the pond is.

```scheme
(define mirror (reflect-plane-matrix 0.0))          ; about y = 0
(define rvp (m4-mul proj (m4-look-at mirrored-eye focus up)))
(reflect-range vp rvp (list footprint) 8 tw th)
;; => #f  skip the pass
;;    #t  draw the whole target
;;    #(x y w h)  scissor to this, in pixels from the LOWER LEFT
```

The failure mode this exists to avoid is a **silently missing
reflection**: a rectangle one pixel too small reflects nothing there,
and nothing reports it — no error, no black, just a plausible wrong
picture. So the arithmetic leans one way throughout. Anything that
cannot be projected conservatively answers `#t`: a footprint crossing
the eye plane, a vertex that lands at `w <= 0` under the mirrored
projection, a non-finite intermediate, an intersection whose divisor
is too near zero. Rounding is outward only — floor the minimum, ceil
the maximum, then pad, then clamp. `#f` comes back only when the
footprint is provably not visible, never because the arithmetic ran
out of precision.

Clipping happens in homogeneous space against the six half-spaces
`w ± x`, `w ± y`, `w ± z`, carrying world coordinates through the
intersections, because what survives has to be re-projected with a
different matrix. `m4-transform` is the wrong primitive for this: it
divides by w, and w is exactly what these tests are about.

**What the caller owes.** The polygons passed in must already enclose
the maximum displacement the caller's shader applies. A pixel pad
cannot recover geometry a wave pushes into view, because padding
happens after the footprint has been clipped against the main view: a
crest rising into frame from a footprint already rejected contributes
nothing, and the reflection is missing exactly where the wave is.
`pad` covers what happens after projection — distorted sampling,
filter taps.

`m4-crop-rect` restricts a projection to the rectangle, so the
rectangle becomes the whole of clip space. Its first use is culling
the reflection pass against the smaller frustum. Cropping the
projection and scissoring the pass are **alternatives**, not a pair:
cropping while leaving the full viewport stretches the image.

Pixels have their origin at the lower left, matching `gl.scissor` and
`cmd-viewport!`; `(gfx sprite)` speaks the opposite convention. The
bounds are the target's own dimensions, not `fx-width`/`fx-height`,
which are the canvas backing size.

## 8. CPU rasterization

`(gfx raster)` is a rasterizer with no GPU under it and no canvas in
front of it: orbit camera → vertex projection → screen-space scanline →
z-buffer → perspective-correct barycentrics, all of it arithmetic over
staging memory. It verifies headlessly and answers identically on the
Wasm and the JS backend, which is what makes it usable as the geometric
core of a *fitting* pipeline — searching for the camera pose that best
explains a photograph, baking photographs back onto a UV atlas, deciding
what a given view can actually see. Shading, textures and image I/O are
deliberately absent; those belong to the caller.

```scheme
(define n     (rmesh-vertex-count mesh))
(define scr   (make-rmask 256 256 (fx-alloc! (rmask-bytes 256 256))))
(define scratch (fx-alloc! (raster-scratch-bytes n)))
(define cam   (rcam 35.0 15.0 300.0 45.0 0.0 70.0 0.0))  ; az el dist fov target
(render-mask! scr mesh cam scratch)
(mask-iou scr reference)                                 ; the measure of fit
```

**The camera** is an orbit around `target`: `az` degrees about +Y (at
az=0 the camera sits towards +Z and looks at −Z, increasing az swings it
towards +X), `el` degrees of elevation (positive lifts the camera and
tips it down), `roll` about the view direction (positive turns the
*picture* clockwise), `fov` the **vertical** field of view, and
`shift-u` / `shift-v` translating target along the camera's own right
and up axes — how "the subject is off-centre in frame" is said without
opening two more degrees of freedom that move world coordinates. `near`
clips; `far` is metadata that travels along and is never applied.
`make-rcam` takes all twelve, with `#f` for `near`/`far` meaning the
defaults derived from `dist`; `rcam` is the seven-argument shorthand.
`rcam->list` / `list->rcam` move a camera through a fixed field order,
so a pose serialized by another tool reconstructs without either side
owning a private layout.

`rcam-project` answers `#(sx sy depth)` or `#f` when the point is at or
behind the eye plane; `rcam-ray` is the inverse, `#(ox oy oz dx dy dz)`,
and every point along it with t > 0 projects back onto the screen point
it came from. Screen coordinates run x right over [0,W] and y
**downwards** over [0,H], with pixel centres at (i+.5, j+.5).

**The input face is wide and the record is one.** Everything per-vertex
— positions, normals, UVs, colours, a scalar — is a *count, a component
count, and a reader*: `rattr-f32` reads interleaved 32-bit floats out of
staging (base, stride, byte offset: exactly the shape a glTF
primitive's vertex block already has, so `(rattr-f32 (gprim-vbase p)
(gprim-stride p) 0 n 3)` needs no repacking), `rattr-f64` the same at
double width, `rattr-vector` a flat Scheme vector, `rattr-proc` anything
else. Indices are the same idea: `ridx-u16`, `ridx-u32`, `ridx-vector`,
`ridx-range` (the non-indexed draw). Positions are just an attribute
whose first three components get read, so a source carrying a whole
interleaved vertex is accepted where positions are wanted, and
`frame-interp!` interpolates at whatever width the attribute declares
without a second interface.

`render-mask!` owns the whole mask — it clears at entry.
`render-mask-add!` is the accumulating entry: it unions the mesh into
whatever the mask already holds, which is how a multi-primitive asset
renders into one silhouette. Both return the mask's set-pixel count.

**Two rendering paths, on purpose.** `render-mask!` wants only the
silhouette, so it builds no depth buffer and computes no barycentrics;
`render-frame!` builds the full visibility buffer (per pixel: triangle
id, perspective-correct barycentrics, 1/depth). Neither culls backfaces,
so for one and the same camera their silhouettes must agree *byte for
byte* — `frame-mask!` writes the second one and the test compares them.
Two separately written fills being wrong in the very same way is far
less likely than either being wrong alone, which is the whole reason for
keeping both.

Buffers are caller-owned: `rmask-bytes`, `rframe-bytes` and
`raster-scratch-bytes` size them, `make-rmask` / `make-rframe` name a
base. Queries over a rendered frame are `frame-tri`, `frame-depth`
(`#f` where nothing was rasterized — a sentinel infinity would have to
be compared correctly by every caller), `frame-bary!`, `frame-interp!`,
and `frame-point-visible?`, which is the criterion a baker needs:
project a world point, and let it through when the pixel it lands on
holds its own triangle or a depth no nearer than its own within a
relative bias.

**One footprint rule, in one place.** `tri-spans!` decides coverage —
the pixel centre lies inside the triangle — and hands back half-open
`[x0, x1)` spans per scanline. A triangle that covers no pixel centre at
all (a sliver, or one collapsed to a point) falls back to the single
cell holding its centroid, so no triangle ever has an empty footprint
and nothing vanishes from a coverage figure while also escaping the
checks that look for empty regions. `tri-spans!` neither clips nor
wraps: the row window is a parameter and the column clamp is the
caller's, so the same rule serves a viewport that clips and an atlas
that repeats without either policy being buried inside it.

Two edges of the perspective-correct interpolation are worth knowing,
because both were real defects before they were comments:

- **The two barycentric numerators are ordered.** Reversing the terms
  inside either one yields −l1/−l2, and l0 = 1−l1−l2 still sums to 1 with
  a roughly correct depth. Only attribute interpolation *inside* the
  triangle comes out wrong — which neither the mask nor the outline can
  reveal at all, so nothing but an interpolation test catches it.
- **Sub-pixel triangles interpolate at their centroid.** The centroid
  fallback cell lies *outside* the triangle it stands for, so the
  extrapolated weights there can be arbitrarily large — large enough to
  drive 1/depth negative. Weights that leave the triangle collapse to
  (1/3, 1/3, 1/3): on a sub-pixel triangle there is no better answer for
  depth or attributes anyway, and it is what makes the two rendering
  paths' footprints agree strictly.

Trigonometry is reduced **in degrees**, not in radians, so that a
quarter turn is an integer and cos 0 comes back as exactly 1.0. A
reduction that has to evaluate a sine series at π/2 answers 1.0 minus a
few parts in 1e12, and on a 300-unit orbit that error reaches the eye
position multiplied by `dist`. Folded onto [0,45] degrees the series
argument never leaves [0, π/4], where its truncation is far below an
ulp, and the cosine comes from `sqrt(1 − sin²)`.

### Texturing, and the way back

The visibility buffer says *where* every surface point landed. Shading
says what colour it had, and the query below says which texel that
colour came from — the two directions a dense fitting loop needs:
render a pose, compare the render with the photograph, and push the
disagreement back onto the atlas along the very rays that carried the
colour out.

```scheme
(define atlas (make-rimg tw th (fx-alloc! (rimg-bytes tw th))))
(png-decode! src slen (rimg-base atlas))          ; (gfx image) fills it
(define shot  (make-rimg 256 256 (fx-alloc! (rimg-bytes 256 256))))
;; the UV offset is position 12 + normal 12
(define uv    (rattr-f32 (gprim-vbase p) (gprim-stride p) 24 n 2))

(render-textured! fr mesh cam uv atlas 'bilinear shot scratch)
(frame-texel fr mesh uv atlas 130 84)             ; -> #(tx ty), or #f
(frame-diff shot reference silhouette out)        ; -> out = sum count max
```

`rimg` is one container for two roles — the atlas a render samples and
the colour frame a render writes are both *w×h texels of four bytes,
row 0 at the base*, which is exactly what `png-decode!` leaves behind.
Two record types would only have obliged callers to convert between
them. What differs is the sampling rule, and that lives in the samplers.

**The sampling conventions** are stated in one place and assumed
nowhere else. `(u, v)` reach a sampler in the OpenGL sense — u right
over [0,1], v **upwards** from the bottom edge, so row 0 is v = 1 — and
coordinates outside [0,1] *repeat*, glTF's default wrap, under a floored
modulus. glTF itself puts the UV origin at the top left, so a caller
holding glTF texture coordinates samples at `(u, 1-v)`;
`render-textured!`, `frame-texel` and `frame-splat!` apply that flip
themselves. `rimg-texel!` names the texel a nearest sample reads,
`rimg-nearest!` fetches it, `rimg-bilinear!` returns the four channels
**un-quantized** as flonums so the caller decides whether the answer
becomes a byte.

Two details of that rule are load-bearing and neither is an accident:

- **The nearest rule truncates towards zero, it does not floor.** On a
  4-wide atlas, u in (−¼, 0) and u in [0, ¼) both name column 0, while
  u = −¼ exactly names column 3. Flooring instead would shift every
  negative-u sample by a column.
- **1−v is taken twice on the glTF path and the pair is not
  cancelled.** 1−(1−v) is not v to the last bit — v = 0.1 comes back as
  0.09999999999999998 — and cancelling the two would move a texel
  boundary by an ulp on every pixel whose sample lands on one.

**Shading is layered on the visibility buffer, not fused into it.**
`render-textured!` is `render-frame!` followed by `shade-textured!`, and
both halves are exported: two textures through one pose pay for the
geometry once, and the frame is left holding that pose so every query
still applies to the picture just made. Pixels no triangle covered are
written `(0,0,0,0)` — transparent black, so "no surface" is
distinguishable from "a black surface" by alpha alone, which is what
lets the loss below see the difference between wrongly empty and wrongly
dark. `'nearest` copies the texel's bytes verbatim, with no rounding
step anywhere on that path; `'bilinear` quantizes by `min(255, int(x +
0.5))`.

**`frame-texel` is the query, `frame-splat!` is the transpose.** The
query answers "which texel did this pixel read" — `#f` at a background
pixel — and it runs through the same rule the sampler fetches through,
so a nearest render and the query cannot drift apart: the rendered pixel
*is* `rimg-ref` of the texel it returns. Redistributing a correction is
a different question, because under bilinear a pixel has no single
texel, and `frame-splat!` answers that one instead: it calls
`(proc px py tx ty w)` once per (pixel, texel) contribution — once per
covered pixel with w = 1.0 under `'nearest`, four times with the
sampler's own weights under `'bilinear`, so they sum to one and
`Σ w·texel` reproduces the sample. Accumulating `w × correction` into
texel (tx, ty) is what "spray the photograph back onto the UVs" means.
Its `tri` argument selects one triangle, or `#f` for the whole frame.

There is deliberately **no index from texel to pixels**: which pixels a
texel reaches depends on the pose, so the only honest answer is
"enumerate this view and keep what matches" — a caller after one texel
filters on (tx, ty) inside `proc`. And `tri` narrows what is *emitted*,
not what is walked: the scan is the whole frame either way, because a
rendered frame carries no per-triangle bounding box and inventing one
would be a second footprint rule beside `tri-spans!`. What it saves is
the interpolation, the sampling and the callback — nearly all of the
cost — so a caller splatting every triangle in turn should pass `#f`
once and dispatch on `frame-tri` itself.

`frame-diff` is the loss: |a − b| over the pixels a mask admits, filled
into a caller's vector as *(sum, count, largest single-channel
difference)*. **Alpha counts** — a render that put background where the
photograph has surface differs from one that put a black surface there,
and a sum over RGB alone reads both as (0,0,0). The sum comes back as a
flonum: it is a whole number below 2⁵³ for any raster that fits in
memory, so nothing is lost, and every consumer of a loss wants a flonum.
The count and the maximum stay exact, because they are counts. A `#f`
mask means every pixel; an empty mask reports a count of zero rather
than a perfect match over a population of nothing.

`test/raster.ss` pins the geometric conventions against hand-computed
screen coordinates and a pixel-by-pixel countable 8×8 footprint;
`test/raster-tex.ss` pins the sampling ones against a 4×4 atlas on an
8×8 frame whose every expected byte is exact — the fixture's
coefficients are chosen so that no bilinear result lands within a
quarter of a rounding boundary, since a literal that is hostage to the
last ulp tests the ulp and not the sampler. `test/raster-diff.mjs`
renders the same mesh under the same fixture cameras through both
compiler backends and, when a Python reference implementation is pointed
at by `GOETEIA_RASTERLIB`, compares the masks, the visibility buffers
and **both textured renders** with it byte for byte, checks the loss
against a third computation done in JavaScript, and reports the timing
of both.

## 9. Images without a host

`(gfx image)` reads and writes pixels in pure Scheme, so headless
pipelines no longer lean on a browser or a Python helper for their
image IO.  `png-decode!` runs a complete RFC 1950/1951 inflate —
stored, fixed and dynamic Huffman, multi-IDAT streams — plus all
five scanline filters, for 8-bit greyscale, RGB, RGBA and palette
images; interlacing and 16-bit samples are named refusals.
`png-encode!` writes valid PNGs with stored deflate blocks
(correct first; a compressing encoder is a later increment), and
`tga-decode!` covers uncompressed and RLE truecolor.  Inputs come
from staging or a bytevector, output is RGBA8 at a staging base —
exactly the shape `rimg` samples and `render-textured!` writes —
and `inflate!`, `zlib-inflate!`, `crc32` and `adler32` are exported
on their own.  All 32-bit arithmetic rides 16-bit halves, inside the
fixnum range, where a bitwise operation is answered inline.

Two contracts are easy to trip over. First, **these entry points
return multiple values, not aggregates**: `png-info` hands back three
(width, height, source channels), `png-decode!` and `tga-decode!` two,
`tga-info` four, `crc32` and `adler32` two 16-bit halves each. Receive
them, never bind the call with a plain `let`.

```scheme
(let-values (((w h ch) (png-info src len)))
  (png-decode! src len dst (+ dst (* w h 4)) (* h (+ 1 (* w ch)))))
```

Second, **`png-decode!`'s scratch is part of its contract**. The zlib
stream inflates to `h * (1 + w*channels)` bytes of filtered scanlines
before any of it becomes RGBA, and that region has to live somewhere
writable. Omit the argument and it defaults to `dst + w*h*4`, directly
above the output — convenient, but the buffer at `dst` must then be
`w*h*4 + h*(1 + w*channels)` bytes and its tail is overwritten. Pass
one and the output really does need only `w*h*4`. The optional
`scratch-len` bounds it, so a region that is too small is a named
error instead of a wild write. `channels` is the *source's* count,
which is what `png-info` reports and what sizes the scratch; the
decoded output is RGBA8 either way.

## 10. Retargeting and CPU skinning

`(gfx retarget)` moves a clip between skeletons without touching a
bone length: rotations copy locally, only the root chain carries
translation — scaled by the ratio of the two bind extents against
the destination's own bind offsets — and joints resolve by an
explicit map first, normalized names second (case folding,
namespace and rig-prefix stripping), bind pose last.  The channels
come out in the exact shape `glb-write!`'s `'anims` consumes, and
`retarget-glb-node-names` recovers joint names from a GLB's JSON
chunk, since parsed node records do not keep them.

`gltf-skin-positions!` and `gltf-skin-normals!` pose a skinned
primitive on the CPU: the same one-blended-matrix linear blend the
skinned shaders run, through the same f32 lane kernels in the same
order, so the CPU pose is the GPU pose rather than an
approximation — normals included, which take the blended matrix's
cofactor and the sign of its determinant on both sides.  Weights are used as stored — the shader does not
renormalize, so neither does this.  The output is packed vec3 f32
at a staging base, which is an attribute `(gfx raster)` reads
as-is: parse an asset, animate it, pose it, and render it, all
without a GL context.

The pose those two read is whatever the node table currently holds,
which is not required to have come from a clip.
`gltf-node-translation-set!`, `gltf-node-rotation-set!` and
`gltf-node-scale-set!` write a node's local transform by name, and
`gltf-joint-palette!` — which `gltf-skin-positions!` and
`gltf-skin-normals!` both call — recomposes every global from those
slots on every call, so a solver may write a joint and immediately
read the skinned geometry back.  That closes the loop for retargeting
and for motion capture: propose a pose, skin it on the CPU, measure
it against the target, and iterate, with no GL context and no library
edit anywhere in the cycle.  `gltf-node-count` bounds the walk,
`gltf-node-parent` walks the chain and
`gltf-node-matrix?` names the nodes this cannot pose (the setters
refuse them rather than write slots the palette ignores).
`gltf-pose-at!` samples a clip with the clock held instead of
wrapped, which is what a solver seeding itself from a reference
clip's *end* pose needs — see §5.
