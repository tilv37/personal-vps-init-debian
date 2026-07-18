#!/usr/bin/env bash
# Debian 12/13 personal VPS bootstrap
# Version: 1.0.0

set -Eeuo pipefail
IFS=$'\n\t'
umask 027

readonly SCRIPT_VERSION="1.0.0"
readonly DEFAULT_NPM_IMAGE="jc21/nginx-proxy-manager:2.15.1"
readonly DEFAULT_SERVICE_ROOT="/srv/docker"
readonly DEFAULT_PROXY_NETWORK="proxy"
NPM_IMAGE="$DEFAULT_NPM_IMAGE"
SERVICE_ROOT="$DEFAULT_SERVICE_ROOT"
PROXY_NETWORK="$DEFAULT_PROXY_NETWORK"
NPM_DIR="${SERVICE_ROOT}/npm"
NPM_COMPOSE_FILE="${NPM_DIR}/compose.yaml"
readonly SWAP_FILE="/swapfile"
readonly DEFAULT_SWAP_SIZE_MB=2048
SWAP_SIZE_MB="$DEFAULT_SWAP_SIZE_MB"
readonly LOG_DIR="/var/log"
readonly FIREWALL_CONFIG="/etc/default/vps-firewall"
readonly FIREWALL_HELPER="/usr/local/sbin/vps-firewall"
readonly OH_MY_ZSH_REPOSITORY="https://github.com/ohmyzsh/ohmyzsh.git"

ASSUME_YES=false
RUN_FULL_UPGRADE=true
DEPLOY_NPM=true
TIMEZONE="UTC"
SYSTEM_LOCALE="en_US.UTF-8"
POST_INIT_SSH_LOCKDOWN=false
POST_INIT_ADMIN_USER=""
POST_INIT_SSH_PUBKEY=""
FIREWALL_HOST_IPV4_TCP_PORTS="80 443"
FIREWALL_HOST_IPV4_UDP_PORTS=""
FIREWALL_HOST_IPV6_TCP_PORTS=""
FIREWALL_HOST_IPV6_UDP_PORTS=""
FIREWALL_DOCKER_IPV4_TCP_PORTS="80 443"
FIREWALL_DOCKER_IPV4_UDP_PORTS=""
FIREWALL_DOCKER_IPV6_TCP_PORTS=""
FIREWALL_DOCKER_IPV6_UDP_PORTS=""
FIREWALL_PUBLIC_INTERFACES=""
SUBCOMMAND="init"
CONFIG_FILE=""
WRITE_CONFIG_FILE=""
LOG_FILE=""
TARGET_USER="root"
TARGET_HOME="/root"
SSH_KEY_VERIFIED=false
SSH_PORTS=()
STEP="启动"

usage() {
    cat <<'EOF'
用法: ./vps-init.sh [init|harden-ssh] [选项]

为 amd64 Debian 12/13 初始化个人 Docker VPS，并部署 Nginx Proxy Manager。

子命令:
  init            初始化 VPS（默认）
  harden-ssh      仅执行 SSH 后置加固向导

选项:
  -y, --yes                 跳过执行前的确认（仍执行所有安全检查）
  --config <file>           从配置文件读取参数
  --write-config <file>     将本次参数写入配置文件
  -h, --help                显示帮助
  -V, --version             显示版本
EOF
}

refresh_paths() {
    NPM_DIR="${SERVICE_ROOT}/npm"
    NPM_COMPOSE_FILE="${NPM_DIR}/compose.yaml"
}

