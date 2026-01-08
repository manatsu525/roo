#!/usr/bin/env bash
set -euo pipefail

# =========================================================
# Debian V2Ray VMess Manager
# - VMess + WS (TLS terminated by Apache) path: /natsu
# - VMess + mKCP (UDP) with selectable header type + seed
# - Apache:
#   * /natsu -> ws://127.0.0.1:<WS_BACKEND_PORT>/natsu
#   * /file  -> Alias /usr/downloads (no create; warn if missing)
#   * others -> reverse proxy https://www.honda.com/
# - Certbot webroot, renew every 2 months (systemd timer)
# - Uninstall removes Apache cleanly, keeps /etc/letsencrypt certs
# =========================================================

V2RAY_ZIP_URL="https://github.com/manatsu525/roo/releases/download/1/v2ray-linux-64.zip"
INSTALL_DIR="/usr/local/v2ray"
ETC_DIR="/etc/v2ray"
LOG_DIR="/var/log/v2ray"
STATE_FILE="${ETC_DIR}/manager.conf"

APACHE_SITES_AVAIL="/etc/apache2/sites-available"
LE_WEBROOT="/var/www/letsencrypt"

CERT_EMAIL="lineair069@gmail.com"

SERVICE_V2RAY="/etc/systemd/system/v2ray.service"
WRAPPER_BIN="/usr/local/bin/v2ray-wrapper"

RENEW_SERVICE="/etc/systemd/system/certbot-renew-2month.service"
RENEW_TIMER="/etc/systemd/system/certbot-renew-2month.timer"

color() { local c="$1"; shift; echo -e "\033[${c}m$*\033[0m"; }
info() { color "36" "[*] $*"; }
ok()   { color "32" "[+] $*"; }
warn() { color "33" "[!] $*"; }
err()  { color "31" "[x] $*"; }

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    err "请用 root 运行：sudo bash $0"
    exit 1
  fi
}

is_debian_like() {
  [[ -f /etc/debian_version ]]
}

apt_install() {
  info "安装依赖包..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y --no-install-recommends \
    ca-certificates curl unzip uuid-runtime openssl \
    apache2 certbot
  ok "依赖安装完成"
}

ensure_dirs() {
  mkdir -p "${INSTALL_DIR}" "${ETC_DIR}" "${LOG_DIR}" "${LE_WEBROOT}/.well-known/acme-challenge"
  chmod 755 "${LE_WEBROOT}" || true
}

gen_uuid() {
  uuidgen
}

rand_str() {
  # URL-safe random
  head -c 18 /dev/urandom | base64 | tr -d '=' | tr '/+' '_-' | cut -c1-16
}

save_state() {
  cat > "${STATE_FILE}" <<EOF
DOMAIN="${DOMAIN}"
UUID="${UUID}"
WS_BACKEND_PORT="${WS_BACKEND_PORT}"
MKCP_PORT="${MKCP_PORT}"
MKCP_HEADER_TYPE="${MKCP_HEADER_TYPE}"
MKCP_SEED="${MKCP_SEED}"
REMARK="${REMARK}"
EOF
  chmod 600 "${STATE_FILE}"
  ok "配置已保存到 ${STATE_FILE}"
}

