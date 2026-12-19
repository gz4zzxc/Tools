#!/bin/bash

# 禁用 SSH 密码登录
#
# 注意：sshd 对同一关键字采用「首次出现的值」，且主配置顶部的
# Include /etc/ssh/sshd_config.d/*.conf 会先于主配置生效；云镜像常在
# 50-cloud-init.conf 等 drop-in 里写 PasswordAuthentication yes。
# 因此这里写入排序更靠前（00-）的 drop-in，并同步主配置，最后用
# sshd -t 校验语法、sshd -T 复核生效值，通过后才重启服务。

set -euo pipefail

SSHD_CONFIG="${SSHD_CONFIG:-/etc/ssh/sshd_config}"
SSHD_CONFIG_DIR="${SSHD_CONFIG_DIR:-/etc/ssh/sshd_config.d}"
DROPIN_FILE="${SSHD_CONFIG_DIR}/00-disable-password-auth.conf"
SSHD_BIN="${SSHD_BIN:-}"

MAIN_BACKUP=""
DROPIN_BACKUP=""
DROPIN_CREATED=0

echo "禁用 SSH 密码登录..."

fail() {
  echo "错误：$*" >&2
  exit 1
}

find_sshd() {
  if [ -n "$SSHD_BIN" ] && [ -x "$SSHD_BIN" ]; then
    return 0
  fi
  if command -v sshd >/dev/null 2>&1; then
    SSHD_BIN="$(command -v sshd)"
    return 0
  fi
  if [ -x /usr/sbin/sshd ]; then
    SSHD_BIN="/usr/sbin/sshd"
    return 0
  fi
  return 1
}

validate_config() {
  local output
  if ! output=$("$SSHD_BIN" -t 2>&1); then
    if [ -n "$output" ]; then
      printf '%s\n' "$output" >&2
    fi
    return 1
  fi
  return 0
}

effective_password_auth() {
  "$SSHD_BIN" -T 2>/dev/null |
    awk 'tolower($1) == "passwordauthentication" && !seen { print tolower($2); seen = 1 }'
}

backup_file() {
  local file="$1"
  local backup="${file}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$file" "$backup" || return 1
  printf '%s\n' "$backup"
}

restore_configs() {
  if [ -n "$MAIN_BACKUP" ] && [ -f "$MAIN_BACKUP" ]; then
    cp -a "$MAIN_BACKUP" "$SSHD_CONFIG"
  fi
  if [ -n "$DROPIN_BACKUP" ] && [ -f "$DROPIN_BACKUP" ]; then
    cp -a "$DROPIN_BACKUP" "$DROPIN_FILE"
  elif [ "$DROPIN_CREATED" -eq 1 ]; then
    rm -f "$DROPIN_FILE"
  fi
}

set_sshd_option() {
  local file_path="$1"
  local key="$2"
  local value="$3"
  local tmp_file
  local replaced=0
  local in_match=0

  if [ ! -f "$file_path" ]; then
    touch "$file_path"
  fi

  tmp_file=$(mktemp "${file_path}.XXXXXX")

  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^[[:space:]]*Match([[:space:]]|$) ]]; then
      # 全局选项必须写在首个 Match 之前，否则会被当成条件块内的配置
      if [ "$in_match" -eq 0 ] && [ "$replaced" -eq 0 ]; then
        printf '%s %s\n' "$key" "$value"
        replaced=1
      fi
      in_match=1
      printf '%s\n' "$line"
      continue
    fi

    if [ "$in_match" -eq 0 ] && [ "$replaced" -eq 0 ]; then
      if [[ "$line" =~ ^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+ ]]; then
        printf '%s %s\n' "$key" "$value"
        replaced=1
        continue
      fi
    fi

    printf '%s\n' "$line"
  done < "$file_path" > "$tmp_file"

  chmod --reference="$file_path" "$tmp_file"
  mv "$tmp_file" "$file_path"

  if [ "$replaced" -eq 0 ]; then
    printf '%s %s\n' "$key" "$value" >> "$file_path"
  fi
}

