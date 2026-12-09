#!/bin/sh
###############################################################################
# syno_cert_deploy.sh
#
#   独立的 Synology DSM / SRM 外部证书部署脚本（转制自 acme.sh 的
#   deploy hook `deploy/synology_dsm.sh`）。
#
#   与原 hook 的区别：
#     * 不依赖 acme.sh 内部的 _get/_post/_savedeployconf 等函数；
#     * 证书文件不再由 acme.sh 传入，而是从【命令行参数 / 配置文件 /
#       环境变量】三个来源读取（优先级：命令行 > 配置文件 > 环境变量）；
#     * 所有凭据/参数都可通过配置文件持久化，便于无人值守续期；
#     * 内部用 curl 的 --data-urlencode 与 -F 生成请求，代码更短、更稳。
#
#   功能（与原 hook 等价）：
#     * 通过 Synology WebAPI（SYNO.API.Auth / SYNO.Core.Certificate）导入证书；
#     * 支持按描述（description）精确替换已有证书，可选 --create 新建；
#     * 支持用户名+密码、2FA-OTP（交互输入 OTP 或 SYNO_TOTP_SECRET 自动算码）；
#     * 支持 SYNO_USE_TEMP_ADMIN 本机临时管理员模式（需 root + synouser 等）。
#
#   依赖：
#     * curl（必需）
#     * openssl（仅在 TOTP 无值守模式 SYNO_TOTP_SECRET 时需要）
#     * xxd / perl / python3（三选一，仅在 TOTP 模式时用于 hex<->binary）
#     * synouser、synogroup、synosetkeyvalue、synogetkeyvalue（仅临时管理员模式）
#
#   用法示例：
#     # 远程，用户名+密码，按描述替换证书
#     ./syno_cert_deploy.sh \
#         --host 192.168.1.100 --scheme http --port 5000 \
#         --username admin --password 'secret' \
#         --cert-desc 'mysite' \
#         --key-file /path/domain.key \
#         --cert-file /path/domain.cer \
#         --ca-file /path/ca.cer
#
#     # 无人值守（TOTP 自动算码），凭据放配置文件
#     ./syno_cert_deploy.sh --config ./syno.conf \
#         --key-file ... --cert-file ... --ca-file ...
#
#     # 本机临时管理员模式（在 DSM 本机以 root 运行）
#     ./syno_cert_deploy.sh --temp-admin --cert-desc 'mysite' \
#         --key-file ... --cert-file ... --ca-file ...
#
#   配置文件格式（shell 可 source 的 KEY=value，KEY 沿用 SYNO_* 命名）：
#     SYNO_HOSTNAME="192.168.1.100"
#     SYNO_SCHEME="http"
#     SYNO_PORT="5000"
#     SYNO_USERNAME="admin"
#     SYNO_PASSWORD="secret"            # 注意：请对配置文件执行 chmod 600
#     SYNO_TOTP_SECRET="JBSWY3DPEHPK3PXP"  # 2FA 的 Base32 密钥，可实现无值守
#     SYNO_CERTIFICATE="mysite"
#     SYNO_CREATE="1"
#
#   返回码：0 成功，非 0 失败。
###############################################################################

# ----------------------------- 基础工具函数 --------------------------------

# 默认 umask：新建文件仅属主可读写（配合 chmod 600 的配置文件与临时文件）
umask 077

# 打印普通信息 / 错误（运行时状态行保持 ASCII，见全局规范注释）
info()  { printf '%s\n' "[INFO] $*"; }
err()   { printf '%s\n' "[ERROR] $*" >&2; }
warn()  { printf '%s\n' "[WARN] $*" >&2; }

# ------- 全局回退状态（用于 trap 故障还原，见 cleanup_handler）-------
_TEMP_ADMIN_CREATED=""        # 非空表示已创建临时管理员，需删除
_OTP_ORIG_VALUE=""            # 非空表示 otp_enforce_option 被改过，需恢复
_MP_TMPDIR=""                 # 临时 multipart 目录，需删除
_SID=""                       # 已登入会话，用于尽力登出
_DID_LOGOUT=""                # 标记是否已登出，避免重复

# ---------------------- 故障自愈日志（journal） ----------------------------
# trap 只能覆盖能被捕获的退出（正常退出、INT/TERM/HUP）。SIGKILL、断电、
# 硬重启、内核 panic 无法捕获——那些情况下进程内清理代码根本不会运行。
#
# fail-safe 的真正做法：**把"危险状态"先持久化到磁盘，下次运行时自动修复**。
# 本脚本在做出任何不可逆/有安全影响的动作之前，先写 journal：
#   - 创建临时管理员之前：记录 username（以便崩溃后删除）
#   - 修改 otp_enforce_option 之前：记录原值（以便崩溃后恢复）
# 每次启动时（以及显式 --recover）先读 journal，若存在则先自愈再继续。
#
# journal 内容为 KEY=VALUE 行，仅 root 可读（umask 077 保证）。
# journal 目录选择：
#   - 用户显式指定 JOURNAL_DIR：必须可写，否则直接失败（不得静默回退，
#     否则会削弱 fail-safe 保证——用户以为有 journal，实际写到了别处）；
#   - 未指定：默认 /var/tmp，不可写则退化到 TMPDIR。
JOURNAL_DIR_EXPLICIT="${JOURNAL_DIR:-}"
if [ -n "$JOURNAL_DIR_EXPLICIT" ]; then
  if [ ! -d "$JOURNAL_DIR_EXPLICIT" ] || [ ! -w "$JOURNAL_DIR_EXPLICIT" ]; then
    printf '%s\n' "[ERROR] JOURNAL_DIR is set but not writable: $JOURNAL_DIR_EXPLICIT" >&2
    printf '%s\n' "[ERROR] Refusing to run without a durable recovery journal (fail-safe)." >&2
    exit 1
  fi
  JOURNAL_DIR="$JOURNAL_DIR_EXPLICIT"
else
  JOURNAL_DIR="/var/tmp"
  if [ ! -d "$JOURNAL_DIR" ] || [ ! -w "$JOURNAL_DIR" ]; then
    JOURNAL_DIR="${TMPDIR:-/tmp}"
  fi
fi
JOURNAL="$JOURNAL_DIR/syno_cert_deploy.journal"

_journal_write() {
  # 写入 KEY=VALUE 对（stdin），原子替换并落盘
  _jt="$JOURNAL.tmp.$$"
  cat > "$_jt" 2>/dev/null || { rm -f "$_jt"; return 1; }
  chmod 600 "$_jt" 2>/dev/null || true
  mv -f "$_jt" "$JOURNAL" 2>/dev/null || { rm -f "$_jt"; return 1; }
  # 尽力同步到磁盘，降低断电丢数据的概率
  sync 2>/dev/null || true
  return 0
}