parse_args() {
    local args=()
    while (( $# > 0 )); do
        case "$1" in
            init|harden-ssh)
                SUBCOMMAND="$1"
                shift
                ;;
            -y|--yes)
                ASSUME_YES=true
                shift
                ;;
            --config)
                [[ $# -ge 2 ]] || die "--config 需要文件路径参数。"
                CONFIG_FILE="$2"
                shift 2
                ;;
            --write-config)
                [[ $# -ge 2 ]] || die "--write-config 需要文件路径参数。"
                WRITE_CONFIG_FILE="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -V|--version)
                printf '%s\n' "$SCRIPT_VERSION"
                exit 0
                ;;
            --)
                shift
                while (( $# > 0 )); do
                    args+=("$1")
                    shift
                done
                ;;
            *)
                args+=("$1")
                shift
                ;;
        esac
    done

    (( ${#args[@]} == 0 )) || die "未知参数: $(join_by ' ' "${args[@]}")"
}

if (( EUID != 0 )); then
    if command -v sudo >/dev/null 2>&1; then
        exec sudo -- bash "${BASH_SOURCE[0]}" "$@"
    fi
    printf '错误: 此脚本需要 root 权限，且系统未安装 sudo。\n' >&2
    exit 1
fi

mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/vps-init-$(date -u +%Y%m%dT%H%M%SZ).log"
touch "$LOG_FILE"
chmod 0600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

log()  { printf '\n\033[1;32m[+]\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[错误] %s\033[0m\n' "$*" >&2; exit 1; }

on_error() {
    local exit_code=$?
    printf '\n\033[1;31m[失败]\033[0m 步骤“%s”在第 %s 行退出，状态码 %s。\n' \
        "$STEP" "${BASH_LINENO[0]:-未知}" "$exit_code" >&2
    printf '完整日志: %s\n' "$LOG_FILE" >&2
    exit "$exit_code"
}
trap on_error ERR

set_step() {
    STEP="$1"
    log "$STEP"
}

parse_bool() {
    local value="${1:-}"
    case "${value,,}" in
        1|yes|y|true|on) return 0 ;;
        0|no|n|false|off) return 1 ;;
        *) die "无法识别布尔值: $value" ;;
    esac
}

validate_port_list() {
    local value="${1:-}"
    local port
    local saved_ifs="$IFS"
    IFS=' '
    for port in $value; do
        [[ -z "$port" ]] && continue
        [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) \
            || die "端口列表中存在非法端口: $port"
    done
    IFS="$saved_ifs"
}

load_config_file() {
    local file="$1"
    [[ -r "$file" ]] || die "配置文件不可读: $file"

    # shellcheck disable=SC1090
    source "$file"

    [[ -n "${CFG_SWAP_SIZE_MB:-}" ]] && SWAP_SIZE_MB="$CFG_SWAP_SIZE_MB"
    if [[ -n "${CFG_RUN_FULL_UPGRADE:-}" ]]; then
        if parse_bool "$CFG_RUN_FULL_UPGRADE"; then RUN_FULL_UPGRADE=true; else RUN_FULL_UPGRADE=false; fi
    fi
    if [[ -n "${CFG_DEPLOY_NPM:-}" ]]; then
        if parse_bool "$CFG_DEPLOY_NPM"; then DEPLOY_NPM=true; else DEPLOY_NPM=false; fi
    fi
    [[ -n "${CFG_TIMEZONE:-}" ]] && TIMEZONE="$CFG_TIMEZONE"
    [[ -n "${CFG_SYSTEM_LOCALE:-}" ]] && SYSTEM_LOCALE="$CFG_SYSTEM_LOCALE"
    [[ -n "${CFG_SERVICE_ROOT:-}" ]] && SERVICE_ROOT="$CFG_SERVICE_ROOT"
    [[ -n "${CFG_PROXY_NETWORK:-}" ]] && PROXY_NETWORK="$CFG_PROXY_NETWORK"
    [[ -n "${CFG_NPM_IMAGE:-}" ]] && NPM_IMAGE="$CFG_NPM_IMAGE"
    if [[ -n "${CFG_POST_INIT_SSH_LOCKDOWN:-}" ]]; then
        if parse_bool "$CFG_POST_INIT_SSH_LOCKDOWN"; then
            POST_INIT_SSH_LOCKDOWN=true
        else
            POST_INIT_SSH_LOCKDOWN=false
        fi
    fi
    [[ -n "${CFG_POST_INIT_ADMIN_USER:-}" ]] && POST_INIT_ADMIN_USER="$CFG_POST_INIT_ADMIN_USER"
    [[ -n "${CFG_POST_INIT_SSH_PUBKEY:-}" ]] && POST_INIT_SSH_PUBKEY="$CFG_POST_INIT_SSH_PUBKEY"

    [[ -n "${CFG_FIREWALL_HOST_IPV4_TCP_PORTS:-}" ]] && FIREWALL_HOST_IPV4_TCP_PORTS="$CFG_FIREWALL_HOST_IPV4_TCP_PORTS"
    [[ -n "${CFG_FIREWALL_HOST_IPV4_UDP_PORTS:-}" ]] && FIREWALL_HOST_IPV4_UDP_PORTS="$CFG_FIREWALL_HOST_IPV4_UDP_PORTS"
    [[ -n "${CFG_FIREWALL_HOST_IPV6_TCP_PORTS:-}" ]] && FIREWALL_HOST_IPV6_TCP_PORTS="$CFG_FIREWALL_HOST_IPV6_TCP_PORTS"
    [[ -n "${CFG_FIREWALL_HOST_IPV6_UDP_PORTS:-}" ]] && FIREWALL_HOST_IPV6_UDP_PORTS="$CFG_FIREWALL_HOST_IPV6_UDP_PORTS"
    [[ -n "${CFG_FIREWALL_DOCKER_IPV4_TCP_PORTS:-}" ]] && FIREWALL_DOCKER_IPV4_TCP_PORTS="$CFG_FIREWALL_DOCKER_IPV4_TCP_PORTS"
    [[ -n "${CFG_FIREWALL_DOCKER_IPV4_UDP_PORTS:-}" ]] && FIREWALL_DOCKER_IPV4_UDP_PORTS="$CFG_FIREWALL_DOCKER_IPV4_UDP_PORTS"
    [[ -n "${CFG_FIREWALL_DOCKER_IPV6_TCP_PORTS:-}" ]] && FIREWALL_DOCKER_IPV6_TCP_PORTS="$CFG_FIREWALL_DOCKER_IPV6_TCP_PORTS"
    [[ -n "${CFG_FIREWALL_DOCKER_IPV6_UDP_PORTS:-}" ]] && FIREWALL_DOCKER_IPV6_UDP_PORTS="$CFG_FIREWALL_DOCKER_IPV6_UDP_PORTS"
    [[ -n "${CFG_FIREWALL_PUBLIC_INTERFACES:-}" ]] && FIREWALL_PUBLIC_INTERFACES="$CFG_FIREWALL_PUBLIC_INTERFACES"

    [[ "$SWAP_SIZE_MB" =~ ^[0-9]+$ ]] || die "CFG_SWAP_SIZE_MB 必须为数字。"
    (( SWAP_SIZE_MB >= 0 )) || die "CFG_SWAP_SIZE_MB 不能小于 0。"

    validate_port_list "$FIREWALL_HOST_IPV4_TCP_PORTS"
    validate_port_list "$FIREWALL_HOST_IPV4_UDP_PORTS"
    validate_port_list "$FIREWALL_HOST_IPV6_TCP_PORTS"
    validate_port_list "$FIREWALL_HOST_IPV6_UDP_PORTS"
    validate_port_list "$FIREWALL_DOCKER_IPV4_TCP_PORTS"
    validate_port_list "$FIREWALL_DOCKER_IPV4_UDP_PORTS"
    validate_port_list "$FIREWALL_DOCKER_IPV6_TCP_PORTS"
    validate_port_list "$FIREWALL_DOCKER_IPV6_UDP_PORTS"

    refresh_paths
}

write_config_file() {
    local file="$1"
    set_step "写入配置文件"
    install_content "$file" 0600 <<EOF
# Generated by vps-init.sh ${SCRIPT_VERSION}
CFG_SWAP_SIZE_MB=${SWAP_SIZE_MB}
CFG_RUN_FULL_UPGRADE=${RUN_FULL_UPGRADE}
CFG_DEPLOY_NPM=${DEPLOY_NPM}
CFG_TIMEZONE=${TIMEZONE}
CFG_SYSTEM_LOCALE=${SYSTEM_LOCALE}
CFG_SERVICE_ROOT=${SERVICE_ROOT}
CFG_PROXY_NETWORK=${PROXY_NETWORK}
CFG_NPM_IMAGE=${NPM_IMAGE}
CFG_FIREWALL_HOST_IPV4_TCP_PORTS="${FIREWALL_HOST_IPV4_TCP_PORTS}"
CFG_FIREWALL_HOST_IPV4_UDP_PORTS="${FIREWALL_HOST_IPV4_UDP_PORTS}"
CFG_FIREWALL_HOST_IPV6_TCP_PORTS="${FIREWALL_HOST_IPV6_TCP_PORTS}"
CFG_FIREWALL_HOST_IPV6_UDP_PORTS="${FIREWALL_HOST_IPV6_UDP_PORTS}"
CFG_FIREWALL_DOCKER_IPV4_TCP_PORTS="${FIREWALL_DOCKER_IPV4_TCP_PORTS}"
CFG_FIREWALL_DOCKER_IPV4_UDP_PORTS="${FIREWALL_DOCKER_IPV4_UDP_PORTS}"
CFG_FIREWALL_DOCKER_IPV6_TCP_PORTS="${FIREWALL_DOCKER_IPV6_TCP_PORTS}"
CFG_FIREWALL_DOCKER_IPV6_UDP_PORTS="${FIREWALL_DOCKER_IPV6_UDP_PORTS}"
CFG_FIREWALL_PUBLIC_INTERFACES="${FIREWALL_PUBLIC_INTERFACES}"
CFG_POST_INIT_SSH_LOCKDOWN=${POST_INIT_SSH_LOCKDOWN}
CFG_POST_INIT_ADMIN_USER=${POST_INIT_ADMIN_USER}
CFG_POST_INIT_SSH_PUBKEY='${POST_INIT_SSH_PUBKEY}'
EOF
    info "已写入配置文件: $file"
}

prompt_default() {
    local prompt="$1"
    local default="$2"
    local value
    read -r -p "$prompt [$default]: " value
    if [[ -z "$value" ]]; then
        printf '%s' "$default"
    else
        printf '%s' "$value"
    fi
}

prompt_yes_no() {
    local prompt="$1"
    local default="$2"
    local value
    while true; do
        read -r -p "$prompt [$default]: " value
        value="${value:-$default}"
        case "${value,,}" in
            y|yes) return 0 ;;
            n|no) return 1 ;;
            *) warn "请输入 yes 或 no。" ;;
        esac
    done
}

prompt_admin_user() {
    local value
    while true; do
        read -r -p "输入用于 SSH 锁定的管理员用户名: " value
        [[ -n "$value" ]] || { warn "用户名不能为空。"; continue; }
        if [[ "$value" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]]; then
            POST_INIT_ADMIN_USER="$value"
            return 0
        fi
        warn "用户名格式无效，例如 admin。"
    done
}

prompt_pubkey() {
    local value
    while true; do
        read -r -p "粘贴 SSH 公钥（单行）: " value
        [[ -n "$value" ]] || { warn "公钥不能为空。"; continue; }
        if [[ "$value" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$ ]]; then
            POST_INIT_SSH_PUBKEY="$value"
            return 0
        fi
        warn "公钥格式看起来无效，请粘贴完整单行公钥。"
    done
}

