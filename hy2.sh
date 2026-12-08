#!/usr/bin/env bash
# -*- coding: utf-8 -*-
# Hysteria2 防断流 + 自动端口跳跃增强版（专为 Lunes Host / 翼龙面板无 root 容器优化）
# 基于 eishare/tuic-hy2-node.js-python/main/hy2.sh 改造
#
# 用法示例：
#   1) 多端口跳跃（逗号或空格分隔面板 Network 页面分配的所有端口）：
#      bash hy2.sh 21001,21005,21009
#      bash hy2.sh 21001 21005 21009
#   2) 连续端口段跳跃：
#      bash hy2.sh 21001-21005
#   3) 一键远程管道运行：
#      curl -Ls <你的脚本Raw直链> | sed 's/\r$//' | bash -s -- 21001,21005,21009

set -e

# ==================== 可自定义默认配置 ====================
HYSTERIA_VERSION="${HYSTERIA_VERSION:-v2.6.5}"
DEFAULT_PORT="${DEFAULT_PORT:-22222}"          # 未检测到面板端口且未传参时的默认主端口
HOP_PORTS="${HOP_PORTS:-}"                     # 可在此直接填写面板额外分配的跳跃端口，如 "21005,21009"
AUTH_PASSWORD="${AUTH_PASSWORD:-ieshare2025}"  # 节点连接密码（建议修改）

# --- 防断流核心开关 ---
ENABLE_OBFS="${ENABLE_OBFS:-1}"                # 1=开启 Salamander 混淆（防运营商 DPI 识别掐断 UDP 流），0=关闭
OBFS_PASSWORD="${OBFS_PASSWORD:-${AUTH_PASSWORD}_salamander}"
MAX_BW="${MAX_BW:-}"                           # 留空=启用 BBR 拥塞控制（推荐，防 200Mbps 暴力发包触发断流）；如需限速可填 "50mbps"
DISABLE_PMTU="${DISABLE_PMTU:-true}"           # true=关闭路径 MTU 探测，彻底解决容器网桥/跨境 MTU 黑洞导致的假死断流
HOP_INTERVAL="${HOP_INTERVAL:-25}"             # 客户端建议端口跳跃间隔（秒）
MAX_USER_HOP_PORTS=64                          # 无 root 容器模式下最多同时监听的额外跳跃端口数（保护文件句柄与内存）

CERT_FILE="cert.pem"
KEY_FILE="key.pem"
SNI="${SNI:-www.bing.com}"
ALPN="h3"
# ==========================================================

echo "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"
echo "Hysteria2 防断流 + 用户态自动端口跳跃版（适配 Lunes Host / 翼龙面板容器）"
echo "支持传参示例: bash hy2.sh 主端口,跳跃端口2,跳跃端口3"
echo "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"

MAIN_PORT=""
EXTRA_PORTS=()
CLIENT_PORT_SPECS=()
RELAY_PID=""
HY2_PID=""

# ---------- 解析主端口与跳跃端口 ----------
add_port_unique() {
    local p="$1"
    if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
        echo "⚠️ 忽略无效端口号: $p"
        return
    fi
    if [ -z "$MAIN_PORT" ]; then
        MAIN_PORT="$p"
        return
    fi
    if [ "$p" = "$MAIN_PORT" ]; then
        return
    fi
    local existing
    for existing in "${EXTRA_PORTS[@]}"; do
        if [ "$existing" = "$p" ]; then
            return
        fi
    done
    if [ "${#EXTRA_PORTS[@]}" -ge "$MAX_USER_HOP_PORTS" ]; then
        return
    fi
    EXTRA_PORTS+=("$p")
}