_journal_remove() {
  rm -f "$JOURNAL" 2>/dev/null || true
  sync 2>/dev/null || true
}

_journal_get() { # $1=key
  [ -r "$JOURNAL" ] || return 0
  sed -n "s/^$1=//p" "$JOURNAL" 2>/dev/null | head -n 1
}

# 读取 journal 并修复上一次异常中断留下的危险状态。
# 只在确实能操作对应工具时执行；修复后删除 journal。
recover_from_journal() {
  [ -r "$JOURNAL" ] || return 0

  _j_user=$(_journal_get TEMP_ADMIN_USER)
  _j_otp=$(_journal_get OTP_ORIG)
  _j_otp_changed=$(_journal_get OTP_CHANGED)

  if [ -z "$_j_user" ] && [ "${_j_otp_changed:-0}" != "1" ]; then
    # journal 存在但无有效危险项，清掉即可
    _journal_remove
    return 0
  fi

  warn "Detected an interrupted previous run (journal: $JOURNAL). Recovering..."

  # 1) 恢复被临时关闭的强制 2FA（安全关键：必须最先恢复）
  if [ "${_j_otp_changed:-0}" = "1" ]; then
    if has_cmd synosetkeyvalue && [ -n "$_j_otp" ]; then
      if synosetkeyvalue /etc/synoinfo.conf otp_enforce_option "$_j_otp" >/dev/null 2>&1; then
        info "Recovered otp_enforce_option to '$_j_otp'."
      else
        err "Failed to restore otp_enforce_option; please run: synosetkeyvalue /etc/synoinfo.conf otp_enforce_option '$_j_otp'"
        return 1   # 保留 journal，等待人工/下次重试
      fi
    elif [ "${_j_otp_changed:-0}" = "1" ]; then
      err "2FA enforcement was disabled by a previous run but synosetkeyvalue is unavailable. Manually run: synosetkeyvalue /etc/synoinfo.conf otp_enforce_option '$_j_otp'"
      return 1
    fi
  fi

  # 2) 删除残留的临时管理员（一个拥有管理员权限的账号）
  if [ -n "$_j_user" ]; then
    if has_cmd synouser; then
      if synouser --del "$_j_user" >/dev/null 2>&1; then
        info "Removed leftover temp admin user '$_j_user'."
      else
        # 用户可能本就不存在：再探测一次
        if synouser --get "$_j_user" >/dev/null 2>&1; then
          err "Failed to remove leftover temp admin '$_j_user'; please run: synouser --del '$_j_user'"
          return 1
        fi
        info "Leftover temp admin '$_j_user' already absent."
      fi
    else
      err "Leftover temp admin '$_j_user' may exist; run 'synouser --del $_j_user' manually."
      return 1
    fi
  fi

  _journal_remove
  info "Recovery complete; journal cleared."
  return 0
}

# 运行期调试输出级别 DEBUG（0 关闭，1/2/3 递增）由命令行 --debug 设定
DEBUG="${DEBUG:-0}"
debug() { [ "$DEBUG" -ge "${1:-1}" ] 2>/dev/null && printf '%s\n' "[DEBUG] $2" >&2; return 0; }

# 判断命令是否存在
has_cmd() { command -v "$1" >/dev/null 2>&1; }

# 十六进制文本 -> 二进制（stdin -> stdout），三选一后端
hex2bin() {
  if has_cmd xxd; then
    xxd -r -p 2>/dev/null && return 0
  elif has_cmd perl; then
    perl -0777 -e 'print pack("H*", <STDIN>)' 2>/dev/null && return 0
  elif has_cmd python3; then
    python3 -c 'import sys; sys.stdout.buffer.write(bytes.fromhex(sys.stdin.read().strip()))' 2>/dev/null && return 0
  else
    return 1
  fi
}

