# Sauger 运行环境示例

把解压后的 SaugerLab 复制到“文件 → 我的 iPhone 或 iPad → Sauger → 项目”，打开项目。

1. 在“运行与测试”选 React/index.html、Vue/index.html 分别预览，点一次按钮应显示 42。
2. 用项目终端依次运行 bash check.sh、make run、cmake -S . -B build、cmake --build build 和 ctest。
3. 在运行页选择 Go/go.mod、Rust/Cargo.toml 或 Swift/Package.swift，预期输出 42。后两项需要安装对应工具链。
4. 试用 npm install 和 pip install -r requirements.txt。完成后在终端运行 node packages.cjs 和 python packages.py，结果为 true 和 42。
5. 在运行页选 node.cjs，打开原生 Node.js。核对源码和依赖后确认，预期输出版本和 42。
6. 选 files.py，打开实时读写。程序会在输入前写入 first.bin，输入昵称并按回车后写入 greeting.txt。这两个文件会被覆盖。
7. 打开 HTTP 开发服务器，保留默认配置启动。页面应显示 42。开发服务器只托管静态文件。
8. 在 SQLite 数据库页新建 demo.db，执行 SELECT 6*7 AS answer。
