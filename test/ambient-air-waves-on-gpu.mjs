// Copyright 2026 guenchi
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// (gfx gtao), (gfx shafts) and (gfx waves), measured where they run.
//
// The fixtures are analytic, ray-traced into float textures, so every
// expected value below comes from outside the libraries: a cosine-weighted
// ray integration beside a wall, the exponential integral of an even
// medium, the derivative of a sum of sines.  A tolerance is a statement
// about the method (four slices, a half-size target), not about noise --
// the sampling pattern is held at frame 0.
//
// WHAT SEPARATES WHAT.  Fading a sample toward the hemisphere's edge
// instead of toward the horizon found so far leaves 0.83 open a third of
// a metre from the wall, where the integral says 0.73.  That was the first
// version of this library, and it is red here.
//
// NOT SEPARATED.  An open plane reads up to 0.06 low near the horizon,
// where the search radius is a few texels and depth is read at the nearest
// one.  Snapping each tap to its texel's centre does not improve it
// (measured: 0.959 with, 0.962 without, within 20 m), so it is not done.
//
// The program is tools/ambient-air-waves.ss.  This cell stands down,
// loudly, when no browser is present.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { findChrome, withBrowser } from '../tools/cdp.mjs';

const root = new URL('..', import.meta.url).pathname;

// Runs in the page: ray-traces the scenes and reads results back.
function fixturePage(){
  const size=256,canvas=document.createElement('canvas');canvas.width=canvas.height=size;
  const slots={},matrices={vp:[],inverse:[]},results={},cpu=[];let gl;
  const unproject=(x,y,z)=>{const m=matrices.inverse,v=[x,y,z,1],o=[0,1,2,3].map(r=>m[r]*v[0]+m[4+r]*v[1]+m[8+r]*v[2]+m[12+r]*v[3]);return o.slice(0,3).map(c=>c/o[3]);};
  const depthOf=p=>{const m=matrices.vp,v=[...p,1],o=[0,1,2,3].map(r=>m[r]*v[0]+m[4+r]*v[1]+m[8+r]*v[2]+m[12+r]*v[3]);return o[2]/o[3]*.5+.5;};
  const upload=(name,data)=>{gl.bindTexture(gl.TEXTURE_2D,slots[name]);gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA32F,size,size,0,gl.RGBA,gl.FLOAT,data);
    for(const [k,v] of [[gl.TEXTURE_MIN_FILTER,gl.NEAREST],[gl.TEXTURE_MAG_FILTER,gl.NEAREST],[gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE],[gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE]])gl.texParameteri(gl.TEXTURE_2D,k,v);};
  globalThis.Fixture={size,canvas,results,cpu,matrices,points:{},done:false,
    adopt(name){gl??=canvas.getContext('webgl2');slots[name]=gl.getParameter(gl.TEXTURE_BINDING_2D);},
    matrix(name,i,v){matrices[name][i]=v;},
    cpu:(...row)=>{cpu.push(row);},cpuRows:cpu,
    scene(name){
      gl.getExtension('EXT_color_buffer_float');
      // floor y=0; crease adds a wall z=-1 facing +z; gap puts a far floor (y=-30) right of x=0
      const planes=name==='floor'?[[[0,1,0],0]]:name==='crease'?[[[0,1,0],0],[[0,0,1],-1]]:name==='gap'?[[[0,1,0],0,p=>p[0]<0],[[0,1,0],-30]]:[];
      const maps={depth:new Float32Array(size*size*4),normals:new Float32Array(size*size*4),color:new Float32Array(size*size*4),albedo:new Float32Array(size*size*4)},points=[];
      for(let y=0;y<size;y++)for(let x=0;x<size;x++){
        const cx=(x+.5)/size*2-1,cy=(y+.5)/size*2-1,a=unproject(cx,cy,-1),b=unproject(cx,cy,1),d=b.map((v,i)=>v-a[i]),at=(y*size+x)*4;
        let best=null;
        planes.forEach(([n,h,inside],id)=>{const t=(h-n.reduce((s,v,i)=>s+v*a[i],0))/n.reduce((s,v,i)=>s+v*d[i],0),p=a.map((v,i)=>v+d[i]*t);if(t>0&&t<1&&(!inside||inside(p))&&(!best||t<best.t))best={t,p,n,id};});
        points.push(best&&{p:best.p,id:best.id});
        maps.depth.set([best?depthOf(best.p):1,0,0,1],at);
        maps.normals.set([...(best?.n??[0,0,0]).map(v=>v*.5+.5),1],at);
        maps.color.set([1,1,1,1],at);maps.albedo.set([.5,.25,1,0],at);
      }
      this.points[name]=points;
      for(const [k,v] of Object.entries(maps))upload(k,v);
      upload('shadow',new Float32Array(size*size*4).fill(name==='shaded'?0:1));
    },
    record(name){
      const texture=gl.getParameter(gl.TEXTURE_BINDING_2D),fb=gl.createFramebuffer(),old=gl.getParameter(gl.FRAMEBUFFER_BINDING);
      gl.bindFramebuffer(gl.FRAMEBUFFER,fb);gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,texture,0);
      const n=name.endsWith('/reduced')?size/2:size,out=new Float32Array(n*n*4);gl.readPixels(0,0,n,n,gl.RGBA,gl.FLOAT,out);
      gl.bindFramebuffer(gl.FRAMEBUFFER,old);gl.deleteFramebuffer(fb);results[name]=Array.from(out);
    },
    finish(){const info=gl.getExtension('WEBGL_debug_renderer_info');this.renderer=gl.getParameter(info.UNMASKED_RENDERER_WEBGL);this.error=gl.getError();this.done=true;}
  };
}