parse_port_tokens() {
    local raw_input="$*"
    # 将空格统一替换为逗号
    raw_input="${raw_input// /,}"
    IFS=',' read -r -a tokens <<< "$raw_input"

    for token in "${tokens[@]}"; do
        token="${token//[[:space:]]/}"
        [ -z "$token" ] && continue

        if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            local start_p="${BASH_REMATCH[1]}"
            local end_p="${BASH_REMATCH[2]}"
            if [ "$start_p" -le "$end_p" ]; then
                CLIENT_PORT_SPECS+=("${start_p}-${end_p}")
                local cur="$start_p"
                local count=0
                while [ "$cur" -le "$end_p" ]; do
                    add_port_unique "$cur"
                    cur=$((cur + 1))
                    count=$((count + 1))
                    if [ "$count" -gt $((MAX_USER_HOP_PORTS + 1)) ]; then
                        echo "⚠️ 无 root 容器模式最多展开前 $((MAX_USER_HOP_PORTS + 1)) 个端口，避免耗尽容器资源。"
                        break
                    fi
                done
            fi
        elif [[ "$token" =~ ^[0-9]+$ ]]; then
            CLIENT_PORT_SPECS+=("$token")
            add_port_unique "$token"
        else
            echo "⚠️ 忽略无法识别的端口参数: $token"
        fi
    done
}

