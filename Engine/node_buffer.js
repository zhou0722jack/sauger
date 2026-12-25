const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
const encodingName = name => String(name || 'utf8').toLowerCase().replace(/-/g,'');
function bytesOf(text, encoding) {
  const enc = encodingName(encoding);
  if (enc==='hex') {
    const result=[];
    for(let i=0;i+1<text.length;i+=2){
      const pair=text.slice(i,i+2);
      if(!/^[0-9a-f]{2}$/i.test(pair)) break;
      result.push(parseInt(pair,16));
    }
    return result;
  }
  if (enc==='base64'||enc==='base64url') {
    let carry=0, bits=0;
    const result=[];
    for (const ch of text.replace(/-/g,'+').replace(/_/g,'/')) {
      if (ch==='=') break;
      const value=alphabet.indexOf(ch);
      if (value<0) continue;
      carry=(carry<<6)|value;
      bits+=6;
      if (bits>=8){bits-=8; result.push((carry>>bits)&255)}
    }
    return result;
  }
  if (enc==='utf8') {
    const bytes=[];
    for (const ch of text) {
      let cp=ch.codePointAt(0);
      if(cp>=0xd800 && cp<=0xdfff)cp=0xfffd;
      if(cp<128)bytes.push(cp);
      else if(cp<2048)bytes.push(192|(cp>>6),128|(cp&63));
      else if(cp<=65535)bytes.push(224|(cp>>12),128|((cp>>6)&63),128|(cp&63));
      else bytes.push(240|(cp>>18),128|((cp>>12)&63),128|((cp>>6)&63),128|(cp&63));
    }
    return bytes;
  }
  if(!Buffer.isEncoding(enc))throw TypeError('Unsupported encoding '+enc);
  const wide=enc==='utf16le'||enc==='ucs2';
  const result=[];
  for (let i=0;i<text.length;i++){
    const code=text.charCodeAt(i);
    result.push(code&255);
    if(wide)result.push(code>>8);
  }
  return result;
}
function decodeBytes(data, encoding){
  const enc=encodingName(encoding);
  let out='';
  if(enc==='hex'){
    for (const b of data) out+=b.toString(16).padStart(2,'0');
  } else if(enc==='base64' || enc==='base64url'){
    for(let i=0;i<data.length;i+=3){
      const v=(data[i]<<16)|((data[i+1]||0)<<8)|(data[i+2]||0);
      out+=alphabet[(v>>18)&63]+alphabet[(v>>12)&63]+
        (i+1<data.length?alphabet[(v>>6)&63]:'=')+(i+2<data.length?alphabet[v&63]:'=');
    }
    if(enc==='base64url')out=out.replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'');
  } else if(enc==='utf8') {
    for (let i=0;i<data.length;){
      const b=data[i++];
      if(b<=127){out+=String.fromCharCode(b);continue}
      let n=b>=194&&b<=223?1:b>=224&&b<=239?2:b>=240&&b<=244?3:0;
      if(!n){out+='\ufffd';continue}
      let value=b&(127>>(n+1));
      for(let j=0;j<n;j++){
        const next=data[i];
        if(i>=data.length || (next&192)!==128 ||
           (j===0 && ((b===224 && next<160)||(b===237 && next>159)||
             (b===240&&next<144)||(b===244&&next>143)))){value=65533;break}
        value=(value<<6)|(next&63);i++;
      }
      out+=String.fromCodePoint(value);
    }
  } else if (enc==='utf16le'||enc==='ucs2') {
    for(let i=0;i+1<data.length;i+=2)out+=String.fromCharCode(data[i]|(data[i+1]<<8));
  } else if (['latin1','binary','ascii'].includes(enc)) {
    for (const b of data)out+=String.fromCharCode(enc==='ascii'?b&127:b);
  } else throw TypeError('Unsupported encoding '+enc);
  return out;
}
class Buffer extends Uint8Array {
  static from(input,encodingOrOffset,length){
    if(typeof input==='string')return new Buffer(bytesOf(input,encodingOrOffset));
    if(input instanceof ArrayBuffer)return new Buffer(input,encodingOrOffset,length);
    if(input && input.type==='Buffer')input=input.data;
    if(!input||typeof input!=='object')throw TypeError('Invalid Buffer source');
    return new Buffer(input);
  }
  static alloc(size,fill=0,encoding){
    const buf=new Buffer(size);
    if(typeof fill==='string')fill=Buffer.from(fill,encoding);
    if(fill instanceof Uint8Array){
      if(fill.length)for(let i=0;i<buf.length;i++)buf[i]=fill[i%fill.length];
    }else buf.fill(fill);
    return buf;
  }
  static allocUnsafe(size){return new Buffer(size)}
  static isBuffer(v){return v instanceof Buffer}
  static isEncoding(v){return ['utf8','utf16le','ucs2','latin1','binary','hex','base64','base64url','ascii'].includes(encodingName(v))}
  static byteLength(value,enc){return typeof value==='string'?bytesOf(value,enc).length:value.byteLength}
  static compare(a,b){
    for(let i=0;i<Math.min(a.length,b.length);i++)if(a[i]!==b[i])return a[i]<b[i]?-1:1;
    return Math.sign(a.length-b.length);
  }
  static concat(parts,length=parts.reduce((n,v)=>n+v.length,0)){
    const buf=new Buffer(length);let pos=0;
    for(const part of parts){if(pos>=length)break;buf.set(part.subarray(0,length-pos),pos);pos+=part.length}
    return buf;
  }
  toString(enc,start=0,end=this.length){return decodeBytes(this.subarray(Math.max(0,start),Math.max(0,end)),enc)}
  toJSON(){return {type:'Buffer',data:Array.from(this)}}
  equals(b){return Buffer.compare(this,b)===0}
  compare(b){return Buffer.compare(this,b)}
  slice(start,end){return this.subarray(start,end)}
  copy(dest,offset=0,start=0,end=this.length){
    const len=Math.max(0,Math.min(end,this.length)-start);
    const src=this.subarray(start,start+Math.min(len,Math.max(0,dest.length-offset)));
    if(src.length)dest.set(src,offset);
    return src.length;
  }
  write(text,offset=0,length=this.length,encoding='utf8'){
    if(typeof offset==='string'){encoding=offset;offset=0}
    if(typeof length==='string'){encoding=length;length=this.length-offset}
    return Buffer.from(text,encoding).copy(this,offset,0,length);
  }
}
for(const [type,bytes] of Object.entries({UInt8:1,Int8:1,UInt16:2,Int16:2,UInt32:4,Int32:4,Float:4,Double:8})){
  const kind=type==='Float'?'Float32':type==='Double'?'Float64':type.replace('UInt','Uint');
  for(const endian of bytes===1?['']:['LE','BE']){
    Buffer.prototype['read'+type+endian]=function(offset=0){
      return new DataView(this.buffer,this.byteOffset,this.byteLength)['get'+kind](offset,endian==='LE');
    };
    Buffer.prototype['write'+type+endian]=function(value,offset=0){
      new DataView(this.buffer,this.byteOffset,this.byteLength)['set'+kind](offset,value,endian==='LE');
      return offset+bytes;
    };
  }
}
class TextEncoder { get encoding(){return 'utf-8'} encode(text=''){return new Uint8Array(bytesOf(String(text)))} }
class TextDecoder {
  constructor(encoding='utf-8'){this.encoding=encoding}
  decode(bytes=new Uint8Array()){return Buffer.from(bytes.buffer||bytes,bytes.byteOffset,bytes.byteLength).toString(this.encoding)}
}
Object.assign(globalThis,{Buffer,TextEncoder,TextDecoder,
  btoa:s=>Buffer.from(s,'latin1').toString('base64'),atob:s=>Buffer.from(s,'base64').toString('latin1')});
