package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"strings"
	"testing/fstest"
	"time"

	wsys "github.com/tetratelabs/wazero/sys"
)

// A CommonJS adapter over the same interpreted QuickJS guest as "js".
// The only files available to require() and fs are the WASI snapshot.
func runNode(ctx context.Context, base fs.FS, req Request, out *capture, data fstest.MapFS) error {
	bin, err := fs.ReadFile(base, "wasmedge_quickjs.wasm")
	if err != nil {
		return err
	}
	marker := fmt.Sprintf("__SAUGER_COMPLETED_%d__", time.Now().UnixNano())
	config, _ := json.Marshal(map[string]any{"argv": append([]string{"node", "/" + req.Entry}, req.Args...), "stdin": req.Stdin, "marker": marker})
	data[".sauger-node.js"] = &fstest.MapFile{Data: []byte("import * as std from 'std';\nconst config=" + string(config) + ";\n" + nodePrelude)}
	if err := execute(ctx, bin, data, []string{"qjs", "/.sauger-node.js"}, req.Stdin, out, false); err != nil {
		return err
	}
	text := out.String()
	index := strings.LastIndex(text, marker+"\n")
	if index < 0 {
		return wsys.NewExitError(1)
	}
	out.Reset()
	out.Buffer.WriteString(text[:index] + text[index+len(marker)+1:])
	return nil
}

const nodePrelude = `
const normalize = p => {
  let parts=[];
  for (const s of p.split('/')) {
    if(s==='..') parts.pop(); else if (s!=='' && s!=='.') parts.push(s);
  }
  return '/'+parts.join('/');
};
const path = {
  join:(...parts)=>{let p=parts.join('/');return p.startsWith('/')?normalize(p):normalize(p).slice(1)||'.'},
  resolve:(...parts)=>normalize(parts.reduce((a,b)=>b.startsWith('/')?b:a+'/'+b,'')),
  dirname:p=>p.slice(0,p.lastIndexOf('/')) || '/',
  basename:p=>p.split('/').pop(),
  extname:p=>{let f=p.split('/').pop(),i=f.lastIndexOf('.');return i>0?f.slice(i):''},
  sep:'/'
};
const read = name => std.loadFile(normalize(name));
const put = (name,text,mode) => {
  const file=std.open(normalize(name),mode);
  if(!file)throw Error('cannot write '+name);
  try { file.puts(String(text)); file.flush(); } finally { file.close() }
};
const fs = {
  readFileSync:(name,encoding)=>{
    if(name===0)return config.stdin;
    const text=read(name);
    if(text==null)throw Error('ENOENT '+name);
    return text;
  },
  existsSync:name=>read(name)!=null,
  writeFileSync:(name,text)=>put(name,text,'w'),
  appendFileSync:(name,text)=>put(name,text,'a')
};
const assert=(condition,msg)=>{if(!condition)throw Error(msg || 'assertion failed')};
assert.ok=assert;
assert.strictEqual=(a,b,msg)=>assert(a===b,msg||String(a)+' !== '+String(b));
assert.equal=(a,b,msg)=>assert(a==b,msg);
assert.deepStrictEqual=(a,b,msg)=>assert(JSON.stringify(a)===JSON.stringify(b),msg);
assert.deepEqual=assert.deepStrictEqual;
assert.strict=assert;
globalThis.global=globalThis;
globalThis.process={argv:config.argv,cwd:()=>'/',env:{},platform:'wasi',
 stdout:{write:x=>std.out.puts(String(x))},stderr:{write:x=>std.err.puts(String(x))},
 exit:code=>{console.log(config.marker);std.exit(Number(code)||0)},exitCode:0};
globalThis.readline=globalThis.prompt=(msg='')=>{std.out.puts(String(msg));std.out.flush();return std.in.getline()};
console.assert=assert;
const builtins={path,'path/posix':path,fs,assert,'assert/strict':assert,process};
const cache=Object.create(null);
function resolve(base,depth=0){
  if(depth>8)throw Error("package main recursion");
  for(const f of [base,base+'.js',base+'.cjs',base+'.json']){
    let content=read(f);
    if(content!=null)return [f,content];
  }
  const manifest=read(base+'/package.json');
  if(manifest!=null){
    const m=JSON.parse(manifest);
    if(m.type==='module')throw Error("ES module: use js instead of node");
    if(m.main) return resolve(normalize(base+'/'+m.main),depth+1);
  }
  for(const f of [base+'/index.js',base+'/index.cjs',base+'/index.json']){
    let content=read(f);if(content!=null)return [f,content];
  }
  throw Error('Module not found: '+base);
}
function load(name,dir){
  const builtin=name.replace(/^node:/,'');
  if(Object.prototype.hasOwnProperty.call(builtins,builtin))return builtins[builtin];
  const base=normalize(name.startsWith('/')?name:(name.startsWith('.')?dir:'/node_modules')+'/'+name);
  const [filename,source]=resolve(base);
  if(cache[filename])return cache[filename].exports;
  const module={exports:{},filename,id:filename,loaded:false};
  cache[filename]=module;
  const here=path.dirname(filename);
  const require=id=>load(id,here);
  require.main=cache[config.argv[1]];
  if(filename.endsWith('.json'))module.exports=JSON.parse(source);
  else new Function('exports','require','module','__filename','__dirname',source.replace(/^#![^\n]*/,'')+'\n//# sourceURL='+filename).call(module.exports,module.exports,require,module,filename,here);
  module.loaded=true;
  return module.exports;
}
load(config.argv[1],'/');
if(process.exitCode)std.exit(Number(process.exitCode));
console.log(config.marker);
`