# 根据 RFC 6238 (HMAC-SHA1, 30s 步长) 生成 6 位 TOTP 码。
# 用法: syno_totp <base32_secret> [unix_time]
# 无明显差别地复刻原 hook 的 _syno_totp，仅把 HMAC 改用 openssl 完成。
syno_totp() {
  _syno_secret=$(printf '%s' "$1" | tr -d ' =\r\n' | tr 'a-z' 'A-Z')
  _syno_time="${2:-$(date -u +%s)}"
  _syno_alphabet="ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
  _syno_buffer=0
  _syno_bits=0
  _syno_keyhex=""
  _syno_rest="$_syno_secret"

  # 手工 Base32 解码 -> hex key
  while [ -n "$_syno_rest" ]; do
    _syno_c="${_syno_rest%"${_syno_rest#?}"}"
    _syno_rest="${_syno_rest#?}"
    _syno_prefix="${_syno_alphabet%%"$_syno_c"*}"
    if [ "${#_syno_prefix}" -eq 32 ]; then
      err "SYNO_TOTP_SECRET contains an invalid Base32 character."
      return 1
    fi
    _syno_buffer=$(((_syno_buffer << 5) | ${#_syno_prefix}))
    _syno_bits=$((_syno_bits + 5))
    if [ "$_syno_bits" -ge 8 ]; then
      _syno_bits=$((_syno_bits - 8))
      _syno_keyhex="$_syno_keyhex$(printf '%02x' $(((_syno_buffer >> _syno_bits) & 255)))"
      _syno_buffer=$((_syno_buffer & ((1 << _syno_bits) - 1)))
    fi
  done
  if [ -z "$_syno_keyhex" ]; then
    err "SYNO_TOTP_SECRET is empty or too short."
    return 1
  fi

  if ! has_cmd openssl; then
    err "openssl is required when SYNO_TOTP_SECRET is used (TOTP calculation)."
    return 1
  fi

  # HMAC-SHA1 over 8-byte big-endian time counter
  _syno_counter=$((_syno_time / 30))
  _syno_counter_hex=$(printf '%016x' "$_syno_counter")
  # HMAC-SHA1 binary -> od -> hex，全程管道，不经过 $(...) 捕获二进制，
  # 避免摘要末字节为 0x0a 时被命令替换截断导致读错偏移。
  _syno_digest=$(printf '%s' "$_syno_counter_hex" | hex2bin \
    | openssl dgst -sha1 -mac HMAC -macopt "hexkey:$_syno_keyhex" -binary 2>/dev/null \
    | od -A n -v -t x1 2>/dev/null | tr -d ' \n')
  if [ -z "$_syno_digest" ]; then
    # 旧版 openssl 无 -mac HMAC，回退到 -hmac
    _syno_digest=$(printf '%s' "$_syno_counter_hex" | hex2bin \
      | openssl dgst -sha1 -hmac "$(printf '%s' "$_syno_keyhex" | hex2bin)" -binary 2>/dev/null \
      | od -A n -v -t x1 2>/dev/null | tr -d ' \n')
  fi
  if [ "${#_syno_digest}" -ne 40 ]; then
    err "Failed to calculate HMAC-SHA1 for 2FA-OTP code."
    return 1
  fi

  # 动态截断（RFC 4226）
  _syno_off_char=$(printf '%s' "$_syno_digest" | cut -c 40)
  _syno_offset=$((0x$_syno_off_char * 2 + 1))
  _syno_part=$(printf '%s' "$_syno_digest" | cut -c "$_syno_offset-$((_syno_offset + 7))")
  printf '%06d\n' $(((0x$_syno_part & 0x7FFFFFFF) % 1000000))
}

# 临时管理员相关（仅在 SYNO_USE_TEMP_ADMIN=1 时使用，DSM 本机 root 运行）
temp_admin_create() {
  _username="$1"
  _password="$2"
  synouser --del "$_username" >/dev/null 2>/dev/null
  synouser --add "$_username" "$_password" "" 0 "" 0 >/dev/null
}

temp_admin_cleanup() {
  _flag=$1
  _username=$2
  if [ -n "$_flag" ]; then
    debug 1 "Cleanuping temp admin user..."
    synouser --del "$_username" >/dev/null 2>&1 || true
  fi
  _TEMP_ADMIN_CREATED=""
  # 正常清理完成：清除 journal（若本次确实未留下危险状态）
  if [ -z "$_OTP_ORIG_VALUE" ]; then
    _journal_remove
  fi
}

# ------------------------- 故障还原（trap 处理器） -------------------------
# 在退出/被中断时尽力把系统恢复到运行前状态：
#   1) 恢复被临时改动的 otp_enforce_option（最重要：否则强制 2FA 永久关闭）
#   2) 登出会话（避免占用 DSM「已连接用户」）
#   3) 删除临时管理员账号（否则残留一个有 admin 权限的账号）
#   4) 删除临时文件
# 顺序与正常退出路径保持一致：先登出，再删临时管理员。
_cleanup_handler() {
  _rc=$?
  # 只在异常收尾时额外工作；正常路径已自行完成清理（相关标记已被清空）
  if [ -n "$_OTP_ORIG_VALUE" ]; then
    # 优先恢复原值
    if command -v synosetkeyvalue >/dev/null 2>&1; then
      synosetkeyvalue /etc/synoinfo.conf otp_enforce_option "$_OTP_ORIG_VALUE" 2>/dev/null \
        && printf '%s\n' "[WARN] Failure fallback: restored otp_enforce_option=$_OTP_ORIG_VALUE" >&2
    fi
    _OTP_ORIG_VALUE=""
  fi
  if [ -n "$_SID" ] && [ -z "$_DID_LOGOUT" ]; then
    logout 2>/dev/null || true
    _DID_LOGOUT=1
  fi
  if [ -n "$_TEMP_ADMIN_CREATED" ]; then
    if command -v synouser >/dev/null 2>&1; then
      synouser --del "$_TEMP_ADMIN_CREATED" >/dev/null 2>&1 \
        && printf '%s\n' "[WARN] Failure fallback: removed temp admin user $_TEMP_ADMIN_CREATED" >&2
    fi
    _TEMP_ADMIN_CREATED=""
  fi
  if [ -n "$_MP_TMPDIR" ] && [ -d "$_MP_TMPDIR" ]; then
    rm -rf "$_MP_TMPDIR" 2>/dev/null || true
    _MP_TMPDIR=""
  fi
  # 只有在本次确实完成了全部收尾（无残留危险状态）时才清除 journal。
  # 若仍有未恢复项，保留 journal 交由下次运行自愈。
  if [ -z "$_OTP_ORIG_VALUE" ] && [ -z "$_TEMP_ADMIN_CREATED" ]; then
    _journal_remove
  fi
  return $_rc
}

# 在开始任何有副作用的操作前安装 trap（EXIT 覆盖正常/异常/信号中断）
trap '_cleanup_handler' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# 从 JSON 响应中提取字段值（简单 grep/sed，与原 hook 相同方案）
json_prop() { # $1=response $2=prop
  printf '%s' "$1" | sed -n "s/.*\"$2\" *: *\"\([^\"]*\).*/\1/p"
}

error_code_of() { # $1=response
  printf '%s' "$1" | grep '"error":' | grep -o '"code":[0-9]*' | grep -Eo '[0-9]+'
}

# 把相对路径转为绝对路径（不依赖 realpath；以当前工作目录为基准）。
# 目的：写进配置文件的证书路径在 cron 等不同工作目录下仍可用。
_abspath() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    */*|*)
      # 若是已存在的文件，用 cd 到其目录求出绝对路径（同时归一 . 和 ..）
      if [ -e "$1" ]; then
        ( cd "$(dirname "$1")" 2>/dev/null && printf '%s/%s' "$(pwd)" "$(basename "$1")" ) || printf '%s' "$1"
      else
        printf '%s/%s' "$(pwd)" "$1"
      fi ;;
  esac
}

# 保存配置的实现（写回 CONFIG_FILE，敏感字段保留明文但 chmod 600）
_save_config() {
  _cfg="$CONFIG_FILE"
  # 证书路径一律写成绝对路径，避免 cron 工作目录不同导致找不到文件
  _ak="$(_abspath "$SYNO_KEY_FILE")"
  _ac="$(_abspath "$SYNO_CERT_FILE")"
  _aa="$(_abspath "$SYNO_CA_FILE")"
  # 原子写：先写临时文件（umask 077 保证只有属主可读），再 mv 覆盖
  _ctmp="$_cfg.tmp.$$"
  {
    echo "# syno_cert_deploy.sh config (auto-generated)"
    echo "SYNO_HOSTNAME='$SYNO_HOSTNAME'"
    echo "SYNO_SCHEME='$SYNO_SCHEME'"
    echo "SYNO_PORT='$SYNO_PORT'"
    echo "SYNO_USE_TOKEN='$SYNO_USE_TOKEN'"
    echo "SYNO_CERTIFICATE='$SYNO_CERTIFICATE'"
    [ -n "$SYNO_CREATE" ] && echo "SYNO_CREATE='1'"
    # 证书文件位置（纳入配置，计划任务只需 --config 一个参数；存绝对路径）
    echo "SYNO_KEY_FILE='$_ak'"
    echo "SYNO_CERT_FILE='$_ac'"
    echo "SYNO_CA_FILE='$_aa'"
    if [ -n "$SYNO_USE_TEMP_ADMIN" ]; then
      echo "SYNO_USE_TEMP_ADMIN='1'"
      echo "SYNO_LOCAL_HOSTNAME='${SYNO_LOCAL_HOSTNAME:-}'"
    else
      echo "SYNO_USERNAME='$SYNO_USERNAME'"
      echo "SYNO_PASSWORD='$SYNO_PASSWORD'"
      [ -n "$SYNO_DEVICE_ID" ] && echo "SYNO_DEVICE_ID='$SYNO_DEVICE_ID'"
      [ -n "$SYNO_DEVICE_NAME" ] && echo "SYNO_DEVICE_NAME='$SYNO_DEVICE_NAME'"
      [ -n "$SYNO_TOTP_SECRET" ] && echo "SYNO_TOTP_SECRET='$SYNO_TOTP_SECRET'"
    fi
    # 保证 { } 块整体返回 0（否则上面条件不成立的 [ -n ] && echo 会让整个块失败）
    :
  } > "$_ctmp" || { rm -f "$_ctmp"; err "Cannot write config file: $CONFIG_FILE"; return 1; }
  chmod 600 "$_ctmp"
  mv -f "$_ctmp" "$_cfg" || { rm -f "$_ctmp"; err "Cannot replace config file: $CONFIG_FILE"; return 1; }
  # 同步为绝对路径，保证本次后续步骤与下次运行一致
  SYNO_KEY_FILE="$_ak"; SYNO_CERT_FILE="$_ac"; SYNO_CA_FILE="$_aa"
  info "Saved config to $_cfg (chmod 600). Protect it like your password."
}

# ------------------------------ 默认值与加载 --------------------------------

# 默认值（环境变量优先于默认值；后续配置文件覆盖环境变量；命令行最后覆盖）
SYNO_SCHEME="${SYNO_SCHEME:-http}"
SYNO_HOSTNAME="${SYNO_HOSTNAME:-localhost}"
SYNO_PORT="${SYNO_PORT:-5000}"
SYNO_USE_TOKEN="${SYNO_USE_TOKEN:-1}"

SYNO_USERNAME="${SYNO_USERNAME:-}"
SYNO_PASSWORD="${SYNO_PASSWORD:-}"
SYNO_USE_TEMP_ADMIN="${SYNO_USE_TEMP_ADMIN:-}"
SYNO_LOCAL_HOSTNAME="${SYNO_LOCAL_HOSTNAME:-}"
SYNO_OTP_CODE="${SYNO_OTP_CODE:-}"
SYNO_DEVICE_NAME="${SYNO_DEVICE_NAME:-}"
SYNO_DEVICE_ID="${SYNO_DEVICE_ID:-}"
SYNO_TOTP_SECRET="${SYNO_TOTP_SECRET:-}"
SYNO_CERTIFICATE="${SYNO_CERTIFICATE:-}"
SYNO_CREATE="${SYNO_CREATE:-}"
SYNO_KEY_FILE="${SYNO_KEY_FILE:-}"
SYNO_CERT_FILE="${SYNO_CERT_FILE:-}"
SYNO_CA_FILE="${SYNO_CA_FILE:-}"

CONFIG_FILE="${SYNO_CONFIG_FILE:-}"
SAVE_CONFIG="0"
RECOVER_ONLY="0"

usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  Connection:
    --scheme <http|https>     DSM 访问协议（默认 http）
    --host <hostname>         DSM 主机/IP（默认 localhost）
    --port <port>             DSM 端口（默认 5000）

  Credentials:
    --username <user>         管理员账号
    --password <pass>         管理员密码
    --temp-admin              本机临时管理员模式（需 root，仅 DSM 本机可用）
    --local-hostname          配合 --temp-admin，确认 host 指向本机
    --otp-code <code>         2FA-OTP 一次性码（避免交互输入）
    --device-name <name>      2FA 设备名（默认 CertRenewal）
    --device-id <id>          已登记的 2FA 设备 ID（可免每次输 OTP）
    --totp-secret <secret>    2FA 的 Base32 密钥，用于自动生成 OTP（无值守）
    --use-token <0|1>         是否启用 SynoToken 认证（默认 1，SRM 设 0）
    --insecure                跳过 TLS 证书校验（自签证书 https 时使用；
                              等价于原 hook 的 HTTPS_INSECURE=1）
    --recover                 仅执行上一次异常中断的自动修复（不部署）

  Certificate:
    --cert-desc <desc>        目标证书描述（用于定位/命名）
    --create                   找不到描述时允许新建证书
    --key-file <path>         私钥文件（必填）
    --cert-file <path>        证书文件（必填）
    --ca-file <path>          中间证书文件（必填）

  Config / misc:
    --config <file>           从配置文件加载（shell KEY=value 格式）
    --save-config             把当前参数写回 --config 指定的文件（chmod 600）
    --debug [1|2|3]           调试输出级别
    --help                    显示本帮助

优先级：命令行 > 配置文件 > 环境变量 > 默认值。
EOF
}

# 预扫描命令行中的 --config / --save-config，以便在下文先加载配置文件
_prev=""
_save_req=""
for _a in "$@"; do
  case "$_a" in
    --config=*) CONFIG_FILE="${_a#--config=}" ;;
    --config)   _prev="--config" ;;
    --save-config) _save_req="1" ;;
    *)          if [ "$_prev" = "--config" ]; then
                  CONFIG_FILE="$_a"; _prev=""
                fi ;;
  esac
done

# 加载配置文件（覆盖环境变量提供的值）
if [ -n "$CONFIG_FILE" ]; then
  if [ ! -r "$CONFIG_FILE" ]; then
    # 若只是要回写（--save-config）且文件尚不存在，允许跳过加载
    if [ -n "$_save_req" ]; then
      warn "Config file not found; will create: $CONFIG_FILE"
    else
      err "Config file not readable: $CONFIG_FILE"
      exit 1
    fi
  else
    # 若路径不含 /，则加 ./ 前缀（dash 的 . 不搜索当前目录）
    _cfg_path="$CONFIG_FILE"
    case "$_cfg_path" in
      */*) ;;
      *)   _cfg_path="./$_cfg_path" ;;
    esac
    # 注：以 source 方式加载，配置文件本身须可信（见文件头说明）
    # shellcheck disable=SC1090
    . "$_cfg_path"
    debug 1 "Loaded config file: $CONFIG_FILE"
  fi
fi

# 解析命令行（覆盖配置文件）
while [ $# -gt 0 ]; do
  case "$1" in
    --scheme)       SYNO_SCHEME="$2"; shift 2 ;;
    --host)         SYNO_HOSTNAME="$2"; shift 2 ;;
    --port)         SYNO_PORT="$2"; shift 2 ;;
    --username)     SYNO_USERNAME="$2"; shift 2 ;;
    --password)     SYNO_PASSWORD="$2"; shift 2 ;;
    --temp-admin)   SYNO_USE_TEMP_ADMIN=1; shift ;;
    --local-hostname) SYNO_LOCAL_HOSTNAME=1; shift ;;
    --otp-code)     SYNO_OTP_CODE="$2"; shift 2 ;;
    --device-name)  SYNO_DEVICE_NAME="$2"; shift 2 ;;
    --device-id)    SYNO_DEVICE_ID="$2"; shift 2 ;;
    --totp-secret)  SYNO_TOTP_SECRET="$2"; shift 2 ;;
    --use-token)    SYNO_USE_TOKEN="$2"; shift 2 ;;
    --insecure)     HTTPS_INSECURE=1; shift ;;
    --recover)      RECOVER_ONLY=1; shift ;;
    --cert-desc)    SYNO_CERTIFICATE="$2"; shift 2 ;;
    --create)       SYNO_CREATE=1; shift ;;
    --key-file)     SYNO_KEY_FILE="$2"; shift 2 ;;
    --cert-file)    SYNO_CERT_FILE="$2"; shift 2 ;;
    --ca-file)      SYNO_CA_FILE="$2"; shift 2 ;;
    --config)       shift 2 ;;   # 已在预扫描中处理
    --config=*)     shift ;;
    --save-config)  SAVE_CONFIG=1; shift ;;
    --debug)        DEBUG="$2"; shift 2 ;;
    --debug=*)      DEBUG="${1#--debug=}"; shift ;;
    --help|-h)      usage; exit 0 ;;
    *)              err "Unknown option: $1"; usage; exit 1 ;;
  esac
