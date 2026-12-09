#!/usr/bin/env bash
# -*- coding: utf-8 -*-
# VLESS + XTLS-Vision + Reality 极简防断流一键脚本（纯 TCP 协议，彻底告别运营商 UDP 断流与 -1）
# 专为 Lunes Host (betadash.lunes.host) / 翼龙面板无 root 小内存容器设计
#
# 一键运行命令：
#   curl -Ls https://raw.githubusercontent.com/Charlierxie/lune/main/vless.sh | sed 's/\r$//' | bash -s -- 你的端口

set -e

# ---------- 默认配置 ----------
DEFAULT_PORT=22222
SNI="${SNI:-www.apple.com}"       # 伪装目标官网（支持 TLS1.3 + H2，全球高速且免域名）
FINGERPRINT="chrome"
KEY_CACHE_FILE=".reality_keys"    # 自动持久化密钥，容器重启后节点链接保持不变，无需重新导入！
# ------------------------------

echo "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"
echo "VLESS + Vision + Reality 纯 TCP 防断流一键部署脚本（Lunes 容器专版）"
echo "不走 UDP、免域名、免证书、自动持久化密钥、进程异常自动重拉起"
echo "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"

# ---------- 获取端口 ----------
if [ $# -ge 1 ] && [ -n "${1:-}" ]; then
    # 如果用户不小心传了多个逗号端口，自动取第一个主端口
    SERVER_PORT="${1%%,*}"
    SERVER_PORT="${SERVER_PORT%%-*}"
    echo "✅ 使用命令行指定端口: $SERVER_PORT"
else
    SERVER_PORT="${SERVER_PORT:-$DEFAULT_PORT}"
    echo "⚙️ 未提供端口参数，使用面板默认端口: $SERVER_PORT"
fi

# ---------- 检测架构 ----------
arch_name() {
    local machine
    machine=$(uname -m | tr '[:upper:]' '[:lower:]')
    if [[ "$machine" == *"arm64"* ]] || [[ "$machine" == *"aarch64"* ]]; then
        echo "arm64-v8a"
    elif [[ "$machine" == *"x86_64"* ]] || [[ "$machine" == *"amd64"* ]]; then
        echo "64"
    else
        echo ""
    fi
}

XRAY_ARCH=$(arch_name)
if [ -z "$XRAY_ARCH" ]; then
    echo "❌ 无法识别 CPU 架构: $(uname -m)"
    exit 1
fi

BIN_PATH="./xray"
ZIP_PATH="./xray.zip"

# ---------- 解压工具（兼容无 unzip 的极简 Node.js / Python 容器） ----------
extract_xray_binary() {
    local zip_file="$1"
    if command -v unzip >/dev/null 2>&1; then
        unzip -oq "$zip_file" xray
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c "import zipfile; zipfile.ZipFile('$zip_file').extract('xray')"
    elif command -v python >/dev/null 2>&1; then
        python -c "import zipfile; zipfile.ZipFile('$zip_file').extract('xray')"
    elif command -v busybox >/dev/null 2>&1 && busybox unzip -l "$zip_file" >/dev/null 2>&1; then
        busybox unzip -oq "$zip_file" xray
    elif command -v node >/dev/null 2>&1; then
        node -e '
const fs = require("fs");
const zlib = require("zlib");
const buf = fs.readFileSync(process.argv[process.argv.length - 1]);
let eocd = buf.length - 22;
while (eocd >= 0 && buf.readUInt32LE(eocd) !== 0x06054b50) eocd--;
if (eocd < 0) throw new Error("Invalid ZIP");
const cdCount = buf.readUInt16LE(eocd + 10);
let cdPos = buf.readUInt32LE(eocd + 16);
for (let i = 0; i < cdCount; i++) {
  if (buf.readUInt32LE(cdPos) !== 0x02014b50) break;
  const method = buf.readUInt16LE(cdPos + 10);
  const compSize = buf.readUInt32LE(cdPos + 20);
  const nameLen = buf.readUInt16LE(cdPos + 28);
  const extraLen = buf.readUInt16LE(cdPos + 30);
  const commentLen = buf.readUInt16LE(cdPos + 32);
  const localOff = buf.readUInt32LE(cdPos + 42);
  const name = buf.slice(cdPos + 46, cdPos + 46 + nameLen).toString("utf8");
  if (name === "xray") {
    const lNameLen = buf.readUInt16LE(localOff + 26);
    const lExtraLen = buf.readUInt16LE(localOff + 28);
    const dataStart = localOff + 30 + lNameLen + lExtraLen;
    const comp = buf.slice(dataStart, dataStart + compSize);
    const out = method === 0 ? comp : zlib.inflateRawSync(comp);
    fs.writeFileSync("xray", out, { mode: 0o755 });
    process.exit(0);
  }
  cdPos += 46 + nameLen + extraLen + commentLen;
}
throw new Error("xray binary not found in archive");
' "$zip_file"
    else
        echo "❌ 容器内未找到 unzip / python3 / node，无法解压 Xray。"
        exit 1
    fi
}

# ---------- 下载二进制 ----------
download_binary() {
    if [ -f "$BIN_PATH" ] && [ -s "$BIN_PATH" ]; then
        chmod +x "$BIN_PATH" 2>/dev/null || true
        echo "✅ Xray 二进制已存在，跳过下载。"
        return
    fi
    local url="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_ARCH}.zip"
    echo "⏳ 正在下载 Xray-core: $url"
    curl -fL --retry 3 --connect-timeout 30 -o "$ZIP_PATH" "$url"
    echo "📦 正在提取 xray 核心（仅保留核心文件以节省容器内存与磁盘）..."
    extract_xray_binary "$ZIP_PATH"
    rm -f "$ZIP_PATH"
    chmod +x "$BIN_PATH"
    echo "✅ Xray 核心准备完成。"
}

# ---------- 生成或加载持久化 Reality 密钥 ----------
ensure_keys() {
    if [ -f "$KEY_CACHE_FILE" ]; then
        # shellcheck disable=SC1090
        source "$KEY_CACHE_FILE"
        if [ -n "${UUID:-}" ] && [ -n "${PRIVATE_KEY:-}" ] && [ -n "${PUBLIC_KEY:-}" ] && [ -n "${SHORT_ID:-}" ]; then
            echo "✅ 已加载持久化的 Reality 密钥（容器重启后客户端无需重导链接）。"
            return
        fi
    fi

    echo "🔑 正在生成全新的 UUID 与 Reality X25519 密钥对..."
    UUID=$("$BIN_PATH" uuid | tr -d '[:space:]')
    local key_out
    key_out=$("$BIN_PATH" x25519)

    # 同时兼容旧版 (Private key / Public key) 与新版 v25.3+ (PrivateKey / Password)
    PRIVATE_KEY=$(echo "$key_out" | awk -F':' '/Private[[:space:]]*[Kk]ey/ {gsub(/[[:space:]]/, "", $2); print $2; exit}')
    PUBLIC_KEY=$(echo "$key_out" | awk -F':' '/Public[[:space:]]*[Kk]ey|Password/ {gsub(/[[:space:]]/, "", $2); print $2; exit}')

    if command -v openssl >/dev/null 2>&1; then
        SHORT_ID=$(openssl rand -hex 4)
    else
        SHORT_ID=$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')
    fi

    if [ -z "$UUID" ] || [ -z "$PRIVATE_KEY" ] || [ -z "$PUBLIC_KEY" ]; then
        echo "❌ 密钥生成解析失败，x25519 原始输出如下："
        echo "$key_out"
        exit 1
    fi

    cat > "$KEY_CACHE_FILE" <<EOF
UUID="${UUID}"
PRIVATE_KEY="${PRIVATE_KEY}"
PUBLIC_KEY="${PUBLIC_KEY}"
SHORT_ID="${SHORT_ID}"
EOF
    echo "✅ 密钥生成并保存成功。"
}

# ---------- 生成 Xray 服务端配置 ----------
write_config() {
    cat > config.json <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${SERVER_PORT},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${SNI}:443",
          "xver": 0,
          "serverNames": [
            "${SNI}"
          ],
          "privateKey": "${PRIVATE_KEY}",
          "shortIds": [
            "${SHORT_ID}"
          ]
        },
        "sockopt": {
          "tcpKeepAliveIdle": 30,
          "tcpKeepAliveInterval": 15,
          "tcpNoDelay": true
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    }
  ]
}
EOF
    echo "✅ 已写入 TCP 防断流配置 config.json（端口=${SERVER_PORT}, 伪装域名=${SNI}）。"
}

