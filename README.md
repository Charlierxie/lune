# Hysteria2 防断流 + 自动端口跳跃版（适配 Lunes Host / 翼龙面板）

基于 `eishare/tuic-hy2-node.js-python/main/hy2.sh` 深度改造，专门解决 **Lunes Host (`betadash.lunes.host`) 等无 root 翼龙面板容器** 下的**频繁断流**与**多端口自动跳跃**问题。

## 文件说明

- `hy2.sh`：增强版主脚本（内置 Python3 / Node.js 自适应用户态 UDP 多端口跳跃转发器 + 5 项防断流修复 + 崩溃自动重拉起守护）。
- `index.js`：Lunes Host **Node.js 容器**启动入口（自动清理 `\r` 换行并调用 `hy2.sh`）。
- `app.py`：Lunes Host **Python 容器**启动入口（自动清理 `\r` 换行并调用 `hy2.sh`）。
- `hy2_orig.sh`：从 GitHub 下载的原始脚本备份。

## Lunes Host 部署步骤

### 第一步：在面板申请额外端口（重要）
容器网络隔离决定了**只有面板分配给你的端口才能从外网连入**：
1. 打开你的 Lunes 服务器控制面板，进入 **Network（网络）** 页面。
2. 点击 **Create Allocation**，把套餐允许申请的额外端口全部创建出来（记下主端口和所有额外端口，例如：`21001`、`21005`、`21009`）。

### 第二步：启动运行（任选一种方式）

#### 方式 A：上传文件到面板 Files 根目录运行（最稳定，推荐）
- **如果你可修改面板 Startup 启动命令**：上传 `hy2.sh`，启动命令填：
  ```bash
  sed -i 's/\r$//' hy2.sh && bash hy2.sh 21001,21005,21009
  ```
- **如果是 Node.js 容器（默认运行 `index.js`）**：上传 `hy2.sh` 和 `index.js`，打开 `index.js` 把 `PORTS` 改为 `'21001,21005,21009'`，点击 **Start**。
- **如果是 Python 容器（默认运行 `app.py`）**：上传 `hy2.sh` 和 `app.py`，打开 `app.py` 把 `PORTS` 改为 `'21001,21005,21009'`，点击 **Start**。

#### 方式 B：放到你自己的 GitHub / Gist 用单行命令启动
把 `hy2.sh` 上传到你的 GitHub 仓库后，继续使用原来的命令格式（支持传入多个跳跃端口）：
```bash
curl -Ls <你的hy2.sh的Raw链接> | sed 's/\r$//' | bash -s -- 21001,21005,21009
```

### 第三步：导入防断流节点链接
启动后控制台与目录下生成的 `node_info.txt` 会输出带 `mport=` 与 `obfs=salamander` 的新节点链接，**请务必重新导入客户端替换旧节点**（因为开启了 Salamander 混淆与多端口跳跃）。