done

# ----------------------------- 输入参数校验 --------------------------------

# --recover：只做故障自愈，不校验/不需要证书文件
if [ "$RECOVER_ONLY" = "1" ]; then
  if ! recover_from_journal; then
    err "Recovery failed; see messages above."
    exit 1
  fi
  exit 0
fi

# 证书文件为必填输入
_missing=""
for _f in SYNO_KEY_FILE SYNO_CERT_FILE SYNO_CA_FILE; do
  eval "_v=\$$_f"
  if [ -z "$_v" ]; then
    _missing="$_missing $(echo "$_f" | sed 's/^SYNO_//; s/_/-/g' | tr 'A-Z' 'a-z')"
  elif [ ! -r "$_v" ]; then
    err "Certificate file not readable: $_v"
    exit 1
  fi
done
if [ -n "$_missing" ]; then
  err "Missing required certificate file(s):$_missing"
  exit 1
fi

# 认证来源：临时管理员 或 用户名+密码，二选一
if [ -n "$SYNO_USE_TEMP_ADMIN" ]; then
  for _t in synouser synogroup synosetkeyvalue synogetkeyvalue; do
    if ! has_cmd "$_t"; then
      err "Missing required tool '$_t' for temp admin mode. Set SYNO_USERNAME/SYNO_PASSWORD instead."
      err "Note: temp admin mode only supports local deployment on DSM."
      exit 1
    fi
  done
  if synouser --help 2>&1 | grep -q 'Permission denied'; then
    err "For temp admin mode, this script must run as root on the DSM host."
    exit 1
  fi
  # 临时管理员模式：与原 hook 一致，强制使用固定用户名 + 随机密码
  # （不沿用环境变量中的 SYNO_USERNAME/SYNO_PASSWORD，与原实现严格一致）
  SYNO_USERNAME="sc-acmesh-tmp"
  SYNO_PASSWORD="$(head /dev/urandom | tr -dc A-Za-z0-9 | head -c 16)"
  SYNO_DEVICE_ID=""
  SYNO_DEVICE_NAME=""
  SYNO_OTP_CODE=""
  SYNO_TOTP_SECRET=""
