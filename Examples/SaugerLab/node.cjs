const {EventEmitter}=require('node:events')
const bus=new EventEmitter()
bus.on('ready',n=>console.log(process.version,n))
setTimeout(()=>bus.emit('ready',42),20)
