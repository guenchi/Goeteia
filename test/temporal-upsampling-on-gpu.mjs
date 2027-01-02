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

// (gfx temporal), measured where it runs.
//
// The input is an analytic scene sampled at 43x43 with the library's own
// jitter, the output 64x64, so every expected value is the scene itself
// at the output pixel's centre.  Errors are root mean square.
//
// WHAT SEPARATES WHAT.  "flowing" marks content that moves under a motion
// vector reporting rest; the same frames without the mark keep the input
// grid in the image, and the cell asserts both.  "revealed" and
// "same-surface" differ only in the depth the motion vector expects.
//
// The program is tools/temporal-upsampling.ss.  This cell stands down,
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
const OUT = 64, IN = 43;

// A hard diagonal edge and stripes three output pixels wide: narrower
// than two input pixels, so no single input frame holds them.
const scene = (x, y) => (x + .6 * y > .8 ? .9 : .1) * (Math.floor(y * 64 / 3) % 2 ? 1 : .45);
const wave = x => .5 + .4 * Math.sin(x * 2 * Math.PI * 8);

// Runs in the page: draws the input frames and reads the output back.
function fixturePage(out, size, scene, wave) {
  const canvas=document.createElement('canvas');canvas.width=canvas.height=out;
  const slots={},results={};let gl,before=[0,0];
  const near=.1,far=200,depth=.98,distance=2*near*far/(far+near-(2*depth-1)*(far-near));
  const upload=(name,fill)=>{const data=new Float32Array(size*size*4);for(let y=0;y<size;y++)for(let x=0;x<size;x++)data.set(fill(x,y),(y*size+x)*4);
    gl.bindTexture(gl.TEXTURE_2D,slots[name]);gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA32F,size,size,0,gl.RGBA,gl.FLOAT,data);
    for(const [k,v] of [[gl.TEXTURE_MIN_FILTER,gl.NEAREST],[gl.TEXTURE_MAG_FILTER,gl.NEAREST],[gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE],[gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE]])gl.texParameteri(gl.TEXTURE_2D,k,v);};
  const grey=v=>[v,v,v,1];
  globalThis.Fixture={out,in:size,canvas,results,jitters:[],distance,done:false,
    adopt(name){gl??=canvas.getContext('webgl2');gl.getExtension('EXT_color_buffer_float');slots[name]=gl.getParameter(gl.TEXTURE_BINDING_2D);},
    frame(name,k,jx,jy){
      if(k===0)before=[jx,jy];
      if(name==='still')this.jitters.push([jx*size,jy*size]);
      const at=(x,y)=>[(x+.5)/size-jx*.5,(y+.5)/size-jy*.5];
      const shift=name==='moving'?1/out:0;
      const colors={
        still:(x,y)=>scene(...at(x,y)),
        moving:(x,y)=>scene(at(x,y)[0]-k*shift,at(x,y)[1]),
        // sixteen output pixels long, drifting half a pixel a frame
        flowing:(x,y)=>.5+.4*Math.sin((at(x,y)[0]*out-k*.5)*2*Math.PI/16),
        wave:x=>wave(at(x,0)[0]),
        // the second picture has the contrast to let the first through
        other:(x,y)=>k===0?.6:(x+y)%2?.6:.4};
      upload('color',(x,y)=>grey((colors[name.replace('-unmarked','')]??colors.other)(x,y)));
      upload('depth',()=>[name==='background'&&k===1?1:depth,0,0,1]);
      const mark=name==='flowing'?-.08:name==='flowing-unmarked'?.08:0,was=name==='revealed'?distance*1.5:distance;
      upload('motion',()=>[shift+(jx-before[0])*.5,(jy-before[1])*.5,was,mark]);
      before=[jx,jy];
    },
    record(name,k){
      const texture=gl.getParameter(gl.TEXTURE_BINDING_2D),fb=gl.createFramebuffer(),old=gl.getParameter(gl.FRAMEBUFFER_BINDING),p=new Float32Array(out*out*4);
      gl.bindFramebuffer(gl.FRAMEBUFFER,fb);gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,texture,0);
      gl.readPixels(0,0,out,out,gl.RGBA,gl.FLOAT,p);gl.bindFramebuffer(gl.FRAMEBUFFER,old);gl.deleteFramebuffer(fb);
      (results[name]??=[])[k]=Array.from(p);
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
  const {results,jitters,distance,phases,renderer,error,done}=Fixture;
  // frames nobody compares stay in the page
  for(const k of Object.keys(results))results[k]=Object.fromEntries([0,1,34,35].filter(i=>results[k][i]).map(i=>[i,results[k][i]]));
  return JSON.stringify({results,jitters,distance,phases,renderer,error,done});
}

async function measure() {
  const dir=mkdtempSync(join(tmpdir(),'goeteia-temporal-'));
  let server;
  try {
    const wasmFile=join(dir,'test.wasm');
    execFileSync('node',[join(root,'rt/compile.mjs'),join(root,'goeteia.wasm'),join(root,'tools/temporal-upsampling.ss'),wasmFile],{cwd:root});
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
    return JSON.parse(await withBrowser(page=>page.evaluateInNewPage(`(${fixturePage.toString()})(${OUT},${IN},${scene.toString()},${wave.toString()});(${runProgram.toString()})(${JSON.stringify(base)})`),{timeoutMs:90000}));
  } finally {server?.close();rmSync(dir,{recursive:true,force:true});}
}

