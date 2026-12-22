#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

fail() {
    printf '安装失败，%s\n' "$*" >&2
    exit 1
}

download() {
    curl --proto '=https' --connect-timeout 15 --max-time 90 --retry 3 -fsSL "$1" -o "$2"
}

ensure_docker() {
    local packages=()
    local needs_docker_repo=0

    command -v python3 >/dev/null || packages+=(python3)
    if ! command -v docker >/dev/null; then
        packages+=(docker-ce docker-ce-cli containerd.io docker-compose-plugin)
        needs_docker_repo=1
    elif ! docker compose version >/dev/null 2>&1; then
        packages+=(docker-compose-plugin)
        needs_docker_repo=1
    fi

    if (( ${#packages[@]} > 0 )); then
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o Acquire::Retries=3 update
        if (( needs_docker_repo )) && ! apt-cache show docker-compose-plugin >/dev/null 2>&1; then
            apt-get install -y --no-install-recommends ca-certificates
            download "https://download.docker.com/linux/$ID/gpg" "$scratch/docker.asc"
            install -d -m 0755 /etc/apt/keyrings
            install -m 0644 "$scratch/docker.asc" /etc/apt/keyrings/cloud-video-docker.asc
            cat > /etc/apt/sources.list.d/cloud-video-docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/$ID
Suites: $VERSION_CODENAME
Components: stable
Architectures: $arch
Signed-By: /etc/apt/keyrings/cloud-video-docker.asc
EOF
            apt-get -o Acquire::Retries=3 update
        fi
        apt-get install -y --no-install-recommends "${packages[@]}"
    fi

    unset DOCKER_CONTEXT
    export DOCKER_HOST='unix:///var/run/docker.sock'
    if ! docker info >/dev/null 2>&1; then
        systemctl enable --now docker.service
        docker info >/dev/null
    fi
}

read_domain() {
    local prompt="$1" domain
    local label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
    printf '%s' "$prompt" >&2
    IFS= read -r domain || fail '没有读到域名'
    domain="${domain,,}"
    domain="${domain%.}"
    if [[ ${#domain} -gt 253 || ! "$domain" =~ ^($label\.)+[a-z][a-z0-9-]*[a-z0-9]$ ]]; then
        fail "域名格式无效，请输入类似 cloud.example.com 的域名"
    fi
    printf '%s' "$domain"
}

install_cloud_video() {
    local base=/opt/cloud-video
    local cloud_site="$cloud_domain" video_site="$video_domain"
    local reload_attempt

    if [[ "${SUITE_LOCAL_HTTP:-0}" == 1 ]]; then
        cloud_site="http://$cloud_domain"
        video_site="http://$video_domain"
        export PROXY_HTTP_BIND=127.0.0.1:18080:80
        export PROXY_HTTPS_BIND=127.0.0.1:18443:443
    else
        export PROXY_HTTP_BIND=80:80
        export PROXY_HTTPS_BIND=443:443
    fi

    if [[ -L "$base" || ( -e "$base" && ! -d "$base" ) ]]; then
        fail "请检查目录 $base"
    fi
    if [[ -d "$base" && ! -f "$base/.managed-by-cloud-video" ]] &&
       [[ -n "$(find "$base" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
        fail "$base 已有其他文件，请检查后重试"
    fi
    install -d -m 0755 "$base"
    touch "$base/.managed-by-cloud-video"
    for directory in data data/files data/photos data/media data/backup jellyfin upload-tmp; do
        [[ -L "$base/$directory" ]] && fail "请检查目录 $base/$directory"
        if [[ ! -d "$base/$directory" ]]; then
            install -d -m 0755 -o 10001 -g 10001 "$base/$directory"
        fi
    done
    install -d -m 0755 "$base/caddy-data" "$base/caddy-state"
    cd "$base"
    if ! cmp -s "$scratch/compose.yaml" compose.yaml; then
        install -m 0644 "$scratch/compose.yaml" compose.yaml
    fi
    if ! cmp -s "$scratch/simplecloud.py" simplecloud.py; then
        install -m 0644 "$scratch/simplecloud.py" simplecloud.py
    fi
    if ! cmp -s "$scratch/cloud.html" cloud.html; then
        install -m 0644 "$scratch/cloud.html" cloud.html
    fi
    (
        umask 077
        python3 - <<'PY'
import json
from pathlib import Path
import secrets

path = Path("credentials.json")
if not path.exists():
    credentials = {
        "cloud_user": "admin",
        "cloud_password": secrets.token_urlsafe(24),
        "jellyfin_user": "admin",
        "jellyfin_password": secrets.token_urlsafe(24),
    }
    path.write_text(json.dumps(credentials, indent=2) + "\n", encoding="utf-8")
credentials = json.loads(path.read_text(encoding="utf-8"))
env_file = Path("cloud.env")
if not env_file.exists():
    env_file.write_text(
        f"CLOUD_USER={credentials['cloud_user']}\nCLOUD_PASS={credentials['cloud_password']}\n",
        encoding="utf-8",
    )
PY
    )
    printf 'PROXY_HTTP_BIND=%s\nPROXY_HTTPS_BIND=%s\n' "$PROXY_HTTP_BIND" "$PROXY_HTTPS_BIND" > .env
    # Recreate only the cloud service when its bind-mounted application changes.
    printf 'CLOUD_REVISION=%s\n' "$(cat simplecloud.py cloud.html | sha256sum | cut -d' ' -f1)" >> .env

    printf '%s\n' '正在启动网盘和 Jellyfin'
    docker compose up -d cloud video
    if [[ ! -f .jellyfin-initialized ]]; then
        python3 "$scratch/setup-jellyfin.py" "$base/credentials.json"
        touch .jellyfin-initialized
    fi

    cat > "$scratch/Caddyfile" <<EOF
$cloud_site {
    reverse_proxy cloud:8080 {
        transport http {
            versions 1.1
        }
    }
}
$video_site {
    @startup path /Startup/*
    respond @startup 404
    reverse_proxy video:8096
}
EOF
    if ! cmp -s "$scratch/Caddyfile" Caddyfile; then
        cat "$scratch/Caddyfile" > Caddyfile
    fi
    docker compose up -d proxy
    for (( reload_attempt=0; reload_attempt<10; reload_attempt++ )); do
        if docker compose exec -T proxy caddy reload --config /etc/caddy/Caddyfile; then
            break
        fi
        sleep 1
    done
    (( reload_attempt < 10 )) || fail 'Caddy 配置加载失败'

    printf '%s\n' '正在验证两个站点'
    if [[ "${SUITE_LOCAL_HTTP:-0}" == 1 ]]; then
        check_sites http 18080
    else
        check_sites https 443
    fi
    printf '账号初始密码保存在 %s/credentials.json，仅 root 应读取。\n' "$base"
}

check_sites() {
    local scheme="$1" port="$2" cloud_code video_code attempts
    for (( attempts=0; attempts<60; attempts++ )); do
        cloud_code="$(curl --noproxy '*' -s --max-time 5 -o /dev/null -w '%{http_code}' \
            --resolve "$cloud_domain:$port:127.0.0.1" "$scheme://$cloud_domain:$port/" || true)"
        video_code="$(curl --noproxy '*' -s --max-time 5 -o /dev/null -w '%{http_code}' \
            --resolve "$video_domain:$port:127.0.0.1" "$scheme://$video_domain:$port/System/Info/Public" || true)"
        if [[ "$cloud_code" == 401 && "$video_code" == 200 ]]; then
            printf '网盘 %s://%s，视频 %s://%s\n' "$scheme" "$cloud_domain" "$scheme" "$video_domain"
            return
        fi
        sleep 2
    done
    fail "站点未通过验证，网盘 HTTP $cloud_code，视频 HTTP $video_code。请检查 DNS、端口和 docker compose logs proxy。"
}

write_payload() {
    cat > "$scratch/compose.yaml" <<'CLOUD_SUITE_PAYLOAD_0'
services:
  cloud:
    image: python:3.12-slim@sha256:5e2bdb1b0d542d5039cffb8181c65930093949194a65c365dfb1b0fe13a4fa5b
    command: ["python", "/app/simplecloud.py"]
    labels:
      simplecloud.revision: "${CLOUD_REVISION}"
    user: "10001:10001"
    env_file: cloud.env
    environment:
      CLOUD_BIND: 0.0.0.0
      CLOUD_ROOT: /data/cloud
    volumes:
      - ./simplecloud.py:/app/simplecloud.py:ro
      - ./cloud.html:/app/cloud.html:ro
      - ./data:/data/cloud
      - ./upload-tmp:/tmp
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    restart: unless-stopped

  video:
    image: lscr.io/linuxserver/jellyfin@sha256:aef1046ab41bbd7b48e205e711aa31dfb1fa55a3fb8e22cbbb150a323c4a48c7
    environment:
      PUID: "10001"
      PGID: "10001"
      TZ: Asia/Shanghai
    ports:
      - "127.0.0.1:18096:8096"
    volumes:
      - ./jellyfin:/config
      - ./data/media:/media:ro
    restart: unless-stopped

  proxy:
    image: caddy:2-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0
    ports:
      - "${PROXY_HTTP_BIND}"
      - "${PROXY_HTTPS_BIND}"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./caddy-data:/data
      - ./caddy-state:/config
    restart: unless-stopped
CLOUD_SUITE_PAYLOAD_0
    cat > "$scratch/simplecloud.py" <<'CLOUD_SUITE_PAYLOAD_1'
#!/usr/bin/env python3
import base64
import ctypes
import errno
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import stat
import threading
import time
import urllib.parse
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = os.environ.get("CLOUD_ROOT", "/data/cloud")
USER = os.environ["CLOUD_USER"]
PASS = os.environ["CLOUD_PASS"]
PAGE = Path(__file__).with_name("cloud.html").read_bytes()
PROTECTED = {"media", "files", "photos", "backup"}
RESERVED = ".simplecloud-uploads-v1"
MAX_ITEMS = 1000
LOCK = threading.Lock()


def name(value):
    if (not isinstance(value, str) or value in ("", ".", "..")
            or "/" in value or "\0" in value):
        raise ValueError("文件名无效")
    value.encode("utf-8")
    return value


def relative(path):
    if path == "":
        return ""
    if not isinstance(path, str) or path.split("/", 1)[0] == RESERVED:
        raise ValueError("路径无效")
    return "/".join(name(part) for part in path.split("/"))


def writable(path):
    if path in PROTECTED or path == RESERVED:
        raise ValueError("基础目录受保护")
    if path.lower().endswith(".part"):
        raise ValueError("请等待上传完成")


@contextmanager
def directory(path):
    # Every component is opened relative to the previous descriptor, never via a link.
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open(ROOT, flags)
    try:
        if path:
            for part in relative(path).split("/"):
                child = os.open(part, flags, dir_fd=fd)
                os.close(fd)
                fd = child
        yield fd
    finally:
        os.close(fd)


def version(info):
    return f"{info.st_dev}:{info.st_ino}:{info.st_ctime_ns}:{info.st_size}"


def listing(path, query, folders_only):
    items = []
    skipped = 0
    truncated = False

    def visit(current, depth):
        nonlocal skipped, truncated
        with directory(current) as fd, os.scandir(fd) as entries:
            for entry in entries:
                if not current and entry.name == RESERVED:
                    continue
                if len(items) >= MAX_ITEMS and query:
                    truncated = True
                    return
                try:
                    entry.name.encode("utf-8")
                    info = entry.stat(follow_symlinks=False)
                    folder = stat.S_ISDIR(info.st_mode)
                    if not folder and (folders_only or not stat.S_ISREG(info.st_mode)):
                        continue
                    child = os.path.join(current, entry.name)
                    if query in entry.name.casefold():
                        items.append(dict(path=child, folder=folder,
                                          size=None if folder else info.st_size,
                                          modified=info.st_mtime, version=version(info),
                                          locked=child in PROTECTED or child.lower().endswith(".part")))
                    if query and folder:
                        if depth < 64:
                            visit(child, depth + 1)
                        else:
                            skipped += 1
                except (OSError, UnicodeError):
                    skipped += 1

    visit(path, 0)
    total, used, free = shutil.disk_usage(ROOT)
    return dict(path=path, items=items, total=total, used=used, free=free,
                skipped=skipped, truncated=truncated, limit=MAX_ITEMS)


def failure(exc):
    if isinstance(exc, UnicodeError):
        return "名称编码无效"
    if isinstance(exc, ValueError):
        return str(exc)
    return {
        errno.EEXIST: "同名文件或目录已存在，未覆盖",
        errno.ENOENT: "文件或目录不存在，请刷新",
        errno.EACCES: "目录写权限不足，请检查上传账号与网盘权限",
        errno.EPERM: "没有操作权限",
        errno.EROFS: "磁盘只读",
        errno.EBUSY: "目录正在使用",
        errno.ENOTEMPTY: "目录内容发生变化",
        errno.ENOTDIR: "目录无效或为符号链接",
        errno.ELOOP: "不支持符号链接",
        errno.ENOSPC: "磁盘空间不足",
        errno.ENAMETOOLONG: "文件名过长",
        errno.EXDEV: "不支持跨磁盘移动",
    }.get(exc.errno, "操作未完成，请刷新后检查剩余文件")


# Linux (python:3.12-slim). A separate exists() check can race an SFTP upload.
_rename = ctypes.CDLL(None, use_errno=True).renameat2
_rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
_rename.restype = ctypes.c_int


def move(src, old, dst, new):
    if _rename(src, os.fsencode(old), dst, os.fsencode(new), 1):  # RENAME_NOREPLACE
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def inspect_folder(parent, leaf, snapshot):
    def on_error(exc):
        raise exc

    size = 0
    signature = hashlib.blake2b(digest_size=16)
    for path, dirs, files, fd in os.fwalk(leaf, dir_fd=parent, onerror=on_error):
        if any(item.lower().endswith(".part") for item in files + dirs):
            raise ValueError("目录含未完成的 .part 上传，请先检查")
        if not snapshot:
            continue
        # Keep the walk deterministic and include nested changes in the confirmation.
        dirs.sort()
        for item in dirs + sorted(files):
            info = os.stat(item, dir_fd=fd, follow_symlinks=False)
            signature.update(os.fsencode(os.path.join(path, item)) + b"\0" + version(info).encode() + b"\0")
            if stat.S_ISREG(info.st_mode):
                size += info.st_size
    return size, signature.hexdigest()


def apply_item(action, path, expected, dest, new_name):
    writable(path)
    parent, leaf = os.path.split(path)
    with directory(parent) as fd:
        info = os.stat(leaf, dir_fd=fd, follow_symlinks=False)
        folder = stat.S_ISDIR(info.st_mode)
        if not folder and not stat.S_ISREG(info.st_mode):
            raise ValueError("不支持链接或特殊文件")
        if version(info) != expected.get("version"):
            raise ValueError("项目已经变化，请刷新后重新选择")
        if action == "move":
            if parent == dest:
                raise ValueError("已在目标目录")
            if dest == path or dest.startswith(path + "/"):
                raise ValueError("不能移动到自身或其子目录")
        size, snapshot = info.st_size, None
        if folder:
            size, snapshot = inspect_folder(fd, leaf, action in ("preview", "delete"))
        if action == "preview":
            return dict(size=size, snapshot=snapshot)
        if action == "delete":
            if folder:
                if snapshot != expected.get("snapshot"):
                    raise ValueError("目录内容已经变化，请重新确认")
                shutil.rmtree(leaf, dir_fd=fd)
            else:
                os.unlink(leaf, dir_fd=fd)
        elif action == "rename":
            writable(os.path.join(parent, new_name))
            move(fd, leaf, fd, new_name)
        else:
            writable(os.path.join(dest, leaf))
            with directory(dest) as dst:
                move(fd, leaf, dst, leaf)
        return {}


def operate(current, body):
    if not isinstance(body, dict):
        raise ValueError("请求格式无效")
    action = body.get("action")
    if action == "mkdir":
        leaf = name(body.get("name"))
        writable(os.path.join(current, leaf))
        with directory(current) as fd:
            os.mkdir(leaf, mode=0o775, dir_fd=fd)
        return {"results": []}
    if action not in ("move", "delete", "preview", "rename"):
        raise ValueError("操作无效")
    items = body.get("items")
    if not isinstance(items, list) or not 1 <= len(items) <= MAX_ITEMS:
        raise ValueError(f"每次请选择 1 至 {MAX_ITEMS} 项")
    if action == "rename" and len(items) != 1:
        raise ValueError("请只选择一项改名")
    dest = relative(body.get("dest")) if action == "move" else None
    new_name = name(body.get("name")) if action == "rename" else None
    paths = {}
    for item in items:
        if not isinstance(item, dict):
            raise ValueError("无效的选择")
        path = relative(item.get("path"))
        if not path or (current and not path.startswith(current + "/")) or path in paths:
            raise ValueError("目标无效或重复")
        paths[path] = item
    for path in paths:
        parent = os.path.dirname(path)
        while parent:
            if parent in paths:
                raise ValueError("请勿同时选择目录和其中的项目")
            parent = os.path.dirname(parent)

    results = []
    for path, expected in paths.items():
        try:
            details = apply_item(action, path, expected, dest, new_name)
            results.append(dict(path=path, **details))
        except (ValueError, OSError) as exc:
            results.append(dict(path=path, error=failure(exc)))
    return {"results": results}


def upload(current, leaf, stream, length):
    writable(os.path.join(current, leaf))
    temp = f".upload-{secrets.token_hex(12)}.part"
    with directory(current) as fd:
        with LOCK:
            handle = os.open(temp, os.O_WRONLY | os.O_EXCL | os.O_CREAT, 0o664, dir_fd=fd)
        try:
            with os.fdopen(handle, "wb") as out:
                while length:
                    chunk = stream.read(min(length, 1024 * 1024))
                    if not chunk:
                        raise ValueError("上传中断")
                    out.write(chunk)
                    length -= len(chunk)
            with LOCK:
                move(fd, temp, fd, leaf)
        finally:
            try:
                os.unlink(temp, dir_fd=fd)
            except FileNotFoundError:
                pass


# Resumable uploads live on the same filesystem as downloads, outside Jellyfin's media tree.
CHUNK = 16 * 1024 * 1024
EXPIRY = 7 * 86400
STAGING = Path(ROOT) / RESERVED
STAGE_INIT = threading.Lock()
TRANSFER_LOCKS = [threading.Lock() for _ in range(64)]
READERS = threading.BoundedSemaphore(6)


def staging():
    # Never run expiry cleanup on an existing user directory of the same name.
    marker = STAGING / ".managed-by-simplecloud"
    with STAGE_INIT:
        if not STAGING.exists():
            STAGING.mkdir(mode=0o700)
            marker.touch(exist_ok=False)
        info = STAGING.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid()
                or info.st_mode & 0o077 or not marker.is_file()):
            raise ValueError("上传暂存目录不可用，请检查目录名称和权限")


def transfer_lock(key):
    if not re.fullmatch("[0-9a-f]{64}", key):
        raise ValueError("上传编号无效")
    return TRANSFER_LOCKS[int(key[:2], 16) % len(TRANSFER_LOCKS)]


def clean_transfers():
    if not STAGING.exists():
        return
    staging()
    cutoff = time.time() - EXPIRY
    for path in STAGING.iterdir():
        if not re.fullmatch(r"[0-9a-f]{64}\.(json|part|tmp)", path.name):
            continue
        with transfer_lock(path.stem):
            meta = path.with_suffix(".json")
            try:
                if path.lstat().st_mtime < cutoff and (not meta.exists() or meta.lstat().st_mtime < cutoff):
                    path.unlink()
            except FileNotFoundError:
                pass


def janitor():
    while True:
        try:
            clean_transfers()
        except (OSError, ValueError) as exc:
            print(f"Upload cleanup: {exc}", flush=True)
        time.sleep(3600)


def save_meta(path, data):
    tmp = path.with_suffix(".tmp")
    tmp.unlink(missing_ok=True)
    with tmp.open("x", encoding="utf8") as out:
        json.dump(data, out)
    tmp.replace(path)


def folder_id(fd):
    info = os.fstat(fd)
    return [info.st_dev, info.st_ino]


def published(fd, leaf, meta):
    try:
        info = os.stat(leaf, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return False
    if meta.get("receipt") == [info.st_ino, info.st_size, info.st_mtime_ns]:
        return True
    raise FileExistsError(errno.EEXIST, "Destination exists")


def manifest(current, body):
    if not isinstance(body, dict):
        raise ValueError("上传信息无效")
    leaf = name(body.get("name"))
    writable(os.path.join(current, leaf))
    size, hashes = body.get("size"), body.get("hashes")
    if (type(size) is not int or size < 0 or not isinstance(hashes, list)
            or len(hashes) != (size + CHUNK - 1) // CHUNK
            or any(not isinstance(h, str) or not re.fullmatch("[0-9a-f]{64}", h) for h in hashes)):
        raise ValueError("分片清单无效")
    with directory(current) as fd:
        identity = folder_id(fd)
    return dict(directory=current, folder=identity, name=leaf, size=size, hashes=hashes)


def received_chunks(part, meta):
    if not part.exists():
        return set()
    if "received" in meta:
        return set(meta["received"])
    # V1.1.1 only appended in order. A partial trailing chunk must be sent again.
    size = part.stat().st_size
    return set(range(len(meta["hashes"]) if size == meta["size"] else size // CHUNK))


def prefix(meta, received):
    # Old clients still use the contiguous prefix. Sparse file length is not progress.
    index = 0
    while index in received:
        index += 1
    return min(index * CHUNK, meta["size"])


def write_chunk(part, record, meta, index, data):
    hashes = meta["hashes"]
    start = index * CHUNK
    if not 0 <= index < len(hashes) or len(data) != min(CHUNK, meta["size"] - start):
        raise ValueError("上传分片长度或编号无效")
    if hashlib.sha256(data).hexdigest() != hashes[index]:
        raise ValueError("分片校验失败，请重新选择原文件")
    received = received_chunks(part, meta)
    if index not in received:
        with part.open("r+b") as out:
            out.seek(start)
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        # The transfer lock covers both the positional write and the receipt update.
        received.add(index)
        meta["received"] = sorted(received)
        save_meta(record, meta)
    return {"index": index, "offset": prefix(meta, received)}


def finish_transfer(part, record, meta):
    # Re-read the staged bytes before publication, including chunks from earlier sessions.
    received = received_chunks(part, meta)
    if len(received) != len(meta["hashes"]) or part.stat().st_size != meta["size"]:
        raise ValueError("还有分片未上传，请点击重试")
    with part.open("r+b") as source:
        for index, expected in enumerate(meta["hashes"]):
            if hashlib.sha256(source.read(CHUNK)).hexdigest() != expected:
                received.remove(index)
                meta["received"] = sorted(received)
                save_meta(record, meta)
                raise ValueError("完整性校验失败，请重试以补传受影响的分片")
        info = os.fstat(source.fileno())
    # Save the receipt first so a lost final HTTP response can be retried safely.
    meta["receipt"] = [info.st_ino, info.st_size, info.st_mtime_ns]
    save_meta(record, meta)
    with LOCK, directory(meta["directory"]) as dst:
        if folder_id(dst) != meta["folder"]:
            raise ValueError("目标目录已变更")
        src = os.open(STAGING, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            move(src, part.name, dst, meta["name"])
        finally:
            os.close(src)


def transfer(current, query, stream, length):
    action = query["transfer"]
    if action not in ("start", "chunk", "finish", "cancel"):
        raise ValueError("上传操作无效")
    if length > (CHUNK if action == "chunk" else 4 * 1024 * 1024):
        raise ValueError("分片或清单过大")
    # Never hold a filesystem lock while waiting for the client's connection.
    with READERS:
        data = stream.read(length)
        if len(data) != length:
            raise ValueError("上传中断")
        if action == "start":
            initial = manifest(current, json.loads(data))
            key = hashlib.sha256(json.dumps(initial).encode()).hexdigest()
        else:
            key = query.get("id", "")
        staging()
        with transfer_lock(key):
            record = STAGING / (key + ".json")
            part = STAGING / (key + ".part")
            if action == "cancel":
                if record.exists() and json.loads(record.read_bytes())["directory"] != current:
                    raise ValueError("上传路径不匹配")
                if part.exists():
                    part.unlink()
                    record.unlink(missing_ok=True)
                return {"ok": True}
            if record.exists():
                meta = json.loads(record.read_bytes())
            elif action == "start":
                meta = initial
            else:
                raise ValueError("上传已过期，请点击重试")
            if meta["directory"] != current:
                raise ValueError("上传路径不匹配")
            with directory(current) as fd:
                if folder_id(fd) != meta["folder"]:
                    raise ValueError("目标目录已变更")
                if published(fd, meta["name"], meta):
                    return dict(id=key, offset=meta["size"], complete=True)
            if action == "start":
                received = received_chunks(part, meta)
                remaining = sum(min(CHUNK, meta["size"] - i * CHUNK)
                                for i in range(len(meta["hashes"])) if i not in received)
                if remaining > shutil.disk_usage(ROOT).free:
                    raise ValueError("磁盘可用空间不足")
                part.touch(exist_ok=True)
                initial["received"] = sorted(received)
                save_meta(record, initial)
                return dict(id=key, offset=prefix(initial, received), received=initial["received"])
            record.touch()
            if action == "chunk":
                return write_chunk(part, record, meta, int(query.get("index", "-1")), data)
            finish_transfer(part, record, meta)
            return {"complete": True}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def auth_ok(self):
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Basic "):
            return False
        try:
            user, password = base64.b64decode(auth[6:], validate=True).split(b":", 1)
            return hmac.compare_digest(user, USER.encode()) and hmac.compare_digest(password, PASS.encode())
        except ValueError:
            return False

    def reply(self, status, payload):
        data = PAGE if payload is PAGE else json.dumps(payload).encode()
        self.send_response(status)
        if status == 401:
            self.send_header("WWW-Authenticate", 'Basic realm="SimpleCloud"')
        if self.close_connection:
            self.send_header("Connection", "close")
        mime = "text/html" if payload is PAGE else "application/json"
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(data)

    def serve(self, post=False):
        if post:
            # A rejected upload may still have unread bytes.
            self.close_connection = True
        if not self.auth_ok():
            return self.reply(401, {"error": "请登录"})
        try:
            parsed = urllib.parse.urlsplit(self.path)
            current = relative(urllib.parse.unquote(parsed.path.strip("/"), errors="strict"))
            query = dict(urllib.parse.parse_qsl(parsed.query, keep_blank_values=True, errors="strict"))
            if not post:
                return self.read_path(current, query)
            if self.headers.get("X-SimpleCloud") != "1":
                return self.reply(403, {"error": "请刷新网盘页面再操作"})
            length = int(self.headers.get("Content-Length", "-1"))
            if length < 0:
                raise ValueError("缺少请求长度")
            if "transfer" in query:
                self.connection.settimeout(180)
                result = transfer(current, query, self.rfile, length)
            elif "upload" in query:
                upload(current, name(query["upload"]), self.rfile, length)
                result = {"ok": True}
            else:
                if length > 4 * 1024 * 1024:
                    raise ValueError("请求过大，请分批操作")
                body = json.loads(self.rfile.read(length))
                with LOCK:
                    result = operate(current, body)
            return self.reply(200, result)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True
        except (ValueError, OSError) as exc:
            status = 404 if isinstance(exc, FileNotFoundError) else 409 if isinstance(exc, FileExistsError) else 400
            self.reply(status, {"error": failure(exc)})

    def read_path(self, path, query):
        if query.get("api") in ("list", "folders"):
            folders = query["api"] == "folders"
            search = "" if folders else query.get("q", "").strip().casefold()
            return self.reply(200, listing(path, search, folders))
        if not path:
            return self.reply(200, PAGE)
        parent, leaf = os.path.split(path)
        with directory(parent) as fd:
            handle = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
        try:
            info = os.fstat(handle)
            if stat.S_ISDIR(info.st_mode):
                return self.reply(200, PAGE)
            if not stat.S_ISREG(info.st_mode):
                raise ValueError("无法下载此项目")
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(info.st_size))
            self.send_header("Content-Disposition", "attachment; filename*=UTF-8''" + urllib.parse.quote(leaf))
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            with os.fdopen(handle, "rb", closefd=False) as source:
                shutil.copyfileobj(source, self.wfile)
        finally:
            os.close(handle)

    def do_GET(self):
        self.serve()

    def do_POST(self):
        self.serve(post=True)


if __name__ == "__main__":
    bind = os.environ.get("CLOUD_BIND", "127.0.0.1")
    threading.Thread(target=janitor, daemon=True).start()
    print(f"SimpleCloud listening on {bind}:8080", flush=True)
    ThreadingHTTPServer((bind, 8080), Handler).serve_forever()
CLOUD_SUITE_PAYLOAD_1
    cat > "$scratch/cloud.html" <<'SIMPLECLOUD_HTML'
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>我的网盘 · SimpleCloud</title>
<style>
:root{--blue:#295be5;--ink:#16233d;--gray:#60708b;--line:#e3e8f1;--tint:#edf3ff;--red:#c63241}
*{box-sizing:border-box}
body{margin:0;background:#f6f8fc;color:var(--ink);font:14px/1.55 system-ui,"Microsoft YaHei",sans-serif}
button,input,select{font:inherit;color:inherit}
button,select,.button,input[type=search],input[type=text]{border-radius:9px;padding:0 14px;border:1px solid #d8dfec;background:white;min-height:40px}
button,select,.button,a,label,input[type=checkbox]{cursor:pointer}
a{text-decoration:none;color:inherit}
button,.button,.flex,label{display:inline-flex;align-items:center;gap:7px;justify-content:center}
button,.button{white-space:nowrap;font-weight:500}
button:hover,.button:hover{background:#f3f6fc}
button:disabled{opacity:.48;cursor:default}
:focus-visible{outline:3px solid #87acff;outline-offset:1px}
[hidden]{display:none!important}
input[type=checkbox]{width:17px;height:17px;accent-color:var(--blue);margin:0;flex:none}
svg{width:18px;height:18px;flex:none;vertical-align:middle;stroke-linecap:round;stroke-linejoin:round}
.primary,.primary:hover{background:var(--blue);border-color:var(--blue);color:white}
.primary:hover{filter:brightness(.94)}
.danger{color:var(--red)}
.destructive,.destructive:hover{background:var(--red);border-color:var(--red);color:white}
.plain,.icon{background:transparent;border-color:transparent;padding:0 6px;min-height:34px}
.icon{width:36px;color:var(--gray)}
.plain:hover,.icon:hover{background:#e5edfb;color:var(--blue)}
.muted,small{color:var(--gray);font-size:13px}
.between,.bar{display:flex;align-items:center;gap:12px}
.between{justify-content:space-between}
header{background:white;border-bottom:1px solid var(--line)}
.wrap{max-width:1220px;padding:0 32px;margin:auto}
header .wrap{min-height:78px}
.brand{display:flex;align-items:center;gap:10px;letter-spacing:-.7px;font-size:21px;font-weight:700}
.logo{display:grid;place-items:center;background:var(--blue);border-radius:12px;width:39px;height:39px;color:white}
.logo svg{width:26px;height:26px}
#disk{width:292px;font-size:13px;font-variant-numeric:tabular-nums}
.track{margin-top:6px;height:6px;background:#e8edf6;border-radius:4px;overflow:hidden}
#fill{background:var(--blue);height:100%;border-radius:4px}
main.wrap{display:grid;grid-template-columns:185px minmax(0,1fr);gap:32px;margin:34px auto 70px}
nav{align-self:start;position:sticky;top:26px}
nav a{display:flex;gap:13px;align-items:center;border-radius:9px;color:#445574;padding:12px 16px;font-size:15px;margin-bottom:5px}
nav a:hover{background:#e9eff9}
nav a.active{color:var(--blue);background:#e3ecff;font-weight:600}
nav svg{width:20px;height:20px}
nav h2{padding:0 16px;font-size:12px;color:var(--gray);font-weight:500;margin:28px 0 12px}
section{min-width:0}
h1{font-size:24px;line-height:1.45;margin:0;overflow-wrap:anywhere;letter-spacing:-.4px}
#count{font-weight:400;margin-left:12px;font-size:14px;color:var(--gray);white-space:nowrap}
#crumbs{display:flex;gap:6px;align-items:center;flex-wrap:wrap;color:var(--gray);margin:0 0 10px;overflow-wrap:anywhere}
#crumbs a:hover,.name:hover,.link{color:var(--blue)}
#crumbs svg{width:14px}
#filters{margin:20px 0 14px;gap:10px}
.search{position:relative;display:flex;flex:1;max-width:430px;align-items:center}
.search svg{position:absolute;left:12px;color:var(--gray)}
#search{width:100%;padding-left:38px}
#filters label{color:var(--gray);margin:0 auto 0 4px;white-space:nowrap}
#sort{font-size:13px;padding:0 8px}
#parallel{padding:0 6px;font-size:13px;color:#445574}
#heading .bar{flex-wrap:wrap;justify-content:flex-end}
#panel{background:white;border:1px solid var(--line);border-radius:14px;box-shadow:0 3px 8px #24467804}
#tools{position:sticky;top:0;z-index:2;background:white;min-height:56px;border-bottom:1px solid var(--line);border-radius:14px 14px 0 0;padding:7px 19px;flex-wrap:wrap;gap:6px}
#tools.selected,.selected{background:#f1f6ff}
#tools label{gap:10px}
#tools button{min-height:34px}
#selection{color:var(--blue);font-weight:500;font-size:13px}
#batch{margin-left:auto;gap:6px}
#batch .danger{border-color:#f1cbd0}
.row{display:grid;grid-template-columns:25px minmax(0,1fr) 110px 156px 96px;align-items:center;gap:8px;min-height:68px;padding:8px 19px;border-bottom:1px solid #edf0f6}
.row:last-child{border:0;border-radius:0 0 14px 14px}
.row:not(.head):hover{background:#f6f9ff}
.row.head{background:#f9fafd;font-size:13px;min-height:42px;color:var(--gray);padding-block:4px}
.row.head button{justify-self:start;padding:0;border:none;background:transparent;min-height:30px}
.row.head button.current{color:var(--blue)}
.row.head span{text-align:right;padding-right:12px}
.info{display:flex;gap:12px;align-items:center;min-width:0}
.info>div{min-width:0}
.info small{display:block;overflow-wrap:anywhere;font-size:12px}
.name{display:block;width:fit-content;max-width:100%;overflow-wrap:anywhere;font-weight:500;font-size:15px;white-space:pre-wrap}
.info a.muted{display:block;width:fit-content;max-width:100%;overflow-wrap:anywhere;font-size:12px}
.type{width:34px;height:38px;display:grid;place-items:center;flex:none;background:#edf2fc;color:#4c74dd;border-radius:9px}
.type svg{width:21px;height:21px}
.folder{background:transparent;color:#f3ad31}
.folder svg{width:33px;height:30px}
.video{color:#7755d7;background:#f1ecff}
.picture{color:#078170;background:#dcf6f0}
.actions{justify-content:flex-end;gap:2px}
#empty{padding:64px 18px;text-align:center;color:var(--gray)}
#empty svg{display:block;width:40px;height:40px;margin:0 auto 12px;color:#94a8cc}
#more{width:100%;border:0;color:var(--blue)}
#notice,#warning{border-radius:10px;padding:12px 16px;margin:12px 0;overflow-wrap:anywhere}
#notice{background:#e4f6ef;color:#106245}
#notice.error,#warning{background:#fff1e7;color:#964713}
#notice ul{max-height:170px;overflow:auto;padding-left:20px}
#transfers{position:fixed;z-index:5;right:24px;bottom:20px;background:white;width:min(432px,96vw);max-height:78dvh;display:flex;flex-direction:column;box-shadow:0 12px 44px #1b32602b;border:1px solid #d8e1f1;border-radius:17px;overflow:hidden}
#transfers button{font-size:13px}
body:has(#transfers:not([hidden])) main{padding-bottom:134px}
#transferTop{padding:10px 16px 0}
#transferTop strong{font-size:16px}
#transferSummary{padding:4px 16px 12px;line-height:1.8;overflow-wrap:anywhere}
#transferSummary .muted{font-variant-numeric:tabular-nums}
#transferProgress,.job progress{display:block;width:100%;height:6px;border:none;border-radius:8px;overflow:hidden;background:#e7edfa;accent-color:var(--blue);margin:6px 0}
progress::-webkit-progress-bar{background:#e7edfa}
progress::-webkit-progress-value{background:var(--blue);border-radius:8px}
#transferActions{padding:7px 12px;gap:2px;background:#f6f8fe;border-block:1px solid var(--line)}
#transferActions button{color:var(--blue)}
#jobList{overflow-y:auto;overscroll-behavior:contain;min-height:0}
.job{padding:13px 16px;border-bottom:1px solid var(--line)}
.job .between{gap:5px}
.job .bar{gap:0;flex:none}
.job strong{font-size:14px;font-weight:550;overflow-wrap:anywhere}
.job small{font-size:12px;overflow-wrap:anywhere}
.job .status{display:block;color:var(--blue);font-size:13px;overflow-wrap:anywhere}
.job[data-state=failed] .status{color:var(--red)}
.job[data-state=done] .status{color:#057759}
.job[data-state=paused] .status{color:#936010}
#transfers.folded{max-width:340px}
#transfers.folded #jobList,#transfers.folded #transferActions,#transfers.folded #transferTip{display:none}
#transferTip{padding:10px 16px;color:var(--gray);font-size:12px;background:#fafbff}
#dropZone{position:fixed;inset:12px;z-index:10;display:grid;place-content:center;background:#f5f8fff5;color:var(--blue);border:2px dashed var(--blue);border-radius:20px;pointer-events:none;font-size:19px;text-align:center;overflow-wrap:anywhere}
#dropZone svg{width:42px;height:42px;margin:0 auto 12px}
@media(max-width:540px){
  #transfers{right:8px;bottom:max(8px,env(safe-area-inset-bottom));width:calc(100vw - 16px);max-height:74dvh}
  #transferTop{padding:8px 12px 0}
  #transferSummary{padding:0 12px 9px}
  #transferActions{padding:4px 6px}
  #transferActions button{padding:0 5px}
  .job{padding:8px 12px}
}
dialog{width:min(440px,92vw);border:none;border-radius:18px;padding:24px;color:inherit;box-shadow:0 24px 90px #12264840;max-height:90dvh}
dialog::backdrop{background:#17284160}
dialog h2{font-size:19px;margin:0 0 12px;overflow-wrap:anywhere}
dialog p{margin:8px 0 14px;overflow-wrap:anywhere}
dialog footer{justify-content:flex-end;margin-top:22px}
dialog input[type=text]{width:100%}
dialog label{justify-content:flex-start}
#dialogError{margin-top:10px;overflow-wrap:anywhere}
#picker{max-height:40vh;overflow:auto;border:1px solid var(--line);border-radius:10px;margin-top:12px}
#picker button,#menu button,#menu a{width:100%;justify-content:flex-start;gap:12px;border:0;height:auto;min-height:44px;white-space:normal;text-align:left;overflow-wrap:anywhere}
#picker button{border-radius:0;padding:7px 12px}
#picker .folder{height:28px}
#picker .folder svg{width:25px}
#picker p{padding:4px 12px}
#dest{overflow-wrap:anywhere}
#menu{display:grid;gap:4px}
#menu button{padding:0 14px}
.info .mobile{display:none}
@media(max-width:980px){
  main.wrap{display:block;margin-top:16px}
  nav{position:static;display:flex;gap:4px;margin-bottom:18px;flex-wrap:wrap}
  nav a{padding:8px 11px;gap:6px;font-size:14px;margin:0}
  nav h2{display:none}
  .wrap{padding:0 20px}
}
@media(max-width:740px){
  body{font-size:14px}
  .wrap{padding:0 12px}
  header .wrap{min-height:64px;gap:10px}
  .brand{font-size:17px;gap:6px}
  .logo{width:32px;height:32px;border-radius:10px}
  .logo svg{width:22px}
  #disk{max-width:48%;width:180px;font-size:12px}
  #disk small{font-size:11px}
  nav{justify-content:space-between;gap:2px}
  nav a{flex-direction:column;font-size:12px;flex:1;padding:7px 2px;gap:3px;white-space:nowrap}
  h1{font-size:19px}
  #count{font-size:12px;margin-left:6px}
  #heading{flex-wrap:wrap;gap:10px}
  #heading .bar{gap:6px;margin-left:auto}
  #parallel{font-size:12px;padding:0 3px}
  #heading button{padding:0 7px;font-size:13px}
  button,.button{padding:0 10px;gap:4px}
  #filters{flex-wrap:wrap;margin:14px 0 10px;gap:6px}
  .search{flex:1 0 100%;max-width:none}
  #filters label{font-size:13px}
  #sort{max-width:46%;font-size:13px;padding:0 4px;min-height:36px}
  .row.head,.desktop{display:none}
  .info .mobile{display:block}
  .row{grid-template-columns:22px minmax(0,1fr) 37px;gap:6px;min-height:70px;padding:10px 10px 10px 13px}
  .info{gap:9px}
  .name{font-size:14px}
  .info small{font-size:11px}
  .type{width:30px;height:34px}
  .folder svg{width:29px}
  #tools{padding:6px 10px 6px 13px;gap:3px;font-size:13px;min-height:48px}
  #tools .plain{padding:0 6px}
  #selection{margin-left:auto;font-size:12px}
  #batch{width:100%;padding:3px 0}
  #batch button{flex:1;min-height:38px}
  input[type=checkbox]{width:19px;height:19px}
  .actions .icon{min-height:42px}
  .icon{padding:0 6px}
  dialog{padding:20px}
}
</style>
</head>
<body>
<header>
  <div class="wrap between">
    <a class="brand" href="/"><span class="logo" data-icon="cloud"></span>SimpleCloud</a>
    <div id="disk">
      <div class="between"><span id="used">存储空间</span><small id="percent"></small></div>
      <div class="track"><div id="fill"></div></div>
      <small id="free"></small>
    </div>
  </div>
</header>
<main class="wrap">
  <nav aria-label="快捷目录">
    <a href="/" data-icon="grid">全部文件</a>
    <h2>快捷访问</h2>
    <a href="/media" data-icon="video">视频</a>
    <a href="/files" data-icon="file">文件</a>
    <a href="/photos" data-icon="picture">照片</a>
    <a href="/backup" data-icon="backup">备份</a>
  </nav>
  <section>
    <div id="crumbs" hidden></div>
    <div id="heading" class="between">
      <h1><span id="title">全部文件</span><span id="count"></span></h1>
      <div class="bar">
        <button id="mkdir" data-icon="newFolder">新建文件夹</button>
        <select id="parallel" title="同时上传的分片数，切换后对后续分片生效" aria-label="上传并发数">
          <option value="0">自动并发</option>
          <option value="1">单路上传</option><option value="2">2 路并发</option>
          <option value="3">3 路并发</option><option value="4">4 路并发</option>
          <option value="5">5 路并发</option><option value="6">6 路并发</option>
        </select>
        <button id="upload" class="primary" data-icon="upload">上传文件</button>
        <input type="file" multiple id="files" hidden>
      </div>
    </div>
    <div id="filters" class="bar">
      <div class="search" data-icon="search"><input type="search" id="search" placeholder="搜索当前目录" aria-label="搜索文件和文件夹"></div>
      <label><input type="checkbox" id="recursive">含子目录</label>
      <select id="sort" aria-label="排序方式">
        <option value="name+">名称 · 升序</option><option value="name-">名称 · 降序</option>
        <option value="size-">大小 · 从大到小</option><option value="size+">大小 · 从小到大</option>
        <option value="modified-">修改时间 · 最新</option><option value="modified+">修改时间 · 最早</option>
      </select>
      <button id="refresh" class="icon" data-icon="refresh" aria-label="刷新列表" title="刷新列表"></button>
    </div>
    <div id="notice" role="status" hidden></div>
    <div id="warning" hidden></div>
    <div id="panel">
      <div class="bar" id="tools">
        <label><input type="checkbox" id="all">全选</label>
        <button class="plain link" id="invert">反选</button>
        <span id="selection" aria-live="polite"></span>
        <div id="batch" class="bar" hidden>
          <button id="cancelSelection" class="plain">取消选择</button>
          <button id="move" data-icon="move">移动</button>
          <button id="delete" data-icon="trash" class="danger">删除</button>
        </div>
      </div>
      <div class="row head">
        <i></i><button data-sort="name">名称</button><button data-sort="size">大小</button>
        <button data-sort="modified">修改时间</button><span>操作</span>
      </div>
      <div id="list"></div>
      <div id="empty" role="status">加载中…</div>
      <button id="more" hidden>显示更多</button>
    </div>
  </section>
</main>
<div id="dropZone" hidden data-icon="upload">松开文件，上传到当前目录</div>
<aside id="transfers" aria-label="上传任务" hidden>
  <div id="transferTop" class="between">
    <div class="bar"><strong>上传任务</strong><span id="jobCount" class="muted"></span></div>
    <button id="fold" class="plain" aria-expanded="true">收起</button>
  </div>
  <div id="transferSummary">
    <div class="between"><span id="amount"></span><strong id="ratio" class="link"></strong></div>
    <progress id="transferProgress" value="0" max="100" aria-label="总进度"></progress>
    <div class="between muted"><span id="rate"></span><span id="eta"></span></div>
  </div>
  <div id="transferActions" class="between">
    <button id="pauseAll" class="plain">全部暂停</button>
    <button id="resumeAll" class="plain">全部继续</button>
    <button id="clearDone" class="plain">清除已完成</button>
  </div>
  <div id="jobList"></div>
  <div id="transferTip">刷新后，在原目录重新选择相同文件即可续传。未完成的分片保留 7 天。</div>
</aside>
<dialog id="dialog" aria-labelledby="dialogTitle">
  <form id="operation">
    <div class="between"><h2 id="dialogTitle"></h2><button type="button" class="icon" id="close" data-icon="close" aria-label="关闭"></button></div>
    <div id="content"></div>
    <div id="dialogError" class="danger" role="alert"></div>
    <footer class="bar">
      <button id="cancel" type="button">取消</button>
      <button id="confirm" class="primary">确定</button>
    </footer>
  </form>
</dialog>
<script>
'use strict';
const $ = selector => document.querySelector(selector);
const icons = {
  cloud:'M6 18a4.6 4.6 0 0 1-.6-9.2A7 7 0 0 1 19 10a4 4 0 0 1 0 8H6Z M8 14l3-3 2 2 3-3',
  grid:'M3 3h7v7H3z M14 3h7v7h-7z M3 14h7v7H3z M14 14h7v7h-7z',
  file:'M5 3h9l5 5v13H5z M13 3v6h6 M9 13h6 M9 17h4',
  video:'M4 4h16q2 0 2 2v12q0 2-2 2H4q-2 0-2-2V6q0-2 2-2Z M10 9l5 3-5 3Z',
  picture:'M3 4h18v16H3Z M3 17l5-5 4 4 3-3 6 6 M15 9a1 1 0 1 0 0-.01',
  backup:'M3 4h18v5H3z M5 9v11h14V9 M10 13h4',
  newFolder:'M2 6q0-2 2-2h5l2 3h9q2 0 2 2v9q0 2-2 2H4q-2 0-2-2Z M9 13h6 M12 10v6',
  upload:'M12 16V3 M7 8l5-5 5 5 M4 15v5h16v-5',
  download:'M12 3v12 M7 10l5 5 5-5 M4 16v4h16v-4',
  search:'M17 10a7 7 0 1 1-14 0 7 7 0 0 1 14 0 M15 15l6 6',
  refresh:'M20 5v6h-6 M20 11a8 8 0 1 0-2 7',
  move:'M2 6q0-2 2-2h5l2 3h9q2 0 2 2v9q0 2-2 2H4q-2 0-2-2Z M8 13h8 M13 10l3 3-3 3',
  trash:'M3 6h18 M6 6l1 15h10l1-15 M9 6V3h6v3 M10 10v7 M14 10v7',
  more:'M5 12h.2 M12 12h.2 M19 12h.2',
  edit:'M4 16 17 3l4 4L8 20H4Z M14 6l4 4',
  next:'M9 6l6 6-6 6', back:'M19 12H5 M11 6l-6 6 6 6',close:'M6 6l12 12 M18 6 6 18'
};
function icon(key) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg','svg');
  svg.setAttribute('viewBox','0 0 24 24');
  svg.setAttribute('aria-hidden','true');
  svg.setAttribute('fill','none');
  svg.setAttribute('stroke','currentColor');
  svg.setAttribute('stroke-width',key === 'more' ? 3.8 : 1.8);
  if (key === 'folder') {
    svg.innerHTML = '<path fill="#eaa32c" stroke="none" d="M1 6Q1 4 3 4h6l2 2h10q2 0 2 2v10H1Z"/><rect x="1" y="8" width="22" height="12" rx="2" fill="#ffca55" stroke="none"/>';
  } else svg.innerHTML = '<path d="' + icons[key] + '"/>';
  return svg;
}
document.querySelectorAll('[data-icon]').forEach(el => el.prepend(icon(el.dataset.icon)));
function element(tag, text = '', style = '') {
  const node = document.createElement(tag);
  node.textContent = text;
  node.className = style;
  return node;
}
function button(text, key, click, style = '') {
  const node = element('button', text, style);
  node.type = 'button';
  node.onclick = click;
  if (key) node.prepend(icon(key));
  return node;
}
function link(path, text, style = '') {
  const node = element('a', text, style);
  node.href = url(path);
  return node;
}
const url = path => '/' + path.split('/').map(encodeURIComponent).join('/');
const base = path => path.split('/').pop();
const parent = path => path.split('/').slice(0,-1).join('/');
const here = () => decodeURIComponent(location.pathname).replace(/^\/+|\/+$/g,'');
let current = here();
const titles = {media:'视频', files:'文件', photos:'照片', backup:'备份'};
function bytes(n) {
  const i = Math.max(0, Math.min(5, Math.floor(Math.log(n || 1) / Math.log(1024))));
  return +(n / 1024 ** i).toFixed(i ? 2 : 0) + ' ' + ['B','KB','MB','GB','TB','PB'][i];
}
function init() {
  document.querySelectorAll('nav a').forEach(a => {
    a.classList.toggle('active',a.pathname === url(current.split('/')[0]));
  });
  $('#title').textContent = '全部文件';
  document.title = '我的网盘 · SimpleCloud';
  $('#crumbs').replaceChildren();
  $('#crumbs').hidden = true;
  if (current) {
    const crumbs = $('#crumbs');
    crumbs.hidden = false;
    crumbs.append(link('', '全部文件'), icon('next'));
    const parts = current.split('/');
    parts.slice(0,-1).forEach((part,i) => crumbs.append(link(parts.slice(0,i+1).join('/'),part), icon('next')));
    $('#title').textContent = Object.hasOwn(titles,current) ? titles[current] + ' · ' + current : base(current);
    document.title = base(current) + ' · SimpleCloud';
  }
  try { $('#sort').value = localStorage.getItem('cloud-sort') || 'name+'; } catch {}
  if (!$('#sort').value) $('#sort').value = 'name+';
}
async function request(path, body) {
  const options = body ? {method:'POST', headers:{'X-SimpleCloud':'1','Content-Type':'application/json'}, body:JSON.stringify(body)} : {};
  const response = await fetch(path, options);
  const result = await response.json().catch(() => ({}));
  if (!response.ok || result.error) throw new Error(result.error || '请求失败，请刷新重试 (HTTP ' + response.status + ')');
  return result;
}
function notice(message, errors = []) {
  const area = $('#notice');
  area.hidden = false;
  area.classList.toggle('error', errors.length > 0);
  const title = element('div','','between');
  const close = button('', 'close', () => area.hidden = true, 'icon');
  close.setAttribute('aria-label','关闭提示');
  title.append(element('span',message), close);
  area.replaceChildren(title);
  if (errors.length) {
    const list = element('ul');
    errors.forEach(error => list.append(element('li',error)));
    area.append(list);
  }
  area.scrollIntoView({block:'nearest'});
}

let items = [], visible = [], selectable = [], pageSize = 100, limit = 1000, serial = 0, timer;
const selected = new Set();
const collator = new Intl.Collator('zh-CN', {numeric:true, sensitivity:'base'});
function updateTools() {
  const count = selected.size;
  $('#tools').classList.toggle('selected', !!count);
  $('#batch').hidden = !count;
  $('#all').disabled = $('#invert').disabled = !selectable.length;
  $('#all').checked = !!count && count === selectable.length;
  $('#all').indeterminate = !!count && count !== selectable.length;
  const chosen = selectable.filter(i => selected.has(i.path));
  const size = chosen.reduce((sum,i) => sum + i.size,0);
  $('#selection').textContent = count ? '已选 ' + count + ' 项' + (chosen.some(i => i.folder) ? '' : ' · ' + bytes(size)) : '';
  document.querySelectorAll('#list input').forEach(input => {
    input.checked = selected.has(input.value);
    input.closest('.row').classList.toggle('selected', input.checked);
  });
}
function excludeAncestors(path) {
  for (let dir = parent(path); dir; dir = parent(dir)) selected.delete(dir);
}
function toggle(item) {
  const add = !selected.has(item.path);
  if (!add) excludeAncestors(item.path);
  for (const entry of selectable) {
    if (entry === item || (item.folder && entry.path.startsWith(item.path + '/'))) {
      if (add) selected.add(entry.path);
      else selected.delete(entry.path);
    }
  }
}
$('#all').onchange = () => {
  selected.clear();
  if ($('#all').checked) selectable.forEach(i => selected.add(i.path));
  updateTools();
};
$('#invert').onclick = () => {
  const previous = new Set(selected);
  selected.clear();
  selectable.forEach(i => { if (!previous.has(i.path)) selected.add(i.path); });
  previous.forEach(excludeAncestors);
  updateTools();
};
$('#cancelSelection').onclick = () => { selected.clear(); updateTools(); };
function fileType(item) {
  if (item.folder) return 'folder';
  if (/\.(mp4|avi|mkv|mov|webm|flv|ts|m4v)$/i.test(item.path)) return 'video';
  if (/\.(jpe?g|png|webp|gif|heic)$/i.test(item.path)) return 'picture';
  return 'file';
}
function download(item, compact) {
  const node = link(item.path,compact ? '' : '下载',compact ? 'icon desktop' : 'button');
  node.download = base(item.path);
  node.title = '下载';
  node.setAttribute('aria-label','下载 ' + node.download);
  node.prepend(icon('download'));
  return node;
}
function row(item) {
  const name = base(item.path), type = fileType(item);
  const line = element('div','','row');
  const check = element('input');
  check.type = 'checkbox';
  check.value = item.path;
  check.disabled = item.locked;
  check.setAttribute('aria-label','选择 ' + item.path);
  check.onchange = () => { toggle(item); updateTools(); };
  const info = element('div','','info');
  const badge = element('span','','type ' + type);
  badge.append(icon(type));
  const detail = element('div');
  const size = item.folder ? '—' : bytes(item.size);
  const date = new Date(item.modified*1000);
  const time = date.toLocaleDateString('sv-SE') + ' ' + date.toTimeString().slice(0,5);
  const partial = item.path.toLowerCase().endsWith('.part');
  const title = partial ? element('span',name,'name') : link(item.path,name,'name');
  if (!item.folder && !partial) title.download = name;
  detail.append(title);
  if (parent(item.path) !== current) detail.append(link(parent(item.path),'/' + parent(item.path),'muted link'));
  if (item.locked) detail.append(element('small', partial ? '未完成上传' : '基础目录'));
  detail.append(element('small',(item.folder ? '' : size + ' · ') + time,'mobile'));
  info.append(badge, detail);
  const actions = element('div','','bar actions');
  if (!item.folder && !item.locked) actions.append(download(item,true));
  if (!item.locked) {
    const menu = button('', 'more', () => showMenu(item), 'icon');
    menu.title = '更多操作';
    menu.setAttribute('aria-label', '更多操作 ' + name);
    actions.append(menu);
  }
  line.append(check,info,element('span',size,'desktop muted'),element('span',time,'desktop muted'),actions);
  return line;
}
function render() {
  const sort = $('#sort').value;
  const key = sort.slice(0,-1), direction = sort.endsWith('+') ? 1 : -1;
  const q = $('#search').value.trim().toLocaleLowerCase();
  visible = items.filter(i => $('#recursive').checked || base(i.path).toLocaleLowerCase().includes(q));
  visible.sort((a,b) => {
    const byName = collator.compare(base(a.path),base(b.path));
    const delta = key === 'name' ? byName : a[key] - b[key];
    return Number(b.folder) - Number(a.folder) || direction * delta || byName;
  });
  document.querySelectorAll('[data-sort]').forEach(btn => {
    const active = btn.dataset.sort === key;
    btn.textContent = {name:'名称',size:'大小',modified:'修改时间'}[btn.dataset.sort] + (active ? direction === 1 ? ' ↑' : ' ↓' : '');
    btn.classList.toggle('current',active);
  });
  selectable = visible.filter(i => !i.locked);
  $('#count').textContent = visible.length + ' 项';
  $('#list').replaceChildren(...visible.slice(0,pageSize).map(row));
  $('#more').hidden = visible.length <= pageSize;
  $('#more').textContent = '显示更多（还有 ' + (visible.length - pageSize) + ' 项）';
  $('#empty').hidden = !!visible.length;
  $('#empty').replaceChildren(icon(q ? 'search' : 'folder'),q ? '未找到匹配的项目' : '此目录为空，可以上传文件或新建文件夹');
  updateTools();
}
$('#more').onclick = () => { pageSize += 100; render(); };
$('#sort').onchange = () => {
  try { localStorage.setItem('cloud-sort',$('#sort').value); } catch {}
  render();
};
document.querySelectorAll('[data-sort]').forEach(btn => btn.onclick = () => {
  const key = btn.dataset.sort, sort = $('#sort');
  const descending = sort.value.startsWith(key) ? sort.value.endsWith('+') : key !== 'name';
  sort.value = key + (descending ? '-' : '+');
  sort.onchange();
});
function clearList() {
  clearTimeout(timer);
  serial++;
  selected.clear();
  items = [];
  pageSize = 100;
  render();
  $('#warning').hidden = true;
  $('#empty').textContent = '加载中…';
}
async function refresh() {
  clearList();
  const id = serial;
  const q = $('#recursive').checked ? $('#search').value.trim() : '';
  try {
    const data = await request(url(current) + '?api=list&q=' + encodeURIComponent(q));
    if (id !== serial) return;
    const pct = Math.round(data.used / data.total * 100);
    $('#used').textContent = '已用 ' + bytes(data.used);
    $('#percent').textContent = pct + '%';
    $('#fill').style.width = pct + '%';
    $('#fill').style.background = pct >= 90 ? 'var(--red)' : '';
    $('#free').textContent = '可用 ' + bytes(data.free) + ' / ' + bytes(data.total);
    let warning = data.truncated ? '仅显示前 ' + data.limit + ' 条，请细化关键词。' : '';
    if (data.skipped) warning += '已跳过 ' + data.skipped + ' 个不可读取或层级过深的项目。';
    $('#warning').textContent = warning;
    $('#warning').hidden = !warning;
    items = data.items;
    limit = data.limit;
    render();
  } catch (error) {
    if (id === serial) $('#empty').textContent = '读取失败，' + error.message;
  }
}
$('#refresh').onclick = refresh;
$('#recursive').onchange = () => {
  $('#search').placeholder = $('#recursive').checked ? '搜索当前目录及子目录' : '搜索当前目录';
  refresh();
};
$('#search').oninput = () => {
  selected.clear();
  pageSize = 100;
  if ($('#recursive').checked) {
    clearList();
    timer = setTimeout(refresh,300);
  } else render();
};
window.addEventListener('pageshow', e => { if (e.persisted) refresh(); });

const dialog = $('#dialog'), content = $('#content'), confirmBtn = $('#confirm');
let busy = false, modalId = 0;
function openDialog(title, submitText, submit) {
  modalId++;
  $('#dialogTitle').textContent = title;
  content.replaceChildren();
  $('#dialogError').textContent = '';
  $('footer').hidden = !submit;
  confirmBtn.textContent = submitText || '';
  confirmBtn.className = 'primary';
  confirmBtn.disabled = false;
  $('#operation').onsubmit = async event => {
    event.preventDefault();
    if (busy || !submit || confirmBtn.disabled) return;
    busy = confirmBtn.disabled = true;
    $('#dialogError').textContent = '';
    try {
      await submit();
    } catch (error) {
      $('#dialogError').textContent = error.message;
    } finally {
      busy = confirmBtn.disabled = false;
    }
  };
  if (!dialog.open) dialog.showModal();
}
dialog.oncancel = event => { if (busy) event.preventDefault(); };
$('#close').onclick = $('#cancel').onclick = () => { if (!busy) dialog.close(); };
function showMenu(item) {
  openDialog(base(item.path));
  const menu = element('div');
  menu.id = 'menu';
  if (!item.folder) menu.append(download(item,false));
  menu.append(button('重命名','edit',() => edit(item)), button('移动到…','move',() => chooseDestination([item])),
              button('删除','trash',() => remove([item]),'danger'));
  content.append(menu);
}
function payload(items) {
  return items.map(({path,version}) => ({path,version}));
}
async function execute(body, skipped = []) {
  const {results} = await request(url(current),body);
  results.push(...skipped);
  dialog.close();
  const errors = results.filter(i => i.error).map(i => i.path + ' · ' + i.error);
  const done = results.length - errors.length;
  const action = {delete:'删除',move:'移动',rename:'重命名',mkdir:'新建文件夹'}[body.action];
  await refresh();
  notice(body.action === 'mkdir' ? '已新建文件夹 ' + body.name :
    action + '成功 ' + done + ' 项' + (errors.length ? '，失败 ' + errors.length + ' 项，请核对剩余文件' : ''), errors);
}
function edit(item) {
  const input = element('input');
  input.type = 'text';
  input.required = true;
  input.placeholder = item ? '完整名称，含文件后缀' : '文件夹名称';
  input.setAttribute('aria-label',input.placeholder);
  input.value = item ? base(item.path) : '';
  openDialog(item ? '重命名' : '新建文件夹',item ? '保存' : '新建', () => {
    if (!input.value.trim()) throw new Error('名称不能为空');
    return execute({action:item ? 'rename' : 'mkdir',name:input.value,items:item && payload([item])});
  });
  content.append(input);
  input.select();
}
$('#mkdir').onclick = () => edit();
function chooseDestination(items) {
  let dest, ticket = 0;
  openDialog('将 ' + items.length + ' 项移动到', '移动到这里', () => execute({action:'move',items:payload(items),dest}));
  const location = element('div','','muted'), picker = element('div');
  location.id = 'dest';
  picker.id = 'picker';
  content.append(location,picker,element('p','同名项目会跳过，不会覆盖。','muted'));
  const id = modalId;
  async function browse(path) {
    const token = ++ticket;
    confirmBtn.disabled = true;
    $('#dialogError').textContent = '';
    location.textContent = '目标目录  /' + path;
    picker.replaceChildren();
    if (path) picker.append(button('返回上级','back',() => browse(parent(path)),'link'));
    try {
      const data = await request(url(path) + '?api=folders');
      if (token !== ticket || id !== modalId) return;
      dest = path;
      confirmBtn.disabled = items.every(i => parent(i.path) === dest);
      data.items.sort((a,b) => collator.compare(a.path,b.path));
      for (const dir of data.items) {
        const option = button(base(dir.path),null,() => browse(dir.path));
        const badge = element('span','','type folder');
        badge.append(icon('folder'));
        option.prepend(badge);
        option.disabled = items.some(i => dir.path === i.path);
        picker.append(option);
      }
      if (!data.items.length) picker.append(element('p','没有子目录','muted'));
    } catch (error) {
      if (token === ticket && id === modalId) $('#dialogError').textContent = error.message;
    }
  }
  browse(current);
}
async function remove(items) {
  const folders = items.filter(i => i.folder).length;
  const body = payload(items);
  const ready = [], skipped = [];
  openDialog('永久删除 ' + items.length + ' 项？','永久删除',() => execute({action:'delete',items:ready}, skipped));
  const id = modalId;
  confirmBtn.className = 'destructive';
  confirmBtn.disabled = true;
  const summary = element('p', '正在核对文件大小…','muted');
  content.append(element('p',items.slice(0,3).map(i => i.path).join('、') + (items.length > 3 ? ' 等' : '')),summary);
  const consent = element('input');
  consent.type = 'checkbox';
  if (folders) {
    const label = element('label');
    label.append(consent,'我确认删除选中的文件夹及其中全部内容，包括未匹配搜索的文件');
    content.append(label);
  }
  try {
    const {results} = await request(url(current),{action:'preview',items:body});
    if (id !== modalId) return;
    let total = 0;
    for (const [index,result] of results.entries()) {
      if (result.error) skipped.push(result);
      else {
        ready.push({...body[index],snapshot:result.snapshot});
        total += result.size;
      }
    }
    summary.textContent = '可删除 ' + ready.length + ' 项，合计 ' + bytes(total) + '。删除后无法恢复。';
    if (skipped.length) {
      content.append(element('p',skipped.length + ' 项将跳过','danger'));
      skipped.forEach(i => content.append(element('div',i.path + ' · ' + i.error,'muted')));
      if (!ready.length) return;
      confirmBtn.textContent = '仅删除可处理的 ' + ready.length + ' 项';
    }
    confirmBtn.disabled = !!folders && !consent.checked;
    consent.onchange = () => { confirmBtn.disabled = !consent.checked; };
  } catch (error) {
    if (id === modalId) $('#dialogError').textContent = error.message;
  }
}
function batch(run) {
  const chosen = selectable.filter(i => selected.has(i.path));
  if (chosen.length > limit) return notice('请分批操作',['每次最多选择 ' + limit + ' 项']);
  const roots = chosen.filter(i => {
    for (let path = parent(i.path); path; path = parent(path)) {
      if (selected.has(path)) return false;
    }
    return true;
  });
  if (roots.length) run(roots);
}
$('#move').onclick = () => batch(chooseDestination);
$('#delete').onclick = () => batch(remove);

// Directory navigation stays in this document. Each transfer keeps its original destination.
function navigate() {
  current = here();
  $('#search').value = '';
  $('#recursive').checked = false;
  $('#search').placeholder = '搜索当前目录';
  $('#notice').hidden = true;
  init();
  refresh();
  window.scrollTo(0,0);
}
document.addEventListener('click', event => {
  const a = event.target.closest('a[href]:not([download])');
  if (!a || a.origin !== location.origin || event.button || event.defaultPrevented ||
      event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
  event.preventDefault();
  history.pushState({},'',a.href);
  navigate();
});
window.addEventListener('popstate',navigate);

const CHUNK = 16 * 1024 * 1024;
const queue = [];
const panel = $('#transfers');
const parallel = $('#parallel');
const AUTO_LIMIT = 6;
try { parallel.value = localStorage.getItem('cloud-parallel') || '0'; } catch {}
if (!parallel.value) parallel.value = '0';
parallel.onchange = () => {
  try { localStorage.setItem('cloud-parallel',parallel.value); } catch {}
};
function capacity(job) {
  if (Number(parallel.value)) return Number(parallel.value);
  const net = navigator.connection;
  if (net?.saveData || ['slow-2g','2g'].includes(net?.effectiveType)) return 1;
  return job.auto;
}
function interrupt(job) {
  for (const abort of [...job.aborters]) abort();
}
let active = null;
const running = job => job.state === 'active';
const pausable = job => running(job) || job.state === 'waiting';
const resumable = job => job.state === 'paused' || job.state === 'failed';
function percent(n,total,done) {
  return done ? 100 : total ? Math.min(99,Math.floor(n * 100 / total)) : 0;
}
function duration(seconds) {
  const n = Math.ceil(seconds);
  if (n < 60) return n + ' 秒';
  if (n < 3600) return Math.floor(n/60) + ' 分 ' + n%60 + ' 秒';
  return Math.floor(n/3600) + ' 小时 ' + Math.floor(n/60)%60 + ' 分';
}
function drawSummary() {
  panel.hidden = !queue.length;
  if (!queue.length) return;
  const total = queue.reduce((n,j) => n + j.file.size,0);
  const sent = queue.reduce((n,j) => n + j.sent,0);
  const completed = queue.filter(j => j.state === 'done').length;
  const finished = completed === queue.length;
  const pct = percent(sent,total,finished);
  $('#jobCount').textContent = completed + ' / ' + queue.length;
  $('#amount').textContent = bytes(sent) + ' / ' + bytes(total);
  $('#transferProgress').value = pct;
  $('#ratio').textContent = pct + '%';
  const speed = active && running(active) && active.speed;
  $('#rate').textContent = speed ? '↑ ' + bytes(speed) + '/s' :
    finished ? '全部上传完成' : active?.detail || (queue.some(j => j.state === 'failed') ? '有任务需要重试' : '已暂停');
  $('#eta').textContent = speed && sent < total && !queue.some(resumable) ?
    '预计剩余 ' + duration((total-sent)/speed) : '';
  $('#pauseAll').disabled = !queue.some(pausable);
  $('#resumeAll').disabled = !queue.some(resumable);
  $('#clearDone').disabled = !completed;
}
function draw(job) {
  const done = job.state === 'done';
  const pct = percent(job.sent,job.file.size,done);
  job.row.dataset.state = job.state;
  job.bar.value = pct;
  job.status.textContent = job.detail;
  job.info.textContent = bytes(job.sent) + ' / ' + bytes(job.file.size) + ' · ' + pct + '%';
  job.toggle.hidden = !pausable(job) && !resumable(job);
  job.toggle.textContent = job.state === 'failed' ? '重试' : resumable(job) ? '继续' : '暂停';
  job.cancel.hidden = done || job.state === 'finishing' || job.state === 'canceling';
  drawSummary();
}
function change(job,state,detail) {
  job.state = state;
  job.detail = detail;
  job.speed = 0;
  draw(job);
}
function stop(job) {
  if (!pausable(job)) return;
  job.sent = job.offset;
  change(job,'paused','已暂停 · 已保留完整分片');
  interrupt(job);
}
function resume(job) {
  if (!resumable(job)) return;
  change(job,'waiting','等待上传');
  pump();
}
function discard(job) {
  queue.splice(queue.indexOf(job),1);
  job.row.remove();
  drawSummary();
}
async function cancel(job) {
  if (!confirm('取消上传“' + job.file.name + '”并清除已上传的分片？')) return;
  change(job,'canceling','正在取消…');
  interrupt(job);
  try {
    if (job.id) await send(job,'cancel',null);
    discard(job);
  } catch {
    change(job,'failed','取消未确认，请联网后重新取消');
  }
}
function fold(value) {
  panel.classList.toggle('folded',value);
  $('#fold').textContent = value ? '展开' : '收起';
  $('#fold').setAttribute('aria-expanded',String(!value));
}
$('#fold').onclick = () => fold(!panel.classList.contains('folded'));
$('#pauseAll').onclick = () => queue.forEach(stop);
$('#resumeAll').onclick = () => queue.forEach(resume);
$('#clearDone').onclick = () => queue.filter(j => j.state === 'done').forEach(discard);

function addFiles(files) {
  if (!files.length) return;
  if (!window.crypto?.subtle) return notice('浏览器无法校验文件',['请用 HTTPS 打开网盘，或使用支持 Web Crypto 的浏览器。']);
  fold(false);
  for (const file of files) {
    const job = {file,dir:current,sent:0,offset:0,hashes:[],row:element('div','','job'),
                 aborters:new Set(),loaded:new Map(),auto:AUTO_LIMIT,stable:0};
    job.toggle = button('暂停',null,() => resumable(job) ? resume(job) : stop(job),'plain link');
    job.cancel = button('取消',null,() => cancel(job),'plain danger');
    const controls = element('div','','bar');
    controls.append(job.toggle,job.cancel);
    const heading = element('div','','between');
    heading.append(element('strong',file.name),controls);
    job.info = element('small');
    job.bar = element('progress');
    job.bar.max = 100;
    job.bar.setAttribute('aria-label',file.name);
    job.status = element('span','','status');
    job.row.append(heading,element('small','/' + current),job.bar,job.info,job.status);
    $('#jobList').append(job.row);
    queue.push(job);
    change(job,'waiting','等待上传');
  }
  pump();
}
$('#upload').onclick = () => $('#files').click();
$('#files').onchange = event => {
  addFiles(Array.from(event.target.files));
  event.target.value = '';
};
window.addEventListener('dragover',event => {
  if (!event.dataTransfer.types.includes('Files')) return;
  event.preventDefault();
  if (!dialog.open) $('#dropZone').hidden = false;
});
window.addEventListener('dragleave',event => {
  if (!event.relatedTarget) $('#dropZone').hidden = true;
});
window.addEventListener('drop',event => {
  event.preventDefault();
  $('#dropZone').hidden = true;
  if (dialog.open) return;
  if (Array.from(event.dataTransfer.items).some(i => i.webkitGetAsEntry?.()?.isDirectory))
    return notice('请选择文件',['暂不支持拖入整个文件夹']);
  addFiles(Array.from(event.dataTransfer.files));
});

function progress(job) {
  if (!running(job)) return;
  job.sent = job.offset;
  for (const n of job.loaded.values()) job.sent += n;
  const now = performance.now();
  if (now - job.sampleTime >= 450) {
    const speed = Math.max(0,job.sent - job.sampleBytes) * 1000 / (now - job.sampleTime);
    job.speed = job.speed ? job.speed * .7 + speed * .3 : speed;
    job.sampleTime = now;
    job.sampleBytes = job.sent;
  }
  draw(job);
}
function send(job,action,body,index) {
  return new Promise((resolve,reject) => {
    const query = new URLSearchParams({transfer:action});
    if (action !== 'start') query.set('id',job.id);
    if (action === 'chunk') query.set('index',index);
    const xhr = new XMLHttpRequest();
    xhr.open('POST',url(job.dir) + '?' + query);
    xhr.responseType = 'json';
    xhr.setRequestHeader('X-SimpleCloud','1');
    let timeout;
    function watchdog() {
      clearTimeout(timeout);
      timeout = setTimeout(() => xhr.abort(),action === 'finish' ? 600000 : 90000);
    }
    const abort = () => xhr.abort();
    job.aborters.add(abort);
    xhr.onloadend = () => {
      clearTimeout(timeout);
      job.aborters.delete(abort);
    };
    if (action === 'chunk') xhr.upload.onprogress = e => {
      watchdog();
      job.loaded.set(index,Math.min(e.loaded,body.size));
      progress(job);
    };
    xhr.onload = () => {
      if (xhr.status === 200 && xhr.response) return resolve(xhr.response);
      const error = new Error(xhr.response?.error || '服务器响应异常 (HTTP ' + xhr.status + ')');
      error.retry = xhr.status >= 500 || [408,429].includes(xhr.status);
      reject(error);
    };
    xhr.onerror = xhr.onabort = () => reject(Object.assign(new Error('网络中断'),{retry:true}));
    watchdog();
    xhr.send(body);
  });
}
function waitForRetry(job,delay) {
  return new Promise(resolve => {
    const timer = setTimeout(wake,delay);
    function wake() {
      clearTimeout(timer);
      window.removeEventListener('online',wake);
      job.aborters.delete(wake);
      resolve();
    }
    job.aborters.add(wake);
    window.addEventListener('online',wake);
  });
}
async function reliable(job,action,body,index) {
  const state = job.state;
  const live = () => job.state === state && !job.stopping;
  for (let attempt = 0; live(); attempt++) {
    try {
      const result = await send(job,action,body,index);
      if (!live()) throw new Error('已停止');
      return result;
    } catch (error) {
      if (!live() || !error.retry || (navigator.onLine && attempt >= 5)) throw error;
      if (action === 'chunk') {
        job.loaded.delete(index);
        job.auto = Math.max(1,Math.floor(job.auto/2));
        job.stable = 0;
        progress(job);
      }
      change(job,state,navigator.onLine ? '网络异常，正在重试 ' + (attempt+1) + '/5' : '等待网络恢复…');
      await waitForRetry(job,Math.min(16000,1000 * 2 ** attempt));
      while (live() && !navigator.onLine) await waitForRetry(job,16000);
      job.sampleTime = performance.now();
      job.sampleBytes = job.sent;
      if (live()) change(job,state,'正在重试…');
    }
  }
  throw new Error('已停止');
}
async function sendChunks(job,start) {
  const received = new Set(start.received);
  const count = job.hashes.length;
  const pending = new Map();
  const chunkSize = i => Math.min(CHUNK,job.file.size - i*CHUNK);
  job.offset = 0;
  for (const i of received) job.offset += chunkSize(i);
  job.sent = job.sampleBytes = job.offset;
  job.sampleTime = performance.now();
  let next = 0;
  try {
    while (running(job) && received.size < count) {
      while (pending.size < capacity(job) && next < count) {
        const i = next++;
        if (received.has(i)) continue;
        const blob = job.file.slice(i*CHUNK,(i+1)*CHUNK);
        pending.set(i,reliable(job,'chunk',blob,i).then(reply => {
          if (reply.index !== i && !reply.complete) throw new Error('分片确认异常，请重试');
          return i;
        }));
      }
      job.detail = (start.received.length ? '断点续传' : '正在上传') + ' · ' + pending.size +
                   ' 路 · 已确认 ' + received.size + '/' + count + ' 片';
      progress(job);
      const index = await Promise.race(pending.values());
      pending.delete(index);
      job.loaded.delete(index);
      received.add(index);
      job.offset += chunkSize(index);
      if (++job.stable >= 4) {
        job.stable = 0;
        job.auto = Math.min(AUTO_LIMIT, job.auto+1);
      }
      progress(job);
    }
  } catch (error) {
    if (running(job)) {
      job.stopping = true;
      interrupt(job);
    }
    await Promise.allSettled(pending.values());
    throw error;
  } finally {
    job.loaded.clear();
  }
}
async function upload(job) {
  const file = job.file;
  job.stopping = false;
  change(job,'active','正在识别文件…');
  // Hash one slice at a time. The complete manifest distinguishes same-name, same-size files.
  while (job.hashes.length * CHUNK < file.size) {
    const offset = job.hashes.length * CHUNK;
    const buffer = await file.slice(offset,offset+CHUNK).arrayBuffer();
    const hash = await crypto.subtle.digest('SHA-256',buffer);
    if (!running(job)) return;
    job.hashes.push(Array.from(new Uint8Array(hash),n => n.toString(16).padStart(2,'0')).join(''));
    change(job,'active','正在校验本地文件 ' + Math.min(100,Math.floor(job.hashes.length*CHUNK*100/file.size)) + '%');
  }
  const start = await reliable(job,'start',JSON.stringify({name:file.name,size:file.size,hashes:job.hashes}));
  job.id = start.id;
  if (!start.complete) await sendChunks(job,start);
  if (!running(job)) return;
  job.sent = job.offset = file.size;
  if (!start.complete) {
    change(job,'finishing','正在校验服务器文件…');
    await reliable(job,'finish',null);
  }
  change(job,'done', start.complete ? '文件已存在，内容一致' : '已完成 · 校验通过');
}
async function pump() {
  if (active) return;
  const job = queue.find(j => j.state === 'waiting');
  if (!job) return;
  active = job;
  try {
    await upload(job);
  } catch (error) {
    if (running(job) || job.state === 'finishing') {
      job.sent = job.offset;
      change(job,'failed',error.message);
    }
  } finally {
    active = null;
    if (job.state === 'done' && !selected.size && !dialog.open) refresh();
    drawSummary();
    pump();
  }
}
init();
refresh();
</script>
</body>
</html>
SIMPLECLOUD_HTML
    cat > "$scratch/setup-jellyfin.py" <<'CLOUD_SUITE_PAYLOAD_2'
import json
from pathlib import Path
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import ProxyHandler, Request, build_opener


BASE = "http://127.0.0.1:18096"
CLIENT = 'MediaBrowser Client="Cloud Video Setup", Device="Server", DeviceId="cloud-video-install", Version="1.0"'
opener = build_opener(ProxyHandler({}))


def call(method, path, data=None, token=None):
    headers = {"X-Emby-Authorization": CLIENT}
    if token:
        headers["X-Emby-Token"] = token
    if data is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(data).encode()
    request = Request(BASE + path, headers=headers, data=data, method=method)
    try:
        with opener.open(request, timeout=15) as response:
            payload = response.read()
    except HTTPError as exc:
        raise RuntimeError(f"Jellyfin {method} {path} HTTP {exc.code}") from exc
    return json.loads(payload) if payload else None


def wait_for_api():
    deadline = time.monotonic() + 180
    last_error = None
    while time.monotonic() < deadline:
        try:
            information = call("GET", "/System/Info/Public")
            if not information.get("StartupWizardCompleted", False):
                call("GET", "/Startup/User")
            return information
        except (RuntimeError, URLError, TimeoutError, ConnectionError) as exc:
            last_error = exc
            time.sleep(2)
    raise RuntimeError(f"Jellyfin did not become ready within 180 seconds: {last_error}")


def main():
    credentials = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    information = wait_for_api()
    if not information.get("StartupWizardCompleted", False):
        call("POST", "/Startup/User", {
            "Name": credentials["jellyfin_user"], "Password": credentials["jellyfin_password"],
        })
        call("POST", "/Startup/RemoteAccess", {"EnableRemoteAccess": True, "EnableAutomaticPortMapping": False})
        call("POST", "/Startup/Complete")

    session = call("POST", "/Users/AuthenticateByName", {
        "Username": credentials["jellyfin_user"], "Pw": credentials["jellyfin_password"],
    })
    token = session["AccessToken"]
    try:
        folders = call("GET", "/Library/VirtualFolders", token=token)
        if not any("/media" in folder["Locations"] for folder in folders):
            query = urlencode({"name": "网盘视频", "paths": "/media", "refreshLibrary": "true"})
            call("POST", "/Library/VirtualFolders?" + query, {}, token)
        print(f"Jellyfin {information['Version']} 已初始化并接入网盘 media 目录。")
    finally:
        call("POST", "/Sessions/Logout", token=token)


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, URLError, TimeoutError, ConnectionError) as exc:
        sys.exit(str(exc))
CLOUD_SUITE_PAYLOAD_2
    cat > "$scratch/install-douyin.sh" <<'CLOUD_SUITE_PAYLOAD_3'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

repo='https://raw.githubusercontent.com/liucong552-art/douyin/2d45ee54ee142fe8376fd171f32cea142b677463'
base='/opt/douyin-recorder'
container='douyin-recorder'
launcher='/usr/local/bin/dyrec'

fail() {
    printf '安装失败，%s\n' "$*" >&2
    exit 1
}

download() {
    curl --proto '=https' --connect-timeout 15 --max-time 90 --retry 3 -fsSL "$1" -o "$2"
}

install_dependencies() {
    local packages=()
    local needs_docker_repo=0

    command -v python3 >/dev/null || packages+=(python3)
    if ! command -v docker >/dev/null; then
        packages+=(docker-ce docker-ce-cli containerd.io docker-compose-plugin)
        needs_docker_repo=1
    elif ! docker compose version >/dev/null 2>&1; then
        packages+=(docker-compose-plugin)
        needs_docker_repo=1
    fi
    if (( ${#packages[@]} == 0 )); then
        return
    fi

    export DEBIAN_FRONTEND=noninteractive
    apt-get -o Acquire::Retries=3 update
    if (( needs_docker_repo )) && ! apt-cache show docker-compose-plugin >/dev/null 2>&1; then
        apt-get install -y --no-install-recommends ca-certificates
        download "https://download.docker.com/linux/$ID/gpg" "$scratch/docker.asc"
        install -d -m 0755 /etc/apt/keyrings
        install -m 0644 "$scratch/docker.asc" /etc/apt/keyrings/dyrec-docker.asc
        cat > /etc/apt/sources.list.d/dyrec-docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/$ID
Suites: $VERSION_CODENAME
Components: stable
Architectures: $arch
Signed-By: /etc/apt/keyrings/dyrec-docker.asc
EOF
        apt-get -o Acquire::Retries=3 update
    fi
    apt-get install -y --no-install-recommends "${packages[@]}"
}

install_default() {
    local source="$1" target="$2" mode="$3"
    if [[ -L "$target" || ( -e "$target" && ! -f "$target" ) ]]; then
        fail "请检查文件路径 $target"
    fi
    if [[ ! -e "$target" ]]; then
        install -m "$mode" "$source" "$target"
    fi
}

[[ $EUID -eq 0 ]] || fail '请以 root 身份运行'
[[ -r /etc/os-release ]] || fail '无法读取系统版本'
# shellcheck source=/dev/null
source /etc/os-release
case "${ID:-}:${VERSION_CODENAME:-}" in
    debian:bookworm|debian:trixie|ubuntu:jammy|ubuntu:noble) ;;
    *) fail '支持 Debian 12/13 和 Ubuntu 22.04/24.04' ;;
esac
arch="$(dpkg --print-architecture)"
[[ "$arch" =~ ^(amd64|arm64)$ ]] || fail "镜像不支持 $arch"
command -v curl >/dev/null || fail '请先安装 curl'
command -v systemctl >/dev/null || fail '请在使用 systemd 的服务器上运行'

exec 9>/run/lock/dyrec-install.lock
flock -n 9 || fail '已有一个安装进程在运行'
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT

printf '%s\n' '正在下载录播配置和 dyrec 命令'
download "$repo/docker-compose.yaml" "$scratch/docker-compose.yaml"
download "$repo/config/config.ini.example" "$scratch/config.ini"
download "$repo/config/URL_config.ini.example" "$scratch/URL_config.ini"
download "$repo/admin/dyrec" "$scratch/dyrec"
bash -n "$scratch/dyrec"

if [[ -L "$base" || ( -e "$base" && ! -d "$base" ) || -L "$launcher" || ( -e "$launcher" && ! -f "$launcher" ) ]]; then
    fail "请检查 $base 和 $launcher"
fi
if [[ -e "$launcher" && ! -f "$base/docker-compose.yaml" ]]; then
    fail "$launcher 已存在，请先确认它属于这套录播服务"
fi

printf '%s\n' '正在准备 Docker 和系统依赖'
install_dependencies
unset DOCKER_CONTEXT
export DOCKER_HOST='unix:///var/run/docker.sock'
if ! docker info >/dev/null 2>&1; then
    systemctl enable --now docker.service
    docker info >/dev/null
fi

if docker container inspect "$container" >/dev/null 2>&1; then
    owner="$(docker container inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}/{{index .Config.Labels "com.docker.compose.service"}}' "$container")"
    [[ "$owner" == "$base/app" ]] || fail "容器名 $container 已被其他部署使用"
fi

[[ -d "$base" ]] || install -d -m 0755 "$base"
for dir in config backup_config; do
    [[ ! -L "$base/$dir" ]] || fail "请检查目录 $base/$dir"
    [[ -d "$base/$dir" ]] || install -d -m 0700 "$base/$dir"
done
for dir in logs downloads; do
    [[ ! -L "$base/$dir" ]] || fail "请检查目录 $base/$dir"
    [[ -d "$base/$dir" ]] || install -d -m 0755 "$base/$dir"
done
install_default "$scratch/docker-compose.yaml" "$base/docker-compose.yaml" 0644
install_default "$scratch/config.ini" "$base/config/config.ini" 0600
install_default "$scratch/URL_config.ini" "$base/config/URL_config.ini" 0600

printf '%s\n' '正在启动录播容器'
cd "$base"
docker compose -f docker-compose.yaml config --quiet
docker compose -f docker-compose.yaml up -d --no-recreate --wait --wait-timeout 60 app
docker exec "$container" ffmpeg -version >/dev/null
if ! cmp -s "$scratch/dyrec" "$launcher" || [[ ! -x "$launcher" ]]; then
    install -m 0755 "$scratch/dyrec" "$launcher"
fi
"$launcher" status
printf '\n安装完成。运行 dyrec help 查看命令。\n'
CLOUD_SUITE_PAYLOAD_3
}

[[ $EUID -eq 0 ]] || fail '请以 root 身份运行'
source /etc/os-release
case "${ID:-}:${VERSION_CODENAME:-}" in
    debian:bookworm|debian:trixie|ubuntu:jammy|ubuntu:noble) ;;
    *) fail '支持 Debian 12/13 和 Ubuntu 22.04/24.04' ;;
esac
arch="$(dpkg --print-architecture)"
[[ "$arch" =~ ^(amd64|arm64)$ ]] || fail "镜像不支持 $arch"
command -v curl >/dev/null || fail '请先安装 curl'

printf '%s\n' '1. 网盘和视频' '2. 抖音录播' '3. 全部安装'
printf '%s' '选择项目 [3] ' >&2
IFS= read -r selection || fail '没有读到安装选项'
selection="${selection:-3}"
case "$selection" in
    1|2|3) ;;
    *) fail '请输入 1、2 或 3' ;;
esac
if [[ "$selection" != 2 ]]; then
    cloud_domain="$(read_domain '网盘域名 ')"
    video_domain="$(read_domain '视频域名 ')"
    [[ "$cloud_domain" != "$video_domain" ]] || fail '请输入两个不同的域名'
fi

exec 9>/run/lock/cloud-video-install.lock
flock -n 9 || fail '已有一个安装进程在运行'
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
write_payload

if [[ "$selection" != 2 ]]; then
    ensure_docker
    install_cloud_video
fi
if [[ "$selection" != 1 ]]; then
    bash "$scratch/install-douyin.sh"
fi
printf '%s\n' '安装和服务检查完成。'
