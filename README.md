# 网盘、视频和抖音直播录播

## 一行安装

在使用 systemd 的 Debian 12/13 或 Ubuntu 22.04/24.04 服务器上，以 root 执行下面一行。已在 Debian 13 真机和 Ubuntu 24.04 隔离环境验证。

```bash
curl -fsSL 'https://raw.githubusercontent.com/liucong552-art/douyin/main/install-services.sh' -o /root/install-services.sh && chmod 700 /root/install-services.sh && bash /root/install-services.sh
```

- 输入 `1` 安装网盘和 Jellyfin，或输入 `3` 安装全部服务。脚本会依次询问网盘域名和视频域名。两个域名应提前解析到服务器，`80` 和 `443` 端口需要可用并允许公网访问。反向代理会自动申请 HTTPS 证书。
- 输入 `2` 只安装抖音录播。录播服务无需域名，安装后可直接使用 `dyrec`。
- 网盘和 Jellyfin 的初始登录信息在 `/opt/cloud-video/credentials.json`，以 root 查看。把视频上传到网盘的 `media` 目录，Jellyfin 会从这里读取视频。

**上传视频**　[网页上传](#网页上传视频)支持手机和电脑，可暂停和断点续传。Windows 用户也可以用 [PowerShell 一键上传](#windows-一键上传视频)，通过 SFTP 批量传输并查看进度。

## 网盘 V1.1.2

打开网盘域名并登录。右上角显示网盘所在磁盘的总容量、可用空间和使用率，包括这块磁盘上的其他数据。电脑和手机浏览器都可以操作，需要启用 JavaScript。

- **查找文件**　输入名称即可筛选当前目录。勾选「含子目录」后，输入关键词可跨目录搜索。点击结果下的路径能打开所在目录。递归搜索最多返回 1000 条，结果过多时可缩小目录范围或补充关键词。
- **排序**　按名称、大小或修改时间排序。文件夹排在文件前面。桌面浏览器也可以点击列名切换升降序。
- **选择**　勾选文件或文件夹，或点击「全选」「反选」。全选包括当前筛选结果里尚未展开的项目。更换关键词、搜索范围或刷新列表会清空选择。单次操作最多 1000 项。
- **移动**　点击「移动」，进入目标文件夹，再点「移动到这里」。点「返回上级」可以切换到其他目录。重名项目会跳过，保留两边的文件。操作结束后会显示成功数和失败原因。
- **删除**　先核对项目数、名称和总大小。选中文件夹时还要确认删除其中的全部内容，包括搜索未命中的文件。**本版没有回收站，永久删除后无法撤销。** 确认期间发生变化的项目会跳过。若目录内部分文件删除失败，请先刷新核对剩余内容。
- **单项操作**　点击文件名下载，点击右侧「…」可改名、移动或删除。网页多文件上传时，重名文件不会被覆盖。

网盘根目录中的 `media`、`files`、`photos`、`backup` 不可改名、移动或删除。上传中的 `.part` 文件以及包含它们的文件夹受保护。符号链接不参与列表和搜索。若通过 SFTP 上传后提示目录权限不足，请检查该目录是否允许网盘容器用户（UID 10001）写入和进入。升级不会递归改动已有文件的权限。

**从旧版本升级**　等网页上传结束后，重新运行上方的一行安装命令，选择 `1` 并输入原来的网盘域名和视频域名。网盘代码改变时会重建网盘容器，已有数据和账号配置保留。完成后刷新旧标签页，旧版网页的操作表单需要刷新后才能继续使用。

## 网页上传视频

1. 用支持 Web Crypto 的现代浏览器打开 HTTPS 网盘，点击「视频」进入 `media`。需要分类时，先新建并打开文件夹。
2. 点击「上传文件」选择一个或多个视频，电脑也可以直接把文件拖入网盘。网页会先在本地按分片校验文件。文件按队列依次处理，同一文件的多个分片可以同时上传。排队后切换网盘目录不会改变任务的目标位置。
3. 右下角任务窗口显示总进度、当前文件进度、估计速度与剩余时间。可以收起窗口、暂停或继续单个任务，也可以全部暂停或继续。点「取消」并确认会清除该任务已传的分片。
4. 看到「已完成 · 校验通过」后，文件才会出现在目标目录中。Jellyfin 扫描 `media` 后即可读取视频。若文件名已存在且内容不同，原文件会保留，请先改名或换目录。

**选择上传并发数**

上传按钮旁的下拉框默认为「自动并发」，同一文件最多同时发送 6 个分片。遇到分片网络错误时会降低并发数，连续传完 4 片后逐档恢复。浏览器报告省流量模式或 2G 网络时，自动模式仅用单路。

也可以手动选择 1 到 6 路。更改设置后，正在发送的分片会继续传完，后续分片按新设置调度。浏览器会记住选择。并发越高不一定越快，如果网络波动或多人共用网盘，可以调低并发数。

**中断后继续**

- 网络暂时断开时，保持页面打开。浏览器离线时任务会等待重新联网，遇到临时错误会自动重试，连续失败时可点击「重试」。
- 刷新、关闭网页或手机后台休眠可能中断上传。重新登录同一网盘、进入原目录，选择原文件即可续传。浏览器会重新读取本地文件校验内容。即使后面的分片先传完，也只需补传未确认的分片。更改文件名、目标目录或文件内容会产生新任务。
- 每个分片为 16 MiB。未完成的分片保存在网盘根目录下的内部目录 `.simplecloud-uploads-v1`，不进入 Jellyfin 媒体库。服务每小时检查一次，清理超过 7 天无活动的上传记录和临时文件。若磁盘空间不足，请取消不需要的上传或先释放空间。
- 完成时服务器会逐片复核 SHA-256，再将文件移入目标目录。网盘根目录与目标目录需要位于同一挂载点，默认安装即满足此条件。

## Windows 一键上传视频

在装有 OpenSSH 客户端的 Windows 10/11 电脑上打开 **PowerShell**，复制下面一整行运行。支持 Windows PowerShell 5.1 和 PowerShell 7，无需管理员权限。

```powershell
& { $e=[Console]::OutputEncoding; try { [Console]::OutputEncoding=[Text.UTF8Encoding]::new(); & ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Net.WebClient]::new().DownloadData('https://raw.githubusercontent.com/liucong552-art/douyin/9fdc21daebff154f8cdcff5a75893db72d590cc5/Upload-Video.ps1')).TrimStart([char]65279))) -SaveCopy } finally { [Console]::OutputEncoding=$e } }
```

命令从本仓库下载并运行[固定版本的上传脚本](https://github.com/liucong552-art/douyin/blob/9fdc21daebff154f8cdcff5a75893db72d590cc5/Upload-Video.ps1)，自动保存一份带版本标识的 `.ps1` 文件。优先保存在固定磁盘 `D:\DouyinUpload`，没有固定 D 盘时保存在 `%LOCALAPPDATA%\DouyinUpload`。

1. 出现 **SSH 命令** 提示后，粘贴你自己的登录命令。每次运行都可以更换服务器、用户名、端口和密钥。下面的地址仅供示例，使用前请替换。
   ```text
   ssh -i $env:USERPROFILE\.ssh\id_ed25519 -p 22 ubuntu@192.0.2.10
   ssh -i "D:\SSH Keys\server_ed25519" -p 2222 root@198.51.100.20
   ssh user@media.example.org
   ```
2. 在弹窗标题中核对目标服务器。按住 Ctrl 可选择多个视频，点击 **打开** 开始上传。首次连接请先核对服务器指纹。密码或密钥口令只在 OpenSSH 提示时输入，不要粘贴私钥内容。
3. 保留 PowerShell 窗口。右下角可查看按本机发送量估算的总进度、速度和剩余时间。关闭进度窗不影响上传。以终端显示的 **上传成功** 和服务器路径为准。

每批视频都会放进独立的 `upload_日期_时间_随机码` 文件夹。未传完的文件以 `.part` 结尾，传完后恢复原名。如果传输中断，请先检查已完成的文件，只重新选择未完成的视频。

**切换服务器和目录**

- 支持 `ssh [-i 密钥路径] [-p 端口] 用户名@IPv4或域名`，端口默认 22。脚本只解析这些字段，不执行粘贴的命令。省略 `-i` 时由 OpenSSH 选择认证方式。
- 默认先进入 `/opt/cloud-video/data/media`。若无法进入，会重新连接并尝试 `/data/cloud/media`，可能需要再输入一次口令。若已开始创建文件夹或传输，失败时直接停止，避免重复上传。
- 已知实际目录时，可把上面命令里的 `-SaveCopy` 换成 `-SaveCopy -MediaPath '/data/cloud/media'`。目标应为服务器上挂载给 Jellyfin 的可写目录。账号须有创建文件夹和上传文件的权限，脚本不会修改服务器权限。
- 可以直接重复运行一行命令。离线使用已保存的脚本时，在脚本所在文件夹打开 PowerShell，按本机脚本执行策略运行下载的文件。

## 修改网盘和视频密码

### 网盘密码

以 root 在网盘所在服务器的 SSH 终端执行下面一行，按提示输入两次新密码。密码至少 12 位，可用字母、数字、下划线和短横线。输入时终端不会显示字符。

```bash
curl -fsSL 'https://raw.githubusercontent.com/liucong552-art/douyin/main/reset-cloud-password.py' -o /root/reset-cloud-password.py && python3 /root/reset-cloud-password.py
```

改密时网盘容器会短暂重建，已有文件会保留。Jellyfin 和抖音录播会继续运行。成功后用原用户名和新密码登录。

### Jellyfin 视频密码

打开视频网站，用当前密码登录，点右上角头像，依次进入「设置」和「密码」，输入当前密码和新密码并保存。[Jellyfin 密码管理文档](https://jellyfin.org/docs/general/server/users/adding-managing-users/#password)

第一次登录时，可以在服务器运行 `cat /opt/cloud-video/credentials.json` 查看 `jellyfin_password`。网页改密后，以新密码登录，文件中的 `jellyfin_password` 仍是初始密码。

## 只安装抖音录播的直达命令

```bash
curl -fsSL 'https://raw.githubusercontent.com/liucong552-art/douyin/main/install.sh' -o /root/douyin-install.sh && chmod 700 /root/douyin-install.sh && bash /root/douyin-install.sh
```

## 安装后怎么用

第一次使用时，先用 `dyrec add` 添加你想录制的直播间，再用 `dyrec list` 确认。把示例里引号内的文字换成从抖音复制的直播分享链接或整段分享文字，保留两边的单引号。下面每行都是一条独立命令，`#` 后面是说明，复制整行也可以执行。

```bash
dyrec add '抖音分享链接或整段分享文字'  # 添加直播间，开播后自动录制
dyrec list                              # 查看所有直播间的编号和监测状态
dyrec del 1                             # 暂停编号 1 的直播间，保留条目和已有录像
dyrec enable 1                          # 恢复监测编号 1 的直播间
dyrec status                            # 查看服务是否运行、是否正在录制、最近录像和剩余磁盘
dyrec cookie                            # 更新抖音 Cookie，按提示粘贴后按回车
dyrec logs                              # 查看最近 100 行日志并持续跟踪，按 Ctrl+C 退出查看
```

- 暂停或恢复直播间时，把 `del 1` 和 `enable 1` 里的 `1` 换成 `dyrec list` 第一列显示的编号。比如要暂停第 3 个直播间，执行 `dyrec del 3`。`list` 显示「监测中」表示已启用自动监测，想确认此刻是否正在录像，用 `dyrec status`。
- 更新 Cookie 时，终端会隐藏粘贴的内容。空闲时服务会重启以应用新 Cookie，正在录像时会等录像结束后再应用。
- 在日志界面按 `Ctrl+C` 只退出查看，录播服务会继续运行。

## 只清理已暂停的直播间条目

`dyrec del 1` 会暂停编号 1 的直播间并保留条目。下面这段命令会从列表中移除所有标为「已暂停」的条目，保留标为「监测中」的直播间和已有录像。录播服务会继续运行。

如果刚执行 `dyrec del`，等程序处理完暂停再清理。以 root 在录播服务器执行下面整段命令，原列表会先备份到 `/opt/douyin-recorder/backup_config/`。

```bash
(
    set -e
    cd /opt/douyin-recorder
    list=config/URL_config.ini
    test -f "$list"
    backup="$(mktemp backup_config/URL_config.ini.before-remove-paused.XXXXXXXX)"
    cp -- "$list" "$backup"
    updated="$(mktemp config/.URL_config.ini.XXXXXXXX)"
    trap 'rm -f -- "$updated"' EXIT
    cp -p -- "$list" "$updated"

    removed="$(python3 - "$backup" "$updated" <<'PY'
from codecs import BOM_UTF8
from pathlib import Path
import sys

backup, updated = map(Path, sys.argv[1:])
original = backup.read_bytes()
lines = original.decode("utf-8-sig").splitlines(keepends=True)
kept = [line for line in lines if not line.lstrip().startswith("#")]
bom = BOM_UTF8 if original.startswith(BOM_UTF8) else b""
updated.write_bytes(bom + "".join(kept).encode("utf-8"))
print(len(lines) - len(kept))
PY
    )"

    if [ "$removed" -gt 0 ]; then
        if ! cmp -s -- "$list" "$backup"; then
            printf '直播间列表刚被更新，请重新执行。\n' >&2
            exit 1
        fi
        mv -fT -- "$updated" "$list"
    fi
    printf '已移除 %s 个暂停条目。原列表备份在 %s/%s\n' "$removed" "$PWD" "$backup"
    dyrec list
)
```

清理后，剩余条目会重新编号。下次暂停或恢复直播间时，以 `dyrec list` 显示的编号为准。

## 获取并更新抖音 Cookie

1. 在电脑上的 Chrome 或 Edge 打开抖音网页版，登录你自己的账号，再进入任意抖音直播间。旧 Cookie 已失效时，先重新登录。
2. 按 `F12` 打开开发者工具，切到 **网络（Network）**，然后刷新直播间页面，让浏览器重新记录请求。
3. 点开一个请求网址以 `https://live.douyin.com/` 开头的请求。如果列表里有 `webcast/room/web/enter`，可以先点它。在右侧 **标头（Headers）** 里找到 **请求标头（Request Headers）**。
4. 找到 `cookie`，复制它的完整值。若复制出来包含开头的 `cookie:`，粘贴前去掉这个字段名。当前请求没有 `cookie` 时，换一个发往 `live.douyin.com` 的请求查看。
5. 在录播服务器执行 `dyrec cookie`。看到提示后粘贴并按回车。输入内容会隐藏，看到「Cookie 已写入」就表示录播配置已经保存。

Cookie 是账号的登录凭据，只粘贴到自己服务器上的 `dyrec cookie` 提示里。浏览器界面可参考 [Chrome 网络面板](https://developer.chrome.com/docs/devtools/network/reference/) 和 [Edge 网络面板](https://learn.microsoft.com/en-us/microsoft-edge/devtools/network/reference)。

## 录像和配置

新安装的主播列表和 Cookie 都是空的。项目数据在 `/opt/douyin-recorder/`，录像在 `/opt/douyin-recorder/downloads/`。重复执行安装命令会保留已有配置、录像和运行中的容器。

如果自行从源码运行，先将 `config/` 中的两个 `.ini.example` 文件复制为对应的 `.ini` 文件。

录制程序及许可证来自 [DouyinLiveRecorder v4.0.7](https://github.com/ihmily/DouyinLiveRecorder/releases/tag/v4.0.7)。上游文档见 [UPSTREAM.md](UPSTREAM.md)。