interactive_wizard() {
    set_step "交互式参数向导"
    [[ -t 0 ]] || die "当前不是交互终端，无法执行向导。请使用 --config 或 --yes。"

    RUN_FULL_UPGRADE=true
    DEPLOY_NPM=true

    local value
    if prompt_yes_no "是否执行 apt full-upgrade" "yes"; then RUN_FULL_UPGRADE=true; else RUN_FULL_UPGRADE=false; fi
    value="$(prompt_default "Swap 大小（MB，0 表示跳过创建）" "$SWAP_SIZE_MB")"
    [[ "$value" =~ ^[0-9]+$ ]] || die "Swap 大小必须是数字。"
    SWAP_SIZE_MB="$value"
    TIMEZONE="$(prompt_default "时区" "$TIMEZONE")"
    SYSTEM_LOCALE="$(prompt_default "Locale" "$SYSTEM_LOCALE")"
    SERVICE_ROOT="$(prompt_default "服务根目录" "$SERVICE_ROOT")"
    PROXY_NETWORK="$(prompt_default "Docker 反代网络名" "$PROXY_NETWORK")"

    FIREWALL_HOST_IPV4_TCP_PORTS="$(prompt_default "主机 IPv4 TCP 放行端口（空格分隔）" "$FIREWALL_HOST_IPV4_TCP_PORTS")"
    FIREWALL_DOCKER_IPV4_TCP_PORTS="$(prompt_default "Docker IPv4 TCP 放行端口（空格分隔）" "$FIREWALL_DOCKER_IPV4_TCP_PORTS")"
    validate_port_list "$FIREWALL_HOST_IPV4_TCP_PORTS"
    validate_port_list "$FIREWALL_DOCKER_IPV4_TCP_PORTS"

    if prompt_yes_no "是否部署 Nginx Proxy Manager" "yes"; then
        DEPLOY_NPM=true
        NPM_IMAGE="$(prompt_default "NPM 镜像版本" "$NPM_IMAGE")"
    else
        DEPLOY_NPM=false
    fi

    if prompt_yes_no "初始化完成后是否执行 SSH 锁定（禁用 root 和密码登录）" "no"; then
        POST_INIT_SSH_LOCKDOWN=true
        prompt_admin_user
        prompt_pubkey
    else
        POST_INIT_SSH_LOCKDOWN=false
        POST_INIT_ADMIN_USER=""
        POST_INIT_SSH_PUBKEY=""
    fi

    if [[ -z "$WRITE_CONFIG_FILE" ]]; then
        if prompt_yes_no "是否把当前参数保存为配置文件" "yes"; then
            WRITE_CONFIG_FILE="$(prompt_default "配置文件路径" "./vps-init.config")"
        fi
    fi

    refresh_paths
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

backup_file() {
    local path="$1"
    if [[ -e "$path" || -L "$path" ]]; then
        local backup
        backup="${path}.bak.$(date -u +%Y%m%dT%H%M%SZ)"
        cp -a -- "$path" "$backup"
        info "已备份: $backup"
    fi
}

# 从标准输入读取完整内容，仅在内容变化时安装文件。
install_content() {
    local path="$1"
    local mode="$2"
    local owner="${3:-root}"
    local group="${4:-root}"
    local tmp staged
    tmp="$(mktemp)"
    cat > "$tmp"

    if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then
        rm -f "$tmp"
        return 0
    fi

    mkdir -p "$(dirname "$path")"
    backup_file "$path"
    staged="$(mktemp "${path}.tmp.XXXXXX")"
    install -m "$mode" -o "$owner" -g "$group" "$tmp" "$staged"
    mv -f -- "$staged" "$path"
    rm -f "$tmp"
}

join_by() {
    local delimiter="$1"
    shift
    local first=true item
    for item in "$@"; do
        if "$first"; then
            printf '%s' "$item"
            first=false
        else
            printf '%s%s' "$delimiter" "$item"
        fi
    done
}

get_target_user() {
    if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]] && id "$SUDO_USER" >/dev/null 2>&1; then
        TARGET_USER="$SUDO_USER"
    else
        TARGET_USER="root"
    fi

    TARGET_HOME="$(getent passwd "$TARGET_USER" | awk -F: '{print $6}')"
    [[ -n "$TARGET_HOME" && -d "$TARGET_HOME" ]] || die "无法确定用户 $TARGET_USER 的主目录。"
}

