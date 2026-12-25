globalThis.global=globalThis;
const nativeTick=globalThis.nextTick;
const ticks=[],tasks=new Map(),immediates=[],rejections=new Map();
let seq=0, exiting=false, cwd='/';
const failure=(code,msg)=>Object.assign(Error(code+': '+msg),{code});
class EventEmitter {
  constructor(){this._events=new Map()}
  on(name,listener){if(typeof listener!=='function')throw TypeError('listener expected');const q=this._events.get(name)||[];q.push(listener);this._events.set(name,q);return this}
  addListener(name,listener){return this.on(name,listener)}
  prependListener(name,listener){const q=this._events.get(name)||[];q.unshift(listener);this._events.set(name,q);return this}
  once(name,listener){
    const wrapped=(...args)=>{this.off(name,wrapped);return listener.apply(this,args)};
    wrapped.listener=listener;return this.on(name,wrapped);
  }
  off(name,fn){const q=this._events.get(name)||[];for(let i=q.length-1;i>=0;i--)if(q[i]===fn||q[i].listener===fn){q.splice(i,1);break}return this}
  removeListener(name,fn){return this.off(name,fn)}
  removeAllListeners(name){if(name===undefined)this._events.clear();else this._events.delete(name);return this}
  rawListeners(name){return (this._events.get(name)||[]).slice()}
  listeners(name){return this.rawListeners(name).map(fn=>fn.listener||fn)}
  listenerCount(name){return (this._events.get(name)||[]).length}
  eventNames(){return [...this._events.keys()].filter(k=>this.listenerCount(k))}
  emit(name,...args){
    const listeners=this.rawListeners(name);
    if(!listeners.length && name==='error')throw args[0]||Error('Unhandled error event');
    for(const fn of listeners)fn.apply(this,args);
    return listeners.length!==0;
  }
}
EventEmitter.EventEmitter=EventEmitter;
EventEmitter.once=(emitter,event)=>new Promise((resolve,reject)=>{
  const ok=(...args)=>{emitter.off('error',fail);resolve(args)};
  const fail=err=>{emitter.off(event,ok);reject(err)};
  emitter.once(event,ok);if(event!=='error')emitter.once('error',fail);
});
const nextTick=(fn,...args)=>{if(typeof fn!=='function')throw TypeError('callback expected');ticks.push(()=>fn(...args))};
function schedule(fn,ms,args,repeat,immediate){
  if(typeof fn!=='function')throw TypeError('callback expected');
  const delay=immediate?0:Math.max(1,Number(ms)|0);
  const task={id:++seq,fn,args,repeat,immediate,delay,due:Date.now()+delay,active:true,
    ref(){this.active=true;return this},unref(){this.active=false;return this},hasRef(){return this.active},
    [Symbol.toPrimitive](){return this.id}};
  tasks.set(task.id,task);
  if(immediate)immediates.push(task);
  return task;
}
const clear=handle=>{tasks.delete(Number(handle))};
const timers={
  setTimeout:(fn,ms,...args)=>schedule(fn,ms,args,false,false),
  setInterval:(fn,ms,...args)=>schedule(fn,ms,args,true,false),
  setImmediate:(fn,...args)=>schedule(fn,0,args,false,true),
  clearTimeout:clear,clearInterval:clear,clearImmediate:clear
};
Object.assign(globalThis,timers,{nextTick,queueMicrotask:fn=>Promise.resolve().then(fn).catch(fatal)});