init_ports() {
    if [ $# -ge 1 ] && [ -n "${1:-}" ]; then
        parse_port_tokens "$@"
        if [ -n "$HOP_PORTS" ]; then
            parse_port_tokens "$HOP_PORTS"
        fi
    else
        local base_port="${SERVER_PORT:-$DEFAULT_PORT}"
        parse_port_tokens "$base_port"
        if [ -n "$HOP_PORTS" ]; then
            parse_port_tokens "$HOP_PORTS"
        fi
    fi

    if [ -z "$MAIN_PORT" ]; then
        MAIN_PORT="$DEFAULT_PORT"
    fi

    # 组装客户端多端口描述串
    ALL_PORTS_CSV="$MAIN_PORT"
    if [ "${#EXTRA_PORTS[@]}" -gt 0 ]; then
        local ep
        for ep in "${EXTRA_PORTS[@]}"; do
            ALL_PORTS_CSV="${ALL_PORTS_CSV},${ep}"
        done
    fi

    echo "✅ 主监听端口 (Hysteria2 直连): $MAIN_PORT"
    if [ "${#EXTRA_PORTS[@]}" -gt 0 ]; then
        echo "✅ 额外跳跃端口 (用户态零权限自动转发 -> 127.0.0.1:${MAIN_PORT}): ${EXTRA_PORTS[*]}"
    else
        echo "ℹ️ 当前仅检测到 1 个端口 ($MAIN_PORT)。"
        echo "   提示: 在 Lunes 面板 Network 页面点击 Create Allocation 申请额外端口后，"
        echo "   使用 'bash hy2.sh ${MAIN_PORT},额外端口1,额外端口2' 即可激活多端口跳跃！"
    fi
}

# ---------- 检测架构 ----------
arch_name() {
    local machine
    machine=$(uname -m | tr '[:upper:]' '[:lower:]')
    if [[ "$machine" == *"arm64"* ]] || [[ "$machine" == *"aarch64"* ]]; then
        echo "arm64"
    elif [[ "$machine" == *"x86_64"* ]] || [[ "$machine" == *"amd64"* ]]; then
        echo "amd64"
    else
        echo ""
    fi
}

ARCH=$(arch_name)
if [ -z "$ARCH" ]; then
    echo "❌ 无法识别 CPU 架构: $(uname -m)"
    exit 1
fi

BIN_NAME="hysteria-linux-${ARCH}"
BIN_PATH="./${BIN_NAME}"

# ---------- 下载二进制 ----------
download_binary() {
    if [ -f "$BIN_PATH" ] && [ -s "$BIN_PATH" ]; then
        chmod +x "$BIN_PATH" 2>/dev/null || true
        echo "✅ 二进制已存在，跳过下载: $BIN_PATH"
        return
    fi
    local url="https://github.com/apernet/hysteria/releases/download/app/${HYSTERIA_VERSION}/${BIN_NAME}"
    echo "⏳ 正在下载 Hysteria2 (${HYSTERIA_VERSION}): $url"
    curl -fL --retry 3 --connect-timeout 30 -o "$BIN_PATH" "$url"
    chmod +x "$BIN_PATH"
    echo "✅ 下载完成并设置可执行权限: $BIN_PATH"
}

# ---------- 生成自签证书 ----------
ensure_cert() {
    if [ -f "$CERT_FILE" ] && [ -f "$KEY_FILE" ]; then
        echo "✅ 发现现有证书，直接复用 cert.pem / key.pem。"
        return
    fi
    echo "🔑 未发现证书，正在生成自签 ECC 证书 (prime256v1)..."
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -days 3650 -keyout "$KEY_FILE" -out "$CERT_FILE" -subj "/CN=${SNI}" >/dev/null 2>&1
    echo "✅ 证书生成成功。"
}

# ---------- 生成防断流 server.yaml ----------
write_config() {
    local bw_block=""
    if [ -n "$MAX_BW" ]; then
        bw_block=$(cat <<EOF
bandwidth:
  up: "${MAX_BW}"
  down: "${MAX_BW}"
EOF
)
    fi

    local obfs_block=""
    if [ "$ENABLE_OBFS" = "1" ]; then
        obfs_block=$(cat <<EOF
obfs:
  type: salamander
  salamander:
    password: "${OBFS_PASSWORD}"
EOF
)
    fi

    cat > server.yaml <<EOF
listen: ":${MAIN_PORT}"
tls:
  cert: "$(pwd)/${CERT_FILE}"
  key: "$(pwd)/${KEY_FILE}"
  alpn:
    - "${ALPN}"
auth:
  type: "password"
  password: "${AUTH_PASSWORD}"
${bw_block}
${obfs_block}
quic:
  initStreamReceiveWindow: 524288
  maxStreamReceiveWindow: 2097152
  initConnReceiveWindow: 1048576
  maxConnReceiveWindow: 4194304
  maxIdleTimeout: 60s
  maxIncomingStreams: 256
  disablePathMTUDiscovery: ${DISABLE_PMTU}
EOF
    echo "✅ 已生成防断流配置 server.yaml（主端口=${MAIN_PORT}, 混淆=$( [ "$ENABLE_OBFS" = "1" ] && echo "Salamander开启" || echo "关闭" ), 禁用PMTU黑洞=${DISABLE_PMTU}）。"
}

# ---------- 写入并启动用户态 UDP 端口跳跃转发器 ----------
write_relay_scripts() {
    cat > .udp_hop_relay.py <<'PYEOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
超轻量单进程事件驱动 UDP 端口跳跃转发器（无需 root / iptables）
保留每客户端源端口独立会话，完美兼容 QUIC Connection Migration 路径验证
"""
import sys
import time
import socket
import selectors

def main():
    if len(sys.argv) < 3 or not sys.argv[2].strip():
        return
    main_port = int(sys.argv[1])
    extra_ports = [int(p) for p in sys.argv[2].split(",") if p.strip()]
    idle_timeout = 60.0
    max_sessions = 512

    sel = selectors.DefaultSelector()
    listen_socks = {}
    sessions = {}      # (client_addr, hop_port) -> [up_sock, last_active]
    up_map = {}        # fileno -> (up_sock, client_addr, hop_port)

    for hp in extra_ports:
        sock = None
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.setblocking(False)
            sock.bind(("0.0.0.0", hp))
            sel.register(sock, selectors.EVENT_READ, ("listen", hp))
            listen_socks[hp] = sock
            print(f"[UDP-Hop] 已监听跳跃端口 0.0.0.0:{hp} -> 127.0.0.1:{main_port}", flush=True)
        except OSError as e:
            print(f"[UDP-Hop] ⚠️ 端口 {hp} 绑定失败（请确认已在面板 Network 分配且未被占用）: {e}", flush=True)
            if sock:
                try:
                    sock.close()
                except OSError:
                    pass

    if not listen_socks:
        print("[UDP-Hop] ⚠️ 没有可用的额外跳跃端口，转发器退出（主端口仍正常工作）。", flush=True)
        return

    def close_session(key):
        info = sessions.pop(key, None)
        if not info:
            return
        up_sock = info[0]
        up_map.pop(up_sock.fileno(), None)
        try:
            sel.unregister(up_sock)
        except Exception:
            pass
        try:
            up_sock.close()
        except OSError:
            pass

    last_cleanup = time.monotonic()
    while True:
        events = sel.select(timeout=10.0)
        now = time.monotonic()

        for key_ev, _ in events:
            tag = key_ev.data
            if tag[0] == "listen":
                hp = tag[1]
                lsock = key_ev.fileobj
                try:
                    data, client_addr = lsock.recvfrom(65535)
                except OSError:
                    continue
                skey = (client_addr, hp)
                sess = sessions.get(skey)
                if sess is None:
                    if len(sessions) >= max_sessions:
                        oldest_key = min(sessions.items(), key=lambda kv: kv[1][1])[0]
                        close_session(oldest_key)
                    try:
                        up_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                        up_sock.setblocking(False)
                        up_sock.bind(("127.0.0.1", 0))
                        up_sock.connect(("127.0.0.1", main_port))
                        sel.register(up_sock, selectors.EVENT_READ, ("up", up_sock.fileno()))
                        sess = [up_sock, now]
                        sessions[skey] = sess
                        up_map[up_sock.fileno()] = (up_sock, client_addr, hp)
                    except OSError:
                        continue
                else:
                    sess[1] = now
                try:
                    sess[0].send(data)
                except OSError:
                    pass
            else:
                fd = tag[1]
                mapping = up_map.get(fd)
                if not mapping:
                    continue
                up_sock, client_addr, hp = mapping
                try:
                    reply = up_sock.recv(65535)
                except OSError:
                    continue
                skey = (client_addr, hp)
                if skey in sessions:
                    sessions[skey][1] = now
                lsock = listen_socks.get(hp)
                if lsock:
                    try:
                        lsock.sendto(reply, client_addr)
                    except OSError:
                        pass

        if now - last_cleanup >= 15.0:
            expired = [k for k, v in sessions.items() if now - v[1] > idle_timeout]
            for k in expired:
                close_session(k)
            last_cleanup = now

if __name__ == "__main__":
    main()
PYEOF

    cat > .udp_hop_relay.js <<'JSEOF'
#!/usr/bin/env node
/**
 * 超轻量单进程事件驱动 UDP 端口跳跃转发器 (Node.js 版，无需任何第三方依赖)
 */
const dgram = require('dgram');

const mainPort = parseInt(process.argv[2], 10);
const extraPorts = (process.argv[3] || '').split(',').map((s) => parseInt(s.trim(), 10)).filter(Boolean);
if (!mainPort || extraPorts.length === 0) process.exit(0);

const IDLE_TIMEOUT_MS = 60000;
const MAX_SESSIONS = 512;
const sessions = new Map(); // key -> { upSock, lastActive }
let activeListeners = 0;

function closeSession(key) {
  const sess = sessions.get(key);
  if (!sess) return;
  sessions.delete(key);
  try { sess.upSock.close(); } catch (_) {}
}

for (const hp of extraPorts) {
  const hopSock = dgram.createSocket({ type: 'udp4', reuseAddr: true });
  hopSock.on('error', (err) => {
    console.log(`[UDP-Hop] ⚠️ 端口 ${hp} 绑定失败（请确认已在面板 Network 分配且未被占用）: ${err.message}`);
    try { hopSock.close(); } catch (_) {}
  });
  hopSock.on('message', (msg, rinfo) => {
    const key = `${rinfo.address}:${rinfo.port}:${hp}`;
    let sess = sessions.get(key);
    if (!sess) {
      if (sessions.size >= MAX_SESSIONS) {
        let oldestKey = null;
        let oldestTime = Infinity;
        for (const [k, v] of sessions.entries()) {
          if (v.lastActive < oldestTime) {
            oldestTime = v.lastActive;
            oldestKey = k;
          }
        }
        if (oldestKey) closeSession(oldestKey);
      }
      const upSock = dgram.createSocket('udp4');
      upSock.on('error', () => {});
      upSock.on('message', (reply) => {
        const cur = sessions.get(key);
        if (cur) cur.lastActive = Date.now();
        hopSock.send(reply, rinfo.port, rinfo.address, () => {});
      });
      sess = { upSock, lastActive: Date.now() };
      sessions.set(key, sess);
    } else {
      sess.lastActive = Date.now();
    }
    sess.upSock.send(msg, mainPort, '127.0.0.1', () => {});
  });
  hopSock.bind(hp, '0.0.0.0', () => {
    activeListeners++;
    console.log(`[UDP-Hop] 已监听跳跃端口 0.0.0.0:${hp} -> 127.0.0.1:${mainPort}`);
  });
}

setInterval(() => {
  const now = Date.now();
  for (const [key, sess] of sessions.entries()) {
    if (now - sess.lastActive > IDLE_TIMEOUT_MS) {
      closeSession(key);
    }
  }
}, 15000).unref();
JSEOF
}

start_hop_relay() {
    if [ "${#EXTRA_PORTS[@]}" -eq 0 ]; then
        return
    fi

    local extra_csv
    extra_csv=$(IFS=','; echo "${EXTRA_PORTS[*]}")
    write_relay_scripts

    if command -v python3 >/dev/null 2>&1; then
        echo "🔀 检测到 Python3，启动用户态 UDP 多端口跳跃转发引擎..."
        python3 .udp_hop_relay.py "$MAIN_PORT" "$extra_csv" &
        RELAY_PID=$!
    elif command -v python >/dev/null 2>&1; then
        echo "🔀 检测到 Python，启动用户态 UDP 多端口跳跃转发引擎..."
        python .udp_hop_relay.py "$MAIN_PORT" "$extra_csv" &
        RELAY_PID=$!
    elif command -v node >/dev/null 2>&1; then
        echo "🔀 检测到 Node.js，启动用户态 UDP 多端口跳跃转发引擎..."
        node .udp_hop_relay.js "$MAIN_PORT" "$extra_csv" &
        RELAY_PID=$!
    else
        echo "⚠️ 容器内未找到 python3 或 node，无法启动额外端口转发，将仅使用主端口 $MAIN_PORT。"
    fi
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

# ---------- 输出并保存完整防断流节点信息 ----------
print_connection_info() {
    local ip="$1"
    local obfs_query=""
    local obfs_yaml_client=""
    local obfs_yaml_mihomo=""

    if [ "$ENABLE_OBFS" = "1" ]; then
        obfs_query="&obfs=salamander&obfs-password=${OBFS_PASSWORD}"
        obfs_yaml_client=$(cat <<EOF
obfs:
  type: salamander
  salamander:
    password: "${OBFS_PASSWORD}"
EOF
)
        obfs_yaml_mihomo=$(cat <<EOF
  obfs: salamander
  obfs-password: "${OBFS_PASSWORD}"
EOF
)
    fi

    local uri_mport=""
    local uri_inline=""
    if [ "${#EXTRA_PORTS[@]}" -gt 0 ]; then
        uri_mport="hysteria2://${AUTH_PASSWORD}@${ip}:${MAIN_PORT}/?mport=${ALL_PORTS_CSV}&sni=${SNI}&alpn=${ALPN}&insecure=1${obfs_query}#Hy2-Lunes-Hop"
        uri_inline="hysteria2://${AUTH_PASSWORD}@${ip}:${ALL_PORTS_CSV}/?sni=${SNI}&alpn=${ALPN}&insecure=1${obfs_query}#Hy2-Lunes-Hop"
    else
        uri_mport="hysteria2://${AUTH_PASSWORD}@${ip}:${MAIN_PORT}/?sni=${SNI}&alpn=${ALPN}&insecure=1${obfs_query}#Hy2-Lunes"
        uri_inline="$uri_mport"
    fi

    cat > node_info.txt <<EOF
==========================================================================
🎉 Hysteria2 防断流 + 自动端口跳跃部署成功！
==========================================================================
📋 服务器信息:
   🌐 IP 地址       : ${ip}
   🔌 主监听端口    : ${MAIN_PORT}
   🔀 全部可用端口  : ${ALL_PORTS_CSV}
   🔑 认证密码      : ${AUTH_PASSWORD}
   🛡️ Salamander混淆: $( [ "$ENABLE_OBFS" = "1" ] && echo "已开启 (密码: ${OBFS_PASSWORD})" || echo "未开启" )
   🩹 防断流优化    : BBR 拥塞控制 + 禁用 PMTU 黑洞 + 15s 保活心跳 + 进程崩溃自愈

📱 1. 通用节点链接（推荐 v2rayN / v2rayNG / NekoBox / Shadowrocket / Karing 导入）:
${uri_mport}

📱 2. 官方标准多端口链接（推荐 Hiddify / 官方客户端 导入）:
${uri_inline}

📄 3. Clash Meta (Mihomo / Clash Verge Rev / FlClash) 防断流节点配置:
- name: "Hy2-Lunes-Hop"
  type: hysteria2
  server: ${ip}
  port: ${MAIN_PORT}
  ports: "${ALL_PORTS_CSV}"
  hop-interval: "15-30"
  password: "${AUTH_PASSWORD}"
${obfs_yaml_mihomo}
  sni: "${SNI}"
  alpn:
    - "${ALPN}"
  skip-cert-verify: true

📄 4. Hysteria2 官方客户端配置文件 (client.yaml):
server: "${ip}:${ALL_PORTS_CSV}"
auth: "${AUTH_PASSWORD}"
${obfs_yaml_client}
tls:
  sni: "${SNI}"
  alpn: ["${ALPN}"]
  insecure: true
transport:
  udp:
    hopInterval: ${HOP_INTERVAL}s
quic:
  initStreamReceiveWindow: 524288
  maxStreamReceiveWindow: 2097152
  initConnReceiveWindow: 1048576
  maxConnReceiveWindow: 4194304
  maxIdleTimeout: 60s
  keepAlivePeriod: 15s
  disablePathMTUDiscovery: true
socks5:
  listen: 127.0.0.1:1080
http:
  listen: 127.0.0.1:8080
==========================================================================
EOF

    cat node_info.txt
    echo "💾 以上连接信息已同步保存至当前目录 node_info.txt，随时可在面板 Files 查看。"
}

# ---------- 容器低内存自适应调优 ----------
configure_go_runtime() {
    export GOGC="${GOGC:-50}"
    if [ -z "${GOMEMLIMIT:-}" ]; then
        local mem_mb="${SERVER_MEMORY:-0}"
        if [[ "$mem_mb" =~ ^[0-9]+$ ]] && [ "$mem_mb" -gt 0 ]; then
            local limit_mb=$(( mem_mb * 65 / 100 ))
            [ "$limit_mb" -lt 36 ] && limit_mb=36
            export GOMEMLIMIT="${limit_mb}MiB"
        else
            export GOMEMLIMIT="64MiB"
        fi
    fi
    echo "🧠 Go 内存保护已启用: GOGC=${GOGC}, GOMEMLIMIT=${GOMEMLIMIT}"
}

# ---------- 信号清理与双进程守护看门狗 ----------
cleanup() {
    echo "🛑 收到退出信号，正在停止服务..."
    if [ -n "${HY2_PID:-}" ] && kill -0 "$HY2_PID" 2>/dev/null; then
        kill "$HY2_PID" 2>/dev/null || true
    fi
    if [ -n "${RELAY_PID:-}" ] && kill -0 "$RELAY_PID" 2>/dev/null; then
        kill "$RELAY_PID" 2>/dev/null || true
    fi
    exit 0
}

trap cleanup INT TERM

run_with_watchdog() {
    configure_go_runtime
    start_hop_relay

    while true; do
        # 如果跳跃转发器意外退出，自动重新拉起
        if [ "${#EXTRA_PORTS[@]}" -gt 0 ] && [ -n "${RELAY_PID:-}" ]; then
            if ! kill -0 "$RELAY_PID" 2>/dev/null; then
                echo "⚠️ [Watchdog] 检测到 UDP 端口跳跃转发器退出，正在自动重启..."
                start_hop_relay
            fi
        fi

        echo "🚀 启动 Hysteria2 服务器 (监听端口 :${MAIN_PORT})..."
        "$BIN_PATH" server -c server.yaml &
        HY2_PID=$!
        wait "$HY2_PID" || true
        echo "⚠️ [Watchdog] Hysteria2 进程异常退出，2 秒后自动重拉起以防掉线..."
        sleep 2
    done
}

# ---------- 主入口 ----------
main() {
    init_ports "$@"
    download_binary
    ensure_cert
    write_config
    local server_ip
    server_ip=$(get_server_ip)
    print_connection_info "$server_ip"
    run_with_watchdog
}

main "$@"
