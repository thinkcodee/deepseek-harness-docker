#!/usr/bin/env bash
# 一键查看：上游 GitHub 最新 Release 的版本 vs 本仓库已发布的镜像版本
#
# 用法：
#   scripts/check-latest-version.sh            # 对比并给出结论
#   scripts/check-latest-version.sh --json     # 机器可读输出
#
# 为什么需要它：
#   GitHub Actions 的定时触发由平台排队，实测会晚 6~8.5 小时，偶尔会整段漏掉。
#   这个脚本不依赖 CI，随时可跑，用来立刻判断「官方是不是又发了新版本」。
#   判据与 CI 定时触发的 github 通道完全一致（同个 resolve-dsh-version.sh），结论不会打架。
#
# 退出码：0 = 已是最新；10 = 有新版本（需要构建）；1 = 查询失败

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESOLVER="$REPO_DIR/scripts/resolve-dsh-version.sh"

IMAGE_REPO="${DSH_IMAGE_REPO:-thinkcodee/deepseek-harness-docker}"
JSON=0
[ "${1:-}" = "--json" ] && JSON=1

if [ ! -x "$RESOLVER" ]; then
  echo "找不到可执行的解析脚本：$RESOLVER" >&2
  exit 1
fi

latest="$("$RESOLVER" github | tail -n1)" || {
  echo "解析上游 GitHub 最新 Release 失败" >&2
  exit 1
}

published_ver=""
ls_rc=0
ls_out=""
# git smart-HTTP 偶发抖动（Empty reply / 超时），重试几次再判定
for _try in 1 2 3; do
  ls_rc=0
  ls_out="$(timeout 45 git ls-remote --tags "https://github.com/$IMAGE_REPO.git" \
    "refs/tags/dsh-v$latest" 2>/dev/null)" || ls_rc=$?
  [ "$ls_rc" -eq 0 ] && break
  [ "$_try" -lt 3 ] && sleep 6
done
if [ "$ls_rc" -ne 0 ]; then
  # 查询失败 ≠ 没发布。别把网络抖动误报成「有新版本」。
  if [ "$JSON" = "1" ]; then
    printf '{"latest":"%s","error":"git ls-remote 退出码 %s，无法确认是否已发布"}\n' "$latest" "$ls_rc"
  else
    echo "上游 GitHub 最新 Release 版本 : $latest"
    echo "查询镜像仓库失败（git ls-remote 退出码 $ls_rc），无法确认是否已发布；请稍后重试。"
  fi
  exit 1
fi
if printf '%s' "$ls_out" | grep -q .; then
  published_ver="$latest"
fi

# 本仓库 MAINTENANCE.md 里记录的「已核对版本」
recorded="$(grep -oE '已核对版本 *\| *[0-9A-Za-z.+-]+' "$REPO_DIR/MAINTENANCE.md" 2>/dev/null \
  | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*' | head -n1 || true)"
[ -n "$recorded" ] || recorded="未记录"

if [ "$JSON" = "1" ]; then
  printf '{"latest":"%s","published_as_image":%s,"recorded":"%s","up_to_date":%s}\n' \
    "$latest" \
    "$([ -n "$published_ver" ] && echo true || echo false)" \
    "$recorded" \
    "$([ -n "$published_ver" ] && echo true || echo false)"
else
  echo "上游 GitHub 最新 Release 版本 : $latest"
  echo "镜像仓库（$IMAGE_REPO）  : $([ -n "$published_ver" ] && echo "已发布 dsh-v$latest" || echo "尚未发布")"
  echo "本仓库记录的已核对版本    : $recorded"
  if [ -n "$published_ver" ]; then
    echo "结论：已是最新，无需重新构建。"
  else
    echo "结论：有新版本！走 Actions → Build & Push → Run workflow 手动触发，或等待定时流水线。"
  fi
fi

[ -n "$published_ver" ] && exit 0
exit 10
