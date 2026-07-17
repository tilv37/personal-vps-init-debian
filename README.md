# Debian 个人 VPS 一键初始化

本项目用于初始化一台全新的 `amd64` Debian 12（Bookworm）或 Debian 13（Trixie）VPS。脚本需要先通过 SSH 登录 VPS，再在 VPS 内执行；它不会从本地连接服务器，也不会创建、删除或重命名账号。

## 最终配置

- 首次执行 `apt full-upgrade`，结束时仅提示重启，不自动重启。
- 宿主机使用 `UTC` 时区和 `en_US.UTF-8` Locale。
- 没有现有 Swap 时创建 2 GB `/swapfile`，设置 `vm.swappiness=10`。
- 安装常用运维、现代命令行和网络诊断工具。
- 安装 Zsh 和 Oh My Zsh：
  - 直接克隆 Oh My Zsh 官方 GitHub 仓库，不执行远程安装脚本；
  - 使用 `robbyrussell` 主题；
  - 启用内置的 `git`、`docker`、`docker-compose` 插件；
  - 将当前 SSH 用户的默认 Shell 改为 Zsh；
  - 若已有 `.zshrc` 或 `.oh-my-zsh`，保留并跳过对应配置。
- 使用 `chrony` 同步时间。
- 内核支持时启用 BBR + fq；不安装第三方内核。
- SSH 公钥检查通过后关闭密码及键盘交互认证，关闭 X11 转发，并将单次认证尝试限制为 3 次。
- 安装 Fail2ban：10 分钟内失败 5 次，封禁 1 小时。
- 启用 Debian 自动安全更新，不自动重启。
- 使用 Docker 兼容的 `iptables-nft` 与 `DOCKER-USER` 链：
  - 主机 IPv4 入站开放当前 SSH TCP 端口、TCP 80 和 TCP 443；
  - IPv6 保持启用，但只开放 SSH 和必要的 ICMPv6；
  - Docker 容器的 IPv4 公网入口默认仅允许 TCP 80/443；
  - Docker 容器的 IPv6 公网入口默认拒绝。
- 从 Docker 官方 APT 仓库安装 Docker CE、Buildx 和 Compose 插件。
- Docker 使用 `local` 日志驱动并轮转日志；启用 `live-restore`。
- 将通过 `sudo` 启动脚本的普通用户加入 `docker` 组。直接以 root 执行时不修改其他用户组。
- 在 `/srv/docker/npm` 部署固定版本 `jc21/nginx-proxy-manager:2.15.1`：
  - 使用内置 SQLite；
  - 对公网发布 TCP 80/443；
  - 管理端口 81 仅绑定 `127.0.0.1`；
  - 创建外部 Docker 网络 `proxy`；
  - Compose 文件不保存初始管理员邮箱或密码；管理员信息仍会由 NPM 保存在本地 SQLite 数据库中。
- 限制 systemd journal 容量。
- 不修改 hostname，不配置备份、监控、VPN/代理服务或自动容器更新。

## 执行前提

1. 使用服务商控制台安装 Debian 12 或 13 的 amd64 版本。
2. 确认至少还有 4 GB 可用磁盘空间。
3. 先通过 SSH 登录 VPS。
4. 若计划关闭 SSH 密码登录，当前登录用户必须已有有效的 `~/.ssh/authorized_keys`。脚本无法确认公钥时会自动跳过 SSH 加固，而不会冒险锁死。
5. 最好保留服务商 Web/VNC/串口控制台作为救援通道。
6. 新机器不应已有 UFW、firewalld、活动的原生 nftables 服务、非 Docker CE 容器运行时或自定义 INPUT 规则。检测到冲突时脚本会停止，不会自动删除配置。
7. DNS 中需要反代的域名应有指向 VPS 公网 IPv4 的 A 记录。
8. 服务商防火墙入站应允许当前 SSH TCP 端口、TCP 80、TCP 443 和必要 ICMP，出站允许。

> `apt full-upgrade` 和软件包安装无法自动回滚。建议先使用服务商快照；快照不应替代长期异地备份。

## 执行方法

将 `vps-init.sh` 上传到 VPS，先人工阅读，再执行：

```bash
chmod 700 vps-init.sh
./vps-init.sh
```

非 root 用户可直接运行；脚本会通过 `sudo` 重新启动自身。若系统没有 `sudo`，请先切换到 root 后运行。

脚本会显示完整配置摘要。输入大写 `YES` 后才开始修改系统。确认用于自动化且已经审阅配置时，可使用：

```bash
./vps-init.sh --yes
```

执行日志保存在 `/var/log/vps-init-<UTC时间>.log`，权限为 `0600`。