load_state() {
  if [[ -f "${STATE_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${STATE_FILE}"
    return 0
  fi
  return 1
}

download_and_install_v2ray() {
  info "下载并安装 V2Ray（来自你提供的 zip）..."
  local tmpd
  tmpd="$(mktemp -d)"
  trap 'rm -rf "${tmpd}"' RETURN

  curl -fsSL "${V2RAY_ZIP_URL}" -o "${tmpd}/v2ray.zip"
  unzip -oq "${tmpd}/v2ray.zip" -d "${tmpd}/v2ray"

  # 尽量兼容不同压缩包结构：找 v2ray 主程序、geo* 数据
  local v2bin geodat geoip geosite v2ctl
  v2bin="$(find "${tmpd}/v2ray" -type f -name 'v2ray' -perm -111 | head -n1 || true)"
  geodat="$(find "${tmpd}/v2ray" -type f -name 'geoip.dat' | head -n1 || true)"
  geosite="$(find "${tmpd}/v2ray" -type f -name 'geosite.dat' | head -n1 || true)"
  v2ctl="$(find "${tmpd}/v2ray" -type f -name 'v2ctl' -perm -111 | head -n1 || true)"

  if [[ -z "${v2bin}" ]]; then
    err "未在 zip 中找到 v2ray 可执行文件，安装失败。"
    exit 1
  fi

  rm -rf "${INSTALL_DIR}"
  mkdir -p "${INSTALL_DIR}"

  install -m 0755 "${v2bin}" "${INSTALL_DIR}/v2ray"
  if [[ -n "${v2ctl}" ]]; then
    install -m 0755 "${v2ctl}" "${INSTALL_DIR}/v2ctl"
  fi
  if [[ -n "${geodat}" ]]; then
    install -m 0644 "${geodat}" "${INSTALL_DIR}/geoip.dat"
  fi
  if [[ -n "${geosite}" ]]; then
    install -m 0644 "${geosite}" "${INSTALL_DIR}/geosite.dat"
  fi

  ln -sf "${INSTALL_DIR}/v2ray" /usr/local/bin/v2ray
  ok "V2Ray 已安装到 ${INSTALL_DIR}"
}

write_v2ray_config() {
  info "写入 V2Ray 配置（WS + mKCP 共存）..."
  cat > "${ETC_DIR}/config.json" <<EOF
{
  "log": {
    "access": "${LOG_DIR}/access.log",
    "error": "${LOG_DIR}/error.log",
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vmess-ws",
      "listen": "127.0.0.1",
      "port": ${WS_BACKEND_PORT},
      "protocol": "vmess",
      "settings": {
        "clients": [
          { "id": "${UUID}", "alterId": 0 }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "/natsu"
        }
      }
    },
    {
      "tag": "vmess-mkcp",
      "listen": "0.0.0.0",
      "port": ${MKCP_PORT},
      "protocol": "vmess",
      "settings": {
        "clients": [
          { "id": "${UUID}", "alterId": 0 }
        ]
      },
      "streamSettings": {
        "network": "kcp",
        "kcpSettings": {
          "mtu": 1350,
          "tti": 20,
          "uplinkCapacity": 5,
          "downlinkCapacity": 20,
          "congestion": false,
          "readBufferSize": 1,
          "writeBufferSize": 1,
          "seed": "${MKCP_SEED}",
          "header": { "type": "${MKCP_HEADER_TYPE}" }
        }
      }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" }
  ]
}
EOF
  ok "V2Ray 配置写入完成：${ETC_DIR}/config.json"
}

write_v2ray_wrapper_and_service() {
  info "配置 systemd 服务..."
  cat > "${WRAPPER_BIN}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
BIN="/usr/local/v2ray/v2ray"
CFG="/etc/v2ray/config.json"

# 兼容不同 v2ray CLI
if "${BIN}" help 2>&1 | grep -qE '(^|\s)run(\s|$)'; then
  exec "${BIN}" run -c "${CFG}"
else
  exec "${BIN}" -config="${CFG}"
fi
EOF
  chmod 0755 "${WRAPPER_BIN}"

  cat > "${SERVICE_V2RAY}" <<EOF
[Unit]
Description=V2Ray Service (VMess WS+TLS via Apache, VMess mKCP)
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=${INSTALL_DIR}
ExecStart=${WRAPPER_BIN}
Restart=on-failure
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now v2ray
  ok "V2Ray 服务已启动：systemctl status v2ray"
}

apache_enable_modules() {
  info "启用 Apache 模块..."
  a2enmod ssl proxy proxy_http proxy_wstunnel headers rewrite alias >/dev/null
  ok "Apache 模块已启用"
}

write_apache_vhosts() {
  info "写入 Apache 站点配置..."
  local conf80="${APACHE_SITES_AVAIL}/${DOMAIN}.conf"
  local conf443="${APACHE_SITES_AVAIL}/${DOMAIN}-ssl.conf"

  # 80: only acme webroot + redirect to https
  cat > "${conf80}" <<EOF
<VirtualHost *:80>
    ServerName ${DOMAIN}

    DocumentRoot ${LE_WEBROOT}

    Alias /.well-known/acme-challenge/ ${LE_WEBROOT}/.well-known/acme-challenge/
    <Directory "${LE_WEBROOT}/.well-known/acme-challenge/">
        Options None
        AllowOverride None
        Require all granted
    </Directory>

    RewriteEngine On
    RewriteCond %{REQUEST_URI} !^/\.well-known/acme-challenge/
    RewriteRule ^/(.*)$ https://%{HTTP_HOST}/\$1 [R=301,L]
</VirtualHost>
EOF

  # 443: split routing
  cat > "${conf443}" <<EOF
<VirtualHost *:443>
    ServerName ${DOMAIN}

    SSLEngine on
    SSLCertificateFile /etc/letsencrypt/live/${DOMAIN}/fullchain.pem
    SSLCertificateKeyFile /etc/letsencrypt/live/${DOMAIN}/privkey.pem

    Protocols h2 http/1.1

    # --- /file : local file server ---
    Alias /file/ "/usr/downloads/"
    <Directory "/usr/downloads/">
        Options Indexes FollowSymLinks
        AllowOverride None
        Require all granted
    </Directory>

    # Exclude special paths from reverse proxy
    ProxyPass /file/ !
    ProxyPass /natsu !

    # --- /natsu : WebSocket to V2Ray ---
    ProxyPass /natsu ws://127.0.0.1:${WS_BACKEND_PORT}/natsu retry=0
    ProxyPassReverse /natsu ws://127.0.0.1:${WS_BACKEND_PORT}/natsu

    # --- default : camouflage reverse proxy ---
    SSLProxyEngine On
    ProxyPreserveHost Off
    RequestHeader set X-Forwarded-Proto "https"
    RequestHeader set X-Forwarded-Port "443"

    ProxyPass / https://www.honda.com/ retry=0
    ProxyPassReverse / https://www.honda.com/
</VirtualHost>
EOF

  a2dissite 000-default >/dev/null 2>&1 || true
  a2ensite "${DOMAIN}.conf" >/dev/null
  a2ensite "${DOMAIN}-ssl.conf" >/dev/null

  systemctl reload apache2 || systemctl restart apache2
  ok "Apache 站点已写入并加载"
}

obtain_cert() {
  info "申请/检查 Let's Encrypt 证书（webroot）..."
  if [[ -d "/etc/letsencrypt/live/${DOMAIN}" ]]; then
    ok "检测到已有证书：/etc/letsencrypt/live/${DOMAIN}（跳过申请）"
    return 0
  fi

  # 先确保 80 vhost 生效，acme challenge 可访问
  systemctl restart apache2

  certbot certonly --webroot -w "${LE_WEBROOT}" \
    -d "${DOMAIN}" \
    --email "${CERT_EMAIL}" \
    --agree-tos --non-interactive --rsa-key-size 2048

  ok "证书申请完成：/etc/letsencrypt/live/${DOMAIN}"
}

setup_renew_timer() {
  info "配置证书自动续期（每两个月一次）..."
  cat > "${RENEW_SERVICE}" <<'EOF'
[Unit]
Description=Renew Let's Encrypt certificates (every 2 months)

[Service]
Type=oneshot
ExecStart=/usr/bin/certbot renew --quiet --deploy-hook "/bin/systemctl reload apache2"
EOF

  cat > "${RENEW_TIMER}" <<'EOF'
[Unit]
Description=Run certbot renew every 2 months

[Timer]
# 每两个月一次：1/3/5/7/9/11 月 1 号 03:00
OnCalendar=*-01,03,05,07,09,11-01 03:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now certbot-renew-2month.timer
  ok "续期定时器已启用：systemctl list-timers | grep certbot-renew-2month"
}

prompt_install_params() {
  echo
  info "开始交互配置："
  read -rp "请输入你的域名（A 记录需指向本机公网 IP）: " DOMAIN
  DOMAIN="${DOMAIN,,}"
  if [[ -z "${DOMAIN}" ]]; then
    err "域名不能为空"
    exit 1
  fi

  read -rp "WS 后端端口（仅本机 127.0.0.1 监听，默认 10000）: " WS_BACKEND_PORT
  WS_BACKEND_PORT="${WS_BACKEND_PORT:-10000}"
  if ! [[ "${WS_BACKEND_PORT}" =~ ^[0-9]+$ ]] || (( WS_BACKEND_PORT < 1 || WS_BACKEND_PORT > 65535 )); then
    err "WS 端口不合法"
    exit 1
  fi

  read -rp "mKCP 端口（UDP，对外监听，默认 40000）: " MKCP_PORT
  MKCP_PORT="${MKCP_PORT:-40000}"
  if ! [[ "${MKCP_PORT}" =~ ^[0-9]+$ ]] || (( MKCP_PORT < 1 || MKCP_PORT > 65535 )); then
    err "mKCP 端口不合法"
    exit 1
  fi

  echo
  info "选择 mKCP 伪装类型（header.type）："
  echo "  1) none"
  echo "  2) srtp"
  echo "  3) utp"
  echo "  4) wechat-video"
  echo "  5) dtls"
  echo "  6) wireguard"
  read -rp "请选择 [1-6]（默认 4）: " ht
  ht="${ht:-4}"
  case "${ht}" in
    1) MKCP_HEADER_TYPE="none" ;;
    2) MKCP_HEADER_TYPE="srtp" ;;
    3) MKCP_HEADER_TYPE="utp" ;;
    4) MKCP_HEADER_TYPE="wechat-video" ;;
    5) MKCP_HEADER_TYPE="dtls" ;;
    6) MKCP_HEADER_TYPE="wireguard" ;;
    *) MKCP_HEADER_TYPE="wechat-video" ;;
  esac

  read -rp "mKCP seed（留空自动生成）: " MKCP_SEED
  MKCP_SEED="${MKCP_SEED:-$(rand_str)}"

  read -rp "节点备注（ps，留空默认 'natsu'）: " REMARK
  REMARK="${REMARK:-natsu}"

  UUID="$(gen_uuid)"

  echo
  ok "配置摘要："
  echo "  域名:            ${DOMAIN}"
  echo "  UUID:            ${UUID}"
  echo "  WS 路径:         /natsu  (TLS 由 Apache 处理，外部端口 443)"
  echo "  WS 后端端口:     ${WS_BACKEND_PORT} (127.0.0.1)"
  echo "  /file 目录:      /usr/downloads (不创建，不存在会提醒)"
  echo "  mKCP 端口(UDP):  ${MKCP_PORT}"
  echo "  mKCP header:     ${MKCP_HEADER_TYPE}"
  echo "  mKCP seed:       ${MKCP_SEED}"
  echo
}

