// run.js WASM MAP ARGS..: runs with node:wasi and prints the counts
const {WASI}=require('wasi'),fs=require('fs');const [,,w,map,...a]=process.argv;
(async()=>{const wasi=new WASI({version:'preview1',args:['rana',...a],env:process.env,preopens:{'.':'.','/tmp':'/tmp'},returnOnExit:true});
const {instance}=await WebAssembly.instantiate(fs.readFileSync(w),wasi.getImportObject(),{builtins:['js-string']});wasi.start(instance);
const s=JSON.parse(fs.readFileSync(map)),t={make:0,read:0,call:0},by={};
s.forEach(([k,f],i)=>{const v=instance.exports['cnt'+i].value>>>0;t[k]+=v;if(v){(by[f]??={make:0,read:0,call:0})[k]+=v}});
console.log('total',t);Object.entries(by).sort((x,y)=>(y[1].call+y[1].make+y[1].read)-(x[1].call+x[1].make+x[1].read)).slice(0,+process.env.TOP||18).forEach(([f,c])=>console.log(f.padEnd(44),'make',c.make,'read',c.read,'call',c.call));
})()