// Runs in the page after fixturePage: instantiate the program and wait.
async function runProgram(base) {
  const {makeJsBridge}=await import(base+'/rt/jsbridge.mjs');
  let exports;const text=[];
  const io={write_byte:b=>text.push(b),read_byte:()=>-1,path_byte:()=>{},open_read:()=>-1,open_write:()=>-1,fread:()=>-1,fwrite:()=>{},fclose:()=>{}};
  const {instance}=await WebAssembly.instantiate(await (await fetch(base+'/test.wasm')).arrayBuffer(),{io,js:makeJsBridge(()=>exports)});
  exports=instance.exports;
  try{await exports.main();}catch(e){throw new Error(e.message+' '+new TextDecoder().decode(new Uint8Array(text)));}
  const {results,points,cpuRows,matrices,renderer,error,done}=Fixture;
  return JSON.stringify({results,points,cpuRows,matrices,renderer,error,done});
}

async function measure() {
  const dir=mkdtempSync(join(tmpdir(),'goeteia-ambient-'));
  let server;
  try {
    const wasmFile=join(dir,'test.wasm');
    execFileSync('node',[join(root,'rt/compile.mjs'),join(root,'goeteia.wasm'),join(root,'tools/ambient-air-waves.ss'),wasmFile],{cwd:root});
    const wasm=readFileSync(wasmFile);
    // about:blank fetches across origins, so every reply allows it
    server=http.createServer((req,res)=>{
      const at=req.url,head=type=>res.writeHead(200,{'Content-Type':type,'Access-Control-Allow-Origin':'*'});
      if(at==='/test.wasm')return head('application/wasm').end(wasm);
      if(/^\/rt\/[\w.-]+\.mjs$/.test(at))return head('text/javascript').end(readFileSync(join(root,at.slice(1))));
      res.writeHead(404).end();
    });
    await new Promise(r=>server.listen(0,'127.0.0.1',r));
    const base=`http://127.0.0.1:${server.address().port}`;
    return JSON.parse(await withBrowser(page=>page.evaluateInNewPage(`(${fixturePage.toString()})();(${runProgram.toString()})(${JSON.stringify(base)})`),{timeoutMs:90000}));
  } finally {server?.close();rmSync(dir,{recursive:true,force:true});}
}