vmess_link_ws() {
  local json b64
  json=$(cat <<EOF
{"v":"2","ps":"${REMARK}-ws","add":"${DOMAIN}","port":"443","id":"${UUID}","aid":"0","net":"ws","type":"none","host":"${DOMAIN}","path":"/natsu","tls":"tls"}
EOF
)
  b64=$(echo -n "${json}" | base64 -w 0)
  echo "vmess://${b64}"
}

vmess_link_kcp() {
  local json b64
  json=$(cat <<EOF
{"v":"2","ps":"${REMARK}-kcp","add":"${DOMAIN}","port":"${MKCP_PORT}","id":"${UUID}","aid":"0","net":"kcp","type":"${MKCP_HEADER_TYPE}","host":"","path":"","tls":"","seed":"${MKCP_SEED}"}
EOF
)
  b64=$(echo -n "${json}" | base64 -w 0)
  echo "vmess://${b64}"
}

show_urls() {
  if ! load_state; then
    err "未找到已安装配置：${STATE_FILE}"
    return 1
  fi

  echo
  ok "VMess 分享链接如下："
  echo
  echo "【VMess + WS + TLS (Apache 443)】"
  vmess_link_ws
  echo
  echo "【VMess + mKCP (UDP)】"
  vmess_link_kcp
  echo
  info "提示：mKCP 需要放行 UDP 端口 ${MKCP_PORT}"
  echo
}

