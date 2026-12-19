#!/usr/bin/env bash

set -Eeuo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
script_path="$repo_root/shell/disable-password-login.sh"
test_root="$(mktemp -d)"
trap 'rm -rf "$test_root"' EXIT

real_id="$(command -v id)"

# 构造一组 mock：id 返回 root，systemctl 记录调用，sshd 模拟 -t/-T 与 Include 优先级
new_env() {
    local case_name="$1"
    local case_dir="$test_root/$case_name"

    mock_bin="$case_dir/bin"
    ssh_dir="$case_dir/ssh"
    sshd_config="$ssh_dir/sshd_config"
    sshd_config_dir="$ssh_dir/sshd_config.d"
    calls_log="$case_dir/calls.log"

    mkdir -p "$mock_bin" "$ssh_dir"
    : > "$calls_log"

    cat > "$mock_bin/id" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = "-u" ]; then
    echo 0
    exit 0
fi
exec "$real_id" "\$@"
EOS

    cat > "$mock_bin/systemctl" <<EOS
#!/usr/bin/env bash
echo "systemctl \$*" >> "\${MOCK_CALLS_LOG:?}"
action="\${1:-}"
target="\${2:-}"
if [ "\$action" = "is-active" ]; then
    [ "\$target" = "--quiet" ] && target="\${3:-}"
    [ "\$target" = "ssh" ] && exit 0
    exit 1
fi
if [ "\$action" = "list-unit-files" ]; then
    exit 0
fi
exit 0
EOS

    cat > "$mock_bin/sshd" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

mode="${1:-}"
config="${SSHD_CONFIG:?}"
config_dir="${SSHD_CONFIG_DIR:?}"
if [ -n "${MOCK_CALLS_LOG:-}" ]; then
    echo "sshd $mode" >> "$MOCK_CALLS_LOG"
fi

emit_file() {
    local file="$1"
    local line pattern f
    local -a matches=()

    while IFS= read -r line || [ -n "$line" ]; do
        if [[ "$line" =~ ^[[:space:]]*Match([[:space:]]|$) ]]; then
            break
        fi
        if [[ "$line" =~ ^[[:space:]]*Include[[:space:]]+(.+)$ ]]; then
            pattern="${BASH_REMATCH[1]}"
            shopt -s nullglob
            # shellcheck disable=SC2206
            matches=($pattern)
            for f in "${matches[@]}"; do
                [ -f "$f" ] && emit_file "$f"
            done
        elif [[ "$line" =~ ^[[:space:]]*PasswordAuthentication[[:space:]]+([A-Za-z]+) ]]; then
            printf 'passwordauthentication %s\n' "${BASH_REMATCH[1],,}"
        fi
    done < "$file"
}

case "$mode" in
    -t)
        if [ "${MOCK_FAIL_ON_NO:-0}" = "1" ] && grep -q '^PasswordAuthentication no' "$config"; then
            echo "$config: simulated syntax error" >&2
            exit 1
        fi
        if grep -Rqs 'INVALID_SYNTAX' "$config" "$config_dir" 2>/dev/null; then
            echo "$config: invalid syntax" >&2
            exit 1
        fi
        exit 0
        ;;
    -T)
        value="$(emit_file "$config" | awk 'tolower($1) == "passwordauthentication" && !seen { print tolower($2); seen = 1 }')"
        printf 'passwordauthentication %s\n' "${value:-yes}"
        exit 0
        ;;
esac
exit 2
EOS

    chmod +x "$mock_bin/id" "$mock_bin/systemctl" "$mock_bin/sshd"
}

run_script() {
    local extra_env="${1:-}"
    local status

    if output=$(env \
        PATH="$mock_bin:$PATH" \
        SSHD_CONFIG="$sshd_config" \
        SSHD_CONFIG_DIR="$sshd_config_dir" \
        MOCK_CALLS_LOG="$calls_log" \
        ${extra_env} \
        bash "$script_path" 2>&1); then
        status=0
    else
        status=$?
    fi
    return "$status"
}

fail_case() {
    printf 'FAIL: %s\n%s\n' "$1" "${output:-}" >&2
    exit 1
}

