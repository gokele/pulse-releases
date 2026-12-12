#!/usr/bin/env bash
# pulse-server 安装 / 升级脚本（systemd）
#
# 在线安装（推荐）：
#   curl -fsSL https://raw.githubusercontent.com/gokele/pulse-releases/main/install-server.sh \
#     | sudo bash -s -- --port 8899
#
# 离线安装：把发布包解压后在目录里执行
#   sudo ./install-server.sh
#   脚本会优先使用同目录下的 pulse-server，不再访问网络。
#
# 重复执行即为升级：二进制换掉、配置与数据保留。
set -euo pipefail

REPO="${PULSE_REPO:-gokele/pulse-releases}"
RELEASE="${PULSE_RELEASE:-latest}"
PORT="${PULSE_PORT:-8899}"
PORT_SET=0
BINARY_URL=""

# 二进制、配置、数据全在一个目录下，整个目录拷走就能搬到别处。
INSTALL_DIR="/opt/pulse"
CONF_FILE="${INSTALL_DIR}/server.env"
DATA_DIR="${INSTALL_DIR}/data"
SERVICE="pulse-server"

usage() {
  cat <<USAGE
用法：sudo ./install-server.sh [选项]
      curl -fsSL <脚本地址> | sudo bash -s -- [选项]

选项：
  --port PORT       监听端口，默认 ${PORT}
  --release TAG     指定版本，默认 latest（仅在线安装时有效）
  --repo OWNER/NAME 发布仓库，默认 ${REPO}
  --binary-url URL  直接指定二进制地址（跳过校验和比对）
USAGE
}

need_value() {
  if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
    echo "选项 $1 缺少取值" >&2
    exit 2
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --port) need_value "$@"; PORT="$2"; PORT_SET=1; shift 2 ;;
    --release) need_value "$@"; RELEASE="$2"; shift 2 ;;
    --repo) need_value "$@"; REPO="$2"; shift 2 ;;
    --binary-url) need_value "$@"; BINARY_URL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage; exit 2 ;;
  esac
done

# 和服务端一样，采用最后一个有效赋值，支持 export、空白和成对引号。
# 只改端口时保留原来的监听范围，尤其不能把回环地址扩大为所有接口。
LISTEN_LINE=""
if [ -f "$CONF_FILE" ]; then
  RECORD="$(awk '
    /^[[:space:]]*(export [[:space:]]*)?PULSE_LISTEN[[:space:]]*=/ {
      line = NR
      sub(/^[^=]*=[[:space:]]*/, "")
      sub(/[[:space:]]+$/, "")
      if (/^".*"$/ || /^\047.*\047$/) $0 = substr($0, 2, length($0)-2)
      addr = $0
    }
    END { if (line) print line ":" addr }
  ' "$CONF_FILE")"
  if [ -n "$RECORD" ]; then
    LISTEN_LINE="${RECORD%%:*}"
    ADDR="${RECORD#*:}"
    if [[ ! "$ADDR" =~ ^(\[[^][]+\]|[^:[:space:]]*):([0-9]+)$ ]]; then
      echo "无法识别 $CONF_FILE 第 $LISTEN_LINE 行的监听地址，请检查 PULSE_LISTEN" >&2
      exit 2
    fi
    if [ "$PORT_SET" = 0 ]; then PORT="${ADDR##*:}"; fi
  fi
fi

# 先限制位数再做整数比较，避免超长数字让 test 报错后继续安装。
if [[ ! "$PORT" =~ ^[0-9]{1,5}$ ]] || [ "$PORT" -lt 1024 ] || [ "$PORT" -gt 65535 ]; then
  echo "监听端口必须是 1024 到 65535 之间的整数" >&2
  exit 2
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "请用 root 运行（sudo）" >&2
  exit 1
fi
if ! command -v systemctl >/dev/null 2>&1; then
  echo "当前系统没有 systemd，无法按服务安装" >&2
  exit 1
fi

case "$(uname -m)" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) echo "不支持的架构: $(uname -m)（服务端只发布 amd64 / arm64）" >&2; exit 1 ;;
esac
ASSET="pulse-server-linux-${ARCH}"

