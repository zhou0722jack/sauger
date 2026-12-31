import Foundation

/// Manual, trusted projects only. This runtime has the app's filesystem and
/// network permissions. It is intentionally absent from the agent tool list.
@MainActor
final class NativeNode {
    static let shared = NativeNode()
    static let liteUnavailableMessage = "当前轻量化构建未内置 NodeMobile 运行时；请导入 QuickJS 运行时组件或使用全量组件版 Sauger。"
    private var directory: URL?
    private var failed = false
    private var busy = false
    private let fm = FileManager.default

    // Keep one host per app. Workers get separate globals, module caches and
    // stdio. No port or URL scheme can submit a job to the private mailbox.
    private static let host = #"""
    const fs = require('node:fs'), path = require('node:path');
    const { Worker } = require('node:worker_threads');
    const box = process.argv[1], home = process.cwd();
    const file = name => path.join(box, name);
    fs.writeFileSync(file('input.cjs'), `
      const { Readable } = require('node:stream');
      const { workerData } = require('node:worker_threads');
      const stream = Readable.from([Buffer.from(workerData.stdin)]);
      Object.defineProperty(process,'stdin',{value:stream,configurable:true});
    `);
    const publish = (name, data) => {
      fs.writeFileSync(file(name + '.part'), data);
      fs.renameSync(file(name + '.part'), file(name));
    };
    let active;
    function launch(job) {
      const { id, entry, root, input } = job;
      let used = 0, forced = 0;
      const append = bytes => {
        if (used >= 262144) return;
        const data = Buffer.from(bytes);
        fs.appendFileSync(file(id+'.txt'),data.subarray(0,262144-used));
        used += data.length;
        if (used > 262144) {
          fs.appendFileSync(file(id+'.txt'),'\n[输出已截断]\n');
          forced = 125;
          active.worker.terminate();
        }
      };
      function done(code) {
        if (active && active.timer) clearTimeout(active.timer);
        process.chdir(home);
        active = null;
        publish(id+'.done', String(forced || code));
      }
      try {
        process.chdir(root);
        const worker = new Worker(entry, {stdout:true,stderr:true,
          workerData:{stdin:input},execArgv:input ? ['--require',file('input.cjs')] : [],
          env:{NODE_PATH:job.modules},
          resourceLimits:{maxOldGenerationSizeMb:128,stackSizeMb:4}});
        active = {id,worker, stop(code){ forced=code;worker.terminate() }};
        active.timer = setTimeout(()=>active && active.stop(124), 180000);
        worker.stdout.on('data',append);
        worker.stderr.on('data',append);
        worker.on('error',e=>append(String(e.stack || e)+'\n'));
        worker.on('exit',done);
      } catch (e) { append(String(e)+'\n'); done(125); }
    }
    setInterval(()=>{
      if (active) {
        if (fs.existsSync(file(active.id+'.stop'))) active.stop(130);
        return;
      }
      const next=file('next');
      if (fs.existsSync(next)) {
        const text=fs.readFileSync(next,'utf8');
        fs.unlinkSync(next);
        launch(JSON.parse(text));
      }
    },150);
    publish('ready',process.version);
    """#

    private func prepare() async throws -> URL {
        #if SAUGER_LITE
        throw Failure(Self.liteUnavailableMessage)
        #else
        guard !failed else { throw Failure("Node.js 已退出，请重启 Sauger") }
        if directory == nil {
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try fm.createDirectory(at:root,withIntermediateDirectories:false)
            directory = root
            let script = Self.host
            let thread = Thread {
                _ = sg_node_host(script,root.path)
                Task { @MainActor in NativeNode.shared.failed = true }
            }
            thread.stackSize = 8 * 1024 * 1024
            thread.name = "Sauger.Node"
            thread.start()
        }
        guard let root = directory else { throw Failure("Node.js 初始化失败") }
        for _ in 0..<120 {
            if failed { break }
            if fm.fileExists(atPath:root.appendingPathComponent("ready").path) { return root }
            try await Task.sleep(for:.milliseconds(100))
        }
        throw Failure("Node.js 未能启动，请重启 Sauger")
        #endif
    }

    func run(folder:URL,entry:String,input:String,output:(String)->Void) async throws -> Int32 {
        #if SAUGER_LITE
        throw Failure(Self.liteUnavailableMessage)
        #else
        guard !busy else { throw Failure("另一个 Node.js 任务尚未结束") }
        busy = true
        defer { busy = false }
        let ws = try Workspace(folder)
        let source = try ws.url(entry)
        _ = try ws.read(entry)
        let root = try await prepare()
        let id = UUID().uuidString
        let log = root.appendingPathComponent(id+".txt")
        let done = root.appendingPathComponent(id+".done")
        let stop = root.appendingPathComponent(id+".stop")
        let modules = root.appendingPathComponent(id + "-modules",isDirectory:true)
        try fm.createDirectory(at:modules,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:modules) }
        try await Task.detached(priority:.userInitiated) {
            var packages = [String:String]()
            try Packages.inject(language:"node",workspace:ws,folder:".",files:&packages)
            let temporary = try Workspace(modules)
            for (name,text) in packages {
                guard name.hasPrefix("node_modules/") else { throw Failure("无效的模块路径") }
                let file = try temporary.url(String(name.dropFirst("node_modules/".count)))
                try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
                try Data(text.utf8).write(to:file,options:.withoutOverwriting)
            }
        }.value
        let request = try JSONEncoder().encode(["root":ws.root.path,"entry":source.path,"input":input,"id":id,"modules":modules.path])
        try Task.checkCancellation()
        try request.write(to:root.appendingPathComponent("next"),options:.atomic)
        let end = Date().addingTimeInterval(200)
        var cancelling = false
        while !failed && Date() < end {
            if Task.isCancelled && !cancelling {
                cancelling = true
                try Data().write(to:stop)
            }
            let complete = try? String(contentsOf:done,encoding:.utf8)
            if let data = try? Data(contentsOf:log) { output(String(decoding:data,as:UTF8.self)) }
            if let complete, let code = Int32(complete) {
                for file in [log,done,stop] { try? fm.removeItem(at:file) }
                return code
            }
            if cancelling {
                await Task.detached { try? await Task.sleep(for:.milliseconds(100)) }.value
            } else { try? await Task.sleep(for:.milliseconds(150)) }
        }
        failed = true
        throw Failure("Node.js 未正常退出，请重启 Sauger")
        #endif
    }
}
