// 适配 Lunes Host (betadash.lunes.host) Node.js 容器启动入口
// 在下方 PORTS 填写面板 Network 页面分配给你的全部端口（第一个为主端口，其余为跳跃端口）
const fs = require('fs');
const { spawn } = require('child_process');

// 示例: '21001,21005,21009'；留空则自动读取面板默认 SERVER_PORT 与 hy2.sh 内的 HOP_PORTS
const PORTS = process.env.PORTS || '';

// 自动去除 Windows 换行符 (\r) 并赋予执行权限
const scriptPath = './hy2.sh';
const content = fs.readFileSync(scriptPath, 'utf8').replace(/\r\n/g, '\n');
fs.writeFileSync(scriptPath, content, { mode: 0o755 });

const args = PORTS ? [scriptPath, PORTS] : [scriptPath];
const child = spawn('bash', args, { stdio: 'inherit' });

child.on('exit', (code) => process.exit(code ?? 0));
process.on('SIGINT', () => child.kill('SIGINT'));
process.on('SIGTERM', () => child.kill('SIGTERM'));