else
  if [ -z "$SYNO_USERNAME" ] || [ -z "$SYNO_PASSWORD" ]; then
    err "You must set --temp-admin, or set both --username and --password."
    exit 1
  fi
  # 有 TOTP secret 时每次现算 OTP，无需（且不应保留）旧 device id
  if [ -n "$SYNO_TOTP_SECRET" ]; then
    SYNO_DEVICE_ID=""
    [ -n "$SYNO_DEVICE_NAME" ] || SYNO_DEVICE_NAME="CertRenewal"
  fi
fi

# 临时管理员模式仅支持本机
if [ -n "$SYNO_USE_TEMP_ADMIN" ] \
   && [ "$SYNO_HOSTNAME" != "localhost" ] \
   && [ "$SYNO_HOSTNAME" != "127.0.0.1" ] \
   && [ "$SYNO_LOCAL_HOSTNAME" != "1" ]; then
  err "SYNO_USE_TEMP_ADMIN only supports local deployment. If you are sure that '$SYNO_HOSTNAME' targets this machine, add --local-hostname."
  exit 1
fi

if ! has_cmd curl; then
  err "curl is required."
  exit 1
fi

# scheme 与 port 基本校验（避免拼出畸形 URL）
case "$SYNO_SCHEME" in
  http|https) ;;
  *) err "Invalid --scheme '$SYNO_SCHEME' (expected http or https)."; exit 1 ;;
esac
case "$SYNO_PORT" in
  ''|*[!0-9]*) err "Invalid --port '$SYNO_PORT' (expected a number)."; exit 1 ;;
esac
if [ "$SYNO_PORT" -lt 1 ] || [ "$SYNO_PORT" -gt 65535 ]; then
  err "Invalid --port '$SYNO_PORT' (out of range 1-65535)."; exit 1
fi

# 证书描述不可含反斜杠（会破坏后续正则匹配）
if printf '%s' "$SYNO_CERTIFICATE" | grep '\\' >/dev/null 2>&1; then
  err "Do not use a backslash (\) in certificate description."
  exit 1
fi

# ------------------------------ 主流程 -------------------------------------