get_ssh_ports() {
    local port
    local -A seen=()
    SSH_PORTS=()

    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        port="$(awk '{print $4}' <<<"$SSH_CONNECTION")"
        if [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )); then
            SSH_PORTS+=("$port")
            seen["$port"]=1
        fi
    fi

    if command_exists sshd; then
        while read -r port; do
            if [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) \
                && [[ -z "${seen[$port]:-}" ]]; then
                SSH_PORTS+=("$port")
                seen["$port"]=1
            fi
        done < <(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}')
    fi

    if (( ${#SSH_PORTS[@]} == 0 )); then
        SSH_PORTS=(22)
    fi
}

has_authorized_key() {
    local candidate line
    local candidates=(
        "${TARGET_HOME}/.ssh/authorized_keys"
        "${TARGET_HOME}/.ssh/authorized_keys2"
    )

    for candidate in "${candidates[@]}"; do
        [[ -f "$candidate" && -r "$candidate" ]] || continue
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*# || -z "${line//[[:space:]]/}" ]] && continue
            if [[ "$line" =~ (^|[[:space:]])(ssh-(rsa|ed25519)|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)[[:space:]]+[A-Za-z0-9+/=]+ ]]; then
                return 0
            fi
        done < "$candidate"
    done
    return 1
}

check_foreign_firewalls() {
    local service
    for service in ufw firewalld; do
        if systemctl is-active --quiet "$service" 2>/dev/null; then
            die "检测到活动的 $service。为避免覆盖现有防火墙，请先明确迁移策略后再执行。"
        fi
    done

    if systemctl is-active --quiet nftables 2>/dev/null; then
        die "检测到活动的原生 nftables 服务。Docker 初始化采用 iptables-nft，请先停用或迁移现有规则。"
    fi

    if command_exists iptables; then
        local foreign
        foreign="$(iptables -w 5 -S INPUT 2>/dev/null \
            | grep '^-A INPUT ' \
            | grep -Ev -- '(-j VPS-INPUT|-j f2b-|^-A INPUT -j (DOCKER|DOCKER-USER))' || true)"
        [[ -z "$foreign" ]] || die "INPUT 链已有非本脚本规则，拒绝覆盖。现有规则: $foreign"
    fi
}

check_environment() {
    [[ -r /etc/os-release ]] || die "无法识别操作系统。"
    # shellcheck disable=SC1091
    source /etc/os-release

    [[ "${ID:-}" == "debian" ]] || die "仅支持 Debian，当前系统为 ${PRETTY_NAME:-未知}。"
    case "${VERSION_ID:-}" in
        12|13) ;;
        *) die "仅支持 Debian 12/13，当前版本为 ${VERSION_ID:-未知}。" ;;
    esac
    [[ "$(dpkg --print-architecture)" == "amd64" ]] || die "仅支持 amd64 架构。"
    [[ -d /run/systemd/system ]] || die "未检测到 systemd；此脚本不支持容器化 Debian 或非 systemd 环境。"

    get_target_user
    get_ssh_ports
    if has_authorized_key; then
        SSH_KEY_VERIFIED=true
    fi

    check_foreign_firewalls

    local free_mb
    free_mb="$(df -Pm / | awk 'NR == 2 {print $4}')"
    [[ "$free_mb" =~ ^[0-9]+$ ]] || die "无法读取根文件系统剩余空间。"
    (( free_mb >= 4096 )) || die "根文件系统仅剩 ${free_mb} MB，至少需要 4096 MB 才能安全初始化。"

    if command_exists docker && ! dpkg-query -W -f='${Status}' docker-ce 2>/dev/null | grep -q 'install ok installed'; then
        die "检测到非 Docker CE 的 Docker 安装。脚本不会自动删除或替换现有容器运行时。"
    fi

    local conflicting=()
    local package
    if ! dpkg-query -W -f='${Status}' docker-ce 2>/dev/null | grep -q 'install ok installed'; then
        for package in docker.io docker-compose docker-doc podman-docker containerd runc; do
            if dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -q 'install ok installed'; then
                conflicting+=("$package")
            fi
        done
    fi
    (( ${#conflicting[@]} == 0 )) || die "检测到与 Docker CE 冲突的软件包: $(join_by ', ' "${conflicting[@]}")。脚本不会自动卸载。"
}

show_summary() {
    # shellcheck disable=SC1091
    source /etc/os-release
    printf '\n\033[1;36m========== 初始化配置摘要 ==========\033[0m\n'
    printf '系统              : %s / %s\n' "$PRETTY_NAME" "$(dpkg --print-architecture)"
    printf '管理当前用户      : %s（不创建或删除账号）\n' "$TARGET_USER"
    printf '时区 / Locale     : %s / %s\n' "$TIMEZONE" "$SYSTEM_LOCALE"
    if "$RUN_FULL_UPGRADE"; then
        printf '首次升级          : apt full-upgrade，不自动重启\n'
    else
        printf '首次升级          : 跳过 full-upgrade（仅安装所需软件包）\n'
    fi
    if (( SWAP_SIZE_MB > 0 )); then
        printf 'Swap              : 无现有 Swap 时创建 %s MB，swappiness=10\n' "$SWAP_SIZE_MB"
    else
        printf 'Swap              : 跳过创建 Swap，仅设置 swappiness=10\n'
    fi
    printf 'SSH 端口          : %s\n' "$(join_by ', ' "${SSH_PORTS[@]}")"
    if "$SSH_KEY_VERIFIED"; then
        printf 'SSH 加固          : 启用（保留密码登录，同时启用公钥登录）\n'
    else
        printf 'SSH 加固          : \033[1;33m跳过（未验证到 %s 的 authorized_keys）\033[0m\n' "$TARGET_USER"
    fi
    printf '安全              : Fail2ban、自动安全更新、保守 sysctl\n'
    printf '网络              : chrony、检测启用 BBR + fq\n'
    printf '主机防火墙        : iptables-nft；IPv4 开放 SSH/80/443\n'
    printf 'IPv6              : 保持启用；仅开放 SSH 和必要 ICMPv6\n'
    printf 'Docker             : 官方 APT；CE + Buildx + Compose；本地日志轮转\n'
    printf 'Docker 公网端口   : 仅允许 IPv4 TCP 80/443\n'
    printf '交互 Shell         : Zsh + Oh My Zsh（robbyrussell；git/docker/docker-compose）\n'
    printf '服务目录          : %s（归 %s 管理）\n' "$SERVICE_ROOT" "$TARGET_USER"
    if "$DEPLOY_NPM"; then
        printf 'NPM                : %s / SQLite / %s 网络\n' "$NPM_IMAGE" "$PROXY_NETWORK"
        printf 'NPM 管理端口      : 127.0.0.1:81（仅通过 SSH 隧道访问）\n'
    else
        printf 'NPM                : 跳过部署\n'
    fi
    if "$POST_INIT_SSH_LOCKDOWN"; then
        printf 'SSH 锁定          : 末尾执行（禁用 root 和密码登录）\n'
    else
        printf 'SSH 锁定          : 不执行\n'
    fi
    printf '不包含             : hostname 修改、备份、监控、VPN/代理服务、自动容器更新\n'
    printf '日志               : %s\n' "$LOG_FILE"
    printf '\n\033[1;33m注意: apt full-upgrade 和软件包变更无法由脚本自动回滚。\033[0m\n'

    if ! "$ASSUME_YES"; then
        [[ -t 0 ]] || die "当前不是交互终端。请在终端运行脚本，或明确使用 --yes。"
        local answer
        read -r -p "输入 YES 继续执行: " answer
        [[ "$answer" == "YES" ]] || die "用户取消。"
    fi
}

configure_swap() {
    set_step "配置 Swap"
    local active_swap
    if (( SWAP_SIZE_MB == 0 )); then
        info "根据配置跳过 Swap 创建。"
        install_content /etc/sysctl.d/20-vps-swap.conf 0644 <<'EOF'
# Managed by vps-init.sh
vm.swappiness = 10
EOF
        sysctl -q -p /etc/sysctl.d/20-vps-swap.conf
        return 0
    fi

    active_swap="$(swapon --noheadings --show=NAME 2>/dev/null || true)"
    if [[ -n "$active_swap" ]]; then
        info "检测到已启用 Swap，保留现状: $(tr '\n' ' ' <<<"$active_swap")"
    else
        if [[ -e "$SWAP_FILE" ]]; then
            if [[ "$(blkid -p -s TYPE -o value "$SWAP_FILE" 2>/dev/null || true)" == "swap" ]]; then
                chmod 0600 "$SWAP_FILE"
                swapon "$SWAP_FILE"
                info "已启用现有 $SWAP_FILE。"
            else
                die "$SWAP_FILE 已存在但不是可识别的 Swap 文件，拒绝覆盖。"
            fi
        else
            local free_mb
            free_mb="$(df -Pm / | awk 'NR == 2 {print $4}')"
            (( free_mb >= SWAP_SIZE_MB + 2048 )) || die "磁盘空间不足，无法安全创建 ${SWAP_SIZE_MB} MB Swap。"
            if ! fallocate -l "${SWAP_SIZE_MB}M" "$SWAP_FILE"; then
                rm -f "$SWAP_FILE"
                dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$SWAP_SIZE_MB" status=progress
            fi
            chmod 0600 "$SWAP_FILE"
            sync
            mkswap "$SWAP_FILE" >/dev/null
            sync
            swapon "$SWAP_FILE"
            backup_file /etc/fstab
            printf '%s none swap sw 0 0\n' "$SWAP_FILE" >> /etc/fstab
            info "已创建并启用 ${SWAP_SIZE_MB} MB Swap。"
        fi
    fi

    install_content /etc/sysctl.d/20-vps-swap.conf 0644 <<'EOF'
# Managed by vps-init.sh
vm.swappiness = 10
EOF
    sysctl -q -p /etc/sysctl.d/20-vps-swap.conf
}

apt_install_available() {
    local packages=()
    local package
    for package in "$@"; do
        if apt-cache show "$package" >/dev/null 2>&1; then
            packages+=("$package")
        else
            warn "当前 Debian 仓库没有可用软件包，已跳过: $package"
        fi
    done
    if (( ${#packages[@]} > 0 )); then
        DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none \
            apt-get install -y --no-install-recommends "${packages[@]}"
    fi
}

upgrade_and_install_packages() {
    set_step "更新系统并安装基础工具"
    export DEBIAN_FRONTEND=noninteractive
    export APT_LISTCHANGES_FRONTEND=none
    export NEEDRESTART_MODE=a

    apt-get update
    if "$RUN_FULL_UPGRADE"; then
        apt-get full-upgrade -y
    else
        info "按配置跳过 apt full-upgrade。"
    fi

    apt_install_available \
        ca-certificates curl wget gnupg git vim tmux jq rsync unzip zip tree lsof \
        bash-completion zsh htop btop ripgrep fd-find bat eza \
        dnsutils mtr-tiny traceroute tcpdump nmap netcat-openbsd iproute2 ethtool \
        iptables fail2ban unattended-upgrades chrony locales logrotate \
        procps psmisc apparmor apparmor-utils
}

configure_zsh() {
    set_step "安装并配置 Oh My Zsh"
    local zsh_path omz_dir zshrc
    zsh_path="$(command -v zsh)"
    [[ -x "$zsh_path" ]] || die "Zsh 安装失败。"

    omz_dir="${TARGET_HOME}/.oh-my-zsh"
    zshrc="${TARGET_HOME}/.zshrc"

    if [[ -e "$omz_dir" ]]; then
        info "检测到现有 $omz_dir，按要求保留且不修改。"
    else
        runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" git clone --depth=1 \
            "$OH_MY_ZSH_REPOSITORY" "$omz_dir"
        chown -R "$TARGET_USER:$(id -gn "$TARGET_USER")" "$omz_dir"
        info "已从 Oh My Zsh 官方仓库完成安装，未执行远程安装脚本。"
    fi

    if [[ -e "$zshrc" ]]; then
        info "检测到现有 $zshrc，按要求保留且不修改。"
    else
        install_content "$zshrc" 0640 "$TARGET_USER" "$(id -gn "$TARGET_USER")" <<'EOF'
# Created by vps-init.sh
export ZSH="$HOME/.oh-my-zsh"
ZSH_THEME="robbyrussell"
plugins=(git docker docker-compose)

source "$ZSH/oh-my-zsh.sh"
EOF
    fi

    if [[ "$(getent passwd "$TARGET_USER" | awk -F: '{print $7}')" != "$zsh_path" ]]; then
        chsh -s "$zsh_path" "$TARGET_USER"
        info "已将 $TARGET_USER 的默认 Shell 设置为 $zsh_path，下次登录生效。"
    else
        info "$TARGET_USER 的默认 Shell 已是 Zsh。"
    fi
}

configure_locale_and_time() {
    set_step "配置时区、Locale 与时间同步"
    timedatectl set-timezone "$TIMEZONE"
    local locale_line="${SYSTEM_LOCALE} UTF-8"
    local locale_regex
    locale_regex="^${SYSTEM_LOCALE//./\\.} UTF-8$"
    if ! grep -Eq "$locale_regex" /etc/locale.gen; then
        sed -i -E "s/^# *${SYSTEM_LOCALE//./\\.} UTF-8$/${SYSTEM_LOCALE} UTF-8/" /etc/locale.gen
        grep -Eq "$locale_regex" /etc/locale.gen \
            || printf '%s\n' "$locale_line" >> /etc/locale.gen
    fi
    locale-gen "$SYSTEM_LOCALE"
    locale -a | grep -Eqi "^${SYSTEM_LOCALE//./\\.}$|^${SYSTEM_LOCALE//./\\.}\.utf-?8$" \
        || die "$SYSTEM_LOCALE Locale 生成失败。"
    update-locale LANG="$SYSTEM_LOCALE"
    systemctl enable --now chrony.service
    chronyc tracking || warn "chrony 尚未完成首次时间同步，可稍后运行 chronyc tracking 检查。"
}

configure_sysctl() {
    set_step "配置保守内核安全参数与 BBR"
    install_content /etc/sysctl.d/30-vps-hardening.conf 0644 <<'EOF'
# Managed by vps-init.sh. Docker/VPN 所需的转发和 rp_filter 不在此修改。
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
EOF
    sysctl -q -p /etc/sysctl.d/30-vps-hardening.conf

    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq 2>/dev/null || true
    if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr \
        && [[ -e /proc/sys/net/core/default_qdisc ]]; then
        install_content /etc/sysctl.d/31-vps-bbr.conf 0644 <<'EOF'
# Managed by vps-init.sh
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
        sysctl -q -p /etc/sysctl.d/31-vps-bbr.conf
        info "BBR + fq 已启用。"
    else
        warn "当前内核不支持 BBR + fq，已跳过且未更换内核。"
    fi
}

configure_journald() {
    set_step "限制系统日志容量"
    install_content /etc/systemd/journald.conf.d/20-vps-limits.conf 0644 <<'EOF'
# Managed by vps-init.sh
[Journal]
SystemMaxUse=200M
RuntimeMaxUse=50M
MaxRetentionSec=2week
Compress=yes
EOF
    systemctl restart systemd-journald.service
}

configure_unattended_upgrades() {
    set_step "启用自动安全更新"
    install_content /etc/apt/apt.conf.d/20auto-upgrades 0644 <<'EOF'
// Managed by vps-init.sh
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
    install_content /etc/apt/apt.conf.d/52vps-unattended-upgrades 0644 <<'EOF'
// Managed by vps-init.sh. Debian 默认规则仅自动安装安全更新。
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
Unattended-Upgrade::Remove-New-Unused-Dependencies "false";
EOF
    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
    unattended-upgrade --dry-run --debug >/dev/null || warn "自动更新 dry-run 未通过，请检查 $LOG_FILE。"
}

configure_firewall_files() {
    set_step "安装 Docker 兼容防火墙"

    local firewall_is_new=false
    if [[ ! -e "$FIREWALL_CONFIG" ]]; then
        firewall_is_new=true
        install_content "$FIREWALL_CONFIG" 0644 <<EOF
# Managed by vps-init.sh. 仅填写以空格分隔的数字端口。
# SSH 端口会从 sshd 配置动态探测，不需要写入下面的列表。
HOST_IPV4_TCP_PORTS="${FIREWALL_HOST_IPV4_TCP_PORTS}"
HOST_IPV4_UDP_PORTS="${FIREWALL_HOST_IPV4_UDP_PORTS}"
HOST_IPV6_TCP_PORTS="${FIREWALL_HOST_IPV6_TCP_PORTS}"
HOST_IPV6_UDP_PORTS="${FIREWALL_HOST_IPV6_UDP_PORTS}"
DOCKER_IPV4_TCP_PORTS="${FIREWALL_DOCKER_IPV4_TCP_PORTS}"
DOCKER_IPV4_UDP_PORTS="${FIREWALL_DOCKER_IPV4_UDP_PORTS}"
DOCKER_IPV6_TCP_PORTS="${FIREWALL_DOCKER_IPV6_TCP_PORTS}"
DOCKER_IPV6_UDP_PORTS="${FIREWALL_DOCKER_IPV6_UDP_PORTS}"
PUBLIC_INTERFACES="${FIREWALL_PUBLIC_INTERFACES}"
EOF
    else
        info "保留已有防火墙配置: $FIREWALL_CONFIG"
    fi

    install_content "$FIREWALL_HELPER" 0750 <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

CONFIG=/etc/default/vps-firewall
[[ -r "$CONFIG" ]] || { echo "缺少 $CONFIG" >&2; exit 1; }
# shellcheck disable=SC1090
source "$CONFIG"

HOST_IPV4_TCP_PORTS="${HOST_IPV4_TCP_PORTS:-}"
HOST_IPV4_UDP_PORTS="${HOST_IPV4_UDP_PORTS:-}"
HOST_IPV6_TCP_PORTS="${HOST_IPV6_TCP_PORTS:-}"
HOST_IPV6_UDP_PORTS="${HOST_IPV6_UDP_PORTS:-}"
DOCKER_IPV4_TCP_PORTS="${DOCKER_IPV4_TCP_PORTS:-}"
DOCKER_IPV4_UDP_PORTS="${DOCKER_IPV4_UDP_PORTS:-}"
DOCKER_IPV6_TCP_PORTS="${DOCKER_IPV6_TCP_PORTS:-}"
DOCKER_IPV6_UDP_PORTS="${DOCKER_IPV6_UDP_PORTS:-}"
PUBLIC_INTERFACES="${PUBLIC_INTERFACES:-}"

validate_ports() {
    local value port
    value="$1"
    local saved_ifs="$IFS"
    IFS=' '
    for port in $value; do
        [[ -z "$port" ]] && continue
        [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) \
            || { echo "非法端口: $port" >&2; IFS="$saved_ifs"; exit 1; }
    done
    IFS="$saved_ifs"
}

for values in \
    "$HOST_IPV4_TCP_PORTS" "$HOST_IPV4_UDP_PORTS" \
    "$HOST_IPV6_TCP_PORTS" "$HOST_IPV6_UDP_PORTS" \
    "$DOCKER_IPV4_TCP_PORTS" "$DOCKER_IPV4_UDP_PORTS" \
    "$DOCKER_IPV6_TCP_PORTS" "$DOCKER_IPV6_UDP_PORTS"; do
    validate_ports "$values"
done

ssh_ports() {
    local found=false port
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        port="$(awk '{print $4}' <<<"$SSH_CONNECTION")"
        if [[ "$port" =~ ^[0-9]+$ ]]; then
            printf '%s\n' "$port"
            found=true
        fi
    fi
    if command -v sshd >/dev/null 2>&1; then
        while read -r port; do
            printf '%s\n' "$port"
            found=true
        done < <(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}')
    fi
    "$found" || printf '22\n'
}

ensure_input_jump() {
    local cmd="$1"
    if ! "$cmd" -w 5 -C INPUT -j VPS-INPUT 2>/dev/null; then
        if "$cmd" -w 5 -C INPUT -j f2b-sshd 2>/dev/null; then
            "$cmd" -w 5 -I INPUT 2 -j VPS-INPUT
        else
            "$cmd" -w 5 -I INPUT 1 -j VPS-INPUT
        fi
    fi
}

apply_host_family() {
    local cmd="$1" family="$2" tcp_ports="$3" udp_ports="$4"
    local port

    "$cmd" -w 5 -N VPS-INPUT 2>/dev/null || true
    "$cmd" -w 5 -F VPS-INPUT
    "$cmd" -w 5 -A VPS-INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    "$cmd" -w 5 -A VPS-INPUT -m conntrack --ctstate INVALID -j DROP
    "$cmd" -w 5 -A VPS-INPUT -i lo -j ACCEPT

    if [[ "$family" == 4 ]]; then
        "$cmd" -w 5 -A VPS-INPUT -p icmp -j ACCEPT
        "$cmd" -w 5 -A VPS-INPUT -p udp --sport 67 --dport 68 -j ACCEPT
    else
        "$cmd" -w 5 -A VPS-INPUT -p ipv6-icmp -j ACCEPT
        "$cmd" -w 5 -A VPS-INPUT -p udp --sport 547 --dport 546 -j ACCEPT
    fi

    while read -r port; do
        [[ -n "$port" ]] && "$cmd" -w 5 -A VPS-INPUT -p tcp --dport "$port" -j ACCEPT
    done < <(ssh_ports | sort -nu)

    for port in $tcp_ports; do
        "$cmd" -w 5 -A VPS-INPUT -p tcp --dport "$port" -j ACCEPT
    done
    for port in $udp_ports; do
        "$cmd" -w 5 -A VPS-INPUT -p udp --dport "$port" -j ACCEPT
    done

    "$cmd" -w 5 -A VPS-INPUT -j DROP
    ensure_input_jump "$cmd"
}

public_interfaces() {
    local iface
    if [[ -n "$PUBLIC_INTERFACES" ]]; then
        for iface in $PUBLIC_INTERFACES; do
            printf '%s\n' "$iface"
        done
        return
    fi
    ip -o route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "dev") print $(i+1)}'
    ip -o -6 route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "dev") print $(i+1)}'
}

apply_docker_family() {
    local cmd="$1" tcp_ports="$2" udp_ports="$3"
    local iface port
    local interfaces=()

    if ! "$cmd" -w 5 -nL DOCKER-USER >/dev/null 2>&1; then
        echo "$cmd 尚无 DOCKER-USER 链，跳过该地址族。" >&2
        return 0
    fi

    mapfile -t interfaces < <(public_interfaces | sort -u)
    (( ${#interfaces[@]} > 0 )) \
        || { echo "无法识别公网默认接口，拒绝生成可能放行容器端口的规则。" >&2; return 1; }

    "$cmd" -w 5 -N VPS-DOCKER-USER 2>/dev/null || true
    "$cmd" -w 5 -F VPS-DOCKER-USER
    "$cmd" -w 5 -C DOCKER-USER -j VPS-DOCKER-USER 2>/dev/null \
        || "$cmd" -w 5 -I DOCKER-USER 1 -j VPS-DOCKER-USER
    "$cmd" -w 5 -A VPS-DOCKER-USER -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN

    for iface in "${interfaces[@]}"; do
        [[ -n "$iface" ]] || continue
        for port in $tcp_ports; do
            "$cmd" -w 5 -A VPS-DOCKER-USER -i "$iface" -p tcp --dport "$port" -j RETURN
        done
        for port in $udp_ports; do
            "$cmd" -w 5 -A VPS-DOCKER-USER -i "$iface" -p udp --dport "$port" -j RETURN
        done
        "$cmd" -w 5 -A VPS-DOCKER-USER -i "$iface" -j DROP
    done

    "$cmd" -w 5 -A VPS-DOCKER-USER -j RETURN
}

case "${1:-all}" in
    host)
        apply_host_family iptables 4 "$HOST_IPV4_TCP_PORTS" "$HOST_IPV4_UDP_PORTS"
        apply_host_family ip6tables 6 "$HOST_IPV6_TCP_PORTS" "$HOST_IPV6_UDP_PORTS"
        ;;
    docker)
        apply_docker_family iptables "$DOCKER_IPV4_TCP_PORTS" "$DOCKER_IPV4_UDP_PORTS"
        apply_docker_family ip6tables "$DOCKER_IPV6_TCP_PORTS" "$DOCKER_IPV6_UDP_PORTS"
        ;;
    all)
        "$0" host
        "$0" docker
        ;;
    *)
        echo "用法: $0 {host|docker|all}" >&2
        exit 2
        ;;
esac
EOF

    install_content /etc/systemd/system/vps-host-firewall.service 0644 <<'EOF'
[Unit]
Description=Personal VPS host firewall
DefaultDependencies=no
After=local-fs.target systemd-modules-load.service
Before=network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-firewall host
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

    install_content /etc/systemd/system/vps-docker-firewall.service 0644 <<'EOF'
[Unit]
Description=Personal VPS Docker ingress firewall
Requires=docker.service
After=docker.service
PartOf=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-firewall docker
RemainAfterExit=yes

[Install]
WantedBy=docker.service
EOF

    systemctl daemon-reload
    if "$firewall_is_new"; then
        info "首次安装防火墙，启动相关服务..."
        systemctl enable --now vps-host-firewall.service
    else
        info "防火墙配置已存在，仅刷新服务定义。请手动检查服务状态或重启以应用变更。"
    fi
}

configure_ssh() {
    set_step "配置 SSH 与 Fail2ban"
    local ssh_port_list
    ssh_port_list="$(join_by ',' "${SSH_PORTS[@]}")"

    install_content /etc/fail2ban/jail.d/sshd.local 0644 <<EOF
# Managed by vps-init.sh
[sshd]
enabled = true
backend = systemd
port = ${ssh_port_list}
maxretry = 5
findtime = 10m
bantime = 1h
banaction = iptables-multiport
EOF

    if "$SSH_KEY_VERIFIED" && has_authorized_key; then
        local ssh_hardening_file=/etc/ssh/sshd_config.d/00-vps-hardening.conf
        local previous_config
        local had_previous=false
        previous_config="$(mktemp)"
        if [[ -e "$ssh_hardening_file" ]]; then
            cp -a -- "$ssh_hardening_file" "$previous_config"
            had_previous=true
        fi

        sshd -t
        install_content "$ssh_hardening_file" 0644 <<'EOF'
# Managed by vps-init.sh
PubkeyAuthentication yes
PasswordAuthentication yes
KbdInteractiveAuthentication yes
X11Forwarding no
MaxAuthTries 3
EOF
        if ! sshd -t; then
            if "$had_previous"; then
                install -m 0644 -o root -g root "$previous_config" "$ssh_hardening_file"
            else
                rm -f -- "$ssh_hardening_file"
            fi
            rm -f "$previous_config"
            die "SSH 加固配置语法检查失败，已自动恢复原文件。"
        fi
        rm -f "$previous_config"
        systemctl reload ssh.service

        local effective
        effective="$(sshd -T 2>/dev/null)"
        grep -q '^passwordauthentication yes$' <<<"$effective" \
            || warn "SSH 有效配置未显示 PasswordAuthentication=yes，请检查 Include 顺序。"
    else
        warn "未在 $TARGET_HOME/.ssh 中验证到公钥，已跳过 SSH 配置修改，避免锁死。"
    fi

    systemctl restart fail2ban.service
    fail2ban-client status sshd || warn "Fail2ban sshd jail 状态暂不可用，请稍后检查。"
}

configure_docker_repository() {
    set_step "配置 Docker 官方 APT 仓库"
    # shellcheck disable=SC1091
    source /etc/os-release
    case "$VERSION_CODENAME" in
        bookworm|trixie) ;;
        *) die "不支持的 Debian codename: $VERSION_CODENAME" ;;
    esac

    install -m 0755 -d /etc/apt/keyrings
    local key_tmp
    key_tmp="$(mktemp)"
    curl --fail --silent --show-error --location \
        https://download.docker.com/linux/debian/gpg -o "$key_tmp"
    gpg --show-keys "$key_tmp" >/dev/null 2>&1 || die "Docker GPG 公钥无法解析。"
    if [[ ! -f /etc/apt/keyrings/docker.asc ]] || ! cmp -s "$key_tmp" /etc/apt/keyrings/docker.asc; then
        backup_file /etc/apt/keyrings/docker.asc
        install -m 0644 -o root -g root "$key_tmp" /etc/apt/keyrings/docker.asc
    fi
    rm -f "$key_tmp"

    install_content /etc/apt/sources.list.d/docker.sources 0644 <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: ${VERSION_CODENAME}
