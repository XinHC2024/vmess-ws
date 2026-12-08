#!/usr/bin/env bash
# VMess + WebSocket + no TLS | IPv4 | Debian/Ubuntu with systemd >= 247
# Usage: bash vmess-ws-install.sh [install [port] [public_IP] [host] | host [hostname] | info | status | restart | remove]
set -Eeuo pipefail
umask 077

CONF=/etc/vmess-ws
BIN=/opt/vmess-ws
UNIT=/etc/systemd/system/vmess-ws.service
SERVICE=vmess-ws.service

fail() { printf '错误：%s\n' "$*" >&2; exit 1; }
usage() {
  cat <<'EOF'
VMess + WS + 无 TLS 一键搭建
  bash vmess-ws-install.sh install [端口，默认8080] [公网IPv4，可省略] [自定义Host，可省略]
  bash vmess-ws-install.sh install 8080 "" example.com  自动获取公网IP并设置Host
  bash vmess-ws-install.sh host example.com  修改分享链接中的Host（无需重启）
  bash vmess-ws-install.sh host ""    清空Host
  bash vmess-ws-install.sh info       查看节点和分享链接
  bash vmess-ws-install.sh status     查看服务状态
  bash vmess-ws-install.sh restart    重启服务
  bash vmess-ws-install.sh remove     删除本脚本创建的服务与节点
安装时默认 Host 留空；可自定义客户端 Host，服务端不限制 Host。
不自动修改系统防火墙或云安全组。
EOF
}
require_root() { [[ $EUID -eq 0 ]] || fail '请以 root 身份运行（或使用 sudo bash）。'; }
fetch() { curl -fLsS --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 --retry 2 "$@"; }

