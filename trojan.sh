#!/usr/bin/env bash
# -*- coding: utf-8 -*-
# Trojan + TLS 纯 TCP 极简防断流一键脚本（原生 IP 直连、无 Cloudflare、固定密码零密钥误差、100% 兼容所有客户端）
#
# 一键运行命令：
#   curl -Ls https://raw.githubusercontent.com/Charlierxie/lune/main/trojan.sh | sed 's/\r$//' | bash -s -- 3021

set -e

DEFAULT_PORT=3021
AUTH_PASSWORD="${AUTH_PASSWORD:-ieshare2025}"
SNI="${SNI:-www.bing.com}"
CERT_FILE="cert.pem"
KEY_FILE="key.pem"

if [ $# -ge 1 ] && [ -n "${1:-}" ]; then
    SERVER_PORT="${1%%,*}"
else
    SERVER_PORT="${SERVER_PORT:-$DEFAULT_PORT}"
fi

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
BIN_PATH="./xray"

extract_xray_binary() {
    local zip_file="$1"
    if command -v unzip >/dev/null 2>&1; then
        unzip -oq "$zip_file" xray
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c "import zipfile; zipfile.ZipFile('$zip_file').extract('xray')"
    elif command -v node >/dev/null 2>&1; then
        node -e '
const fs = require("fs"), zlib = require("zlib");
const buf = fs.readFileSync(process.argv[process.argv.length - 1]);
let eocd = buf.length - 22;
while (eocd >= 0 && buf.readUInt32LE(eocd) !== 0x06054b50) eocd--;
const cdCount = buf.readUInt16LE(eocd + 10);
let cdPos = buf.readUInt32LE(eocd + 16);
for (let i = 0; i < cdCount; i++) {
  const method = buf.readUInt16LE(cdPos + 10), compSize = buf.readUInt32LE(cdPos + 20);
  const nameLen = buf.readUInt16LE(cdPos + 28), extraLen = buf.readUInt16LE(cdPos + 30), commentLen = buf.readUInt16LE(cdPos + 32);
  const localOff = buf.readUInt32LE(cdPos + 42);
  const name = buf.slice(cdPos + 46, cdPos + 46 + nameLen).toString("utf8");
  if (name === "xray") {
    const dataStart = localOff + 30 + buf.readUInt16LE(localOff + 26) + buf.readUInt16LE(localOff + 28);
    const comp = buf.slice(dataStart, dataStart + compSize);
    fs.writeFileSync("xray", method === 0 ? comp : zlib.inflateRawSync(comp), { mode: 0o755 });
    process.exit(0);
  }
  cdPos += 46 + nameLen + extraLen + commentLen;
}
' "$zip_file"
    fi
}

if [ ! -f "$BIN_PATH" ] || [ ! -s "$BIN_PATH" ]; then
    curl -fL --retry 3 --connect-timeout 30 -o xray.zip "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_ARCH}.zip"
    extract_xray_binary xray.zip
    rm -f xray.zip
fi
chmod +x "$BIN_PATH"

if [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ]; then
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -days 3650 -keyout "$KEY_FILE" -out "$CERT_FILE" -subj "/CN=${SNI}" >/dev/null 2>&1
fi

cat > trojan.json <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${SERVER_PORT},
      "protocol": "trojan",
      "settings": {
        "clients": [
          {
            "password": "${AUTH_PASSWORD}"
          }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "tls",
        "tlsSettings": {
          "alpn": [
            "h2",
            "http/1.1"
          ],
          "certificates": [
            {
              "certificateFile": "${CERT_FILE}",
              "keyFile": "${KEY_FILE}"
            }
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

SERVER_IP=$(curl -fsSL --max-time 8 https://api.ipify.org 2>/dev/null || echo "23.156.136.115")
echo "=========================================================================="
echo "🎉 Trojan + TLS 纯 TCP 原生 IP 节点启动成功！"
echo "🌐 地址: ${SERVER_IP}:${SERVER_PORT} | 🔑 密码: ${AUTH_PASSWORD} | 🎭 SNI: ${SNI}"
echo "📱 节点链接:"
echo "trojan://${AUTH_PASSWORD}@${SERVER_IP}:${SERVER_PORT}?security=tls&sni=${SNI}&allowInsecure=1&insecure=1&type=tcp#Trojan-Lunes-原生IP"
echo "=========================================================================="

export GOGC=50
export GOMEMLIMIT="64MiB"
while true; do
    "$BIN_PATH" run -c trojan.json || true
    sleep 2
done