Components: stable
Architectures: amd64
Signed-By: /etc/apt/keyrings/docker.asc
EOF

    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

configure_docker_daemon() {
    set_step "配置 Docker 守护进程与日志轮转"
    local current tmp
    current="$(mktemp)"
    tmp="$(mktemp)"
    if [[ -e /etc/docker/daemon.json ]]; then
        jq empty /etc/docker/daemon.json || die "/etc/docker/daemon.json 不是有效 JSON，拒绝覆盖。"
        cp /etc/docker/daemon.json "$current"
    else
        printf '{}\n' > "$current"
    fi

    jq '
        if has("log-driver") then .
        else . + {"log-driver":"local", "log-opts":{"max-size":"10m", "max-file":"3"}}
        end
        | if .["log-driver"] == "local" and (has("log-opts") | not)
          then . + {"log-opts":{"max-size":"10m", "max-file":"3"}}
          else .
          end
        | if has("live-restore") then . else . + {"live-restore":true} end
    ' "$current" > "$tmp"

    if command_exists dockerd; then
        dockerd --validate --config-file="$tmp" >/dev/null
    fi

    install_content /etc/docker/daemon.json 0644 < "$tmp"
    rm -f "$current" "$tmp"

    systemctl daemon-reload
    systemctl enable containerd.service docker.service
    
    # 仅在首次运行时启用和启动 Docker 防火墙服务；重复运行时跳过，避免服务启动失败
    if ! systemctl is-enabled --quiet vps-docker-firewall.service 2>/dev/null; then
        systemctl enable vps-docker-firewall.service
        systemctl start vps-docker-firewall.service
    fi
    
    if ! systemctl is-active --quiet docker.service; then
        systemctl start docker.service
    else
        systemctl restart docker.service
    fi

    docker info >/dev/null
    docker compose version

    if [[ "$TARGET_USER" != "root" ]]; then
        usermod -aG docker "$TARGET_USER"
        info "已将 $TARGET_USER 加入 docker 组；需要重新登录 SSH 后生效。"
    fi
}

