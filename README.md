<div align="center">
  <h1>TuiMonitor</h1>
  <p><strong><code>scm-top</code>：Server Core 上的进程与资源监控，纯 PowerShell，一条命令直接跑。</strong></p>
  <p>
    <a href="https://github.com/Server-Core-Mananger/TuiMonitor/stargazers"><img src="https://img.shields.io/github/stars/Server-Core-Mananger/TuiMonitor?style=flat-square&color=e3b341" alt="stars"></a>
    <img src="https://img.shields.io/badge/language-PowerShell%205.1-5391fe?style=flat-square" alt="powershell">
    <img src="https://img.shields.io/badge/dependencies-0-2ea043?style=flat-square" alt="zero deps">
    <img src="https://img.shields.io/badge/platform-Windows%20Server%202008%20R2%2B-0078d4?style=flat-square" alt="platform">
  </p>
</div>

## 是什么

Server Core 上 `btop` / `glances` 都不是系统自带，用包管理器装又常被证书与代理卡住。`scm-top` 只用系统自带的 `Get-Counter` 与 CIM，零依赖、离线可用，双击就能看机器状态。

它原本是 [Server Core Manager](https://github.com/Server-Core-Mananger/Server-core-manager) 的内置监控页，独立出来方便单机使用。

## 用法

```powershell
# 双击 scm-top.cmd，或：
powershell -NoProfile -ExecutionPolicy Bypass -File .\scm-top.ps1

# 指定刷新间隔（秒）
.\scm-top.cmd 5
```

按 `q` 或 `Esc` 退出。

## 说明

- 只读采集，不做任何修改；不需要额外组件
- 只用 `Get-Counter` / CIM，受限网络与离线环境同样可用
- 终端需支持 VT 转义序列（Windows 10 / Server 2016 及以上默认支持）

## 相关项目

- [Server-core-manager](https://github.com/Server-Core-Mananger/Server-core-manager)：Server Core 图形化管理工具
- [scterm](https://github.com/Server-Core-Mananger/scterm)：终端多路复用
- [Textm](https://github.com/Server-Core-Mananger/Textm)：文本 / Word / Excel 编辑器
- [craftdock](https://github.com/Server-Core-Mananger/craftdock)：Minecraft 服务器管理器

官网与文档：<https://server-core-mananger.github.io/>
