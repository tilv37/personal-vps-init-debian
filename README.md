# Debian VPS Init

一套面向个人用途的 Debian 12/13 VPS 初始化脚本，重点是保守、安全、可重复执行。

## 适用场景

- 全新 amd64 Debian 12/13 VPS
- 通过 SSH 登录后在服务器本机执行
- 希望一次完成系统基线、安全加固、Docker 与 NPM 部署

## 你会得到什么

- 系统更新、常用运维工具、时区/Locale、chrony、自动安全更新
- 保守内核参数、Fail2ban、SSH 基础加固
- Docker CE + Buildx + Compose 插件
- Docker 兼容防火墙（iptables-nft + DOCKER-USER）
- Nginx Proxy Manager（默认管理端口仅绑定 127.0.0.1）
- 可选的 SSH 后置锁定流程（创建管理员并禁用 root/密码登录）

## 快速开始

```bash
chmod 700 vps-init.sh
./vps-init.sh init
```

## 常用命令

```bash
# 交互执行
./vps-init.sh init

# 非交互执行（适合自动化）
./vps-init.sh init --yes

# 导出本次参数为配置文件
./vps-init.sh init --write-config ./vps-init.config

# 复用配置文件无交互执行
./vps-init.sh init --config ./vps-init.config --yes

# 仅执行 SSH 后置加固
./vps-init.sh harden-ssh
```

## 文档导航

- 详细执行说明、前置条件、风险边界：[docs/script-manual.md](docs/script-manual.md)
- 安全与幂等策略说明：[docs/script-manual.md#幂等与保守策略](docs/script-manual.md#幂等与保守策略)
- 防火墙维护与端口模型：[docs/script-manual.md#防火墙维护](docs/script-manual.md#防火墙维护)

## 重要提示

- apt full-upgrade 和软件包安装不支持自动回滚
- 强烈建议先做服务商快照，再执行脚本
- 脚本偏保守：发现冲突环境会直接停止，不会自动清理现有防火墙或容器运行时
