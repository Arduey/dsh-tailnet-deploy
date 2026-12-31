#!/usr/bin/env bash
# Regression tests for the interactive prompt helpers in scripts/common.sh:
# CRLF/CR answers from terminals must not break confirm(); empty Enter must
# select the default; prompts must read from $DSH_TTY_DEVICE; user-facing
# prompts must be Chinese.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

t_begin "_clean_answer strips CR and surrounding whitespace"
cleaned="$(bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  printf "%s|" "$(_clean_answer "$1")" "$(_clean_answer "$2")" "$(_clean_answer "$3")" "$(_clean_answer "$4")"
' _ $'y\r' $'\r' $'  Y  ' $' no \r')"
assert_eq "$cleaned" "y||Y|no|" "_clean_answer removes CR and trims spaces"

t_begin "confirm accepts Enter, y, Y, yes, CRLF y and rejects n"
run_confirm() {
  local input="$1" default="${2:-y}" rc=0
  # Feed the answer through a fake tty device file.
  printf '%s' "$input" > "$WORK/answer"
  DSH_TTY_DEVICE="$WORK/answer" bash -c '
    set -Eeuo pipefail
    source "'"$PROJECT_DIR"'/scripts/common.sh"
    confirm "Continue?" "$1"
  ' _ "$default" >/dev/null 2>&1 || rc=$?
  printf '%s' "$rc"
}
assert_eq "$(run_confirm $'\n')" "0" "empty Enter selects default y"
assert_eq "$(run_confirm $'\r\n')" "0" "CRLF Enter selects default y"
assert_eq "$(run_confirm $'y\r\n')" "0" "CRLF y accepted"
assert_eq "$(run_confirm $'Y\n')" "0" "uppercase Y accepted"
assert_eq "$(run_confirm $'yes\r\n')" "0" "yes accepted"
assert_ne "$(run_confirm $'n\n')" "0" "n is rejected"
assert_ne "$(run_confirm $'x\n')" "0" "invalid answer is rejected"
assert_ne "$(run_confirm $'\n' n)" "0" "empty Enter selects default n when default is n"
assert_eq "$(run_confirm $'\r\n' y)" "0" "CR-only Enter selects default y"

t_begin "tty_prompt returns cleaned answer from DSH_TTY_DEVICE"
printf '  hello \r\n' > "$WORK/tty1"
out="$(DSH_TTY_DEVICE="$WORK/tty1" bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  tty_prompt "value: "
')"
assert_eq "$out" "hello" "tty_prompt strips CR and surrounding spaces"

t_begin "tty_prompt_secret reads hidden input from DSH_TTY_DEVICE"
printf 'secret123\r\n' > "$WORK/tty2"
out="$(DSH_TTY_DEVICE="$WORK/tty2" bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  tty_prompt_secret "password: "
' 2>/dev/null)"
assert_eq "$out" "secret123" "tty_prompt_secret returns the secret without CR"

t_begin "confirm without a usable terminal warns in Chinese and returns non-zero"
printf '' > "$WORK/not_a_tty"   # empty regular file can be opened; confirm reads it -> empty -> default
rc=0
out="$(DSH_TTY_DEVICE="$WORK/missing_tty" bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  confirm "Continue?" y
' 2>&1)" || rc=$?
assert_ne "$rc" "0" "missing terminal returns non-zero"
assert_contains "$out" "没有可用终端" "warning is Chinese"

t_begin "interactive prompts in install.sh are Chinese"
prompts="$(grep -nE 'confirm "|prompt_value |tty_prompt_secret|tty_prompt ' "$PROJECT_DIR/install.sh" | grep -v '^[0-9]*:[[:space:]]*#' || true)"
assert_contains "$prompts" "是否继续使用以上固定版本？" "pinned version prompt is Chinese"
assert_contains "$prompts" "请选择 workspace 存储方式" "storage prompt is Chinese"
assert_contains "$prompts" "是否通过 https://" "public host prompt is Chinese"
assert_contains "$prompts" "网关密码（至少 8 位，留空则自动生成）" "gateway password prompt is Chinese"
assert_contains "$prompts" "现在开始安装？" "start prompt is Chinese"
assert_not_contains "$prompts" "Continue with" "old English prompt removed"
assert_not_contains "$prompts" "Gateway password" "old English password prompt removed"