# 启动即自愈：修复上一次异常中断（SIGKILL/断电等 trap 无法覆盖的情形）留下的状态
# （--recover 已在参数校验前短路处理；这里处理正常运行的启动自愈）
if ! recover_from_journal; then
  err "Automatic recovery failed. Resolve the reported issue (or run --recover) before proceeding."
  exit 1
fi

_base_url="$SYNO_SCHEME://$SYNO_HOSTNAME:$SYNO_PORT"
debug 1 "base_url: $_base_url"

# 是否启用 SynoToken（DSM 默认开启，SRM 设 0 关闭）
_syno_use_token=1
[ "$SYNO_USE_TOKEN" = "0" ] && _syno_use_token=""

info "Getting API version..."
# TLS 校验跳过选项（--insecure / HTTPS_INSECURE=1）
# 同时设置连接/传输超时：主机不可达时快速失败而非永久挂起
CURL_TIMEOUT_CONNECT="${CURL_TIMEOUT_CONNECT:-10}"
CURL_TIMEOUT_MAX="${CURL_TIMEOUT_MAX:-300}"
_k_opt="--connect-timeout $CURL_TIMEOUT_CONNECT --max-time $CURL_TIMEOUT_MAX"
if [ -n "${HTTPS_INSECURE:-}" ] && [ "${HTTPS_INSECURE}" != "0" ]; then _k_opt="$_k_opt -k"; fi
# shellcheck disable=SC2086
response=$(curl -sS $_k_opt -G "$_base_url/webapi/query.cgi" \
  --data-urlencode "api=SYNO.API.Info" \
  --data-urlencode "version=1" \
  --data-urlencode "method=query" \
  --data-urlencode "query=SYNO.API.Auth" 2>/dev/null)
_curl_rc=$?
debug 2 "query response: $response (curl rc=$_curl_rc)"
api_path=$(json_prop "$response" "path")
api_version=$(printf '%s' "$response" | sed -n 's/.*"maxVersion" *: *\([0-9]*\).*/\1/p')
debug 2 "api_path=$api_path api_version=$api_version"

if [ -z "$api_path" ] || [ -z "$api_version" ]; then
  err "Unable to query SYNO.API.Auth info from $_base_url."
  err "Check --host/--port/--scheme."
  if [ "$_curl_rc" != "0" ]; then
    case "$_curl_rc" in
      6)  err "Reason: cannot resolve host (curl 6)." ;;
      7)  err "Reason: connection refused (curl 7). Is the port right?" ;;
      28) err "Reason: connection timed out (curl 28)." ;;
      35|60)
          if [ -n "$_k_opt" ] && printf '%s' "$_k_opt" | grep -q -- '-k'; then
            err "Reason: TLS error (curl $_curl_rc) even with --insecure."
          else
            err "Reason: TLS failure (curl $_curl_rc). A self-signed DSM needs --insecure."
          fi ;;
      *)  err "Reason: curl exit code $_curl_rc." ;;
    esac
  fi
  exit 1
fi

info "Logging into $SYNO_HOSTNAME:$SYNO_PORT..."

# 构造登录请求。$@ 为额外的 --data-urlencode "k=v" 参数对。
_login() {
  # shellcheck disable=SC2086
  curl -sS $_k_opt -G "$_base_url/webapi/$api_path" \
    --data-urlencode "api=SYNO.API.Auth" \
    --data-urlencode "version=$api_version" \
    --data-urlencode "method=login" \
    --data-urlencode "format=sid" \
    --data-urlencode "account=$SYNO_USERNAME" \
    --data-urlencode "passwd=$SYNO_PASSWORD" \
    "$@"
}

_enable_token_param=""
[ -n "$_syno_use_token" ] && _enable_token_param='--data-urlencode enable_syno_token=yes'

# 若设了 TOTP secret，则在登录前先算码（对齐时间步，避免刚过界失效）
if [ -n "$SYNO_TOTP_SECRET" ]; then
  _left=$((30 - $(date -u +%s) % 30))
  if [ "$_left" -lt 5 ]; then
    debug 1 "Waiting $_left seconds for the next 2FA time step..."
    sleep "$_left"
  fi
  if ! SYNO_OTP_CODE=$(syno_totp "$SYNO_TOTP_SECRET") || [ -z "$SYNO_OTP_CODE" ]; then
    err "Failed to generate 2FA-OTP code from SYNO_TOTP_SECRET."
    exit 1
  fi
  response='{"error":{"code":403}}'
elif [ -n "$SYNO_DEVICE_ID" ] || [ -n "$SYNO_OTP_CODE" ]; then
  response='{"error":{"code":403}}'
else
  # 假设账号未开 2FA，直接尝试登录
  if [ -n "$SYNO_USE_TEMP_ADMIN" ]; then
    debug 1 "Creating temp admin user..."
    # 先落 journal：即使此刻被 SIGKILL/断电，下次运行也能删掉残留账号
    { echo "TEMP_ADMIN_USER=$SYNO_USERNAME"; echo "OTP_CHANGED=0"; } | _journal_write || true
    if synogroup --help 2>&1 | grep -q -- '--memberadd '; then
      _TEMP_ADMIN_CREATED="$SYNO_USERNAME"
      temp_admin_create "$SYNO_USERNAME" "$SYNO_PASSWORD" || _TEMP_ADMIN_CREATED=""
      synogroup --memberadd administrators "$SYNO_USERNAME" >/dev/null
    elif synogroup --help 2>&1 | grep -q -- '--member '; then
      cur_admins=$(synogroup --get administrators | awk -F '[][]' '/Group Members/,0{if(NF>1)printf "%s ", $2}')
      if [ -n "$cur_admins" ]; then
        _TEMP_ADMIN_CREATED="$SYNO_USERNAME"
        temp_admin_create "$SYNO_USERNAME" "$SYNO_PASSWORD" || _TEMP_ADMIN_CREATED=""
        synogroup --member administrators $cur_admins "$SYNO_USERNAME" >/dev/null
      else
        err "synogroup appears broken. Use SYNO_USERNAME/SYNO_PASSWORD instead."
        exit 1
      fi
    else
      err "Unsupported synogroup tool. Use SYNO_USERNAME/SYNO_PASSWORD instead."
      exit 1
    fi
    # 临时关闭强制 2FA。改之前必须先把原值+已改标记落 journal——
    # 这是最强的 fail-safe：无论怎样中断，2FA 强制都能被（自愈或人工）恢复。
    otp_enforce_option=$(synogetkeyvalue /etc/synoinfo.conf otp_enforce_option)
    if [ -n "$otp_enforce_option" ] && [ "${otp_enforce_option:-none}" != "none" ]; then
      { echo "TEMP_ADMIN_USER=$SYNO_USERNAME"
        echo "OTP_ORIG=$otp_enforce_option"
        echo "OTP_CHANGED=1"; } | _journal_write || {
          err "Cannot persist recovery journal; refusing to disable enforced 2FA (fail-safe)."
          exit 1
        }
      _OTP_ORIG_VALUE="$otp_enforce_option"
      synosetkeyvalue /etc/synoinfo.conf otp_enforce_option none
      info "Enforcing 2FA-OTP temporarily disabled for temp admin auth."
    else
      otp_enforce_option=""
      _OTP_ORIG_VALUE=""
    fi
  fi
  # shellcheck disable=SC2046,SC2086
  response=$(_login $_enable_token_param)
  if [ -n "$SYNO_USE_TEMP_ADMIN" ] && [ -n "$otp_enforce_option" ]; then
    synosetkeyvalue /etc/synoinfo.conf otp_enforce_option "$otp_enforce_option"
    _OTP_ORIG_VALUE=""
    info "Restored previous enforce 2FA-OTP option."
  fi
  debug 2 "login response: $response"