首次 `full-upgrade`、拉取 Docker 镜像和 NPM 初始化可能需要数分钟。脚本结束后若提示需要重启，请在合适的维护窗口执行 `reboot`，随后重新登录。重新登录也会使 Zsh 默认 Shell和普通用户的 `docker` 组权限生效。

## 首次访问 Nginx Proxy Manager

NPM 管理端口不会暴露到公网。在本地终端建立 SSH 隧道：

```bash
ssh -L 8081:127.0.0.1:81 <SSH用户>@<VPS地址>
```

若 SSH 使用非 22 端口，增加 `-p <SSH端口>`。保持隧道连接，在本地浏览器打开：

- <http://127.0.0.1:8081>

首次启动可能需要一两分钟。使用页面中的初始化向导创建管理员，并使用唯一的强密码。

## 接入其他 Compose 服务

需要被 NPM 反代的 Web 服务加入外部 `proxy` 网络，但数据库、Redis 等内部组件不应加入。示例：

```yaml
services:
  app:
    image: example/app:1.0.0
    restart: unless-stopped
    networks:
      - default
      - proxy
    # 不需要向公网 ports 发布 Web 端口

networks:
  proxy:
    external: true
    name: proxy
```

在 NPM 的 Forward Hostname/IP 中填写 Compose 服务名（示例为 `app`），Forward Port 填容器内部监听端口。不同 Compose 项目共享 `proxy` 网络后可通过服务名通信。

不要把数据库加入 `proxy` 网络，也不要给只需被 NPM 访问的 Web 服务配置公网 `ports`。确实需要宿主机访问时优先绑定 `127.0.0.1`。

## 防火墙维护

配置文件为 `/etc/default/vps-firewall`，执行器为 `/usr/local/sbin/vps-firewall`。修改端口列表后执行：

```bash
sudo systemctl restart vps-host-firewall.service
sudo systemctl restart vps-docker-firewall.service
```

规则分为两类：

- `HOST_*`：宿主机自身监听端口。
- `DOCKER_*`：Docker 发布端口进入容器前的规则。

未来部署 WireGuard、其他 VPN 或非 HTTP 容器时，按 TCP/UDP 和 IPv4/IPv6 将端口加入对应列表。SSH 端口由脚本从 `sshd` 有效配置动态读取，无需手工加入列表。

Docker 的 `DOCKER-USER` 链看到的是经过 DNAT 后的容器目标端口。因此复杂的“宿主机端口与容器端口不同”映射需要额外使用 conntrack 原始目标条件，不能只把宿主机端口加入默认列表。

查看当前规则：

```bash
sudo iptables -S VPS-INPUT
sudo ip6tables -S VPS-INPUT
sudo iptables -S VPS-DOCKER-USER
```

## 常用维护

查看 NPM 状态和日志：

```bash
cd /srv/docker/npm
docker compose ps
docker compose logs --tail=100
```

手动更新 NPM 时，先阅读发行说明并修改 `compose.yaml` 中的明确版本，然后执行：

```bash
cd /srv/docker/npm
docker compose pull
docker compose up -d
docker image prune
```

更新 Oh My Zsh：

```bash
omz update
```

检查服务：

```bash
systemctl status docker fail2ban chrony --no-pager
sudo fail2ban-client status sshd
chronyc tracking
docker network inspect proxy
```

检查自动安全更新：

```bash
sudo unattended-upgrade --dry-run --debug
```

## 幂等与保守策略

脚本可以重复执行，但遵循保守策略：

- 已存在且由脚本管理的配置只有在内容变化时才更新，修改前生成带 UTC 时间戳的备份。
- 已有 Swap 不重复创建。
- 已有 `.zshrc` 或 `.oh-my-zsh` 不覆盖、不自动更新。
- 已有 `/srv/docker/npm/compose.yaml`、`docker-compose.yml` 或 `docker-compose.yaml` 不覆盖，但仍会校验并启动该 Compose 项目。
- 已有 NPM 数据目录不删除、不重置。
- 防火墙链会清空并重建脚本自己的规则，不重复追加，也不清空其他链。
- 检测到无法安全合并的系统、防火墙、Docker 或端口冲突时直接停止。

“可重复执行”不代表所有系统升级都可逆，也不代表第三方镜像永远兼容。重要变更前仍应做快照和异地备份。

## 尚未覆盖的风险

- 当前没有备份。至少应异地备份 `/srv/docker/npm/data` 与 `/srv/docker/npm/letsencrypt`，并定期验证恢复。
- 当前没有可用性监控或告警。
- Docker 组等价于 root 权限，只应加入可信管理员。
- NPM 是公网 HTTP/HTTPS 入口，应定期手动检查并升级到经过阅读和验证的明确版本。
- 主机防火墙不能替代服务商防火墙；两层规则应保持一致。