t_begin "existing Compose project is checked before installer prompts"
first_project_check_line="$(grep -nF 'assert_compose_project_available "$DSH_PROJECT_NAME"' "$PROJECT_DIR/install.sh" | head -n1 | cut -d: -f1)"
collect_options_line="$(grep -nF '  collect_options' "$PROJECT_DIR/install.sh" | head -n1 | cut -d: -f1)"
if [[ -n "$first_project_check_line" && -n "$collect_options_line" && "$first_project_check_line" -lt "$collect_options_line" ]]; then
  t_ok "existing project is checked before collect_options"
else
  t_fail "existing project check must precede collect_options (check=${first_project_check_line:-missing}, collect=${collect_options_line:-missing})"
fi
second_project_check_line="$(grep -nF 'assert_compose_project_available "$DSH_PROJECT_NAME"' "$PROJECT_DIR/install.sh" | tail -n1 | cut -d: -f1)"
if [[ -n "$second_project_check_line" && "$second_project_check_line" -gt "$collect_options_line" ]]; then
  t_ok "project is checked again immediately before setup"
else
  t_fail "project check must repeat after collect_options to reduce the race window"
fi

mkdir -p "$WORK/fakebin"
cat > "$WORK/fakebin/docker" <<'FAKE'
#!/usr/bin/env bash
if [[ "$1" == "ps" && "$2" == "-aq" && "$3" == "--filter" ]]; then
  [[ "${FAKE_DOCKER_PS_EXIT:-0}" == "0" ]] || exit "$FAKE_DOCKER_PS_EXIT"
  printf '%s\n' "${FAKE_DOCKER_PS_OUTPUT:-}"
  exit 0
fi
exit 99
FAKE
chmod +x "$WORK/fakebin/docker"
rc=0
out="$(PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_PS_OUTPUT='' bash -c '
  set -Eeuo pipefail
  source "$1/scripts/common.sh"
  assert_compose_project_available dsh
' _ "$PROJECT_DIR" 2>&1)" || rc=$?
assert_eq "$rc" "0" "empty project passes availability check"
rc=0
out="$(PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_PS_OUTPUT='existing-container-id' bash -c '
  set -Eeuo pipefail
  source "$1/scripts/common.sh"
  assert_compose_project_available dsh
' _ "$PROJECT_DIR" 2>&1)" || rc=$?
assert_ne "$rc" "0" "existing project is rejected"
assert_contains "$out" "项目 'dsh' 已存在容器" "existing project error is clear"
rc=0
out="$(PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_PS_EXIT=1 bash -c '
  set -Eeuo pipefail
  source "$1/scripts/common.sh"
  assert_compose_project_available dsh
' _ "$PROJECT_DIR" 2>&1)" || rc=$?
assert_ne "$rc" "0" "Docker query failure is rejected closed"
assert_contains "$out" "无法检查 Docker Compose 项目 'dsh'" "Docker query failure is reported"

t_begin "other interaction prompts are Chinese"
for f in scripts/bootstrap.sh scripts/download.sh scripts/image-pull.sh scripts/cleanup.sh scripts/migrate.sh scripts/restore.sh uninstall.sh; do
  if grep -qE '"(Continue|Apply|Connect|Gateway|Choose|Host|Encryption|Decryption|Delete|Type|Expose|Start)' <<<"$(grep -nE '(confirm|prompt_value|tty_prompt|tty_prompt_secret) "' "$PROJECT_DIR/$f")"; then
    t_fail "$f still has an English prompt"
  else
    t_ok "$f prompts are localized"
  fi
done

t_end