# 管道执行时 $0 是 bash，取不到脚本所在目录，此时只能走在线安装。
HERE=""
if [ -f "${BASH_SOURCE[0]:-}" ]; then
  HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

TMP="$(mktemp)"
SUMS="$(mktemp)"
STAGED_BIN=""
STAGED_CONF=""
trap 'rm -f "$TMP" "$SUMS" "${STAGED_BIN:-}" "${STAGED_CONF:-}"' EXIT

# --- 取得二进制 -----------------------------------------------------------
if [ -n "$HERE" ] && [ -f "$HERE/pulse-server" ]; then
  echo "使用本地二进制 $HERE/pulse-server"
  cp "$HERE/pulse-server" "$TMP"
elif [ -n "$BINARY_URL" ]; then
  echo "下载 ${BINARY_URL}（已指定直链，跳过校验和比对）"
  if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 300 -o "$TMP" "$BINARY_URL"; then
    echo "下载失败：${BINARY_URL}" >&2
    exit 1
  fi
else
  if [ "$RELEASE" = "latest" ]; then
    BASE="https://github.com/${REPO}/releases/latest/download"
  else
    BASE="https://github.com/${REPO}/releases/download/${RELEASE}"
  fi
  echo "下载 ${BASE}/${ASSET}"
  if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 300 -o "$TMP" "${BASE}/${ASSET}"; then
    echo "下载失败：${BASE}/${ASSET}" >&2
    echo "请确认这台机器能访问 GitHub；也可以下载发布包后离线安装" >&2
    exit 1
  fi
  if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 300 -o "$SUMS" "${BASE}/checksums.txt"; then
    echo "下载 checksums.txt 失败，无法校验二进制，已放弃安装" >&2
    exit 1
  fi
  WANT="$(awk -v f="$ASSET" '$2 == f || $2 == "*" f { print $1; exit }' "$SUMS")"
  if [ -z "$WANT" ]; then
    echo "checksums.txt 里没有 ${ASSET} 的校验和，已放弃安装" >&2
    exit 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    GOT="$(sha256sum "$TMP" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    GOT="$(shasum -a 256 "$TMP" | awk '{print $1}')"
  else
    echo "系统里没有 sha256sum / shasum，无法校验，已放弃安装" >&2
    exit 1
  fi
  if [ "$GOT" != "$WANT" ]; then
    echo "校验和不匹配，已丢弃下载内容" >&2
    echo "  期望 ${WANT}" >&2
    echo "  实际 ${GOT}" >&2
    exit 1
  fi
  echo "校验和通过 (${GOT:0:16}…)"
fi

if [ ! -s "$TMP" ]; then
  echo "拿到的二进制是空文件" >&2
  exit 1
fi

# --- 安装 -----------------------------------------------------------------
id -u pulse >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin pulse
if ! id -u pulse >/dev/null 2>&1; then
  echo "无法创建 pulse 用户，请先手动创建后重试" >&2
  exit 1
fi

mkdir -p "$INSTALL_DIR" "$DATA_DIR"
FIRST_RUN=0
[ -f "$DATA_DIR/pulse.db" ] || FIRST_RUN=1

# 同目录暂存，配置和服务单元准备好后再原子替换，复制中断不影响旧程序。
STAGED_BIN="$(mktemp "$INSTALL_DIR/.pulse-server.XXXXXXXX")"
install -m 0755 "$TMP" "$STAGED_BIN"
# 二进制、配置、数据都在 $INSTALL_DIR 下，整个交给服务账号：
# 后台的「更新服务端」要在这里写临时文件并改名覆盖旧二进制，
# 改名要的是目录写权限。不需要就地升级的话，可以只 chown data 子目录，
# 并去掉 unit 里的 ReadWritePaths。
chown -R pulse:pulse "$INSTALL_DIR"

