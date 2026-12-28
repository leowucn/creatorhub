#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

FRONTEND_PORT="${FRONTEND_PORT:-56981}"
BACKEND_PORT="${BACKEND_PORT:-56982}"

log() {
    echo "[CreatorHub] $*" >&2
}

is_project_pid() {
    local pid="$1" comm cmd
    [ -r "/proc/$pid/comm" ] || return 1
    comm="$(cat "/proc/$pid/comm" 2>/dev/null || true)"
    case "$comm" in
        python|python3|python3.*) ;;
        *) return 1 ;;
    esac
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
    case "$cmd" in
        *creatorhub.py*|*" -m uvicorn "*|*"uvicorn app.main"*) return 0 ;;
        *) return 1 ;;
    esac
}

project_pids() {
    local p cwd cmd
    for p in $(pgrep -f 'creatorhub\.py|uvicorn app\.main' 2>/dev/null || true); do
        [ "$p" = "$$" ] && continue
        [ "$p" = "$PPID" ] && continue
        if is_project_pid "$p"; then
            echo "$p"
        fi
    done
    for port in "$FRONTEND_PORT" "$BACKEND_PORT" 8000; do
        if command -v fuser >/dev/null 2>&1; then
            for p in $(fuser "$port/tcp" 2>/dev/null || true); do
                if is_project_pid "$p"; then
                    echo "$p"
                fi
            done
        fi
    done
}

stop_old_service() {
    log "正在停止旧服务（检查端口 ${FRONTEND_PORT}、${BACKEND_PORT} 及本目录旧进程）..."
    local pids
    pids="$(project_pids | sort -u)"
    if [ -n "$pids" ]; then
        log "发送停止信号给进程：$(echo $pids)"
        kill $pids 2>/dev/null || true
        for _ in $(seq 1 20); do
            local alive=""
            for p in $pids; do
                if kill -0 "$p" 2>/dev/null; then alive="$alive $p"; fi
            done
            if [ -z "$alive" ]; then break; fi
            sleep 0.5
        done
        for p in $pids; do
            if kill -0 "$p" 2>/dev/null; then kill -9 "$p" 2>/dev/null || true; fi
        done
    fi

    # Ensure target ports are free; never kill unrelated processes blindly
    local still_busy
    for port in "$FRONTEND_PORT" "$BACKEND_PORT"; do
        still_busy="$(ss -ltnH "sport = :$port" 2>/dev/null || true)"
        if [ -n "$still_busy" ]; then
            log "警告：端口 $port 仍被其他非本项目进程占用，请先释放端口：$still_busy"
            exit 1
        fi
    done
    log "旧服务已停止。"
}

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
        if sudo -n true 2>/dev/null; then
            SUDO="sudo -n"
        else
            SUDO="sudo"
        fi
    fi
fi

has_pkg() {
    local group p
    for group in "$@"; do
        local found=0
        IFS=':' read -ra alts <<< "$group"
        for p in "${alts[@]}"; do
            if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed"; then
                found=1
                break
            fi
        done
        if [ "$found" -eq 0 ]; then
            return 1
        fi
    done
    return 0
}

first_pkg() {
    local group="$1" p cand
    IFS=':' read -ra alts <<< "$group"
    for p in "${alts[@]}"; do
        cand="$($SUDO apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/ {print $2}' | head -n1 || true)"
        if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
            echo "$p"
            return 0
        fi
    done
    echo "${alts[0]}"
}

ensure_local_node() {
    local machine arch target ver tmp
    machine="$(uname -m)"
    case "$machine" in
        x86_64) arch="x64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) log "不支持的 CPU 架构：$machine，跳过本地 Node 安装"; return 1 ;;
    esac
    ver="${CREATORHUB_LOCAL_NODE_VERSION:-v22.14.0}"
    target="$HOME/.local/opt/creatorhub-node"
    if [ ! -x "$target/bin/node" ]; then
        log "正在从国内镜像下载免安装 Node.js $ver ..."
        tmp="$(mktemp -d)"
        curl -fSL --retry 3 --connect-timeout 15 -o "$tmp/node.tar.xz" \
            "https://cdn.npmmirror.com/binaries/node/$ver/node-$ver-linux-$arch.tar.xz"
        rm -rf "$target"
        mkdir -p "$target"
        tar -xJf "$tmp/node.tar.xz" -C "$target" --strip-components=1
        rm -rf "$tmp"
    fi
    export PATH="$target/bin:$PATH"
}

node_ok() {
    command -v node >/dev/null 2>&1 || return 1
    command -v npm >/dev/null 2>&1 || return 1
    local major
    major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
    [ "$major" -ge 18 ] 2>/dev/null
}