verify_docker() {
    set_step "运行 Docker hello-world 测试"
    docker run --rm hello-world
    docker image rm hello-world:latest >/dev/null 2>&1 || true
}

port_is_listening() {
    local port="$1"
    ss -H -ltn "( sport = :${port} )" 2>/dev/null | grep -q .
}

prepare_service_root() {
    if [[ ! -d "$SERVICE_ROOT" ]]; then
        install -d -m 0750 -o "$TARGET_USER" -g docker "$SERVICE_ROOT"
    else
        info "保留已有服务根目录及其所有权: $SERVICE_ROOT"
    fi

    local directory
    for directory in "$NPM_DIR" "$NPM_DIR/data" "$NPM_DIR/letsencrypt"; do
        if [[ ! -d "$directory" ]]; then
            install -d -m 0750 -o "$TARGET_USER" -g docker "$directory"
        fi
    done
}

deploy_npm() {
    set_step "部署 Nginx Proxy Manager"
    if ! "$DEPLOY_NPM"; then
        info "按配置跳过 Nginx Proxy Manager 部署。"
        return 0
    fi

    local candidate
    if [[ ! -e "$NPM_COMPOSE_FILE" ]]; then
        for candidate in "${NPM_DIR}/docker-compose.yml" "${NPM_DIR}/docker-compose.yaml"; do
            if [[ -e "$candidate" ]]; then
                NPM_COMPOSE_FILE="$candidate"
                break
            fi
        done
    fi
    prepare_service_root

    local compose_preexisting=false
    [[ -f "$NPM_COMPOSE_FILE" ]] && compose_preexisting=true

    if ! "$compose_preexisting"; then
        local port
        for port in 80 443 81; do
            if port_is_listening "$port"; then
                die "TCP 端口 $port 已被占用，拒绝部署 NPM。请先确认占用进程。"
            fi
        done

        install_content "$NPM_COMPOSE_FILE" 0640 "$TARGET_USER" docker <<EOF
name: npm

services:
  npm:
    image: ${NPM_IMAGE}
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
      - "127.0.0.1:81:81"
    environment:
      TZ: "Etc/UTC"
    volumes:
      - ./data:/data
      - ./letsencrypt:/etc/letsencrypt
    networks:
      - proxy

networks:
  proxy:
    external: true
    name: ${PROXY_NETWORK}
EOF
    else
        info "检测到已有 $NPM_COMPOSE_FILE，保留原文件且不会改写。"
        warn "请自行确认已有 Compose 是否将管理端口 81 仅绑定到 127.0.0.1。"
    fi

    docker network inspect "$PROXY_NETWORK" >/dev/null 2>&1 \
        || docker network create --driver bridge --attachable "$PROXY_NETWORK" >/dev/null

    docker compose -f "$NPM_COMPOSE_FILE" config --quiet
    docker compose -f "$NPM_COMPOSE_FILE" pull
    docker compose -f "$NPM_COMPOSE_FILE" up -d
    docker compose -f "$NPM_COMPOSE_FILE" ps
}

