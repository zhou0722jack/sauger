package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestNodeLiveAndReadline(t *testing.T) {
	root := t.TempDir()
	src := "const fs=require('node:fs'); const reader=require('readline/promises').createInterface({input:process.stdin,output:process.stdout});" +
		"reader.question('Value? ').then(value=>{reader.close();fs.mkdirSync('result');fs.writeFileSync('result/out.bin',Buffer.from([0,255,Number(value)]));console.log(fs.readFileSync('result/out.bin').toString('hex'))});"
	if err := os.WriteFile(filepath.Join(root, "app.cjs"), []byte(src), 0600); err != nil {
		t.Fatal(err)
	}
	req := Request{Language: "node", Entry: "app.cjs", LiveRoot: root, Stdin: "42\n", Files: map[string]string{"app.cjs": src}}
	result := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 25*time.Second)
	data, err := os.ReadFile(filepath.Join(root, "result", "out.bin"))
	if err != nil || !bytes.Equal(data, []byte{0, 255, 42}) || result.Code != 0 || !strings.Contains(result.Output, "Value? 00ff2a") {
		t.Fatalf("%+v data %v err %v", result, data, err)
	}
}

func runNodeProgram(t *testing.T, source string, fixtures map[string]string) Result {
	t.Helper()
	if fixtures == nil {
		fixtures = map[string]string{}
	}
	fixtures["src/app.cjs"] = source
	req := Request{Language: "node", Entry: "src/app.cjs", Files: fixtures, Writable: true}
	return evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 25*time.Second)
}

func TestNodeEventLoop(t *testing.T) {
	result := runNodeProgram(t, `
 const {EventEmitter,once}=require('node:events');
 const timers=require('timers/promises');
 const events=new EventEmitter();
 let order=['sync'];
 process.nextTick(()=>order.push('tick'));
 Promise.resolve().then(()=>order.push('promise'));
 const cancel=setTimeout(()=>{throw Error('cancelled timer fired')},20);
 clearTimeout(cancel);
 const stale=setTimeout(()=>{throw Error('unref timer fired')},10000);
 stale.unref();
 setImmediate(()=>{
   order.push('immediate');
   let n=0;
   const id=setInterval(()=>{if(++n===2){clearInterval(id);events.emit('answer',42)}},5);
 });
 once(events,'answer').then(async ([answer])=>{
   await timers.setTimeout(10);
   console.log(order.join(','),answer);
 });
 `, nil)
	if result.Code != 0 || strings.TrimSpace(result.Output) != "sync,tick,promise,immediate 42" {
		t.Fatalf("%+v", result)
	}
}

func TestNodeBufferAndFiles(t *testing.T) {
	result := runNodeProgram(t, `
 const fs=require('node:fs');
 const verify=require('node:assert/strict');
 const {Buffer}=require('node:buffer');
 const p=require('path');
 verify.strictEqual(p.relative('/src','/data/x'),'../data/x');
 verify.strictEqual(p.dirname('index.js'),'.');
 const b=Buffer.from('你好😀');
 verify.strictEqual(b.toString('hex'),'e4bda0e5a5bdf09f9880');
 verify.strictEqual(Buffer.from(b.toString('base64'),'base64').toString(),'你好😀');
 const num=Buffer.alloc(4);num.writeUInt32BE(258);verify.strictEqual(num.readUInt32LE(),0x02010000);
 verify.ok(fs.statSync('src').isDirectory());
 verify.ok(fs.readdirSync('src').includes('app.cjs'));
 fs.mkdirSync('build/sub',{recursive:true});
 fs.writeFileSync('build/sub/test.txt','hi');
 verify.strictEqual(fs.readFileSync('build/sub/test.txt','utf8'),'hi');
 fs.writeFileSync('note.txt','4');
 require('node:fs/promises').appendFile('note.txt','2').then(()=>{
    fs.readFile('note.txt',(err,data)=>{
      if(err)throw err;
      verify.ok(Buffer.isBuffer(data));
      console.log(data.toString());
    })
 });
 `, nil)
	if result.Code != 0 || strings.TrimSpace(result.Output) != "42" || result.Changes["note.txt"] != "42" {
		t.Fatalf("%+v", result)
	}
}

func TestNodeExportsAndModuleCache(t *testing.T) {
	result := runNodeProgram(t, `
 const m=require('@demo/math');
 console.log(m.answer,require.main===module,require.cache[require.resolve('@demo/math')].loaded,
 require('@demo/math/ver').version,require('helper'));
 `, map[string]string{
		"node_modules/@demo/math/package.json":                 `{"exports":{".":{"require":"./lib/math.cjs"},"./ver":"./ver.json"}}`,
		"node_modules/@demo/math/lib/math.cjs":                 `exports.answer=require('helper')*2`,
		"node_modules/@demo/math/node_modules/helper/index.js": `module.exports=21`,
		"node_modules/@demo/math/ver.json":                     `{"version":"1.2.3"}`,
		"node_modules/helper/index.js":                         `module.exports=11`,
	})
	if result.Code != 0 || strings.TrimSpace(result.Output) != "42 true true 1.2.3 11" {
		t.Fatalf("%+v", result)
	}
}

func TestNodeExitAndAsyncErrors(t *testing.T) {
	for _, item := range []struct {
		source  string
		code    int
		message string
	}{
		{`setTimeout(()=>{throw Error('timer failure')},1)`, 1, "timer failure"},
		{`require('node:child_process')`, 1, "ERR_UNKNOWN_BUILTIN_MODULE"},
		{`Promise.reject(Error('rejected'))`, 1, "rejected"},
		{`Promise.reject(Error('handled')).catch(()=>console.log('ok'))`, 0, "ok"},
		{`process.exitCode=7`, 7, ""},
	} {
		result := runNodeProgram(t, item.source, nil)
		if result.Code != item.code || !strings.Contains(result.Output, item.message) {
			t.Errorf("%s: %+v", item.source, result)
		}
	}
}
