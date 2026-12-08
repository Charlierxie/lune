#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
适配 Lunes Host (betadash.lunes.host) Python 容器启动入口
在下方 PORTS 填写面板 Network 页面分配给你的全部端口（第一个为主端口，其余为跳跃端口）
"""
import os
import signal
import subprocess
import sys

# 示例: "21001,21005,21009"；留空则自动读取面板默认 SERVER_PORT 与 hy2.sh 内的 HOP_PORTS
PORTS = os.environ.get("PORTS", "")

script_path = "./hy2.sh"
with open(script_path, "rb") as f:
    raw = f.read().replace(b"\r\n", b"\n")
with open(script_path, "wb") as f:
    f.write(raw)
os.chmod(script_path, 0o755)

cmd = ["bash", script_path] + ([PORTS] if PORTS else [])
proc = subprocess.Popen(cmd)

def _forward_sig(signum, _frame):
    proc.terminate()

signal.signal(signal.SIGINT, _forward_sig)
signal.signal(signal.SIGTERM, _forward_sig)
sys.exit(proc.wait())
