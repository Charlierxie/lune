#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

die() { printf 'VLESS 启动失败：%s\n' "$*" >&2; exit 1; }

port=${1:-${SERVER_PORT:-3136}}
public_port=${VLESS_PUBLIC_PORT:-$port}
host=${2:-${VLESS_HOST:-${SERVER_IP:-}}}
sni=${SNI:-www.apple.com}
target=${REALITY_TARGET:-$sni:443}

valid_port() {
    [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}
valid_port "$port" && valid_port "$public_port" || die '端口必须为 1–65535。'
port=$((10#$port))
public_port=$((10#$public_port))
[[ $sni =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || die 'SNI 需要是域名。'
[[ $target =~ ^[A-Za-z0-9.-]+:[0-9]+$ || $target =~ ^\[[a-fA-F0-9:]+\]:[0-9]+$ ]] &&
    valid_port "${target##*:}" || die 'REALITY_TARGET 需要包含主机和端口。'
case "$host" in
    ''|0.0.0.0|::|'[::]') host=YOUR_SERVER_ADDRESS ;;
esac
host=${host#\[}
host=${host%\]}
[[ $host =~ ^[A-Za-z0-9_.:-]+$ ]] || die '公网地址只填写域名或 IP。'
if [[ $host == *:* ]]; then host="[$host]"; fi

version=v26.11.9
case "$(uname -m)" in
    x86_64|amd64)
        arch=64
        sha=b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82 ;;
    aarch64|arm64)
        arch=arm64-v8a
        sha=64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be ;;
    *) die '需要 Linux x86_64 或 ARM64 容器。' ;;
esac

state="$PWD/.vless-reality"
mkdir -p -- "$state"
if command -v flock >/dev/null 2>&1; then
    exec 9>"$state/start.lock"
    flock -n 9 || die '这个目录下已有另一个 VLESS 进程。'
fi
tmp=$(mktemp -d "$state/tmp.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

extract() {
    if command -v unzip >/dev/null 2>&1; then
        unzip -p "$1" xray
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, zipfile; sys.stdout.buffer.write(zipfile.ZipFile(sys.argv[1]).read("xray"))' "$1"
    elif command -v node >/dev/null 2>&1; then
        node - "$1" <<'NODE'
const fs = require("fs");
const zip = fs.readFileSync(process.argv[2]);
const inflate = require("zlib").inflateRawSync;
let end = zip.length - 22;
while (end >= 0 && zip.readUInt32LE(end) !== 0x06054b50) end--;
if (end < 0) throw Error("Invalid ZIP");
let entry = zip.readUInt32LE(end + 16);
for (let i = 0; i < zip.readUInt16LE(end + 10); i++) {
    const nameLength = zip.readUInt16LE(entry + 28);
    if (zip.toString("utf8", entry + 46, entry + 46 + nameLength) === "xray") {
        const offset = zip.readUInt32LE(entry + 42);
        const start = offset + 30 + zip.readUInt16LE(offset + 26) + zip.readUInt16LE(offset + 28);
        const data = zip.subarray(start, start + zip.readUInt32LE(entry + 20));
        fs.writeFileSync(1, zip.readUInt16LE(entry + 10) === 0 ? data : inflate(data));
        process.exit(0);
    }
    entry += 46 + nameLength + zip.readUInt16LE(entry + 30) + zip.readUInt16LE(entry + 32);
}
throw Error("Missing xray in ZIP");
NODE
    else
        die '需要 unzip、Python 3 或 Node.js 才能解压 Xray。'
    fi
}

xray="$state/xray-$version-$arch"
if [[ ! -x $xray ]] || ! "$xray" version >/dev/null 2>&1; then
    url="https://github.com/XTLS/Xray-core/releases/download/$version/Xray-linux-$arch.zip"
    curl -fLsS --retry 2 --connect-timeout 10 --max-time 120 -o "$tmp/xray.zip" "$url" ||
        die '容器无法下载 GitHub 上的 Xray。'
    printf '%s  %s\n' "$sha" "$tmp/xray.zip" | sha256sum -c - >/dev/null ||
        die 'Xray 压缩包 SHA-256 校验失败。'
    extract "$tmp/xray.zip" >"$tmp/xray" || die 'Xray 解压失败。'
    chmod 700 "$tmp/xray"
    "$tmp/xray" version >/dev/null || die 'Xray 无法在当前容器运行。'
    mv -f -- "$tmp/xray" "$xray"
fi

read_key() {
    awk -v name="$1" 'index($0, name "=") == 1 {
        value = substr($0, length(name) + 2)
        sub(/\r$/, "", value)
        sub(/^"/, "", value)
        sub(/"$/, "", value)
        print value
        exit
    }' "$2"
}

keys="$state/keys"
source_keys=$keys
if [[ ! -f $keys && -f .reality_keys ]]; then source_keys=.reality_keys; fi

if [[ -f $source_keys ]]; then
    uuid=$(read_key UUID "$source_keys")
    private=$(read_key PRIVATE_KEY "$source_keys")
    short=$(read_key SHORT_ID "$source_keys")
else
    uuid=$("$xray" uuid)
    private=$("$xray" x25519 | awk '$1 == "PrivateKey:" {print $2}')
    short=$(od -An -N4 -tx1 /dev/urandom | tr -d '[:space:]')
fi

[[ $uuid =~ ^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$ &&
   $private =~ ^[A-Za-z0-9_-]{43}$ &&
   $short =~ ^([a-fA-F0-9]{2}){1,8}$ ]] || die 'Reality 密钥文件格式有误。'
public=$("$xray" x25519 -i "$private" | awk '/^Password \(PublicKey\):/ {print $NF}')
[[ $public =~ ^[A-Za-z0-9_-]{43}$ ]] || die 'Xray 无法生成 Reality 公钥。'

cat >"$tmp/config.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "listen": "0.0.0.0", "port": $port, "protocol": "vless",
    "settings": {"clients": [{"id": "$uuid", "flow": "xtls-rprx-vision"}], "decryption": "none"},
    "streamSettings": {
      "network": "tcp", "security": "reality",
      "realitySettings": {
        "target": "$target", "serverNames": ["$sni"],
        "privateKey": "$private", "shortIds": ["$short"]
      }
    }
  }],
  "outbounds": [{"protocol": "freedom", "tag": "direct"}]
}
EOF

export GOGC=${GOGC:-50}
export GOMEMLIMIT=${GOMEMLIMIT:-64MiB}
"$xray" run -test -c "$tmp/config.json" || die 'Xray 配置校验失败。'

if [[ ! -f $keys ]]; then
    printf 'UUID=%s\nPRIVATE_KEY=%s\nSHORT_ID=%s\n' "$uuid" "$private" "$short" >"$tmp/keys"
    ln -- "$tmp/keys" "$keys" || die '密钥文件已由另一个进程创建，请重新启动。'
fi

uri="vless://$uuid@$host:$public_port?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$sni&fp=chrome&pbk=$public&sid=$short&type=tcp#VLESS-Reality-Lunes"
printf '%s\n' "$uri" >"$tmp/vless_node_info.txt"
mv -f -- "$tmp/vless_node_info.txt" "$state/vless_node_info.txt"
mv -f -- "$tmp/config.json" "$state/config.json"
printf '正在启动 Xray，监听 TCP %s。客户端链接：\n%s\n' "$port" "$uri"
rm -rf -- "$tmp"
trap - EXIT
exec "$xray" run -c "$state/config.json"
