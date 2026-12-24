#!/usr/bin/env bash
# VLESS + Reality + Vision 管理脚本（无面板，支持多节点）
# 用法: bash reality.sh   （按菜单和提示操作）
set -euo pipefail

CONF=/usr/local/etc/xray/config.json
NODES=/root/vless-nodes.txt      # 每行: 端口<TAB>名称<TAB>链接
STATE=/root/.reality-env         # 伪装设置
OLDLINK=/root/vless-link.txt     # 旧版脚本的链接文件
INSTALLER=https://github.com/XTLS/Xray-install/raw/main/install-release.sh
SNI=www.amd.com
DOMAIN=""
TARGET=""
NGX=/etc/nginx/conf.d/reality.conf
CERT=/etc/nginx/reality-cert

die() { echo "错误: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "请用 root 运行"

run_installer() {
  local tmp; tmp=$(mktemp)
  curl -fsSL "$INSTALLER" -o "$tmp" || die "下载官方安装脚本失败"
  bash "$tmp" "$@"
  rm -f "$tmp"
}

install_deps() {
  if command -v apt-get >/dev/null; then
    apt-get update -qq && apt-get install -y -qq curl openssl unzip iproute2 jq
  elif command -v dnf >/dev/null; then
    dnf install -y -q curl openssl unzip iproute jq
  else
    die "只支持 Debian/Ubuntu/RHEL 系"
  fi
}

setup_cert() {
  local acme=/root/.acme.sh/acme.sh rc=0
  local saved=/root/.acme.sh/account.conf
  read -rsp "Cloudflare API Token（输入不显示，续用已保存的直接回车）: " CF_Token; echo
  read -rp "Cloudflare Zone ID（续用已保存的直接回车）: " CF_Zone_ID
  if [[ -n $CF_Token && -n $CF_Zone_ID ]]; then
    export CF_Token CF_Zone_ID
  else
    grep -q SAVED_CF_Token "$saved" 2>/dev/null || die "Token 和 Zone ID 不能为空"
    unset CF_Token CF_Zone_ID
  fi

  if command -v apt-get >/dev/null; then
    apt-get install -y -qq nginx cron
    systemctl enable --now cron
  else
    dnf install -y -q nginx cronie
    systemctl enable --now crond
  fi

  if [[ ! -x $acme ]]; then
    read -rp "证书账户邮箱: " ACME_EMAIL
    [[ -n $ACME_EMAIL ]] || die "邮箱不能为空"
    curl -fsSL https://get.acme.sh | sh -s "email=$ACME_EMAIL"
    "$acme" --register-account -m "$ACME_EMAIL"
  fi

  # 返回码 2 = 证书还没到续期时间，跳过
  "$acme" --issue --dns dns_cf -d "$DOMAIN" -d "*.$DOMAIN" || rc=$?
  [[ $rc -eq 0 || $rc -eq 2 ]] || die "证书申请失败"

  mkdir -p "$CERT"
  chmod 700 "$CERT"
  "$acme" --install-cert -d "$DOMAIN" --ecc \
    --key-file "$CERT/key.pem" --fullchain-file "$CERT/fullchain.pem" \
    --reloadcmd "systemctl reload nginx 2>/dev/null || true"
  "$acme" --upgrade --auto-upgrade

  cat > "$NGX" <<EOF
server {
    listen 127.0.0.1:8443 ssl http2;
    server_name $DOMAIN;
    ssl_certificate $CERT/fullchain.pem;
    ssl_certificate_key $CERT/key.pem;
    ssl_protocols TLSv1.3;
    location / {
        default_type text/html;
        return 200 '<h1>Welcome</h1>';
    }
}
EOF
  nginx -t || die "nginx 配置有误"
  systemctl enable nginx
  systemctl restart nginx || die "nginx 启动失败（检查 80 端口是否被占用）"
  SNI=$DOMAIN
  TARGET=127.0.0.1:8443
}

# 测试新配置，通过才替换；启动失败则回滚。参数: 临时配置文件
apply_conf() {
  local new=$1 bak="$CONF.bak"
  xray run -test -config "$new" >/dev/null || die "配置校验失败，原配置未改动"
  cp "$CONF" "$bak"
  command install -m 644 "$new" "$CONF"
  rm -f "$new"
  if ! { systemctl restart xray && sleep 1 && systemctl is-active --quiet xray; }; then
    cp "$bak" "$CONF"
    systemctl restart xray || true
    die "启动失败，已恢复原配置。查看: journalctl -u xray -n 30"
  fi
}

# 把旧版脚本装的单节点导入节点列表
import_old() {
  [[ ! -f $NODES && -s $OLDLINK && -f $CONF ]] || return 0
  local link port tmp
  link=$(head -n1 "$OLDLINK")
  port=$(sed -E 's/.*@[^:]+:([0-9]+)\?.*/\1/' <<<"$link")
  jq -e --argjson p "$port" 'any(.inbounds[]; .port == $p)' "$CONF" >/dev/null 2>&1 || return 0
  tmp=$(mktemp --suffix=.json)
  jq --argjson p "$port" '(.inbounds[] | select(.port == $p)).tag = "node-\($p)"' "$CONF" > "$tmp"
  command install -m 644 "$tmp" "$CONF"; rm -f "$tmp"
  (umask 077; printf '%s\t%s\t%s\n' "$port" "默认节点" "$link" > "$NODES")
  if grep -q '"127.0.0.1:8443"' "$CONF"; then
    TARGET=127.0.0.1:8443
    SNI=$(jq -r --argjson p "$port" '.inbounds[] | select(.port == $p) | .streamSettings.realitySettings.serverNames[0]' "$CONF")
  else
    SNI=$(jq -r --argjson p "$port" '.inbounds[] | select(.port == $p) | .streamSettings.realitySettings.serverNames[0]' "$CONF")
    TARGET=$SNI:443
  fi
  save_state
}

save_state() { (umask 077; printf 'SNI=%q\nTARGET=%q\n' "$SNI" "$TARGET" > "$STATE"); }

need_init() {
  command -v xray >/dev/null && command -v jq >/dev/null && [[ -f $NODES && -f $STATE ]] \
    || die "请先选 1 安装"
  source "$STATE"
}

install() {
  local input
  install_deps
  import_old
  if [[ -s $NODES ]]; then
    read -rp "重新安装会清空所有节点，确定？[Y/n]: " input
    [[ -z $input || $input == [yY] ]] || return 0
  fi

  read -rp "你的域名（申请证书用；直接回车则不申请，借用别人网站伪装）: " DOMAIN
  if [[ -n $DOMAIN ]]; then
    [[ $DOMAIN =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "域名格式不对"
    setup_cert
  else
    read -rp "伪装域名 SNI [$SNI]: " input
    SNI=${input:-$SNI}
    TARGET=$SNI:443
  fi
  echo | timeout 10 openssl s_client -connect "$TARGET" -servername "$SNI" \
    -tls1_3 -alpn h2 2>/dev/null | grep 'ALPN protocol: h2' >/dev/null \
    || die "$SNI 的 TLS1.3 + H2 检测失败"

  run_installer install

  [[ -f $CONF ]] && cp "$CONF" "$CONF.before-init.$(date +%s)"
  chmod 755 "$(dirname "$CONF")"
  cat > "$CONF" <<'EOF'
{
  "log": { "loglevel": "warning" },
  "inbounds": [],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ],
  "routing": {
    "rules": [{ "type": "field", "ip": ["geoip:private"], "outboundTag": "block" }]
  }
}
EOF
  chmod 644 "$CONF"
  (umask 077; : > "$NODES")
  rm -f "$OLDLINK"
  save_state
  systemctl enable xray >/dev/null 2>&1

  # 开启 BBR（部分虚拟化环境不支持，忽略失败）
  printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' \
    > /etc/sysctl.d/99-bbr.conf
  sysctl --system >/dev/null 2>&1 || true

  echo "初始化完成，现在新建第一个节点。"
  add_node
}

add_node() {
  need_init
  local name port uuid keys priv pub sid ip tmp link def addr
  read -rp "节点名称: " name
  name=${name//$'\t'/ }
  [[ -n $name ]] || die "名称不能为空"
  read -rp "节点端口: " port
  [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || die "端口无效"
  [[ $TARGET != 127.0.0.1:8443 || ( $port != 80 && $port != 8443 ) ]] || die "80 和 8443 已留给 nginx"
  jq -e --argjson p "$port" 'any(.inbounds[]; .port == $p)' "$CONF" >/dev/null && die "端口 $port 已有节点"
  [[ -z $(ss -ltnH "sport = :$port") ]] || die "端口 $port 已被其他程序占用（比如 x-ui）"

  ip=$(curl -4 -fsS --max-time 10 https://api.ipify.org) || die "获取公网 IP 失败"
  def=$ip
  [[ $TARGET == 127.0.0.1:8443 ]] && def=$SNI
  read -rp "节点地址（客户端连接用，可填解析到本机的域名）[$def]: " addr
  addr=${addr:-$def}
  [[ $addr =~ ^[A-Za-z0-9.-]+$ ]] || die "地址格式不对"
  if [[ $addr != "$ip" ]] && ! getent ahostsv4 "$addr" | awk '{print $1}' | grep -qxF "$ip"; then
    echo "警告: $addr 当前没有解析到本机 $ip，请检查 A 记录（Cloudflare 要设为仅 DNS / 灰云）"
  fi
  uuid=$(xray uuid)
  keys=$(xray x25519)
  priv=$(echo "$keys" | awk -F': *' '/^Private/{print $2}')
  pub=$(echo "$keys" | awk -F': *' '/^(Password|Public)/{print $2}')
  [[ -n $priv && -n $pub ]] || die "密钥解析失败"
  sid=$(openssl rand -hex 8)

  tmp=$(mktemp --suffix=.json)
  jq --argjson port "$port" --arg id "$uuid" --arg key "$priv" --arg sid "$sid" \
     --arg sni "$SNI" --arg target "$TARGET" '.inbounds += [{
      tag: "node-\($port)", listen: "0.0.0.0", port: $port, protocol: "vless",
      settings: { clients: [{ id: $id, flow: "xtls-rprx-vision" }], decryption: "none" },
      streamSettings: { network: "tcp", security: "reality", realitySettings: {
        target: $target, serverNames: [$sni], privateKey: $key, shortIds: [$sid] } },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
    }]' "$CONF" > "$tmp"
  apply_conf "$tmp"

  link="vless://$uuid@$addr:$port?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$SNI&fp=chrome&pbk=$pub&sid=$sid&type=tcp#$(jq -rn --arg n "$name" '$n|@uri')"
  printf '%s\t%s\t%s\n' "$port" "$name" "$link" >> "$NODES"

  if command -v ufw >/dev/null && ufw status | grep -q 'Status: active'; then
    ufw allow "$port/tcp" >/dev/null
  elif systemctl is-active --quiet firewalld; then
    firewall-cmd -q --permanent --add-port="$port/tcp"
    firewall-cmd -q --reload
  fi

  echo; echo "节点「$name」已创建（记得在云安全组放行 TCP $port）："; echo "$link"
}

list_nodes() {
  need_init
  [[ -s $NODES ]] || { echo "还没有节点"; return 0; }
  awk -F'\t' '{printf "\n%d) %s（端口 %s）\n%s\n", NR, $2, $1, $3}' "$NODES"
}

del_node() {
  need_init
  [[ -s $NODES ]] || { echo "还没有节点"; return 0; }
  local n port name yes tmp
  awk -F'\t' '{printf "%d) %s（端口 %s）\n", NR, $2, $1}' "$NODES"
  read -rp "要删除的序号（回车取消）: " n
  [[ -n $n ]] || return 0
  [[ $n =~ ^[0-9]+$ ]] || die "请输入序号"
  port=$(awk -F'\t' -v n="$n" 'NR==n{print $1}' "$NODES")
  [[ -n $port ]] || die "没有这个序号"
  name=$(awk -F'\t' -v n="$n" 'NR==n{print $2}' "$NODES")
  read -rp "确定删除「$name」？[Y/n]: " yes
  [[ -z $yes || $yes == [yY] ]] || return 0
  tmp=$(mktemp --suffix=.json)
  jq --arg t "node-$port" 'del(.inbounds[] | select(.tag == $t))' "$CONF" > "$tmp"
  apply_conf "$tmp"
  sed -i "${n}d" "$NODES"
  echo "已删除「$name」"
}

update() {
  command -v xray >/dev/null || die "还没有安装 Xray"
  local ver
  echo "当前版本: $(xray version | head -n1)"
  read -rp "要安装的版本号（如 26.3.27，直接回车 = 最新稳定版）: " ver
  if [[ -n $ver ]]; then
    run_installer install --version "$ver"
  else
    run_installer install
  fi
  xray run -test -config "$CONF" >/dev/null || die "新版本不兼容现有配置，可重新运行更新并填回旧版本号"
  systemctl restart xray
  sleep 1
  systemctl is-active --quiet xray || die "启动失败，查看: journalctl -u xray -n 30"
  echo "现在版本: $(xray version | head -n1)"
}

uninstall() {
  local yes port domain=""
  echo "[警告] 此操作将彻底抹除本脚本创建的所有节点、Xray 核心及配置！"
  read -rp "确定执行彻底卸载吗? [Y/n]: " yes || return 0
  [[ -z $yes || $yes == [yY] ]] || return 0

  echo "[信息] 停止所有服务..."
  systemctl disable --now xray >/dev/null 2>&1 || true

  if [[ -f $NODES ]]; then
    while IFS=$'\t' read -r port _; do
      if command -v ufw >/dev/null; then
        ufw delete allow "$port/tcp" >/dev/null 2>&1 || true
      fi
      if command -v firewall-cmd >/dev/null; then
        firewall-cmd -q --permanent --remove-port="$port/tcp" 2>/dev/null || true
      fi
    done < "$NODES"
    if command -v firewall-cmd >/dev/null; then firewall-cmd -q --reload 2>/dev/null || true; fi
  fi
  if [[ -f $STATE ]] && grep -q '127.0.0.1' "$STATE"; then
    domain=$(source "$STATE"; echo "$SNI")
  fi

  if command -v xray >/dev/null; then
    run_installer remove --purge || echo "[警告] 官方卸载脚本执行失败，继续清理本地文件"
  fi
  rm -rf /usr/local/etc/xray /var/log/xray /usr/local/share/xray
  rm -f "$NODES" "$STATE" "$OLDLINK" "$NGX" /etc/sysctl.d/99-bbr.conf
  rm -rf "$CERT"
  systemctl reload nginx >/dev/null 2>&1 || true

  if [[ -n $domain && -x /root/.acme.sh/acme.sh ]]; then
    read -rp "是否同时删除 $domain 的证书（重装需重新申请）？[y/N]: " yes || yes=n
    if [[ $yes == [yY] ]]; then
      /root/.acme.sh/acme.sh --remove -d "$domain" --ecc || true
      rm -rf "/root/.acme.sh/${domain}_ecc"
    fi
  fi
  echo "[成功] 已清理完成！"

  read -rp "是否顺便删除本安装脚本？[Y/n]: " yes || yes=n
  if [[ -z $yes || $yes == [yY] ]]; then
    rm -f -- "$0"
    echo "[成功] 脚本已自毁。再见！"
  fi
  exit 10   # 通知主菜单直接退出
}

menu() {
  cat <<'EOF'

===== VLESS + Reality 管理 =====
1) 安装 / 重新初始化
2) 新建节点
3) 删除节点
4) 查看节点
5) 更新 Xray 版本
6) 卸载
0) 退出
EOF
}

run_choice() {
  [[ $1 =~ ^[2-4]$ ]] && import_old
  case "$1" in
    1) install ;;
    2) add_node ;;
    3) del_node ;;
    4) list_nodes ;;
    5) update ;;
    6) uninstall ;;
    *) die "无效选项" ;;
  esac
}

# 每个操作放在子 shell 里执行，出错也能回到菜单
while true; do
  menu
  read -rp "请选择: " choice || break
  [[ $choice == 0 ]] && break
  set +e
  (set -e; run_choice "$choice")
  rc=$?
  set -e
  [[ $rc -eq 10 ]] && break
  echo
  read -rp "按回车返回菜单..." _ || break
done