// QuickJS's host does not report unhandled promise rejections. Attach a
// native reaction to user-visible promises and check them after microtasks.
const NativePromise=Promise;
const originalThen=NativePromise.prototype.then;
const observed=new WeakSet(),handled=new WeakSet();
function observe(p){
  if(!(p instanceof NativePromise)||observed.has(p))return p;
  observed.add(p);
  originalThen.call(p,undefined,err=>{if(!handled.has(p))rejections.set(p,err)});
  return p;
}
NativePromise.prototype.then=function(...args){
  handled.add(this);rejections.delete(this);
  return observe(originalThen.apply(this,args));
};
globalThis.Promise=class Promise extends NativePromise {
  constructor(executor){super(executor);observe(this)}
  static get [Symbol.species](){return NativePromise}
};
const asyncTimers={
  setTimeout:(ms,value)=>new Promise(resolve=>timers.setTimeout(resolve,ms,value)),
  setImmediate:value=>new Promise(resolve=>timers.setImmediate(resolve,value))
};
timers.promises=asyncTimers;
function writeOutput(stream,value,cb){
  const text=value instanceof Uint8Array?Buffer.from(value).toString():String(value);
  stream.puts(text);stream.flush();if(typeof cb==='function')nextTick(cb);return true;
}
const process=Object.assign(new EventEmitter(),{
  argv:config.argv,env:{},platform:'wasi',arch:'wasm32',versions:{},exitCode:0,
  stdin:Object.assign(new EventEmitter(),{fd:0}),
  stdout:{write:(data,cb)=>writeOutput(std.out,data,cb)},stderr:{write:(data,cb)=>writeOutput(std.err,data,cb)},
  cwd:()=>cwd,chdir:p=>{if(!fs.statSync(p).isDirectory()) throw failure('ENOTDIR',p);cwd=path.resolve(p)},
  nextTick,exit:code=>finish(code===undefined?process.exitCode:code)
});
function finish(code){
  code=Number(code);
  if(!Number.isInteger(code))throw TypeError('invalid exit code');
  if(!exiting){exiting=true;process.emit('exit',code)}
  if(!code)writeOutput(std.out,config.marker+'\n');
  std.exit(code);
}
function fatal(err){
  writeOutput(std.err,String(err)+'\n'+(err&&err.stack||''));
  std.exit(1);
}
function drainTicks(){while(ticks.length)observe(ticks.shift()())}
function pump(){
  try{
    if(ticks.length){drainTicks();nativeTick(pump);return}
    for(const [p,err] of rejections){
      rejections.delete(p);
      if(!process.emit('unhandledRejection',err,p))throw err;
    }
    let next=null,active=false;
    for(const task of tasks.values()){
      if(task.active)active=true;
      if(!task.immediate&&(!next||task.due<next.due))next=task;
    }
    if(!active){finish(process.exitCode);return}
    while(immediates.length&&!tasks.has(immediates[0].id))immediates.shift();
    if(immediates.length&&(!next||next.due>Date.now()))next=immediates.shift();
    const delay=next.due-Date.now();
    if(delay>0 && std.loadFile('/.sauger-node-control/delay/'+delay)==null)
      throw Error('timer unavailable');
    if(next.repeat)next.due=Date.now()+next.delay;
    else tasks.delete(next.id);
    observe(next.fn.apply(next,next.args));
    drainTicks();
    nativeTick(pump);
  }catch(e){fatal(e)}
}
globalThis.process=process;
globalThis.readline=globalThis.prompt=(msg='')=>{writeOutput(std.out,msg);return std.in.getline()};
function createReadline(options={},promises=false){
  const {input=process.stdin,output=process.stdout}=options;
  if(input!==process.stdin)throw failure('ENOTSUP','readline only supports process.stdin');
  const rl=new EventEmitter();
  let closed=false;
  rl.close=()=>{if(!closed){closed=true;rl.emit('close')}};
  const read=prompt=>{
    if(closed)throw failure('ERR_USE_AFTER_CLOSE','readline closed');
    if(output)output.write(prompt);
    const line=std.in.getline();
    if(line==null){rl.close();throw failure('EOF','end of input')}
    return line;
  };
  rl.question=promises?
    prompt=>new Promise((resolve,reject)=>setImmediate(()=>{try{resolve(read(prompt))}catch(err){reject(err)}})):
    (prompt,callback)=>setImmediate(()=>callback(read(prompt)));
  rl[Symbol.asyncIterator]=async function*(){
    try{
      while(!closed){const line=std.in.getline();if(line==null)break;yield line}
    }finally{rl.close()}
  };
  return rl;
}
const readlineModule={createInterface:opts=>createReadline(opts),
  promises:{createInterface:opts=>createReadline(opts,true)}};
function inspect(value){
  if(typeof value!=='object'||value===null)return String(value);
  if(value instanceof Error)return value.stack||String(value);
  try{return JSON.stringify(value)}catch(_){return String(value)}
}
function format(...args){
  if(typeof args[0]!=='string')return args.map(inspect).join(' ');
  const first=args.shift().replace(/%[sdifjoO%]/g,token=>{
    if(token==='%%')return '%';
    if(!args.length)return token;
    const arg=args.shift();
    if(token==='%s')return String(arg);
    if(token==='%d')return String(Number(arg));
    if(token==='%i')return String(parseInt(arg));
    if(token==='%f')return String(parseFloat(arg));
    return inspect(arg);
  });
  return [first,...args.map(inspect)].join(' ');
}
const util={inspect,format,TextEncoder,TextDecoder,
  promisify:fn=>function(...args){return new Promise((resolve,reject)=>fn.call(this,...args,(err,value)=>err?reject(err):resolve(value)))},
  callbackify:fn=>function(...args){const cb=args.pop();fn.apply(this,args).then(value=>cb(null,value),cb)}
};
const log=(...args)=>{writeOutput(std.out,format(...args)+'\n')};
const warn=(...args)=>{writeOutput(std.err,format(...args)+'\n')};
const assert=(condition,msg)=>{if(!condition)throw failure('ERR_ASSERTION',msg || 'assertion failed')};
assert.ok=assert;
assert.strictEqual=(a,b,msg)=>assert(Object.is(a,b),msg||String(a)+' !== '+String(b));
assert.notStrictEqual=(a,b,msg)=>assert(!Object.is(a,b),msg);
assert.equal=(a,b,msg)=>assert(a==b,msg);
assert.notEqual=(a,b,msg)=>assert(a!=b,msg);
assert.deepStrictEqual=(a,b,msg)=>assert(JSON.stringify(a)===JSON.stringify(b),msg);
assert.deepEqual=assert.deepStrictEqual;
assert.throws=(fn,expected)=>{try{fn()}catch(e){if(expected instanceof RegExp)assert(expected.test(String(e)));else if(typeof expected==='function')assert(e instanceof expected);return}throw Error('Expected exception')};
assert.strict=assert;
Object.assign(console,{log,info:log,debug:log,error:warn,warn,assert});