# 端口等参数写进独立的 env 文件：升级会覆盖 unit，写在这里才不会丢。
#
# 已存在的文件是用户自己维护的，默认一个字都不动 —— 只有显式传了 --port
# 才去改那一行。否则「先放好配置再跑安装脚本」会被悄悄改回默认端口。
if [ ! -f "$CONF_FILE" ] || [ "$PORT_SET" = 1 ]; then
  STAGED_CONF="$(mktemp "$INSTALL_DIR/.server.env.XXXXXXXX")"
fi
if [ ! -f "$CONF_FILE" ]; then
  cat > "$STAGED_CONF" <<ENVFILE
# Pulse 服务端配置。改完执行 systemctl restart ${SERVICE} 生效。
# 其余设置（站点名、访客密码、上报节奏、保留天数…）都在后台改，不在这里。

# 监听地址。只想本机访问就写 127.0.0.1:${PORT}，前面再用 Nginx 反代。
PULSE_LISTEN=:${PORT}

# 机密字段的加密密钥（64 位十六进制）。留空则用 data/secret.key。
#PULSE_SECRET_KEY=

# GitHub API 地址。访问不了 api.github.com 时可指向镜像。
#PULSE_GITHUB_API=https://你的镜像/
ENVFILE
elif [ "$PORT_SET" = "1" ]; then
  if [ -n "$LISTEN_LINE" ]; then
    sed -E "${LISTEN_LINE}s/:[0-9]+(['\"]?[[:space:]]*)$/:${PORT}\\1/" "$CONF_FILE" > "$STAGED_CONF"
  else
    cat "$CONF_FILE" > "$STAGED_CONF"
    printf '\nPULSE_LISTEN=:%s\n' "$PORT" >> "$STAGED_CONF"
  fi
else
  echo "沿用已有配置 $CONF_FILE（要改端口请带 --port）"
fi
chmod 0640 "${STAGED_CONF:-$CONF_FILE}"
chown pulse:pulse "${STAGED_CONF:-$CONF_FILE}"

cat > "/etc/systemd/system/${SERVICE}.service" <<UNIT
[Unit]
Description=Pulse server (极简探针面板)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=pulse
Group=pulse
WorkingDirectory=${INSTALL_DIR}
# 配置由程序自己读取 ${CONF_FILE}（二进制同目录），
# 这里不再用 Environment= / EnvironmentFile= 注入 ——
# 这样不管是 systemd 拉起还是手动执行，行为完全一致。
ExecStart=${INSTALL_DIR}/pulse-server
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
# 数据、配置、二进制都在这个目录里，它必须可写
ReadWritePaths=${INSTALL_DIR}
# 面板只需要读写数据目录和监听端口，其余能力一律收掉
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ProtectClock=true
RestrictSUIDSGID=true
RestrictRealtime=true
LockPersonality=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable "$SERVICE" >/dev/null 2>&1 || true
if [ -n "$STAGED_CONF" ]; then mv -f "$STAGED_CONF" "$CONF_FILE"; fi
mv -f "$STAGED_BIN" "$INSTALL_DIR/pulse-server"
# 只有完成手动替换后才清理旧版本的自动回滚标记和备份。
rm -f "$INSTALL_DIR/pulse-server.pending" "$INSTALL_DIR/pulse-server.prev"
systemctl restart "$SERVICE"
sleep 2

if ! systemctl is-active --quiet "$SERVICE"; then
  echo "pulse-server 启动失败，查看：journalctl -u ${SERVICE} -n 50" >&2
  exit 1
fi

echo
if [ "$FIRST_RUN" = "1" ]; then
  journalctl -u "$SERVICE" --no-pager -n 30 2>/dev/null | grep -E '初始管理员账号|初始管理员密码|登录后台' || true
  echo
fi
echo "面板：http://<本机IP>:${PORT}      后台：http://<本机IP>:${PORT}/admin"
echo "日志：journalctl -u ${SERVICE} -f"
echo "配置：${CONF_FILE}（改完 systemctl restart ${SERVICE}）"
echo "忘记密码：systemctl stop ${SERVICE} && sudo -u pulse ${INSTALL_DIR}/pulse-server reset-password && systemctl start ${SERVICE}"
echo "数据：${DATA_DIR}（整个 ${INSTALL_DIR} 拷走即可迁移）"