check_file_dir() {
  if [[ ! -d /usr/downloads ]]; then
    warn "/usr/downloads 不存在：/file 访问可能 404（按你要求我不会创建该目录）"
  else
    ok "/usr/downloads 存在：/file 将提供目录浏览/下载"
  fi
}

install_all() {
  need_root
  if ! is_debian_like; then
    err "只支持 Debian / Debian-like 系统"
    exit 1
  fi

  prompt_install_params
  apt_install
  ensure_dirs
  download_and_install_v2ray
  write_v2ray_config
  write_v2ray_wrapper_and_service

  apache_enable_modules
  write_apache_vhosts
  obtain_cert
  systemctl restart apache2
  setup_renew_timer

  save_state
  check_file_dir

  ok "安装完成 ✅"
  show_urls
}

stop_and_remove_v2ray() {
  systemctl disable --now v2ray >/dev/null 2>&1 || true
  rm -f "${SERVICE_V2RAY}"
  rm -f "${WRAPPER_BIN}"
  systemctl daemon-reload || true

  rm -rf "${ETC_DIR}"
  rm -rf "${INSTALL_DIR}"
  rm -f /usr/local/bin/v2ray /usr/local/bin/v2ctl >/dev/null 2>&1 || true
  rm -rf "${LOG_DIR}"

  ok "V2Ray 已移除"
}