fi

error_code=$(error_code_of "$response")
debug 2 "error_code=$error_code"

# 403 => 账号开了 2FA，需要二次登录
if [ "$error_code" = "403" ]; then
  if [ -z "$SYNO_DEVICE_NAME" ]; then
    printf 'Enter device name or leave empty for default (CertRenewal): '
    read -r SYNO_DEVICE_NAME
    [ -n "$SYNO_DEVICE_NAME" ] || SYNO_DEVICE_NAME="CertRenewal"
  fi

  if [ -n "$SYNO_DEVICE_ID" ]; then
    # shellcheck disable=SC2046,SC2086
    response=$(_login $_enable_token_param --data-urlencode "device_name=$SYNO_DEVICE_NAME" --data-urlencode "device_id=$SYNO_DEVICE_ID")
    debug 2 "login(device_id) response: $response"
  else
    if [ -z "$SYNO_OTP_CODE" ]; then
      printf "Enter OTP code for user '%s': " "$SYNO_USERNAME"
      read -r SYNO_OTP_CODE
    fi
    if [ -z "$SYNO_OTP_CODE" ]; then
      response='{"error":{"code":404}}'
    else
      _syno_device_token="--data-urlencode enable_device_token=yes"
      [ -z "$SYNO_TOTP_SECRET" ] || _syno_device_token=""
      # shellcheck disable=SC2046,SC2086
      response=$(_login $_enable_token_param $_syno_device_token --data-urlencode "device_name=$SYNO_DEVICE_NAME" --data-urlencode "otp_code=$SYNO_OTP_CODE")
      debug 2 "login(otp) response: $response"
      _id_prop="device_id"
      [ "$api_version" -gt 6 ] || _id_prop="did"
      SYNO_DEVICE_ID=$(json_prop "$response" "$_id_prop")
    fi
  fi
  error_code=$(error_code_of "$response")
fi

# 认证失败的统一出口
if [ -n "$error_code" ]; then
  case "$error_code" in
    403) [ -n "$SYNO_DEVICE_ID" ] \
           && err "Failed to auth with SYNO_DEVICE_ID (expired/invalid)." \
           || err "Failed to authenticate (2FA refused)." ;;
    404) err "Failed to authenticate with provided 2FA-OTP code." ;;
    406) if [ -n "$SYNO_USE_TEMP_ADMIN" ]; then
           err "Unexpected error, rerun with --debug 3 for full log."
         else
           err "2FA-OTP enforced; please enable and provide OTP."
         fi ;;
    400) err "Failed to authenticate: no such account or wrong password." ;;
    401) err "Failed to authenticate: non-existent account." ;;
    408|409|410) err "Failed to authenticate: password expired or must be changed." ;;
    *)   err "Failed to authenticate with error: $error_code." ;;
  esac
  temp_admin_cleanup "$SYNO_USE_TEMP_ADMIN" "$SYNO_USERNAME"
  exit 1
fi

sid=$(json_prop "$response" "sid")
token=$(json_prop "$response" "synotoken")
debug 1 "sid=$sid token=${token:+<present>}"
if [ -z "$sid" ] || { [ -n "$_syno_use_token" ] && [ -z "$token" ]; }; then
  err "Unable to authenticate to $_base_url (API may have changed)."
  temp_admin_cleanup "$SYNO_USE_TEMP_ADMIN" "$SYNO_USERNAME"
  exit 1
fi
_SID="$sid"    # 供 trap 兜底登出

# SynoToken 通过请求头传递
SYNO_TOKEN=""
[ -n "$_syno_use_token" ] && SYNO_TOKEN="$token"

# 带可选 SynoToken 请求头的 curl 包装。超时与 TLS 选项由 _k_opt 统一携带。
_curl() {
  # shellcheck disable=SC2086
  if [ -n "$SYNO_TOKEN" ]; then
    curl -sS $_k_opt -H "X-SYNO-TOKEN: $SYNO_TOKEN" "$@"
  else
    curl -sS $_k_opt "$@"
  fi
}

# 登出（在删除临时管理员之前调用，否则其会话无法登出）
logout() {
  [ -n "${sid:-}" ] || return 0
  _curl -G "$_base_url/webapi/$api_path" \
    --data-urlencode "api=SYNO.API.Auth" \
    --data-urlencode "version=$api_version" \
    --data-urlencode "method=logout" \
    --data-urlencode "_sid=$sid" >/dev/null 2>&1 || true
  _DID_LOGOUT=1
}

info "Getting certificate list from DSM..."
response=$(_curl "$_base_url/webapi/entry.cgi" \
  --data-urlencode "api=SYNO.Core.Certificate.CRT" \
  --data-urlencode "method=list" \
  --data-urlencode "version=1" \
  --data-urlencode "_sid=$sid")
debug 2 "list response: $response"

error_code=$(error_code_of "$response")
if [ -n "$error_code" ]; then
  if [ "$error_code" -eq 105 ]; then
    err "Current user is not administrator."
  else
    err "Failed to fetch certificate info: $error_code."
  fi
  logout
  temp_admin_cleanup "$SYNO_USE_TEMP_ADMIN" "$SYNO_USERNAME"
  exit 1
fi

