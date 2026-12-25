# 第三方代码声明

SuperTools 自身以 MIT 许可证发布（见 [LICENSE](LICENSE)）。下面列出包含或改写自其他项目的代码，以及它们的版权与许可声明。

## Disbar

- 项目：<https://github.com/stuible/disbar>（参考版本 1.7.2，提交 `780da54`）
- 用在：`Sources/SuperTools/ProtectionOverride/`，文件开头标有 "Adapted from Disbar" 的部分
- 改写内容：隐藏保护覆盖胶囊的系统接口与偏好键、`trackedApplications` 的读写、统一日志的过滤条件与事件识别、回退图标「先允许再不允许」的处理时机、两处文件的打开面板授权

```text
MIT License

Copyright (c) 2026 Josh Stuible

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

```