if [ "$(id -u)" -ne 0 ]; then
  fail "请使用 root 权限运行。"
fi

if ! find_sshd; then
  fail "未找到 sshd，无法校验配置。"
fi

if [ ! -f "$SSHD_CONFIG" ]; then
  fail "未找到 ${SSHD_CONFIG}。"
fi

echo "检查当前 SSH 配置..."
if ! validate_config; then
  fail "当前 SSH 配置校验失败，未做任何修改。"
fi

if ! current_auth=$(effective_password_auth); then
  fail "sshd -T 执行失败，无法读取当前生效值。"
fi
if [ -z "$current_auth" ]; then
  fail "无法从 sshd -T 解析 PasswordAuthentication 生效值。"
fi
if [ "$current_auth" = "no" ]; then
  echo "SSH 密码登录已禁用（生效值：${current_auth}）。"
  exit 0
fi

MAIN_BACKUP=$(backup_file "$SSHD_CONFIG") || fail "备份 ${SSHD_CONFIG} 失败。"

if [ -f "$DROPIN_FILE" ]; then
  DROPIN_BACKUP=$(backup_file "$DROPIN_FILE") || fail "备份 ${DROPIN_FILE} 失败。"
fi

echo "写入 SSH 配置..."
if [ ! -d "$SSHD_CONFIG_DIR" ]; then
  mkdir -p "$SSHD_CONFIG_DIR" || fail "无法创建目录 ${SSHD_CONFIG_DIR}。"
fi

tmp_dropin=$(mktemp "${DROPIN_FILE}.XXXXXX")
{
  printf '# Managed by disable-password-login.sh\n'
  printf 'PasswordAuthentication no\n'
} > "$tmp_dropin"
chmod 644 "$tmp_dropin"
mv "$tmp_dropin" "$DROPIN_FILE"
if [ -z "$DROPIN_BACKUP" ]; then
  DROPIN_CREATED=1
fi

set_sshd_option "$SSHD_CONFIG" PasswordAuthentication no

echo "验证 SSH 配置..."
if ! validate_config; then
  restore_configs
  fail "SSH 配置语法校验失败，已恢复原配置。"
fi

if ! actual_auth=$(effective_password_auth); then
  restore_configs
  fail "sshd -T 执行失败，已恢复原配置。"
fi
if [ "$actual_auth" != "no" ]; then
  restore_configs
  echo "错误：配置写入后 sshd -T 生效值仍为 ${actual_auth:-空}，已恢复原配置。" >&2
  echo "可能被更靠前的文件或启动参数覆盖，请检查 ${SSHD_CONFIG_DIR}/*.conf 与 ${SSHD_CONFIG}。" >&2
  exit 1
fi

echo "重启 SSH 服务..."
SSH_SERVICE=""

# 先优先选择当前正在运行的服务名，再回退到已安装的服务名
if systemctl is-active --quiet sshd; then
  SSH_SERVICE="sshd"
elif systemctl is-active --quiet ssh; then
  SSH_SERVICE="ssh"
elif [[ "$(systemctl list-unit-files sshd.service --no-legend 2>/dev/null || true)" == sshd.service* ]]; then
  SSH_SERVICE="sshd"
elif [[ "$(systemctl list-unit-files ssh.service --no-legend 2>/dev/null || true)" == ssh.service* ]]; then
  SSH_SERVICE="ssh"
else
  restore_configs
  fail "未检测到 SSH 服务（sshd 或 ssh），已恢复原配置。"
fi

echo "检测到 SSH 服务名：${SSH_SERVICE}"

if ! systemctl restart "${SSH_SERVICE}"; then
  restore_configs
  fail "重启 SSH 服务失败，已恢复原配置。"
fi

echo "已重启 SSH 服务：${SSH_SERVICE}"

if ! final_auth=$(effective_password_auth) || [ "$final_auth" != "no" ]; then
  fail "服务已重启，但 sshd -T 复核生效值异常（当前：${final_auth:-未知}）。"
fi

echo "SSH 配置已更新并重启，sshd -T 复核 PasswordAuthentication=${final_auth}，密码登录已禁用。"