install_apt_packages() {
    local groups=() missing_groups=() pkgs=() group pkg
    groups=("$@")
    for group in "${groups[@]}"; do
        if ! has_pkg "$group"; then
            missing_groups+=("$group")
        fi
    done
    if [ "${#missing_groups[@]}" -eq 0 ]; then
        return 0
    fi
    if ! command -v apt-get >/dev/null 2>&1; then
        log "未检测到 apt-get，请手动安装以下依赖后重试：${missing_groups[*]}"
        return 1
    fi
    log "更新 apt 软件包索引..."
    $SUDO apt-get update -y
    for group in "${missing_groups[@]}"; do
        pkg="$(first_pkg "$group")"
        pkgs+=("$pkg")
    done
    log "自动安装缺失的系统依赖：${pkgs[*]}"
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${pkgs[@]}"
}

stop_old_service

if [ "$(uname -s)" = "Linux" ] && command -v apt-get >/dev/null 2>&1; then
    log "检查系统基础依赖（Python/venv/Node/编译工具/浏览器运行库）..."

    base_groups=(curl git ca-certificates xz-utils)
    if ! command -v python3 >/dev/null 2>&1; then
        base_groups+=(python3 python3-venv python3-pip)
    else
        pyver="$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
        if ! python3 -c 'import venv, ensurepip' >/dev/null 2>&1; then
            base_groups+=(python3-venv python3-pip "python${pyver}-venv")
        else
            if ! tmp_probe="$(mktemp -d)" || ! python3 -m venv "$tmp_probe" >/dev/null 2>&1 || [ ! -x "$tmp_probe/bin/pip" ]; then
                rm -rf "${tmp_probe:-}"
                base_groups+=(python3-venv python3-pip "python${pyver}-venv")
            else
                rm -rf "$tmp_probe"
            fi
        fi
    fi

    if ! has_pkg "build-essential"; then base_groups+=(build-essential); fi
    if ! has_pkg "python3-dev"; then base_groups+=(python3-dev); fi

    if ! node_ok; then
        base_groups+=(nodejs npm)
    fi

    base_groups+=(
        libnss3 libnspr4
        libatk1.0-0:libatk1.0-0t64
        libatk-bridge2.0-0:libatk-bridge2.0-0t64
        libcups2:libcups2t64
        libdrm2 libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libgbm1
        libasound2:libasound2t64
        libpango-1.0-0 libcairo2
        libatspi2.0-0:libatspi2.0-0t64
        fonts-liberation
    )

    install_apt_packages "${base_groups[@]}" || log "部分 apt 依赖未能安装，将继续尝试启动"

    if ! node_ok; then
        if ! ensure_local_node || ! node_ok; then
            log "Node.js 18+ 未就绪：核心功能仍可启动，小红书发布等依赖 Node 的功能暂不可用"
        fi
    fi
fi

if ! command -v python3 >/dev/null 2>&1 && ! command -v python >/dev/null 2>&1; then
    log "未找到 python3，请先安装 Python 3.10+"
    exit 1
fi

PY_CMD="python3"
if ! command -v python3 >/dev/null 2>&1; then PY_CMD="python"; fi

if [ -e ".venv" ]; then
    venv_ok=1
    if [ ! -x ".venv/bin/python" ]; then
        venv_ok=0
    elif ! ".venv/bin/python" -m pip --version >/dev/null 2>&1; then
        venv_ok=0
    else
        sys_py="$($PY_CMD -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || echo unknown)"
        venv_py="$(".venv/bin/python" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || echo unknown)"
        if [ "$sys_py" != "$venv_py" ]; then venv_ok=0; fi
    fi
    if [ "$venv_ok" -eq 0 ]; then
        log "检测到残缺或 Python 版本不匹配的 .venv，正在清理并交给启动器自动重建..."
        rm -rf .venv
    fi
fi

# Keep server.port in config.yaml aligned with FRONTEND_PORT so UI/config reads match
if [ -f "config.yaml" ]; then
    sed -i "0,/^  port:[[:space:]]*[0-9]\+/s//  port: $FRONTEND_PORT/" config.yaml
fi

: "${PIP_INDEX_URL:=https://pypi.tuna.tsinghua.edu.cn/simple}"
: "${PIP_TIMEOUT:=60}"
: "${PIP_RETRIES:=5}"
: "${npm_config_registry:=https://registry.npmmirror.com}"
: "${PLAYWRIGHT_DOWNLOAD_HOST:=https://cdn.npmmirror.com/binaries/playwright}"
export PIP_INDEX_URL PIP_TIMEOUT PIP_RETRIES npm_config_registry PLAYWRIGHT_DOWNLOAD_HOST
export PYTHONUTF8=1 PYTHONIOENCODING=utf-8

log "启动新服务：http://127.0.0.1:$FRONTEND_PORT（前端与后端 API 同一服务进程）"
exec "$PY_CMD" creatorhub.py --port "$FRONTEND_PORT" "$@"