# 按描述定位证书 id，并判断是否默认证书。
# 与原 hook 一致：始终按 desc 匹配，不因 desc 为空而跳过
# （真实 DSM 的默认证书 desc 就是空字符串，原 hook 可匹配到）。
# 与原 hook 的差异：用 awk 做字面量匹配而非 sed 的 s///，这样 desc 中的
# "/" 等字符不会破坏分隔符（原 hook 若 desc 含 "/" 会解析失败）。
_desc="$SYNO_CERTIFICATE"
id=$(printf '%s' "$response" | awk -v d="\"desc\":\"$_desc\"" '
  {
    i = index($0, d)
    if (i > 0) {
      rest = substr($0, i + length(d))
      if (rest ~ /^,"id":"/) {
        rest = substr(rest, 8)
        j = index(rest, "\"")
        if (j > 0) print substr(rest, 1, j - 1)
      }
    }
  }' | head -n 1)
is_default=""
if printf '%s' "$response" | awk -v d="\"desc\":\"$_desc\"" '
  {
    i = index($0, d)
    if (i > 0) {
      rest = substr($0, i + length(d))
      k = index(rest, "\"is_default\":true")
      if (k > 0 && k < 400) { found=1 }
    }
  }
  END { exit(found ? 0 : 1) }'; then
  is_default="true"
fi
debug 1 "cert id=$id default=$is_default"

if [ -z "$id" ] && [ -z "$SYNO_CREATE" ]; then
  err "Unable to find certificate: ${SYNO_CERTIFICATE:-<empty>} and --create is not set."
  logout
  temp_admin_cleanup "$SYNO_USE_TEMP_ADMIN" "$SYNO_USERNAME"
  exit 1
fi

# 登录成功，将凭据写入配置文件（可选）
if [ "$SAVE_CONFIG" = "1" ]; then
  if [ -z "$CONFIG_FILE" ]; then
    err "--save-config requires --config <file>."
    exit 1
  fi
  _save_config
fi

info "Uploading certificate to DSM..."
_token_param=""
[ -n "$_syno_use_token" ] && _token_param="&SynoToken=$token"

_import_url="$_base_url/webapi/entry.cgi?api=SYNO.Core.Certificate&method=import&version=1$_token_param&_sid=$sid"

# 完全复刻原 hook 的 multipart 拼装算法（含 $(cat) 剥尾部换行、\0015\0012 分隔符），
# 以保证上传的字节流与原 hook 逐字节一致。内容写入临时文件后再 --data-binary，
# 避免超长变量超过 ARG_MAX。
_utc_date() { date -u "+%Y-%m-%d %H:%M:%S"; }

_nl="\0015\0012"
_delim="--------------------------$(_utc_date | tr -d -- '-: ')"
_content="--$_delim${_nl}Content-Disposition: form-data; name=\"key\"; filename=\"$(basename "$SYNO_KEY_FILE")\"${_nl}Content-Type: application/octet-stream${_nl}${_nl}$(cat "$SYNO_KEY_FILE")\0012"
_content="$_content${_nl}--$_delim${_nl}Content-Disposition: form-data; name=\"cert\"; filename=\"$(basename "$SYNO_CERT_FILE")\"${_nl}Content-Type: application/octet-stream${_nl}${_nl}$(cat "$SYNO_CERT_FILE")\0012"
_content="$_content${_nl}--$_delim${_nl}Content-Disposition: form-data; name=\"inter_cert\"; filename=\"$(basename "$SYNO_CA_FILE")\"${_nl}Content-Type: application/octet-stream${_nl}${_nl}$(cat "$SYNO_CA_FILE")\0012"
_content="$_content${_nl}--$_delim${_nl}Content-Disposition: form-data; name=\"id\"${_nl}${_nl}$id"
_content="$_content${_nl}--$_delim${_nl}Content-Disposition: form-data; name=\"desc\"${_nl}${_nl}${SYNO_CERTIFICATE}"
if [ "$is_default" = "true" ]; then
  _content="$_content${_nl}--$_delim${_nl}Content-Disposition: form-data; name=\"as_default\"${_nl}${_nl}true"
fi
_content="$_content${_nl}--$_delim--${_nl}"
_content="$(printf "%b_" "$_content")"
_content="${_content%_}" # 保护尾部换行不被命令替换剥掉

# 落临时文件并 --data-binary 发送，避免：
#   (a) 超长变量超过 ARG_MAX；
#   (b) 私钥内容出现在进程命令行（ps 可见）——绝不把 _content 作为 argv。
# 临时目录登记到 _MP_TMPDIR，交由 trap 兜底删除。
_mp_dir="$(mktemp -d "${TMPDIR:-/tmp}/syno_mp.XXXXXX" 2>/dev/null)"
if [ -n "$_mp_dir" ]; then
  _MP_TMPDIR="$_mp_dir"
  _mp_body="$_mp_dir/body"
  # umask 077 已保证该文件仅属主可读
  printf "%s" "$_content" > "$_mp_body"
  response=$(_curl \
    -X POST \
    -H "Content-Type: multipart/form-data; boundary=$_delim" \
    --data-binary "@$_mp_body" \
    "$_import_url")
  rm -rf "$_mp_dir"
  _MP_TMPDIR=""
else
  # 无法创建临时文件：拒绝把私钥放进 argv，直接失败退出（安全优先于兼容）
  err "Cannot create a temporary file (mktemp failed); refusing to pass the private key on the command line for security reasons."
  logout
  temp_admin_cleanup "$SYNO_USE_TEMP_ADMIN" "$SYNO_USERNAME"
  exit 1
fi
debug 2 "import response: $response"

# 成功判定：响应必须非空、可识别为 JSON，且不含 "error"。
# 仅凭"无 error 字样"会把空响应/HTML 错误页误判为成功（DSM 重启 httpd 时可能返回）。
if printf '%s' "$response" | grep -q '"success"'; then
  if printf '%s' "$response" | grep '"error":' >/dev/null; then
    err "Unable to update certificate: $response"
    logout
    temp_admin_cleanup "$SYNO_USE_TEMP_ADMIN" "$SYNO_USERNAME"
    exit 1
  fi
  if printf '%s' "$response" | grep '"restart_httpd":true' >/dev/null; then
    info "Certificate updated; HTTP services restarted."
  else
    info "Certificate updated; HTTP services restart not necessary."
  fi
  logout
  temp_admin_cleanup "$SYNO_USE_TEMP_ADMIN" "$SYNO_USERNAME"
  exit 0
else
  err "Unable to update certificate: response is empty or not JSON: $response"
  logout
  temp_admin_cleanup "$SYNO_USE_TEMP_ADMIN" "$SYNO_USERNAME"
  exit 1
fi