print_final_status() {
    set_step "完成检查"
    local reboot_needed=false
    local running_kernel latest_kernel
    running_kernel="$(uname -r)"
    latest_kernel="$(find /lib/modules -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | sort -V | tail -n1 || true)"
    if [[ -e /var/run/reboot-required ]] || [[ -n "$latest_kernel" && "$latest_kernel" != "$running_kernel" ]]; then
        reboot_needed=true
    fi

    printf '\n\033[1;36m========== 初始化完成 ==========\033[0m\n'
    printf '日志: %s\n' "$LOG_FILE"
    if "$DEPLOY_NPM"; then
        printf 'NPM:  %s\n' "$NPM_COMPOSE_FILE"
        printf '网络: %s（需要反代的容器加入此外部网络）\n' "$PROXY_NETWORK"
    else
        printf 'NPM:  本次已跳过部署\n'
    fi
    printf '状态: docker=%s, fail2ban=%s, chrony=%s\n' \
        "$(systemctl is-active docker.service)" \
        "$(systemctl is-active fail2ban.service)" \
        "$(systemctl is-active chrony.service)"

    if "$DEPLOY_NPM"; then
        cat <<'EOF'

NPM 管理页面没有暴露到公网。请在本地另开终端建立 SSH 隧道：
  ssh -L 8081:127.0.0.1:81 <SSH用户>@<VPS地址>
然后在本地浏览器打开 http://127.0.0.1:8081，并完成首次管理员向导。
EOF
    fi

    printf '\n服务商防火墙建议: 入站仅放行当前 SSH TCP 端口、TCP 80、TCP 443 和必要 ICMP；出站允许。\n'
    if [[ "$TARGET_USER" != "root" ]]; then
        printf '\033[1;33m需要重新登录 SSH，docker 组权限才会生效。\033[0m\n'
    fi
    if "$reboot_needed"; then
        printf '\033[1;33m检测到内核或系统更新可能需要重启。请在合适的维护窗口手动重启。\033[0m\n'
        printf '当前内核: %s；最新模块目录: %s\n' "$running_kernel" "${latest_kernel:-未知}"
    else
        printf '当前未检测到明确的重启需求。\n'
    fi
    printf '\033[1;33m尚未配置备份；NPM 的 data 与 letsencrypt 目录目前只有 VPS 本地副本。\033[0m\n'
}

