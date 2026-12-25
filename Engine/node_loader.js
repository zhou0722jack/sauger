function normalize(p){
  const absolute=p.startsWith('/');
  const parts=[];
  for(const segment of p.split('/')){
    if(segment==='.'||!segment)continue;
    if(segment==='..'){
      if(parts.length&&parts[parts.length-1]!=='..'){parts.pop();continue}
      if(absolute)continue;
    }
    parts.push(segment);
  }
  const normalized=(absolute?'/':'')+parts.join('/');
  return normalized||'.';
}
const path={
  normalize,join:(...parts)=>normalize(parts.filter(Boolean).join('/')),
  resolve:(...parts)=>normalize(parts.reduce((base,part)=>part.startsWith('/')?part:base+'/'+part,cwd)),
  isAbsolute:p=>p.startsWith('/'),
  dirname:p=>{p=p.replace(/\/+$/,'');const i=p.lastIndexOf('/');return i<0?(p?'.':'/'):p.slice(0,i)||'/'},
  basename:(p,ext)=>{const name=p.replace(/\/+$/,'').split('/').pop();return ext&&name.endsWith(ext)?name.slice(0,-ext.length):name},
  extname:p=>{const name=path.basename(p), i=name.lastIndexOf('.');return i>0&&name!=='..'?name.slice(i):''},
  relative:(from,to)=>{
    const a=path.resolve(from).split('/').filter(Boolean),b=path.resolve(to).split('/').filter(Boolean);
    while(a.length&&a[0]===b[0]){a.shift();b.shift()}
    return [...a.map(()=>'..'),...b].join('/');
  },
  parse:p=>{
    const base=path.basename(p),ext=path.extname(p);
    return {root:p.startsWith('/')?'/':'',dir:p.includes('/')?path.dirname(p):'',base,ext,name:base.slice(0,base.length-ext.length)};
  },
  format:p=>path.join(p.dir||p.root||'',p.base||p.name+(p.ext||'')),
  sep:'/',delimiter:':'
};
path.posix=path;
const nameOf=name=>{
  if(typeof name!=='string'||name.includes('\0')||!name)throw TypeError('invalid path');
  const p=path.resolve(name);
  if(p.startsWith('/.sauger-node-control/')||p==='/.sauger-node.js')throw failure('EACCES',p);
  return p;
};
function metadata(name,op){
  const p=nameOf(name);
  const value=std.loadFile('/.sauger-node-control/'+op+'/'+(p==='/'?'_root':'files'+p));
  if(value==null)throw failure('ENOENT',p);
  return JSON.parse(value);
}
function statSync(name){
  const s=metadata(name,'stat');
  return {...s,mtime:new Date(s.mtimeMs),isFile:()=>!s.directory,isDirectory:()=>s.directory,isSymbolicLink:()=>false};
}
function readFileSync(name,opts){
  const enc=typeof opts==='string'?opts:opts&&opts.encoding;
  let data;
  if(name===0)data=Buffer.from(config.stdin);
  else {
    const file=std.open(nameOf(name),'rb');
    if(!file)throw failure('ENOENT',name);
    try{
      if(file.seek(0,std.SEEK_END)!==0)throw failure('EIO',name);
      const size=file.tell();
      if(size<0||size>16*1024*1024||file.seek(0,std.SEEK_SET)!==0)throw failure('EIO',name);
      data=new Buffer(size);
      if(size&&file.read(data.buffer,0,size)!==size)throw failure('EIO',name);
    }finally{file.close()}
  }
  return enc?data.toString(enc):data;
}
function put(name,value,options,mode){
  const enc=typeof options==='string'?options:options&&options.encoding;
  const flag=options&&options.flag||mode;
  if(!['w','a','wx','ax'].includes(flag))throw failure('ENOTSUP','write flag '+flag);
  const data=value instanceof Uint8Array?value:Buffer.from(value,enc);
  const file=std.open(nameOf(name),flag);
  if(!file)throw failure('EACCES',name);
  try {
    if(data.length && file.write(data.buffer,data.byteOffset,data.length)!==data.length)throw failure('EIO',name);
    file.flush();
    if(file.error())throw failure('EIO',name);
  }finally{file.close()}
}
const fs={
  statSync,lstatSync:statSync,readFileSync,
  existsSync:name=>{try{statSync(name);return true}catch(_){return false}},
  accessSync:(name,mode=0)=>{if(mode!==0)throw failure('ENOTSUP','access mode');statSync(name)},
  mkdirSync:(name,opts)=>{
    const p=nameOf(name);
    let created;
    const dirs=opts&&opts.recursive?p.split('/').slice(1).map((_,i,a)=>'/'+a.slice(0,i+1).join('/')):[p];
    for(const dir of dirs){
      if(fs.existsSync(dir)){
        if(opts&&opts.recursive&&statSync(dir).isDirectory())continue;
        throw failure('EEXIST',dir);
      }
      const handle=std.open('/.sauger-node-control/mkdir/files'+dir,'w');
      if(!handle)throw failure('EACCES',dir);
      handle.close();
      if(!created)created=dir;
    }
    if(opts&&opts.recursive)return created;
  },
  readdirSync:(name,opts)=>{
    if(opts&&opts.recursive)throw failure('ENOTSUP','recursive readdir');
    const names=metadata(name,'list').sort();
    return opts&&opts.withFileTypes?names.map(n=>({name:n,...statSync(path.join(name,n))})):names;
  },
  writeFileSync:(name,text,opts)=>put(name,text,opts,'w'),
  appendFileSync:(name,text,opts)=>put(name,text,opts,'a'),
  copyFileSync:(source,dest)=>put(dest,readFileSync(source),null,'w'),
  promises:{}
};
for(const method of ['access','readFile','writeFile','appendFile','copyFile','mkdir','readdir','stat','lstat']){
  fs[method]=(...args)=>{
    const cb=args.pop();
    if(typeof cb!=='function')throw TypeError('callback expected');
    setImmediate(()=>{
      let value;
      try{value=fs[method+'Sync'](...args)}catch(e){return cb(e)}
      return cb(null,value);
    });
  };
  fs.promises[method]=util.promisify(fs[method]);
}
const builtins={path,'path/posix':path,fs,'fs/promises':fs.promises,assert,'assert/strict':assert,process,console,
  readline:readlineModule,'readline/promises':readlineModule.promises,
  buffer:{Buffer,atob,btoa},events:EventEmitter,timers,'timers/promises':asyncTimers,util,
  os:{platform:()=>process.platform,arch:()=>process.arch,EOL:'\n',endianness:()=>'LE'}
};
const cache=Object.create(null);
function readSource(file){
  if(file.startsWith('/.sauger-node-control/')||file==='/.sauger-node.js')return null;
  if(file.endsWith('.node'))throw failure('ENOTSUP','Native addons cannot run: '+file);
  return std.loadFile(file);
}
function resolveFile(base,depth=0){
  if(depth>12)throw failure('MODULE_NOT_FOUND','Recursive package main');
  for(const file of [base,base+'.js',base+'.cjs',base+'.json']){
    const source=readSource(file);
    if(source!=null)return [file,source];
  }
  const manifest=readSource(base+'/package.json');
  if(manifest!=null){
    const m=JSON.parse(manifest);
    if(m.main && typeof m.main==='string'){
      const nested=path.resolve(base,m.main);
      if(nested!==base){
        const found=resolveFile(nested,depth+1);
        if(found)return found;
      }
    }
  }
  for(const file of [base+'/index.js',base+'/index.cjs',base+'/index.json']){
    const source=readSource(file);
    if(source!=null)return [file,source];
  }
}
function selectExport(item){
  if(typeof item==='string')return item;
  if(!item||typeof item!=='object')return;
  for(const key of Object.keys(item)){
    if(Array.isArray(item)||['node','require','default'].includes(key)){
      const found=selectExport(item[key]);if(found)return found;
    }
  }
}
function resolveModule(name,dir){
  if(typeof name!=='string'||!name||name.includes('\0'))throw TypeError('invalid module name');
  const builtin=name.replace(/^node:/,'');
  if(Object.prototype.hasOwnProperty.call(builtins,builtin))return [builtin,null];
  if(name.startsWith('node:'))throw failure('ERR_UNKNOWN_BUILTIN_MODULE','Unsupported Node module '+name);
  if(name.startsWith('/')||name.startsWith('./')||name.startsWith('../')||name==='.'||name==='..'){
    const found=resolveFile(path.resolve(dir,name));if(found)return found;
  }else{
    const parts=name.split('/');
    const pkg=parts.splice(0,name.startsWith('@')?2:1).join('/');
    const sub=parts.length?'./'+parts.join('/'):'.';
    while(true){
      const root=path.join(dir,'node_modules',pkg);
      const manifest=readSource(root+'/package.json');
      if(manifest!=null){
        const m=JSON.parse(manifest);
        if(m.exports!==undefined){
          const map=m.exports;
          const keys=map&&typeof map==='object'?Object.keys(map):[];
          const entry=keys.some(k=>k.startsWith('.'))?map[sub]:sub==='.'?map:null;
          const target=selectExport(entry);
          if(!target||!target.startsWith('./')||!path.resolve(root,target).startsWith(root+'/'))
            throw failure('ERR_PACKAGE_PATH_NOT_EXPORTED',name);
          const found=resolveFile(path.resolve(root,target));if(found)return found;
          break;
        }
      }
      const found=resolveFile(path.join(root,sub));if(found)return found;
      if(dir==='/')break;
      dir=path.dirname(dir);
    }
  }
  throw failure('MODULE_NOT_FOUND','Cannot find module '+name+' from '+dir);
}
function makeRequire(dir,parent){
  const require=name=>load(name,dir,parent);
  require.resolve=name=>resolveModule(name,dir)[0];
  require.cache=cache;
  require.main=cache[config.argv[1]];
  return require;
}
builtins.module={createRequire:filename=>makeRequire(path.dirname(nameOf(filename)),null),builtinModules:Object.keys(builtins)};
function load(name,dir,parent){
  const [filename,source]=resolveModule(name,dir);
  if(source===null)return builtins[filename];
  if(cache[filename])return cache[filename].exports;
  if(filename.endsWith('.mjs'))throw failure('ERR_REQUIRE_ESM','Use js for ES modules');
  const here=path.dirname(filename);
  const module={exports:{},filename,path:here,id:filename===config.argv[1]?'.':filename,loaded:false,parent,children:[]};
  cache[filename]=module;
  if(parent)parent.children.push(module);
  const require=makeRequire(here,module);
  module.require=require;
  try{
    const body=source.replace(/^\uFEFF/,'').replace(/^#![^\n]*/,'');
    if(filename.endsWith('.json'))module.exports=JSON.parse(body);
    else new Function('exports','require','module','__filename','__dirname',body+'\n//# sourceURL='+filename.replace(/[\r\n]/g,'')).call(module.exports,module.exports,require,module,filename,here);
    module.loaded=true;
  }catch(e){
    delete cache[filename];
    if(parent)parent.children=parent.children.filter(child=>child!==module);
    throw e;
  }
  return module.exports;
}
try {
  load(config.argv[1],'/',null);
  drainTicks();
  nativeTick(pump);
}catch(e){fatal(e)}
