# FastPrism iOS

这个仓库是 FastPrism 的 iOS 端：<https://github.com/ArturoYi/fast-prism-ios>。Android 端在 <https://github.com/ArturoYi/fast-prism-android>。

单仓库放多个 SDK。每个 SDK 占仓库根目录的一个目录，源码、测试和示例都在这个目录里。Swift Package 的产品从根上的 `Package.swift` 暴露，接入方按产品依赖，不用把整个仓库链进工程。

现在有两个 SDK。FastDownload 把文件下到调用方给出的目录。AlbumCleaner 读取相册元数据并按指纹分组，目前不删除照片。

## 接入

```swift
dependencies: [
    .package(url: "https://github.com/ArturoYi/fast-prism-ios.git", branch: "main"),
],
targets: [
    .target(
        name: "App",
        dependencies: [
            .product(name: "FastDownload", package: "fast-prism-ios"),
            .product(name: "AlbumCleaner", package: "fast-prism-ios"),
        ]
    ),
]
```

平台是 iOS 16 和 macOS 13。macOS 用来在本机跑 `swift test`，相册的 Photos 实现只在 iOS 上编译。

## FastDownload

| 产品 | 现在做什么 |
| --- | --- |
| `FastDownloadCore` | 请求、状态、错误码、稳定任务标识、HTTP 契约 |
| `FastDownloadEngine` | 单连接下载、断点、`URLSessionHTTPClient` |
| `FastDownload` | `FastDownloader` 门面。回调在主线程 |
| `FastDownloadSample` | 一个地址框、开始按钮和任务列表。不发布 |

对外入口是 `FastDownloader`。任务标识由地址、相对路径和命名空间算出，同一组输入得到同一个 32 位十六进制字符串。文件写在调用方给出的根目录里，相对路径不能逃出这个目录。

未完成的字节留在 `相对路径.partial`。暂停后再继续时，如果服务器返回 206，就从已写入的偏移接着写。进程退出时，正在下载或排队的任务会在下次打开索引时变成暂停，不会在后台继续。

## FastDownload 的非目标

- 不保活，不使用后台 `URLSession`
- 不做多连接分块
- 不提供通知
- 响应按 64 KiB 从 `URLSession.bytes` 读出再落盘

## AlbumCleaner

端侧相册清理，没有界面，也不上网。对外入口是 `AlbumCleaner`。宿主自己申请读取权限，自己画界面。

| 产品 | 现在做什么 |
| --- | --- |
| `AlbumCleaner` | 入口和状态机。只能从未初始化进入就绪，释放后不能再初始化 |
| `AlbumCleanerStorage` | 索引。当前是 JSON 文件，协议是 `AlbumIndex` |
| `AlbumCleanerScan` | 按指纹做精确分组，并在 iOS 上读取相册元数据 |
| `AlbumCleanerSample` | 初始化、扫描、释放。不发布 |

可以扫描调用方给出的媒体列表，指纹相同的归为一组，建议留下创建时间最早的那条。`PhotosMediaCatalog` 只读元数据，不计算哈希，所以系统相册扫出来的结果还不会分成重复组。还不能删除，也不能监听相册变化。

## 命令

```bash
swift test
```

示例工程在 `FastPrism.xcworkspace`。下载示例只访问网络，相册示例会申请读取权限。