if (!findChrome()) {
  test('ambient occlusion, sunlit air and waves on a GPU', {skip: 'no Chrome binary found; set GOETEIA_CHROME to one'}, () => {});
} else {
  const {results,points,cpuRows,matrices,renderer,error,done}=await measure();
  const check=(name,run)=>test(name,t=>{const note=run();if(note!==undefined)t.diagnostic(String(note));});
  const size=256,mean=a=>a.reduce((x,y)=>x+y,0)/a.length;
  const near=(a,b,t,m)=>assert.ok(Math.abs(a-b)<=t,`${m}: ${a} against ${b} (tolerance ${t})`);
  const pixels=(scene,mode)=>results[`${scene}/${mode}`].reduce((o,v,i)=>{(i%4?o.at(-1):(o.push([]),o.at(-1))).push(v);return o;},[]).map((c,i)=>({c,x:i%size,y:Math.floor(i/size),at:points[scene][i]}));
  const inner=q=>q.x>6&&q.y>6&&q.x<size-7&&q.y<size-7&&q.at;
  check('the program finished without a GL error',()=>{assert.ok(done);assert.equal(error,0);return renderer;});
  check('an open plane is not occluded at any tilt',()=>{
    // Four slices integrate the arc to within a few per cent; near the horizon the whole
    // radius shrinks to a texel and the error is largest.
    const a=pixels('floor','buffer').filter(inner),low=(from,to)=>Math.min(...a.filter(q=>-q.at.p[2]>=from&&-q.at.p[2]<to).map(q=>q.c[3])),close=low(-99,20),far=low(20,1e9);
    assert.ok(close>.95&&far>.93,`lowest visibility ${close} within 20 m, ${far} beyond`);near(mean(a.map(q=>q.c[3])),1,.015,'mean');return `${close.toFixed(3)} / ${far.toFixed(3)}`;});
  check('an open plane receives no bounce',()=>assert.ok(Math.max(...pixels('floor','buffer').filter(inner).map(q=>q.c[0]))<.02));
  const crease=pixels('crease','buffer').filter(inner),floorAt=(lo,hi)=>crease.filter(q=>q.at.id===0&&q.at.p[2]+1>lo&&q.at.p[2]+1<hi&&Math.abs(q.at.p[0])<1.2).map(q=>q.c[3]);
  // Reference: cosine-weighted rays from the floor, each blocked by the wall as much as the
  // library counts a surface at that distance, max 1 fading over the last 5/8 of the radius.
  const open=d=>{let sum=0;const n=400;for(let i=0;i<n;i++)for(let j=0;j<n;j++){const r=Math.sqrt((i+.5)/n),z=-r*Math.cos(2*Math.PI*(j+.5)/n);sum+=z<0?Math.min(1,Math.max(0,(1-d/-z/1.5)*1.6)):0;}return 1-sum/n/n;};
  check('occlusion beside a wall matches ray integration',()=>{const rows=[[.03,.12],[.3,.4],[.7,.8]].map(([a,b])=>[mean(floorAt(a,b)),mean([a,(a+b)/2,b].map(open))]);for(const [v,e] of rows)near(v,e,.06,rows.map(r=>r.map(x=>x.toFixed(3)).join("~")).join(" "));return rows.map(r=>r.map(x=>x.toFixed(3)).join('~')).join(' ');});
  check('occlusion fades with distance and ends at the radius',()=>{const v=[[.02,.12],[.3,.45],[.7,.9],[1.6,2.4]].map(r=>mean(floorAt(...r)));for(let i=1;i<4;i++)assert.ok(v[i]>v[i-1],v.join(' '));near(v[3],1,.02,'beyond the radius');return v.map(x=>x.toFixed(3)).join(' ');});
  check('bounce replaces blocked light and never exceeds it',()=>{const s=crease.map(q=>q.c[0]/.5+q.c[3]);assert.ok(Math.max(...s)<1.03,`largest sum ${Math.max(...s)}`);const foot=crease.filter(q=>q.at.id===0&&q.at.p[2]+1<.3).map(q=>q.c[0]/.5+q.c[3]);assert.ok(mean(foot)>.85,`foot of the wall ${mean(foot)}`);return `${mean(foot).toFixed(3)} of white`;});
  check('bounce is tinted by the receiving albedo',()=>{const q=crease.filter(q=>q.c[0]>.05);assert.ok(q.length>50);for(const {c} of q){near(c[1]/c[0],.5,.02,'green');near(c[2]/c[0],2,.05,'blue');}});
  check('overlay output is the complement of buffer output',()=>{const b=results['crease/buffer'],o=results['crease/overlay'];for(let i=3;i<b.length;i+=4)near(o[i],1-b[i],.002,'alpha');});
  check('a near edge does not shade the ground far below it',()=>{const far=pixels('gap','buffer').filter(q=>inner(q)&&q.at.id===1).map(q=>q.c[3]);assert.ok(far.length>200);assert.ok(Math.min(...far)>.93,`lowest ${Math.min(...far)}`);return Math.min(...far);});
  const g=.6,through=Math.exp(-.02*40),unproject=(x,y,z)=>{const m=matrices.inverse,v=[x,y,z,1],o=[0,1,2,3].map(r=>m[r]*v[0]+m[4+r]*v[1]+m[8+r]*v[2]+m[12+r]*v[3]);return o.slice(0,3).map(c=>c/o[3]);};
  const phaseAt=(x,y)=>{const a=unproject((x+.5)/size*2-1,(y+.5)/size*2-1,-1),b=unproject((x+.5)/size*2-1,(y+.5)/size*2-1,1),d=b.map((v,i)=>v-a[i]),c=d[1]/Math.hypot(...d);return (1-g*g)/(4*Math.PI*Math.pow(1+g*g-2*g*c,1.5));};
  check('sunlit air matches the exponential integral',()=>{for(const [x,y] of [[128,128],[40,200],[200,40]])for(let k=0;k<3;k++){const c=results['air/lit'][(y*size+x)*4+k],e=([6,5,4][k]*phaseAt(x,y)+[.3,.4,.5][k])*(1-through);near(c,e,e*.03,`pixel ${x},${y} channel ${k}`);}near(results['air/lit'][(128*size+128)*4+3],1-through,.003,'opacity');});
  check('shaded air scatters skylight only',()=>{for(let k=0;k<3;k++)near(results['air/shaded'][(128*size+128)*4+k],[.3,.4,.5][k]*(1-through),.004,'channel');});
  check('CPU slope is the derivative of CPU height',()=>{assert.equal(cpuRows.length,8);for(const r of cpuRows){near(r[3],r[5],1e-5,'x');near(r[4],r[6],1e-5,'z');}});
  check('GPU waves are the CPU waves',()=>{for(const r of cpuRows){const i=(Math.round(r[2]*100)*size+Math.round(r[1]*100))*4;near(results['wave/slope'][i],r[3],.0006,'x');near(results['wave/slope'][i+1],r[4],.0006,'z');}});
  check('curvature is the derivative of slope',()=>{const s=results['wave/slope'],c=results['wave/curvature'];let worst=0,largest=0;for(let y=1;y<size-1;y++)for(let x=1;x<size-1;x++){const i=(y*size+x)*4;for(const [a,b,k] of [[s[i+4],s[i-4],0],[s[i+size*4+1],s[i-size*4+1],1],[s[i+5],s[i-3],2]]){worst=Math.max(worst,Math.abs((a-b)/.02-c[i+k]));largest=Math.max(largest,Math.abs(c[i+k]));}}assert.ok(worst<largest*.05,`${worst} of ${largest}`);return `${worst.toFixed(4)} of ${largest.toFixed(2)}`;});
  check('caustics focus light without creating it',()=>{const v=results['wave/caustic'].filter((_,i)=>i%4===0),m=mean(v),sd=Math.sqrt(mean(v.map(x=>(x-m)**2)));near(m,1,.05,'mean');assert.ok(sd>.12,`contrast ${sd}`);return `mean ${m.toFixed(3)}, contrast ${sd.toFixed(3)}, peak ${Math.max(...v).toFixed(2)}`;});
  check('waves below a pixel fade to flat water',()=>{const v=results['wave/far'];for(let i=0;i<v.length;i+=4){near(v[i],0,1e-4,'slope');near(v[i+2],1,1e-3,'caustic');}});
}