if (!findChrome()) {
  test('temporal upsampling on a GPU', {skip: 'no Chrome binary found; set GOETEIA_CHROME to one'}, () => {});
} else {
  const {results,jitters,distance,phases,renderer,error,done}=await measure();
  const check=(name,run)=>test(name,t=>{const note=run();if(note!==undefined)t.diagnostic(String(note));});
  const mean=a=>a.reduce((x,y)=>x+y,0)/a.length,rms=a=>Math.sqrt(mean(a.map(v=>v*v)));
  const inner=(x0=2)=>{const at=[];for(let y=2;y<OUT-2;y++)for(let x=x0;x<OUT-2;x++)at.push([x,y]);return at;};
  const value=(frame,x,y)=>frame[(y*OUT+x)*4];
  const against=(frame,want,x0)=>rms(inner(x0).map(([x,y])=>value(frame,x,y)-want((x+.5)/OUT,(y+.5)/OUT)));
  // one unjittered input frame, enlarged bilinearly: what there is to beat
  const bilinear=(()=>{const at=(i,j)=>scene((Math.min(IN-1,Math.max(0,i))+.5)/IN,(Math.min(IN-1,Math.max(0,j))+.5)/IN);
    return rms(inner().map(([x,y])=>{const u=(x+.5)/OUT*IN-.5,v=(y+.5)/OUT*IN-.5,i=Math.floor(u),j=Math.floor(v),f=u-i,g=v-j;
      return (at(i,j)*(1-f)+at(i+1,j)*f)*(1-g)+(at(i,j+1)*(1-f)+at(i+1,j+1)*f)*g-scene((x+.5)/OUT,(y+.5)/OUT);}));})();
  const still=results.still,converged=against(still[35],scene);
  check('the program finished without a GL error',()=>{assert.ok(done);assert.equal(error,0);return renderer;});
  check('the jitter covers a pixel evenly before it repeats',()=>{
    assert.equal(phases,Math.ceil(8*OUT*OUT/IN/IN));
    const cycle=jitters.slice(0,phases);
    for(const axis of [0,1]){const v=cycle.map(j=>j[axis]);assert.ok(v.every(x=>Math.abs(x)<1),'within half a pixel');assert.ok(Math.abs(mean(v))<.1,`mean ${mean(v)}`);assert.ok(Math.abs(rms(v)-Math.sqrt(1/3))<.06,`spread ${rms(v)}`);}
    assert.deepEqual(jitters[phases],jitters[0]);assert.equal(new Set(cycle.map(String)).size,phases);return `${phases} phases`;});
  check('a still view holds more than one input frame can',()=>{const first=against(still[0],scene);
    assert.ok(converged<first*.6&&converged<bilinear*.6,`${converged} against ${first} and bilinear ${bilinear}`);return `${converged.toFixed(3)}, first frame ${first.toFixed(3)}, bilinear ${bilinear.toFixed(3)}`;});
  check('a still view does not flicker',()=>{const worst=Math.max(...inner().map(([x,y])=>Math.abs(value(still[35],x,y)-value(still[34],x,y))));assert.ok(worst<.08,`largest step ${worst}`);return worst.toFixed(3);});
  check('a moving view follows its motion vectors',()=>{const e=against(results.moving[35],(x,y)=>scene(x-35/OUT,y),8);assert.ok(e<bilinear*.9,`${e} against bilinear ${bilinear}`);return e.toFixed(3);});
  check('a frame without history does not show the input grid',()=>{const f=results.wave[0],e=x=>value(f,x,32)-wave((x+.5)/OUT),steps=[];for(let x=4;x<OUT-5;x++)steps.push(e(x+1)-e(x));assert.ok(rms(steps)<.06,`steps of ${rms(steps)}`);return rms(steps).toFixed(3);});
  // what is left of a row after its own sine is taken out; 48 pixels hold three periods
  const residue=f=>Math.max(...[28,29,30,31,32,33].map(y=>{const row=Array.from({length:48},(_,i)=>value(f,i+8,y)),m=mean(row);let c=0,s=0;
    row.forEach((v,i)=>{c+=v*Math.cos(i*Math.PI/8)/24;s+=v*Math.sin(i*Math.PI/8)/24;});return rms(row.map((v,i)=>v-m-c*Math.cos(i*Math.PI/8)-s*Math.sin(i*Math.PI/8)));}));
  check('negative reactivity keeps the grid out of flowing content',()=>{const a=residue(results.flowing[35]),b=residue(results['flowing-unmarked'][35]);assert.ok(a<b*.6,`${a} marked, ${b} unmarked`);return `${a.toFixed(4)} marked, ${b.toFixed(4)} unmarked`;});
  // The second frame has the same colors in all three; its history is
  // wanted in one, belongs to another surface in one, and is not kept
  // for background in the last.
  const level=n=>mean(inner().map(([x,y])=>value(results[n][1],x,y)));
  check('history of another surface is refused',()=>{const same=level('same-surface'),other=level('revealed');assert.ok(Math.abs(other-.5)<.01,`revealed ${other}`);assert.ok(same>.53,`same surface ${same}`);return `${same.toFixed(3)} kept, ${other.toFixed(3)} refused`;});
  check('background starts afresh and is marked as such',()=>{for(const [x,y] of inner()){assert.equal(results.background[1][(y*OUT+x)*4+3],0);}const v=level('background');assert.ok(Math.abs(v-.5)<.01,`background ${v}`);return v.toFixed(3);});
  check('alpha is the distance the depth stands for',()=>{for(const [x,y] of inner())assert.ok(Math.abs(still[35][(y*OUT+x)*4+3]/distance-1)<.002);return distance.toFixed(3);});
}