validate_host() {
  python3 - "$1" <<'PYHOST'
import ipaddress, re, sys
h=sys.argv[1]
if not h:
    print('')
    sys.exit(0)
# Accept a DNS hostname or IPv4 address, optionally with a numeric port.
# Reject URLs, whitespace, control characters and HTTP header injection.
if not h.isascii() or len(h)>259 or any(c.isspace() for c in h):
    sys.exit(1)
if ':' in h:
    name, sep, port=h.rpartition(':')
    if not re.fullmatch(r'[0-9]{1,5}',port) or not 1<=int(port)<=65535:
        sys.exit(1)
else:
    name=h
if len(name.rstrip('.'))>253 or not name:
    sys.exit(1)
if not all(re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', label) for label in (name[:-1] if name.endswith('.') else name).split('.')):
    sys.exit(1)
if re.fullmatch(r'[0-9.]+',name):
    try: ipaddress.IPv4Address(name)
    except ValueError: sys.exit(1)
print(h)
PYHOST
}

build_config() {
  python3 - "$1" "$2" "$3" "${4:-}" <<'PY'
import json, sys, uuid, base64, ipaddress, pathlib
p=pathlib.Path(sys.argv[1]); port=int(sys.argv[2]); address=str(ipaddress.IPv4Address(sys.argv[3]))
u=str(uuid.uuid4()); path='/'+str(uuid.uuid4()); host=sys.argv[4]
config={"log":{"loglevel":"warning"},"inbounds":[{"listen":"0.0.0.0","port":port,"protocol":"vmess","settings":{"clients":[{"id":u,"alterId":0}]},"streamSettings":{"network":"ws","security":"none","wsSettings":{"path":path}}}],"outbounds":[{"protocol":"freedom","tag":"direct"}]}
profile={"v":"2","ps":"VMess-WS-"+address,"add":address,"port":str(port),"id":u,"aid":"0","scy":"auto","net":"ws","type":"none","host":host,"path":path,"tls":""}
(p/'config.json').write_text(json.dumps(config,indent=2)+'\n')
(p/'profile.json').write_text(json.dumps(profile,indent=2)+'\n')
(p/'link.txt').write_text('vmess://'+base64.b64encode(json.dumps(profile,separators=(',',':')).encode()).decode()+'\n')
PY
}

show_info() {
  [[ -s "$CONF/profile.json" && -s "$CONF/link.txt" ]] || fail '没有找到本脚本生成的节点。'
  python3 - "$CONF/profile.json" <<'PY'
import json, sys
p=json.load(open(sys.argv[1]))
print('\n========== VMess + WS + 无 TLS ==========')
for key,label in [('ps','别名'),('add','地址'),('port','端口'),('id','UUID'),('aid','AlterID'),('scy','加密'),('net','传输'),('type','伪装类型'),('host','Host'),('path','Path'),('tls','TLS')]:
    print(f'{label:<12}: {p[key] or "（留空）"}')
print('\n分享链接（复制到 v2rayN 导入）：')
PY
  cat "$CONF/link.txt"
  printf '\n链接保存在 %s/link.txt（仅 root 可读）。\n' "$CONF"
}

install_node() (
  require_root
  [[ -d /run/systemd/system ]] || fail '需要正在运行的 systemd（不是普通容器/WSL）。'
  local port=${1:-8080} address=${2:-} host=${3:-} arch asset tmp version
  [[ $# -le 3 ]] || fail '参数过多。'
  [[ "$port" =~ ^[0-9]{1,5}$ ]] || fail '端口必须为 1024–65535 的整数。'
  port=$((10#$port))
  ((port>=1024 && port<=65535)) || fail '端口必须在 1024–65535 之间。'
  [[ -r /etc/os-release ]] || fail '无法识别系统。'
  . /etc/os-release
  [[ "$ID" == debian || "$ID" == ubuntu ]] || fail '本脚本仅支持 Debian / Ubuntu。'
  version=$(systemctl --version | awk 'NR==1 {print $2}')
  ((version>=247)) || fail '需要 systemd 247 或更新版本。'
  exec 9>/run/lock/vmess-ws-install.lock
  flock -n 9 || fail '另一个安装操作正在运行。'
  for f in "$CONF" "$BIN" "$UNIT"; do
    [[ ! -e "$f" && ! -L "$f" ]] || fail "检测到已有文件 $f；为避免覆盖，请使用 info 或先 remove。"
  done
  if systemctl cat "$SERVICE" >/dev/null 2>&1; then fail '已存在同名 systemd 服务。'; fi
  case $(uname -m) in
    x86_64) asset=Xray-linux-64.zip;;
    aarch64|arm64) asset=Xray-linux-arm64-v8a.zip;;
    *) fail '仅支持 x86_64 / ARM64。';;
  esac
  if ! command -v curl >/dev/null || ! command -v python3 >/dev/null || ! command -v ss >/dev/null || [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates python3 iproute2
  fi
  # Interactive setup when Host is not supplied; unattended installs stay non-interactive.
  if (( $# < 3 )) && [[ -t 0 && -t 1 ]]; then
    read -r -p '自定义 WebSocket Host（直接回车留空）: ' host || fail '读取 Host 失败。'
  fi
  host=$(validate_host "$host") || fail 'Host 格式无效，请输入域名或IPv4（可带端口），不要输入 http://、路径或空格。'
  if ss -H -ltn "sport = :$port" | grep -q .; then fail "端口 $port 已被占用，请换一个端口。"; fi
  if [[ -z "$address" ]]; then
    address=$(fetch -4 --max-time 15 https://api.ipify.org) || fail '无法获取公网 IP，请手动指定。'
  fi
  address=$(python3 - "$address" <<'PY'
import ipaddress,sys
try:
    p=ipaddress.IPv4Address(sys.argv[1].strip())
    if not p.is_global or p.is_multicast: raise ValueError('not a public unicast IPv4')
    print(p)
except ValueError: sys.exit(1)
PY
  ) || fail '请输入有效的公网 IPv4。'
  tmp=$(mktemp -d)
  local created_conf=0 created_bin=0 created_unit=0 success=0
  cleanup() {
    local rc=$?
    trap - EXIT
    if (( ! success )); then
      if (( created_unit )); then
        systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true
        rm -f -- "$UNIT"
        systemctl daemon-reload || true
      fi
      if (( created_conf )); then rm -rf -- "$CONF"; fi
      if (( created_bin )); then rm -rf -- "$BIN"; fi
    fi
    rm -rf -- "$tmp"
    exit "$rc"
  }
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  printf '正在下载 Xray 官方稳定版（%s）...\n' "$asset"
  fetch -o "$tmp/release.json" https://api.github.com/repos/XTLS/Xray-core/releases/latest
  # Only use the official repository and require GitHub's SHA-256 asset digest.
  python3 - "$tmp/release.json" "$asset" > "$tmp/asset.txt" <<'PY'
import sys,json,re
r=json.load(open(sys.argv[1])); name=sys.argv[2]
a=next((a for a in r.get('assets',[]) if a['name']==name),None)
if not a: sys.exit('官方 Release 中找不到适合本机的安装包。')
url=a.get('browser_download_url',''); digest=a.get('digest') or ''
if not url.startswith('https://github.com/XTLS/Xray-core/releases/download/') or not re.fullmatch(r'sha256:[a-fA-F0-9]{64}',digest):
    sys.exit('下载地址或 SHA-256 摘要缺失；为安全起见停止安装。')
print(url); print(digest[7:])
PY
  local -a meta
  mapfile -t meta < "$tmp/asset.txt"
  fetch -o "$tmp/xray.zip" "${meta[0]}"
  printf '%s  %s\n' "${meta[1]}" "$tmp/xray.zip" | sha256sum -c -
  python3 - "$tmp" <<'PY'
import pathlib,sys,zipfile
p=pathlib.Path(sys.argv[1])
with zipfile.ZipFile(p/'xray.zip') as z:
    (p/'xray').write_bytes(z.read('xray'))
PY
  chmod 755 "$tmp/xray"
  build_config "$tmp" "$port" "$address" "$host"
  "$tmp/xray" run -test -config "$tmp/config.json"
  mkdir -m 700 -- "$CONF"; created_conf=1
  mkdir -m 755 -- "$BIN"; created_bin=1
  install -m 755 "$tmp/xray" "$BIN/xray"
  install -m 600 "$tmp/config.json" "$tmp/profile.json" "$tmp/link.txt" "$CONF/"
  cat > "$tmp/vmess-ws.service" <<'EOF'
[Unit]
Description=Standalone VMess WebSocket Proxy
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
DynamicUser=yes
LoadCredential=config.json:/etc/vmess-ws/config.json
ExecStart=/opt/vmess-ws/xray run -config %d/config.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  install -m 644 "$tmp/vmess-ws.service" "$UNIT"; created_unit=1
  systemctl daemon-reload
  systemctl enable --now "$SERVICE"
  for _ in {1..10}; do
    if systemctl is-active --quiet "$SERVICE" && ss -H -ltnp "sport = :$port" | grep -q 'xray'; then
      success=1; break
    fi
    sleep 1
  done
  if (( ! success )); then
    journalctl -u "$SERVICE" -n 30 --no-pager >&2 || true
    fail '服务未成功监听，已安排清理本次新建文件。'
  fi
  printf '\n安装成功，服务已启动并设置开机自启。\n'
  show_info
  printf '\n请在云安全组及系统防火墙（如已启用）放行 TCP %s。\n' "$port"
  printf '如使用 UFW：ufw allow %s/tcp\n' "$port"
  printf '如果连接失败，请检查 VPS 公网地址、端口及系统时间。\n'
)

change_host() (
  require_root
  [[ $# -le 1 ]] || fail '用法：bash vmess-ws-install.sh host [域名或空字符串]'
  local host=${1:-}
  if (( $# == 0 )); then
    [[ -t 0 && -t 1 ]] || fail '非交互模式请指定 Host；清空请传入空字符串。'
    read -r -p '请输入新的 Host（直接回车清空）: ' host || fail '读取 Host 失败。'
  fi
  host=$(validate_host "$host") || fail 'Host 格式无效，请输入域名或IPv4（可带端口），不要输入 http://、路径或空格。'
  exec 9>/run/lock/vmess-ws-install.lock
  flock -n 9 || fail '另一个安装或修改操作正在运行。'
  [[ -s "$CONF/profile.json" && -s "$CONF/config.json" && -s "$CONF/link.txt" ]] || fail '没有找到本脚本生成的节点。'
  python3 - "$CONF" "$host" <<'PYCHANGE'
import base64, json, os, pathlib, sys, tempfile
p=pathlib.Path(sys.argv[1]); h=sys.argv[2]
profile=json.loads((p/'profile.json').read_text())
config=json.loads((p/'config.json').read_text())
stream=config['inbounds'][0]['streamSettings']
if stream.get('network')!='ws' or stream.get('security','none')!='none' or stream.get('wsSettings',{}).get('host') or stream.get('wsSettings',{}).get('headers'):
    sys.exit('服务端存在自定义传输或 Host 设置，为避免不一致，停止修改。')
profile['host']=h
values={'profile.json':json.dumps(profile,indent=2)+'\n','link.txt':'vmess://'+base64.b64encode(json.dumps(profile,separators=(',',':')).encode()).decode()+'\n'}
# Stage both files in the private configuration directory before replacing them.
with tempfile.TemporaryDirectory(prefix='.host-', dir=p) as d:
    for name,value in values.items():
        dest=pathlib.Path(d)/name
        with dest.open('w') as f:
            f.write(value)
            f.flush()
            os.fsync(f.fileno())
        dest.chmod(0o600)
    for name in values:
        os.replace(pathlib.Path(d)/name,p/name)
PYCHANGE
  printf 'Host 已更新，仅修改客户端分享配置；服务端、UUID、Path 和端口保持不变。无需重启。\n'
  show_info
)

remove_node() {
  [[ -f "$CONF/profile.json" && -f "$UNIT" && -x "$BIN/xray" ]] || fail '没有找到完整的本脚本安装记录；不自动删除文件。'
  systemctl disable --now "$SERVICE"
  rm -f -- "$UNIT"
  rm -rf -- "$CONF" "$BIN"
  systemctl daemon-reload
  printf '本脚本创建的服务与配置已删除；其他 Xray 实例、防火墙规则未修改。\n'
}

main() {
  local cmd=${1:-install}
  if (($#)); then shift; fi
  case "$cmd" in
    -h|--help|help) usage;;
    install) install_node "$@";;
    info) require_root; show_info;;
    host) change_host "$@";;
    status) require_root; systemctl status "$SERVICE" --no-pager;;
    restart) require_root; systemctl restart "$SERVICE"; systemctl is-active "$SERVICE";;
    remove) require_root; remove_node;;
    *) usage; exit 1;;
  esac
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
