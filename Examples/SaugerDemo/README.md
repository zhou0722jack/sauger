# Sauger 0.7 示例

将 SaugerDemo 目录复制到「文件 → 我的 iPhone 或 iPad → Sauger → 项目」。返回 Sauger 打开该目录，无需模型即可验证运行环境。

- 运行 index.html，点一次「点击加一」，页面应从 41 变为 42，控制台有计数日志。
- 运行 main.py，等提示后输入昵称，确认写入，再运行 cat message.txt。该文件仅在你确认后生成。
- 终端中运行 python -m unittest discover，预期 1 项测试通过。
- 分别运行 run main.js、run demo.cjs、run main.go、run main.rs、run main.c、run main.cpp、run main.m 或 run main.swift。CommonJS 示例显示 CommonJS OK，其余输出 42。重型编译器需要足够可用内存。
- 在终端逐条试用 bash test.sh、make run、cmake --build build 及 ctest。
- 联网时可试 pip install six==1.17.0 后执行 python -c 'import six; print(six.__version__)'。npm install is-number@7.0.0 后执行 node -e 'console.log(require("is-number")(42))'。