# 1. 云镜像 drop-in（50-cloud-init.conf: yes），脚本应写入 00- 高优先级 drop-in 并复核生效
new_env "cloud-init-dropin"
mkdir -p "$sshd_config_dir"
cat > "$sshd_config" <<EOF
Include ${sshd_config_dir}/*.conf
Port 22
EOF
echo "PasswordAuthentication yes" > "$sshd_config_dir/50-cloud-init.conf"

run_script || fail_case "cloud-init-dropin 应成功"
grep -qx 'PasswordAuthentication no' "$sshd_config_dir/00-disable-password-auth.conf" \
    || fail_case "未写入 00- drop-in 或内容不对"
grep -q 'systemctl restart ssh' "$calls_log" || fail_case "未重启 ssh"
[[ "$output" == *"PasswordAuthentication=no"* ]] || fail_case "输出未提示生效值复核"
printf 'PASS: cloud-init-dropin\n'

# 2. 已生效为 no 时跳过，不写文件也不重启
new_env "already-disabled"
echo "PasswordAuthentication no" > "$sshd_config"

run_script || fail_case "already-disabled 应成功退出"
[[ "$output" == *"已禁用"* ]] || fail_case "already-disabled 未提示已禁用"
[[ ! -e "$sshd_config_dir/00-disable-password-auth.conf" ]] || fail_case "已禁用时不应写 drop-in"
! grep -q 'systemctl restart' "$calls_log" || fail_case "已禁用时不应重启"
printf 'PASS: already-disabled\n'

# 3. 存在排序更靠前且冲突的配置时，不得误报成功，应恢复原配置
new_env "conflicting-early-file"
mkdir -p "$sshd_config_dir"
cat > "$sshd_config" <<EOF
Include ${sshd_config_dir}/*.conf
EOF
echo "PasswordAuthentication yes" > "$sshd_config_dir/00-aaa-early.conf"
echo "PasswordAuthentication yes" > "$sshd_config_dir/50-cloud-init.conf"
main_before="$(sha256sum "$sshd_config")"

if run_script; then
    fail_case "conflicting-early-file 不应成功"
fi
[[ "$output" == *"仍为 yes"* && "$output" == *"已恢复"* ]] || fail_case "冲突时未明确报错"
[[ ! -e "$sshd_config_dir/00-disable-password-auth.conf" ]] || fail_case "冲突时未删除新建 drop-in"
[[ "$(sha256sum "$sshd_config")" == "$main_before" ]] || fail_case "冲突时未恢复主配置"
! grep -q 'systemctl restart' "$calls_log" || fail_case "校验未通过不应重启"
printf 'PASS: conflicting-early-file\n'

# 4. sshd -t 校验失败时应恢复备份并退出，不重启
new_env "invalid-restored"
echo "PasswordAuthentication yes" > "$sshd_config"
original_main="$(cat "$sshd_config")"

if run_script "MOCK_FAIL_ON_NO=1"; then
    fail_case "invalid-restored 不应成功"
fi
[[ "$output" == *"语法校验失败，已恢复"* ]] || fail_case "校验失败未提示恢复"
[[ "$(cat "$sshd_config")" == "$original_main" ]] || fail_case "校验失败未恢复主配置"
[[ ! -e "$sshd_config_dir/00-disable-password-auth.conf" ]] || fail_case "校验失败未删除新建 drop-in"
! grep -q 'systemctl restart' "$calls_log" || fail_case "校验失败不应重启"
printf 'PASS: invalid-restored\n'

# 5. 无 Include 的旧配置：主配置生效，不依赖 drop-in 目录
new_env "no-include"
echo "PasswordAuthentication yes" > "$sshd_config"

run_script || fail_case "no-include 应成功"
grep -qx 'PasswordAuthentication no' "$sshd_config" || fail_case "no-include 未更新主配置"
grep -qx 'PasswordAuthentication no' "$sshd_config_dir/00-disable-password-auth.conf" \
    || fail_case "no-include 未写入 drop-in"
grep -q 'systemctl restart ssh' "$calls_log" || fail_case "no-include 未重启"
printf 'PASS: no-include\n'

# 6. 主配置含 Match 块：全局选项应插在首个 Match 之前，且不改 Match 内配置
new_env "match-before-insert"
cat > "$sshd_config" <<'EOF'
Port 22
Match User foo
    PasswordAuthentication yes
EOF

run_script || fail_case "match-before-insert 应成功"
awk '
    /^PasswordAuthentication no$/ { found = NR }
    /^Match User foo$/ { match_line = NR }
    END { exit !(found && match_line && found < match_line) }
' "$sshd_config" || fail_case "全局 PasswordAuthentication no 未插在 Match 之前"
grep -q '^    PasswordAuthentication yes$' "$sshd_config" || fail_case "Match 内配置被误改"
printf 'PASS: match-before-insert\n'

printf 'All disable-password-login cases passed.\n'
