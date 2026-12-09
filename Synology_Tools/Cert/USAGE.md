# syno_cert_deploy.sh 使用文档

将**外部证书**（私钥 + 证书 + 中间证书链）通过 Synology WebAPI 导入
DSM / SRM，支持无人值守续期、2FA、本机临时管理员模式，并带故障自愈。

- 脚本：`syno_cert_deploy.sh`
- 依赖：`curl`（必需）；`openssl`（仅 `--totp-secret` 时）；`xxd`/`perl`/`python3` 三选一（同上）；`synouser`/`synogroup`/`synosetkeyvalue`/`synogetkeyvalue`（仅 `--temp-admin`，在 `/usr/syno/sbin`）
- 平台：Linux / DSM 7.x / DSM 6.x / SRM

---

## 目录

1. [文件清单](#1-文件清单)
2. [安装](#2-安装)
3. [快速上手（三种典型场景）](#3-快速上手三种典型场景)
4. [参数完整参考](#4-参数完整参考)
5. [环境变量参考](#5-环境变量参考)
6. [配置文件格式与示例](#6-配置文件格式与示例)
7. [子命令/参数组合示例总表](#7-子命令参数组合示例总表)
8. [退出码](#8-退出码)
9. [故障自愈与回退](#9-故障自愈与回退)
10. [与 acme.sh 集成](#10-与-acmesh-集成)
11. [验证与审计工具](#11-验证与审计工具)
12. [安全须知](#12-安全须知)
13. [故障排查](#13-故障排查)

---

## 1. 文件清单

| 文件 | 用途 |
|---|---|
| `syno_cert_deploy.sh` | 主脚本（部署证书） |
| `examples/*.conf` | 示例配置文件（多种场景） |
| `verify_all.sh` | 与原 acme.sh hook 的行为一致性回归（需 acme.sh 源码） |
| `verify_real.sh` | 对真实/虚拟 DSM 的只读探测与受控导入 |
| `audit.sh` | 静态安全审计（16 项） |
| `mock_dsm.py` / `mock_dsm2.py` | 本地 mock DSM（测试用） |
| `shims/` `shims6/` | 记录型 DSM CLI 伪造（temp-admin 一致性测试） |

---

## 2. 安装

```sh
# 1) 放到合适位置
install -m 0755 syno_cert_deploy.sh /usr/local/bin/syno_cert_deploy.sh

# 2) 确认依赖
command -v curl && command -v openssl

# 3) 自检
/usr/local/bin/syno_cert_deploy.sh --help
```

> **以 root 运行的场景**：`--temp-admin` 必须 root，且 `synouser`/`synogroup`
> 位于 `/usr/syno/sbin`。cron 运行时务必保证 PATH 含该目录（见 §10）。

---

## 3. 快速上手（三种典型场景）

### 场景 A：远程 + 用户名密码（最简）

```sh
./syno_cert_deploy.sh \
    --host 192.168.1.100 --port 5000 --scheme http \
    --username admin --password '你的密码' \
    --cert-desc mysite \
    --key-file  /etc/certs/mysite.key \
    --cert-file /etc/certs/mysite.crt \
    --ca-file   /etc/certs/mysite-chain.crt
```

### 场景 B：2FA 无人值守（TOTP 自动算码，配置含证书路径）

```sh
# 连接、凭据、证书路径全在配置里 —— 一个参数即可（cron 友好）
./syno_cert_deploy.sh --config /etc/syno/mysite.conf
```

（`/etc/syno/mysite.conf` 含账号密码、`SYNO_TOTP_SECRET` 与三个证书路径，见 §6）

### 场景 C：DSM 本机临时管理员（不改密码、不落盘凭据）

```sh
sudo ./syno_cert_deploy.sh --temp-admin \
    --cert-desc mysite \
    --key-file  /etc/certs/mysite.key \
    --cert-file /etc/certs/mysite.crt \
    --ca-file   /etc/certs/mysite-chain.crt
```

---

## 4. 参数完整参考

### 4.1 连接类

| 参数 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `--scheme` | `http` \| `https` | `http` | DSM 访问协议。DSM 7 默认 https/5001 |
| `--host` | 主机名/IP | `localhost` | DSM 地址 |
| `--port` | 数字 1-65535 | `5000` | DSM 端口（https 常用 5001） |
| `--insecure` | 开关 | 关 | 跳过 TLS 证书校验（自签证书时必需） |

### 4.2 认证类

| 参数 | 取值 | 说明 |
|---|---|---|
| `--username` | 账号 | 管理员账号 |
| `--password` | 密码 | 管理员密码 |
| `--temp-admin` | 开关 | 本机临时管理员模式（需 root；**忽略** `--username/--password`） |
| `--local-hostname` | 开关 | 配合 `--temp-admin`，确认 `--host` 指向本机 |
| `--otp-code` | 6 位数字 | 一次性 OTP（避免交互输入） |
| `--device-name` | 字符串 | 2FA 设备名（默认 `CertRenewal`） |
| `--device-id` | 字符串 | 已登记的 2FA 设备 ID（免每次输 OTP） |
| `--totp-secret` | Base32 | 2FA 密钥，自动算码（**无人值守关键**） |
| `--use-token` | `0`\|`1` | 是否启用 SynoToken（默认 1；SRM 设 0） |
| `--recover` | 开关 | **仅**执行上次异常中断的自动修复，不部署（不需证书文件） |

### 4.3 证书类

| 参数 | 说明 |
|---|---|
| `--cert-desc` | 目标证书描述（用于在 DSM 中定位/命名；空串表示 DSM 默认证书） |
| `--create` | 找不到该描述时允许**新建**证书；不带则找不到即失败 |
| `--key-file` | 私钥文件（**必填**，除非已写入配置文件） |
| `--cert-file` | 叶子证书文件（**必填**，除非已写入配置文件） |
| `--ca-file` | 中间证书链文件（**必填**，除非已写入配置文件） |

> 证书文件分工：`--cert-file` 只放**叶子证书**，`--ca-file` 放**中间链**
> （可含多张中间证书）。
>
> **这三个路径可以写进配置文件**（`SYNO_KEY_FILE` / `SYNO_CERT_FILE` /
> `SYNO_CA_FILE`），这样计划任务只需 `--config` 一个参数。用 `--save-config`
> 回写时会自动把相对路径转成**绝对路径**，避免 cron 工作目录不同导致找不到文件。

### 4.4 配置与调试

| 参数 | 说明 |
|---|---|
| `--config <file>` / `--config=<file>` | 加载配置文件（shell `KEY=value` 格式） |
| `--save-config` | 把当前参数写回 `--config` 指定的文件（自动 `chmod 600`） |
| `--debug 1\|2\|3` / `--debug=1` | 调试输出级别（**必须带值**） |
| `--help` / `-h` | 显示帮助 |

> ⚠️ `--debug` 必须跟一个值（如 `--debug 1`），不能独立使用。

### 4.5 优先级

```
命令行参数  >  配置文件  >  环境变量  >  内置默认值
```

---

## 5. 环境变量参考

所有 `SYNO_*` 变量均可通过环境变量传入（与配置文件同名）：

| 环境变量 | 对应参数 | 默认 |
|---|---|---|
| `SYNO_HOSTNAME` | `--host` | `localhost` |
| `SYNO_SCHEME` | `--scheme` | `http` |
| `SYNO_PORT` | `--port` | `5000` |
| `SYNO_USERNAME` | `--username` | — |
| `SYNO_PASSWORD` | `--password` | — |
| `SYNO_USE_TEMP_ADMIN` | `--temp-admin` | — |
| `SYNO_LOCAL_HOSTNAME` | `--local-hostname` | — |
| `SYNO_OTP_CODE` | `--otp-code` | — |
| `SYNO_DEVICE_NAME` | `--device-name` | — |
| `SYNO_DEVICE_ID` | `--device-id` | — |
| `SYNO_TOTP_SECRET` | `--totp-secret` | — |
| `SYNO_USE_TOKEN` | `--use-token` | `1` |
| `SYNO_CERTIFICATE` | `--cert-desc` | — |
| `SYNO_CREATE` | `--create` | — |
| `SYNO_KEY_FILE` | `--key-file` | — |
| `SYNO_CERT_FILE` | `--cert-file` | — |
| `SYNO_CA_FILE` | `--ca-file` | — |
| `SYNO_CONFIG_FILE` | `--config` | — |

**额外控制变量（非 SYNO_ 前缀）：**

| 变量 | 默认 | 说明 |
|---|---|---|
| `HTTPS_INSECURE` | 空 | 设为非 0 等价于 `--insecure` |
| `DEBUG` | `0` | 调试级别 |
| `TMPDIR` | `/tmp` | 临时目录（multipart body、journal 回退） |
| `CURL_TIMEOUT_CONNECT` | `10` | curl 连接超时（秒） |
| `CURL_TIMEOUT_MAX` | `300` | curl 总超时（秒） |
| `JOURNAL_DIR` | `/var/tmp` | 故障自愈日志目录（**显式指定则必须可写**） |

示例：

```sh
SYNO_HOSTNAME=192.168.1.100 SYNO_PORT=5001 SYNO_SCHEME=https \
HTTPS_INSECURE=1 SYNO_USERNAME=admin SYNO_PASSWORD='pw' \
SYNO_CERTIFICATE=mysite \
./syno_cert_deploy.sh \
    --key-file k.key --cert-file c.crt --ca-file chain.crt
```

---

## 6. 配置文件格式与示例

配置文件是 **shell 可直接 source 的 `KEY=value`** 格式。脚本要求 `chmod 600`。

### 6.1 示例一：远程 + 密码 + 无人值守 TOTP（推荐，含证书路径）

文件：`examples/syno-totp.conf`

```sh
# Synology DSM 远程部署配置（2FA 无人值守 + 证书路径内嵌）
# 计划任务只需： ./syno_cert_deploy.sh --config /etc/syno/mysite.conf

# --- 连接 ---
SYNO_HOSTNAME="192.168.1.100"
SYNO_SCHEME="https"
SYNO_PORT="5001"

# --- 认证 ---
SYNO_USERNAME="admin"
SYNO_PASSWORD="把你真实的密码填这里"

# 2FA 的 Base32 密钥（DSM「控制面板→用户→2FA→手动录入密钥」时显示）
# 有了它，脚本每次自动算 OTP，无需人工介入
SYNO_TOTP_SECRET="JBSWY3DPEHPK3PXP"

# --- 证书目标 ---
SYNO_CERTIFICATE="mysite"

# 如需在找不到时新建，取消下面注释
# SYNO_CREATE="1"

# --- 证书文件位置（纳入配置，计划任务无需再传 --key-file 等） ---
SYNO_KEY_FILE="/etc/certs/mysite.key"
SYNO_CERT_FILE="/etc/certs/mysite.crt"
SYNO_CA_FILE="/etc/certs/mysite-chain.crt"
```

使用（**只需一个参数**）：

```sh
chmod 600 /etc/syno/mysite.conf
./syno_cert_deploy.sh --config /etc/syno/mysite.conf
```

### 6.2 示例二：远程 + 密码（无 2FA）

文件：`examples/syno-password.conf`

```sh
# 无 2FA 的简单场景（含证书路径，计划任务只需 --config）
SYNO_HOSTNAME="192.168.1.100"
SYNO_SCHEME="http"
SYNO_PORT="5000"
SYNO_USERNAME="admin"
SYNO_PASSWORD="your-password"
SYNO_CERTIFICATE="mysite"
# SYNO_CREATE="1"
SYNO_KEY_FILE="/etc/certs/mysite.key"
SYNO_CERT_FILE="/etc/certs/mysite.crt"
SYNO_CA_FILE="/etc/certs/mysite-chain.crt"
```

### 6.3 示例三：2FA 交互式（不保存密钥，人工输 OTP）

文件：`examples/syno-otp-interactive.conf`

```sh
# 无 TOTP 密钥时，脚本遇到 403 会交互询问设备名与 OTP
SYNO_HOSTNAME="192.168.1.100"
SYNO_SCHEME="https"
SYNO_PORT="5001"
SYNO_USERNAME="admin"
SYNO_PASSWORD="your-password"
SYNO_DEVICE_NAME="CertRenewal"
SYNO_CERTIFICATE="mysite"
SYNO_KEY_FILE="/etc/certs/mysite.key"
SYNO_CERT_FILE="/etc/certs/mysite.crt"
SYNO_CA_FILE="/etc/certs/mysite-chain.crt"
```

### 6.4 示例四：SRM（Synology Router Manager）

文件：`examples/syno-srm.conf`

```sh
# SRM 关闭 SynoToken（--use-token 0）
SYNO_HOSTNAME="192.168.1.1"
SYNO_SCHEME="https"
SYNO_PORT="8001"
SYNO_USERNAME="admin"
SYNO_PASSWORD="your-password"
SYNO_USE_TOKEN="0"
SYNO_CERTIFICATE=""
SYNO_KEY_FILE="/etc/certs/srm.key"
SYNO_CERT_FILE="/etc/certs/srm.crt"
SYNO_CA_FILE="/etc/certs/srm-chain.crt"
```

### 6.5 示例五：DSM 本机临时管理员

文件：`examples/syno-temp-admin.conf`

```sh
# 在 DSM 本机以 root 运行；不保存任何账号密码
SYNO_HOSTNAME="localhost"
SYNO_SCHEME="https"
SYNO_PORT="5001"
SYNO_USE_TEMP_ADMIN="1"
SYNO_CERTIFICATE="mysite"
SYNO_KEY_FILE="/etc/certs/mysite.key"
SYNO_CERT_FILE="/etc/certs/mysite.crt"
SYNO_CA_FILE="/etc/certs/mysite-chain.crt"
# 如果 --host 指定了本机 IP 而非 localhost：
# SYNO_LOCAL_HOSTNAME="1"
```

> 注意：temp-admin 模式**忽略**配置里的 `SYNO_USERNAME/SYNO_PASSWORD`
> （与原 hook 一致，强制用 `sc-acmesh-tmp` + 随机密码）。

### 6.6 用 --save-config 生成配置（含证书路径）

首次用命令行给全参数，让它把**连接、凭据、证书目标、证书文件路径**一并写回：

```sh
./syno_cert_deploy.sh \
    --host 192.168.1.100 --port 5001 --scheme https --insecure \
    --username admin --password 'pw' --totp-secret 'JBSWY3DPEHPK3PXP' \
    --cert-desc mysite \
    --key-file  /etc/certs/mysite.key \
    --cert-file /etc/certs/mysite.crt \
    --ca-file   /etc/certs/mysite-chain.crt \
    --config /etc/syno/mysite.conf --save-config
```

生成的 `/etc/syno/mysite.conf`（`chmod 600`）内容示例：

```sh
# syno_cert_deploy.sh config (auto-generated)
SYNO_HOSTNAME='192.168.1.100'
SYNO_SCHEME='https'
SYNO_PORT='5001'
SYNO_USE_TOKEN='1'
SYNO_CERTIFICATE='mysite'
SYNO_KEY_FILE='/etc/certs/mysite.key'
SYNO_CERT_FILE='/etc/certs/mysite.crt'
SYNO_CA_FILE='/etc/certs/mysite-chain.crt'
SYNO_USERNAME='admin'
SYNO_PASSWORD='pw'
SYNO_DEVICE_NAME='CertRenewal'
SYNO_TOTP_SECRET='JBSWY3DPEHPK3PXP'
```

> **证书路径自动转绝对路径**：即使命令行给的是相对路径（如 `--key-file k.key`），
> `--save-config` 也会写成本次运行目录下的绝对路径，避免后来在 cron 的不同
> 工作目录里找不到文件。
>
> 若目标配置文件尚不存在，脚本会提示 `Config file not found; will create`
> 后继续创建。

之后（含计划任务）**只需一个参数**：

```sh
./syno_cert_deploy.sh --config /etc/syno/mysite.conf
```

### 6.7 配置文件安全提示

```sh
chmod 600 /path/to/syno.conf
chown root:root /path/to/syno.conf   # 如为 root 使用
```

配置文件含明文密码/TOTP 密钥，等同凭据本身。

---

## 7. 子命令/参数组合示例总表

> 脚本没有传统子命令，行为由参数组合决定。下表覆盖所有有意义的组合。

### 7.1 帮助与只信息类

| 目的 | 命令 |
|---|---|
| 查看帮助 | `./syno_cert_deploy.sh --help` |
| 同义简短 | `./syno_cert_deploy.sh -h` |
| 故障自愈（不部署，不需证书文件） | `./syno_cert_deploy.sh --recover` |
| 自愈且自定义 journal 目录 | `JOURNAL_DIR=/volume1/tmp ./syno_cert_deploy.sh --recover` |

### 7.2 认证方式组合

| 认证方式 | 命令骨架 |
|---|---|
| 账号密码（无 2FA） | `--username U --password P` |
| 账号密码 + 2FA 自动算码 | `--username U --password P --totp-secret BASE32` |
| 账号密码 + 提供 OTP 码 | `--username U --password P --otp-code 123456` |
| 账号密码 + 设备 ID 免 OTP | `--username U --password P --device-id DEVID` |
| 账号密码 + 交互式 OTP | `--username U --password P`（遇 403 时脚本提示输入） |
| 本机临时管理员 | `--temp-admin`（root） |
| 本机临时管理员 + 非 localhost | `--temp-admin --local-hostname --host 192.168.1.100` |
| SRM（无 SynoToken） | `... --use-token 0` |

逐条示例：

```sh
# 账号密码（无 2FA）
./syno_cert_deploy.sh --host 10.0.0.5 --port 5000 \
  --username admin --password 'pw' --cert-desc mysite \
  --key-file k --cert-file c --ca-file ca

# 账号密码 + 2FA 自动算码（无人值守）
./syno_cert_deploy.sh --host 10.0.0.5 --port 5001 --scheme https --insecure \
  --username admin --password 'pw' --totp-secret 'JBSWY3DPEHPK3PXP' \
  --cert-desc mysite --key-file k --cert-file c --ca-file ca

# 账号密码 + 直接给 OTP
./syno_cert_deploy.sh --host 10.0.0.5 --port 5001 --scheme https --insecure \
  --username admin --password 'pw' --otp-code 123456 \
  --cert-desc mysite --key-file k --cert-file c --ca-file ca

# 账号密码 + 设备 ID（长期免 OTP）
./syno_cert_deploy.sh --host 10.0.0.5 --port 5001 --scheme https --insecure \
  --username admin --password 'pw' --device-id 'aBcDeF123' --device-name CertRenewal \
  --cert-desc mysite --key-file k --cert-file c --ca-file ca

# 本机临时管理员（root，DSM 本机）
sudo ./syno_cert_deploy.sh --temp-admin --cert-desc mysite \
  --key-file k --cert-file c --ca-file ca

# 本机临时管理员 + 指定本机 IP
sudo ./syno_cert_deploy.sh --temp-admin --local-hostname \
  --host 192.168.1.100 --port 5001 --scheme https --insecure \
  --cert-desc mysite --key-file k --cert-file c --ca-file ca
```

### 7.3 证书目标组合

| 目标 | 命令骨架 |
|---|---|
| 替换已有证书（按描述） | `--cert-desc "mysite"` |
| 不存在则新建 | `--cert-desc "mysite" --create` |
| 操作 DSM 默认证书（描述为空） | `--cert-desc ""` |
| 操作默认证书且不存在则新建 | `--cert-desc "" --create` |

```sh
# 替换已有
./syno_cert_deploy.sh ... --cert-desc "mysite" --key-file k --cert-file c --ca-file ca

# 不存在则新建
./syno_cert_deploy.sh ... --cert-desc "newsite" --create --key-file k --cert-file c --ca-file ca

# 默认证书（描述为空串）——务必谨慎，会影响 DSM 自身 https
./syno_cert_deploy.sh ... --cert-desc "" --key-file k --cert-file c --ca-file ca
```

> ⚠️ `--cert-desc ""` 指向 DSM 的**默认证书**（DSM 自身管理界面所用）。
> 替换它会影响 DSM 的 https 呈现，请确认后再操作并备份。

### 7.4 配置来源组合

| 方式 | 命令 |
|---|---|
| **最小参数（计划任务首选）**：配置含证书路径 | `./syno_cert_deploy.sh --config /etc/syno/mysite.conf` |
| 最小参数 + 允许新建 | `./syno_cert_deploy.sh --config mysite.conf --create` |
| 全部命令行 | `./syno_cert_deploy.sh --host ... --username ... --key-file ...` |
| 配置文件 + 命令行覆盖证书路径 | `./syno_cert_deploy.sh --config x.conf --key-file k --cert-file c --ca-file ca` |
| 配置文件 + 命令行覆盖证书描述 | `./syno_cert_deploy.sh --config x.conf --cert-desc other` |
| `--config=` 等号形式 | `./syno_cert_deploy.sh --config=x.conf` |
| 环境变量 + 命令行 | `SYNO_HOSTNAME=h SYNO_PORT=5001 ./syno_cert_deploy.sh --username U --password P ...` |
| 生成/更新配置文件 | `./syno_cert_deploy.sh ... --config x.conf --save-config` |

```sh
# 【计划任务最省参数】连接/凭据/证书路径全在配置里
./syno_cert_deploy.sh --config /etc/syno/mysite.conf

# 配置里有连接与凭据，命令行临时覆盖证书路径（如换了 cert 目录）
./syno_cert_deploy.sh --config /etc/syno.conf \
  --key-file /etc/certs/k --cert-file /etc/certs/c --ca-file /etc/certs/ca

# 配置里有证书路径，命令行临时覆盖目标描述
./syno_cert_deploy.sh --config /etc/syno/mysite.conf --cert-desc mysite-staging

# 环境变量给凭据，命令行给证书
SYNO_HOSTNAME=10.0.0.5 SYNO_PORT=5001 SYNO_SCHEME=https SYNO_USE_TOKEN=1 \
HTTPS_INSECURE=1 SYNO_USERNAME=admin SYNO_PASSWORD=pw SYNO_CERTIFICATE=mysite \
./syno_cert_deploy.sh --key-file k --cert-file c --ca-file ca
```

> 优先级：**命令行 > 配置文件 > 环境变量 > 默认值**。配置文件里的值
> 会被同名命令行参数覆盖，所以「配置化 + 临时微调」可以共存。

### 7.5 TLS / 自签证书组合

```sh
# http 端口（无需 insecure）
./syno_cert_deploy.sh --scheme http --port 5000 ...

# https + 自签证书（DSM 默认自签，必须 --insecure）
./syno_cert_deploy.sh --scheme https --port 5001 --insecure ...

# https + 自签证书，用环境变量等价
HTTPS_INSECURE=1 ./syno_cert_deploy.sh --scheme https --port 5001 ...
```

### 7.6 调试级别组合

```sh
./syno_cert_deploy.sh ... --debug 1      # 关键步骤
./syno_cert_deploy.sh ... --debug 2      # 含响应内容
./syno_cert_deploy.sh ... --debug 3      # 最详细
./syno_cert_deploy.sh ... --debug=2      # 等号形式
```

### 7.7 不带 --create 时的失败语义

```sh
# 描述不存在且未 --create -> 报错退出码 1，不做任何修改
./syno_cert_deploy.sh ... --cert-desc "no-such-desc" ...
# [ERROR] Unable to find certificate: no-such-desc and --create is not set.
```

---

## 8. 退出码

| 退出码 | 含义 |
|---|---|
| `0` | 成功（或 `--recover` 自愈成功） |
| `1` | 各类失败（参数错误、认证失败、证书未找到、导入失败、自愈失败等） |
| `129` | 被 SIGHUP 中断（trap 已还原） |
| `130` | 被 SIGINT（Ctrl-C）中断（trap 已还原） |
| `143` | 被 SIGTERM 中断（trap 已还原） |

> 被 `kill -9`（SIGKILL）或断电中断时没有退出码可言，但危险状态已写入
> journal，下次运行自动修复（见 §9）。

---

## 9. 故障自愈与回退

### 9.1 三层防护

1. **trap（可捕获退出）**：`EXIT`/`INT`/`TERM`/`HUP` 时自动——恢复
   `otp_enforce_option`、登出、删除临时管理员、删临时文件。
2. **journal（不可捕获退出）**：在关闭强制 2FA / 创建临时账号**之前**先把
   状态写入 `/var/tmp/syno_cert_deploy.journal`（原子写 + `sync`）。
3. **启动自愈**：每次运行先读 journal，若上次异常中断则先修复再继续。

### 9.2 典型恢复操作

```sh
# 查看是否有待恢复状态
ls -l /var/tmp/syno_cert_deploy.journal 2>/dev/null

# 显式执行自愈（不部署）
./syno_cert_deploy.sh --recover

# 下次正常运行也会自动先自愈
./syno_cert_deploy.sh --config x.conf --key-file k --cert-file c --ca-file ca
```

### 9.3 journal 不可写时的行为

若显式设置 `JOURNAL_DIR` 却不可写，脚本**直接拒绝运行**（宁可不执行，也不
让 2FA 强制处于无法恢复的状态）。

### 9.4 手动兜底（最后手段）

```sh
# 恢复 2FA 强制（DSM 本机 root）
synosetkeyvalue /etc/synoinfo.conf otp_enforce_option custom

# 删除残留临时账号
synouser --del sc-acmesh-tmp
```

---

## 10. 与 acme.sh 集成

### 10.1 方式一：cron 定时导入（推荐，配置驱动，最小参数）

把连接、凭据、证书路径都写进配置（见 §6），cron 只需一行：

```cron
# 每天 03:00 从 acme.sh 的输出目录读取证书并导入 DSM
0 3 * * * /usr/local/bin/syno_cert_deploy.sh --config /etc/syno/mysite.conf \
  >> /var/log/syno_cert_deploy.log 2>&1
```

对应的 `/etc/syno/mysite.conf` 里证书路径指向 acme.sh 的输出：

```sh
SYNO_KEY_FILE="/etc/acme/example.com/example.com.key"
SYNO_CERT_FILE="/etc/acme/example.com/example.com.cer"
SYNO_CA_FILE="/etc/acme/example.com/ca.cer"
```

### 10.2 方式二：acme.sh 续期后自动触发（reloadcmd）

`--reloadcmd` 在证书更新成功后执行，此时可用 acme.sh 传入的路径变量：

```sh
acme.sh --install-cert -d example.com \
  --key-file       /etc/acme/example.com/example.com.key \
  --cert-file      /etc/acme/example.com/example.com.cer \
  --ca-file        /etc/acme/example.com/ca.cer \
  --reloadcmd      "/usr/local/bin/syno_cert_deploy.sh \
                      --config /etc/syno/mysite.conf \
                      --key-file  /etc/acme/example.com/example.com.key \
                      --cert-file /etc/acme/example.com/example.com.cer \
                      --ca-file   /etc/acme/example.com/ca.cer"
```

> 如果配置里的证书路径与 acme.sh 输出路径一致，`--reloadcmd` 可简化为
> `"/usr/local/bin/syno_cert_deploy.sh --config /etc/syno/mysite.conf"`。

### 10.3 方式三：acme.sh deploy-hook 直接调用

```sh
acme.sh --deploy -d example.com --deploy-hook /usr/local/bin/syno_cert_deploy.sh
```

### 10.4 DSM 本机 + 临时管理员 + cron

DSM 的 cron 环境精简，`synouser`/`synogroup` 在 `/usr/syno/sbin`，必须显式设置 PATH：

```cron
0 3 * * * PATH=/usr/syno/sbin:/usr/syno/bin:/usr/local/bin:/usr/bin:/bin \
  /usr/local/bin/syno_cert_deploy.sh --config /etc/syno/temp-admin.conf \
  >> /var/log/syno_cert_deploy.log 2>&1
```

`/etc/syno/temp-admin.conf` 设为 `SYNO_USE_TEMP_ADMIN="1"`（需 root 运行，
脚本用 `--temp-admin` 的等价配置）。cron 本身以 root 执行即可。

---

## 11. 验证与审计工具

### 11.1 静态安全审计

```sh
./audit.sh
# → AUDIT: PASS=16 FAIL=0 WARN=0
```

### 11.2 与原 hook 行为一致性回归（需 acme.sh 源码）

```sh
ACME_DIR=/path/to/acme.sh bash verify_all.sh
# → RESULT: PASS=9 FAIL=0
```

### 11.3 对真实/虚拟 DSM 的验证

```sh
# 只读探测（安全，不修改任何东西）——先跑这个
./verify_real.sh --host 10.10.1.2 --port 5001 --scheme https --insecure \
  --username admin --password 'pw' --totp-secret 'BASE32' --probe

# 受控导入测试（会改 DSM 状态，确认后再用）
./verify_real.sh --host 10.10.1.2 --port 5001 --scheme https --insecure \
  --username admin --password 'pw' --deploy-test \
  --test-desc acme-verify-tmp \
  --key-file k --cert-file c --ca-file ca
```

`verify_real.sh` 参数：`--probe`（默认，只读）、`--deploy-test`、
`--test-desc`、`--import-api-version`、`--insecure`、`--totp-secret`、
`--otp-code`、`--device-id`、`--device-name`、`--use-token`、`--config`、`--debug`。

---

## 12. 安全须知

1. **配置文件是凭据**：含明文密码 / TOTP 密钥，必须 `chmod 600`。
2. **私钥不进 argv**：脚本把 multipart 写入 600 临时文件后以 `--data-binary @file`
   发送，不会让私钥出现在 `ps` 中；若 `mktemp` 失败则**拒绝运行**。
3. **`--insecure` 仅用于自签证书环境**；生产环境能校验证书时不要使用。
4. **`--cert-desc ""` 会改 DSM 默认证书**，影响 DSM 自身 https，操作前备份：
   ```sh
   sudo cp -a /usr/syno/etc/certificate /path/to/backup/
   sudo cp -a /usr/syno/etc/www/certificate /path/to/backup/
   ```
5. **temp-admin 会临时关闭强制 2FA**（用后即恢复，并由 trap/journal 兜底）。
   若发生极端中断，按 §9.4 手动恢复。
6. **不要在真实设备上带 `--create` 做试探性运行**——它会在不存在时真实导入。
   试探请用 `verify_real.sh --probe`（只读）。

---

## 13. 故障排查

| 现象 | 原因 / 处理 |
|---|---|
| `Unable to query SYNO.API.Auth info` | 见紧随其后的 `Reason:` 行（DNS/拒绝/超时/TLS） |
| `Reason: TLS failure ... needs --insecure` | 自签证书 https 未加 `--insecure` |
| `Reason: connection refused (curl 7)` | 端口/协议不对（https 常 5001，http 常 5000） |
| `Reason: cannot resolve host (curl 6)` | `--host` 拼错或 DNS 不通 |
| `Failed to authenticate: no such account or wrong password` (400) | 账号或密码错 |
| `Failed to authenticate with provided 2FA-OTP code` (404) | OTP 错（时钟偏差？`--totp-secret` 的 Base32 错？） |
| `2FA-OTP enforced; please enable and provide OTP` (406) | 账号强制 2FA，需提供 OTP/密钥 |
| `Current user is not administrator` (105) | 账号非管理员 |
| `Unable to find certificate: X and --create is not set` | 描述不存在；加 `--create` 或修正 `--cert-desc` |
| `Missing required tool 'synouser'` | `--temp-admin` 需要 `/usr/syno/sbin` 在 PATH，且 root |
| `SYNO_USE_TEMP_ADMIN only supports local deployment` | 用 `--host localhost`，或确属本机时加 `--local-hostname` |
| `Cannot persist recovery journal; refusing to disable enforced 2FA` | `JOURNAL_DIR` 不可写；换可写目录或修正权限 |
| `response is empty or not JSON` | DSM 返回异常（重启 httpd / 网络中断）；查 `--debug 2` |
| 命令长时间卡住 | 已默认 10s/300s 超时；可调 `CURL_TIMEOUT_CONNECT/MAX` |

**获取更详细日志：**

```sh
./syno_cert_deploy.sh ... --debug 3 2>&1 | tee /tmp/deploy.log
```

**确认当前证书状态（只读）：**

```sh
./verify_real.sh --host H --port P --scheme https --insecure \
  --username U --password P --probe
```