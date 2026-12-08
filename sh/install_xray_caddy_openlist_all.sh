#!/usr/bin/env bash
PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin; export PATH
set -o pipefail

# tempfile & rm it when exit
trap 'rm -f "$TMPFILE"' EXIT; TMPFILE=$(mktemp) || exit 1

XRAY_BIN="/usr/local/bin/xray"
XRAY_CONF="/usr/local/etc/xray/config.json"
OFFICIAL_XRAY_URL="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
LOG_FILE="/var/log/xray_caddy_openlist.log"

RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
CYAN="\033[36m"
BOLD="\033[1m"
RESET="\033[0m"

# 1. Check root
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}[错误] 请使用 root 用户或 sudo 运行此脚本。${RESET}"
    exit 1
fi

# 2. Parse arguments or prompt interactively
if [[ $# -eq 3 || $# -eq 4 ]]; then
    domain="$1"
    name="$2"
    pwd="$3"
    port="${4:-443}"
elif [[ $# -eq 0 ]]; then
    read -rp "请输入你的域名 (已解析到本机 IP，例如 pan.example.com): " domain
    read -rp "请输入 NaiveProxy 账号: " name
    read -rp "请输入 NaiveProxy 密码: " pwd
    read -rp "请输入 Xray VLESS 监听端口 (直接回车默认 443): " port
    port="${port:-443}"
else
    echo "Usage: bash $0 <domain> <name> <pwd> [port]"
    exit 1
fi

if [[ -z "$domain" || -z "$name" || -z "$pwd" ]]; then
    echo -e "${RED}[错误] 域名、账号、密码均不能为空。${RESET}"
    exit 1
fi

if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
    echo -e "${RED}[错误] 端口无效，请输入 1 到 65535 之间的数字。${RESET}"
    exit 1
fi

echo -e "${CYAN}域名: ${domain} | 账号: ${name} | 端口: ${port}${RESET}"

function _enable_bbr() {
    local current_cc
    current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    if [[ "$current_cc" == "bbr" ]]; then
        echo -e "${GREEN}BBR 已开启，跳过配置。${RESET}"
        return
    fi
    modprobe tcp_bbr 2>/dev/null || true
    mkdir -p /etc/sysctl.d
    cat > /etc/sysctl.d/99-bbr.conf <<EOF
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    sysctl -p /etc/sysctl.d/99-bbr.conf >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1
}

function _install() {
    echo -e "${CYAN}[1/4] 安装基础依赖...${RESET}"
    apt-get update -y && apt-get install -y curl wget openssl tar gnupg ca-certificates

    echo -e "${CYAN}[2/4] 安装 Caddy (NaiveProxy 集成版)...${RESET}"
    local arch caddyURL naivecaddyURL
    arch="$(dpkg --print-architecture)"
    caddyURL="$(wget -qO- https://api.github.com/repos/caddyserver/caddy/releases | grep -E "browser_download_url.*linux_${arch}\.deb" | cut -f4 -d\" | head -n1)"
    naivecaddyURL="$(wget -qO- https://api.github.com/repos/lxhao61/integrated-examples/releases | grep -E "browser_download_url.*linux-${arch}\.tar.gz" | cut -f4 -d\" | head -n1)"

    if [[ -z "$caddyURL" || -z "$naivecaddyURL" ]]; then
        echo -e "${RED}[错误] 获取 Caddy 下载链接失败，请检查网络。${RESET}"
        exit 1
    fi

    wget -O "$TMPFILE" "$caddyURL" && dpkg -i "$TMPFILE"
    wget -4 -O "$TMPFILE" "$naivecaddyURL" && tar -zxf "$TMPFILE" -C /usr/bin && chmod +x /usr/bin/caddy
    apt-mark hold caddy >/dev/null 2>&1 || true

    echo -e "${CYAN}[3/4] 调用官方一键脚本安装 OpenList...${RESET}"
    echo -e "${YELLOW}提示：进入 OpenList 管理菜单后，请输入 1 安装，安装完成后输入 0 退出以继续后续部署。${RESET}"
    curl -fsSL https://res.oplist.org/script/v4.sh -o /tmp/install-openlist-v4.sh \
        || curl -fsSL https://raw.githubusercontent.com/OpenListTeam/OpenList-Resource/refs/heads/main/script/v4.sh -o /tmp/install-openlist-v4.sh
    if [[ ! -s /tmp/install-openlist-v4.sh ]]; then
        echo -e "${RED}[错误] 下载 OpenList 官方脚本失败，请检查网络连接。${RESET}"
        exit 1
    fi
    bash /tmp/install-openlist-v4.sh
    rm -f /tmp/install-openlist-v4.sh

    echo -e "${CYAN}[4/4] 安装 Xray...${RESET}"
    if ! bash -c "$(curl -fsSL "$OFFICIAL_XRAY_URL")" @ install; then
        echo -e "${RED}[错误] Xray 安装失败。${RESET}"
        exit 1
    fi
}

function _config() {
    echo -e "${CYAN}正在配置 Caddy (127.0.0.1:8443 -> OpenList 5244)...${RESET}"
    mkdir -p /etc/caddy
    cat <<EOF >/etc/caddy/Caddyfile
{
	order forward_proxy before reverse_proxy

	log {
		exclude http.log.error
	}

	servers 127.0.0.1:8443 {
		listener_wrappers {
			proxy_protocol {
				allow 127.0.0.1/32
			}
			tls
		}
		protocols h1 h2
	}
}

:80 {
	redir https://{host}{uri} permanent
}

:8443 $domain:8443 {
	bind 127.0.0.1

	header {
		Strict-Transport-Security "max-age=31536000; includeSubDomains; preload"
	}

	route {
		forward_proxy {
			basic_auth $name $pwd
			hide_ip
			hide_via
			probe_resistance
		}

		handle {
			reverse_proxy 127.0.0.1:5244
		}
	}
}
EOF

    cat <<EOF >/etc/systemd/system/caddy.service
[Unit]
Description=Caddy
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=notify
User=root
Group=root
ExecStart=/usr/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/bin/caddy reload --config /etc/caddy/Caddyfile --force
Restart=on-failure
RestartSec=5s
TimeoutStopSec=5s
LimitNOFILE=1048576
LimitNPROC=512
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

    echo -e "${CYAN}正在配置 Xray (VLESS + Reality -> 回落 127.0.0.1:8443)...${RESET}"
    local key_output
    uuid=$("$XRAY_BIN" uuid 2>/dev/null)
    key_output=$("$XRAY_BIN" x25519 2>/dev/null)
    private_key=$(echo "$key_output" | grep -iE 'Private ?key' | awk -F':' '{print $2}' | tr -d '[:space:]')
    public_key=$(echo "$key_output" | grep -iE 'Public ?key|Password' | awk -F':' '{print $2}' | tr -d '[:space:]')
    short_id=$(openssl rand -hex 8)

    if [[ -z "$uuid" || -z "$private_key" || -z "$public_key" ]]; then
        echo -e "${RED}[错误] 生成 Xray UUID 或密钥失败。${RESET}"
        exit 1
    fi

    mkdir -p "$(dirname "$XRAY_CONF")"
    [[ -f "$XRAY_CONF" ]] && cp -f "$XRAY_CONF" "${XRAY_CONF}.bak.$(date +%Y%m%d%H%M%S)"

    cat > "$XRAY_CONF" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "::",
      "port": ${port},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${uuid}",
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
          "dest": "127.0.0.1:8443",
          "xver": 1,
          "serverNames": [
            "${domain}"
          ],
          "privateKey": "${private_key}",
          "shortIds": [
            "${short_id}"
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    },
    {
      "protocol": "blackhole",
      "tag": "block"
    }
  ]
}
EOF
    chmod 644 "$XRAY_CONF"

    if ! "$XRAY_BIN" run -test -c "$XRAY_CONF" >/dev/null 2>&1; then
        echo -e "${RED}[错误] Xray 配置校验失败，请运行 $XRAY_BIN run -test -c $XRAY_CONF 检查。${RESET}"
        exit 1
    fi
}

function _start_and_info() {
    echo -e "${CYAN}正在启动并设置所有服务开机自启...${RESET}"
    systemctl daemon-reload
    systemctl enable openlist caddy xray >/dev/null 2>&1
    systemctl restart openlist
    systemctl restart caddy
    systemctl restart xray
    sleep 3

    local ipv4 ipv6
    ipv4=$(curl -fsSL4 --connect-timeout 3 -m 5 https://api.ipify.org 2>/dev/null \
        || curl -fsSL4 --connect-timeout 3 -m 5 https://ifconfig.me 2>/dev/null)
    ipv6=$(curl -fsSL6 --connect-timeout 3 -m 5 https://api64.ipify.org 2>/dev/null \
        || curl -fsSL6 --connect-timeout 3 -m 5 https://ifconfig.me 2>/dev/null)

    {
        echo "========================================="
        echo "部署时间: $(date)"
        echo "服务状态: openlist=$(systemctl is-active openlist) | caddy=$(systemctl is-active caddy) | xray=$(systemctl is-active xray)"
        echo "-----------------------------------------"
        echo "OpenList 访问地址: https://${domain}"
        echo "OpenList 管理面板: openlist-manager (可在菜单中查看/修改密码)"
        echo "-----------------------------------------"
        echo "NaiveProxy 链接:"
        echo "naive+https://${name}:${pwd}@${domain}:${port}#naive"
        echo "-----------------------------------------"
        if [[ -n "$ipv4" ]]; then
        echo "VLESS IPv4: "
        echo "vless://${uuid}@${ipv4}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${domain}&fp=chrome&pbk=${public_key}&sid=${short_id}&type=tcp#VLESS-Reality-IPv4"
        fi
        if [[ -n "$ipv6" ]]; then
            echo "VLESS IPv6: "
        echo "vless://${uuid}@[${ipv6}]:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${domain}&fp=chrome&pbk=${public_key}&sid=${short_id}&type=tcp#VLESS-Reality-IPv6"
        fi
        echo "========================================="
    } | tee "$LOG_FILE"

    echo -e "${GREEN}部署完成！配置信息已保存至: ${LOG_FILE}${RESET}"
}

function main() {
    _enable_bbr
    _install
    _config
    _start_and_info
}

main