# ---------- 获取公网 IP ----------
get_server_ip() {
    local ip=""
    ip=$(curl -fsSL --max-time 8 https://api.ipify.org 2>/dev/null || \
         curl -fsSL --max-time 8 https://ifconfig.me 2>/dev/null || \
         curl -fsSL --max-time 8 https://icanhazip.com 2>/dev/null || true)
    ip="${ip//[[:space:]]/}"
    if [ -z "$ip" ]; then
        ip="${SERVER_IP:-YOUR_SERVER_IP}"
    fi
    echo "$ip"
}

# ---------- 打印并保存客户端节点链接 ----------
print_connection_info() {
    local ip="$1"
    local vless_uri="vless://${UUID}@${ip}:${SERVER_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=${FINGERPRINT}&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&headerType=none#VLESS-Reality-Lunes"

    cat > vless_node_info.txt <<EOF
==========================================================================
🎉 VLESS + Vision + Reality (纯 TCP 防断流版) 部署成功！
==========================================================================
📋 节点参数:
   🌐 服务器 IP  : ${ip}
   🔌 TCP 端口   : ${SERVER_PORT}
   🆔 UUID       : ${UUID}
   🌊 流控 (Flow): xtls-rprx-vision
   🎭 伪装 SNI   : ${SNI}
   🔑 PublicKey  : ${PUBLIC_KEY}
   🏷️ ShortId    : ${SHORT_ID}
   🖐️ 指纹 (FP)  : ${FINGERPRINT}

📱 v2rayN / v2rayNG / Shadowrocket / NekoBox 一键导入链接（复制后在 v2rayN 按 Ctrl+V 即可）:
${vless_uri}

📄 Clash Meta (Mihomo / Clash Verge Rev) 节点配置:
- name: "VLESS-Reality-Lunes"
  type: vless
  server: ${ip}
  port: ${SERVER_PORT}
  uuid: ${UUID}
  network: tcp
  tls: true
  udp: true
  flow: xtls-rprx-vision
  servername: ${SNI}
  reality-opts:
    public-key: ${PUBLIC_KEY}
    short-id: "${SHORT_ID}"
  client-fingerprint: ${FINGERPRINT}
==========================================================================
EOF

    cat vless_node_info.txt
    echo "💾 节点链接已同步保存至当前目录 vless_node_info.txt（重启容器密钥不变）。"
}

# ---------- 容器低内存保护 + 崩溃自愈守护 ----------
run_server() {
    export GOGC="${GOGC:-50}"
    if [ -z "${GOMEMLIMIT:-}" ]; then
        local mem_mb="${SERVER_MEMORY:-0}"
        if [[ "$mem_mb" =~ ^[0-9]+$ ]] && [ "$mem_mb" -gt 0 ]; then
            local limit_mb=$(( mem_mb * 70 / 100 ))
            [ "$limit_mb" -lt 40 ] && limit_mb=40
            export GOMEMLIMIT="${limit_mb}MiB"
        else
            export GOMEMLIMIT="64MiB"
        fi
    fi

    while true; do
        echo "🚀 启动 Xray (VLESS + Reality TCP :${SERVER_PORT})..."
        "$BIN_PATH" run -c config.json || true
        echo "⚠️ Xray 进程异常退出，2 秒后自动重新拉起..."
        sleep 2
    done
}

main() {
    download_binary
    ensure_keys
    write_config
    local server_ip
    server_ip=$(get_server_ip)
    print_connection_info "$server_ip"
    run_server
}

main "$@"