create_or_update_admin_user() {
    set_step "创建或更新 SSH 管理员用户"
    if id "$POST_INIT_ADMIN_USER" >/dev/null 2>&1; then
        info "用户已存在: $POST_INIT_ADMIN_USER"
    else
        adduser --disabled-password --gecos "" "$POST_INIT_ADMIN_USER"
        info "已创建用户: $POST_INIT_ADMIN_USER"
    fi

    usermod -aG sudo "$POST_INIT_ADMIN_USER"
    if getent group docker >/dev/null 2>&1; then
        usermod -aG docker "$POST_INIT_ADMIN_USER"
        info "已加入 docker 组: $POST_INIT_ADMIN_USER"
    else
        info "docker 组不存在，已跳过 docker 组授权"
    fi
}

install_admin_pubkey() {
    set_step "安装 SSH 公钥"

    local home_dir ssh_dir auth_file primary_group
    home_dir="$(getent passwd "$POST_INIT_ADMIN_USER" | awk -F: '{print $6}')"
    [[ -n "$home_dir" ]] || die "无法确定用户 $POST_INIT_ADMIN_USER 的主目录"

    primary_group="$(id -gn "$POST_INIT_ADMIN_USER")"
    ssh_dir="$home_dir/.ssh"
    auth_file="$ssh_dir/authorized_keys"

    install -d -m 0700 -o "$POST_INIT_ADMIN_USER" -g "$primary_group" "$ssh_dir"
    touch "$auth_file"
    chown "$POST_INIT_ADMIN_USER:$primary_group" "$auth_file"
    chmod 0600 "$auth_file"

    if grep -Fqx "$POST_INIT_SSH_PUBKEY" "$auth_file"; then
        info "公钥已存在: $auth_file"
    else
        printf '%s\n' "$POST_INIT_SSH_PUBKEY" >> "$auth_file"
        info "已写入公钥: $auth_file"
    fi
}

confirm_before_lockdown() {
    set_step "SSH 锁定前确认"

    cat <<'EOF'
重要提示:
1) 保持当前 root 会话不断开。
2) 在本地另开终端先验证新用户公钥登录：
   ssh -p <PORT> <ADMIN_USER>@<VPS_IP>
3) 在新会话验证 sudo:
   sudo whoami

输入 YES 后才会执行 SSH 锁定（禁用 root 和密码登录）。
EOF

    if "$ASSUME_YES"; then
        info "检测到 --yes，已跳过人工确认。"
        return 0
    fi

    local answer
    read -r -p "输入 YES 继续: " answer
    [[ "$answer" == "YES" ]] || die "用户取消 SSH 锁定。"
}

apply_ssh_lockdown() {
    set_step "应用 SSH 锁定配置"

    local ssh_hardening_file backup_path had_previous=false
    ssh_hardening_file="/etc/ssh/sshd_config.d/99-local-hardening.conf"
    backup_path="$(mktemp)"

    if [[ -e "$ssh_hardening_file" ]]; then
        cp -a -- "$ssh_hardening_file" "$backup_path"
        had_previous=true
        info "已备份现有文件: $ssh_hardening_file"
    fi

    sshd -t

    cat > "$ssh_hardening_file" <<'EOF'
# Managed by vps-init.sh (harden-ssh)
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
ChallengeResponseAuthentication no
UsePAM yes
X11Forwarding no
MaxAuthTries 3
EOF

    if ! sshd -t; then
        if "$had_previous"; then
            install -m 0644 -o root -g root "$backup_path" "$ssh_hardening_file"
        else
            rm -f -- "$ssh_hardening_file"
        fi
        rm -f "$backup_path"
        die "新 SSH 配置未通过校验，已回滚。"
    fi

    rm -f "$backup_path"
    systemctl reload ssh.service
    info "SSH 已重载。"
}

run_harden_ssh_flow() {
    command_exists adduser || die "缺少 adduser 命令"
    command_exists usermod || die "缺少 usermod 命令"
    command_exists getent || die "缺少 getent 命令"
    command_exists sshd || die "缺少 sshd 命令"
    command_exists systemctl || die "缺少 systemctl 命令"

    if [[ -z "$POST_INIT_ADMIN_USER" ]]; then
        [[ -t 0 ]] || die "未指定管理员用户名，且当前不是交互终端。"
        prompt_admin_user
    fi
    if [[ -z "$POST_INIT_SSH_PUBKEY" ]]; then
        [[ -t 0 ]] || die "未指定 SSH 公钥，且当前不是交互终端。"
        prompt_pubkey
    fi

    create_or_update_admin_user
    install_admin_pubkey
    confirm_before_lockdown
    apply_ssh_lockdown

    set_step "SSH 锁定完成检查"
    sshd -T 2>/dev/null | grep -E '^(pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|permitrootlogin|maxauthtries|x11forwarding) '
}

run_init() {
    printf 'Personal VPS initializer v%s\n' "$SCRIPT_VERSION"
    printf '开始时间 (UTC): %s\n' "$(date -u --iso-8601=seconds)"
    if [[ -n "$CONFIG_FILE" ]]; then
        load_config_file "$CONFIG_FILE"
    elif ! "$ASSUME_YES"; then
        interactive_wizard
    fi

    check_environment
    show_summary
    if [[ -n "$WRITE_CONFIG_FILE" ]]; then
        write_config_file "$WRITE_CONFIG_FILE"
    fi
    configure_swap
    upgrade_and_install_packages
    configure_zsh
    configure_locale_and_time
    configure_sysctl
    configure_journald
    configure_unattended_upgrades
    configure_firewall_files
    configure_ssh
    configure_docker_repository
    configure_docker_daemon
    verify_docker
    deploy_npm
    if "$POST_INIT_SSH_LOCKDOWN"; then
        run_harden_ssh_flow
    fi
    print_final_status
}

main() {
    parse_args "$@"
    refresh_paths

    if [[ "$SUBCOMMAND" == "harden-ssh" ]]; then
        run_harden_ssh_flow
    else
        run_init
    fi
}

main "$@"