remove_apache_clean_keep_cert() {
  info "清理 Apache（保留 /etc/letsencrypt 证书）..."

  # 先停 timer（避免卸载过程中 reload apache2）
  systemctl disable --now certbot-renew-2month.timer >/dev/null 2>&1 || true
  rm -f "${RENEW_SERVICE}" "${RENEW_TIMER}"
  systemctl daemon-reload || true

  # 卸载 Apache 之前，尽量删掉我们写入的站点配置（若存在）
  if load_state; then
    a2dissite "${DOMAIN}-ssl.conf" >/dev/null 2>&1 || true
    a2dissite "${DOMAIN}.conf" >/dev/null 2>&1 || true
    rm -f "${APACHE_SITES_AVAIL}/${DOMAIN}.conf" "${APACHE_SITES_AVAIL}/${DOMAIN}-ssl.conf" || true
  fi

  systemctl stop apache2 >/dev/null 2>&1 || true

  export DEBIAN_FRONTEND=noninteractive
  # purge Apache 相关
  apt-get purge -y apache2 apache2-bin apache2-data apache2-utils >/dev/null 2>&1 || true
  apt-get autoremove -y --purge >/dev/null 2>&1 || true

  ok "Apache 已清理（证书目录 /etc/letsencrypt 未动）"
}

uninstall_all() {
  need_root
  if ! is_debian_like; then
    err "只支持 Debian / Debian-like 系统"
    exit 1
  fi

  stop_and_remove_v2ray
  remove_apache_clean_keep_cert

  warn "已卸载完成。注意：证书文件保留在 /etc/letsencrypt，但续期定时器已移除。"
}

reinstall_all() {
  need_root
  info "开始重装：先卸载再安装..."
  uninstall_all
  install_all
}

status_all() {
  echo
  info "V2Ray 状态："
  systemctl status v2ray --no-pager || true
  echo
  info "Apache 状态："
  systemctl status apache2 --no-pager || true
  echo
  info "证书续期 timer："
  systemctl status certbot-renew-2month.timer --no-pager || true
  echo
}

menu() {
  echo
  echo "=============================="
  echo "  Debian VMess 管理脚本"
  echo "  WS 路径: /natsu   文件: /file"
  echo "=============================="
  echo "1) 安装/搭建"
  echo "2) 卸载（清 Apache，保留证书）"
  echo "3) 重新搭建（卸载+安装）"
  echo "4) 显示 VMess URL"
  echo "5) 查看状态"
  echo "0) 退出"
  echo
  read -rp "请选择 [0-5]: " choice
  case "${choice}" in
    1) install_all ;;
    2) uninstall_all ;;
    3) reinstall_all ;;
    4) show_urls ;;
    5) status_all ;;
    0) exit 0 ;;
    *) warn "无效选择" ;;
  esac
}

main() {
  need_root
  while true; do
    menu
  done
}

main "$@"
