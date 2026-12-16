#!/usr/bin/env bash
# 解析「要打包的 DSH 版本」→ 具体版本号（可复现、可追溯）
#
# 用法：
#   scripts/resolve-dsh-version.sh <输入>            # 只打印解析结果
#   scripts/resolve-dsh-version.sh <输入> --github-output   # 追加写入 $GITHUB_OUTPUT
#
# 输入可以是：
#   github              取上游 GitHub 仓库的最新 Release 版本号（定时触发推荐，严格以「官方发版」为准）
#   auto                取 npm 上**发布最新**的版本（含 alpha / beta / rc 等预发布通道）
#   latest / next / alpha / beta / <任意 dist-tag>   取该 dist-tag 指向的版本
#   0.2.3-alpha.2       具体版本号，直接使用
#   empty               等同 auto
#
# 为什么要有 github 通道：
#   用户诉求是「上游 GitHub 仓库发版才构建镜像」，因此定时触发直接读 deepseek-ai/deepseek-harness
#   的 Releases 列表，按 published_at 取最新一条，从 tag_name（形如 dsh-v0.3.0-rc.2）剥离前缀。
#   不能用 GitHub 的 /releases/latest 接口：上游目前全是预发布版，该接口会返回 404。
#   npm 在这里只做「版本真实存在」的校验（Dockerfile 构建时要 npm install 该版本）。
#
# 为什么还要保留 auto：
#   dist-tag 是「官方推荐位」，会随官方策略移动。next/latest 指向的版本并不总是最新发布的，
#   例如官方可能只给 alpha 通道打 tag，而更高版本的 rc/正式版还没被任何 tag 指向。
#   定时构建若只跟 next，就会漏掉官方已发布的新版本。auto 直接按 semver 优先级 + 发布时间
#   取最新，保证「官方一发版就自动跟上」，同时仍然解析成具体版本号以保证可复现。
#
# 输出（--github-output 时）：
#   version=<具体版本号>
#   channel=<github|auto|dist-tag|exact>  解析方式，便于日志与回填
#   dist_tag=<解析时命中的 dist-tag>      github / auto / 具体版本时为空
#   published=<true|false>                该版本是否已发布过镜像（GitHub 上有 dsh-v<版本> tag）
#
# published 的用途（幂等）：定时流水线每天都会跑，若目标版本已构建发布过，
# 就不必再烧一次构建机额度、也不必覆盖 latest 标签。
# 只有「定时触发 + github/auto 通道 + published=true」才跳过；手动触发与 push 触发一律构建。
#
# 退出码：0 成功；1 解析失败 / 版本不存在。

set -euo pipefail

PKG="${DSH_PACKAGE:-@deepseek-ai/dsh}"
REGISTRY="${NPM_REGISTRY:-https://registry.npmjs.org}"
UPSTREAM="${DSH_UPSTREAM_REPO:-deepseek-ai/deepseek-harness}"   # 上游仓库，可用环境变量覆盖

input="${1:-auto}"
mode="stdout"
case "${2:-}" in
  "") mode="stdout" ;;
  --github-output) mode="github-output" ;;
  *) echo "用法: $0 <auto|dist-tag|具体版本> [--github-output]" >&2; exit 1 ;;
esac

input="$(printf '%s' "$input" | tr -d '[:space:]')"
[ -z "$input" ] && input="auto"

fetch_pkg_meta() {
  curl -fsSL --max-time 60 "$REGISTRY/$PKG"
}

# 从上游 GitHub Releases 里取「发布时间最新」的一条，解析出版本号。
# 关键点：
#   1) 不能用 /releases/latest —— 上游全是预发布版时该接口返回 404；
#      用 /releases 列表 + published_at 排序，才能覆盖 alpha/beta/rc/正式版。
#   2) 排除 draft；tag_name 形如 dsh-v0.3.0-rc.2，剥离 dsh-v 或 v 前缀。
#   3) GH_TOKEN 可选：提供了就带上，避免 Actions 共享 IP 触发 60 次/小时的匿名限流。
resolve_github_release() {
  local headers=(-H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28')
  if [ -n "${GH_TOKEN:-}" ]; then
    headers+=(-H "Authorization: Bearer $GH_TOKEN")
  fi
  curl -fsSL --max-time 60 "${headers[@]}" \
    "https://api.github.com/repos/$UPSTREAM/releases?per_page=100" \
  | node -e '
    let s = "";
    process.stdin.on("data", d => s += d).on("end", () => {
      let j;
      try { j = JSON.parse(s); } catch (e) { console.error("GitHub API 返回非 JSON: " + s.slice(0, 200)); process.exit(1); }
      if (!Array.isArray(j)) { console.error("GitHub API 错误: " + (j.message || JSON.stringify(j))); process.exit(1); }
      const rels = j.filter(r => !r.draft && r.tag_name);
      if (!rels.length) { console.error("上游仓库没有可用的 Release"); process.exit(1); }
      rels.sort((a, b) => {
        const ta = a.published_at || a.created_at || "";
        const tb = b.published_at || b.created_at || "";
        return tb < ta ? -1 : tb > ta ? 1 : 0;
      });
      const tag = rels[0].tag_name;
      const v = tag.replace(/^dsh-v/, "").replace(/^v/, "");
      if (!/^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$/.test(v)) {
        console.error("无法从 Release tag 解析版本号: " + tag); process.exit(1);
      }
      process.stdout.write(v);
    });
  '
}

# 从 npm packument 里挑出「发布最新」的版本：
#   1) 排除 deprecated 版本；
#   2) 排除 0.0.0-* / 0.0.0 之类的占位版本；
#   3) 按 semver 优先级比较（正式版 > rc > beta > alpha），同 core 时发布时间新的优先。
resolve_latest() {
  fetch_pkg_meta | node -e '
    let s = "";
    process.stdin.on("data", d => s += d).on("end", () => {
      const j = JSON.parse(s);
      const versions = j.versions || {};
      const time = j.time || {};
      const parse = (v) => {
        const m = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$/.exec(v);
        if (!m) return null;
        return { core: [Number(m[1]), Number(m[2]), Number(m[3])], pre: m[4] ? m[4].split(".") : [] };
      };
      // 预发布通道优先级：正式版 > rc > beta > alpha > 其它
      const rank = (pre) => {
        if (!pre.length) return 0;
        const head = pre[0].toLowerCase();
        if (head.startsWith("rc")) return 1;
        if (head.startsWith("beta")) return 2;
        if (head.startsWith("alpha")) return 3;
        return 4;
      };
      const cmp = (a, b) => {
        for (let i = 0; i < 3; i++) {
          if (a.core[i] !== b.core[i]) return a.core[i] - b.core[i];
        }
        if (!a.pre.length && b.pre.length) return 1;
        if (a.pre.length && !b.pre.length) return -1;
        const ra = rank(a.pre), rb = rank(b.pre);
        if (ra !== rb) return rb - ra;
        for (let i = 0; i < Math.max(a.pre.length, b.pre.length); i++) {
          const x = a.pre[i], y = b.pre[i];
          if (x === undefined) return -1;
          if (y === undefined) return 1;
          const nx = /^\d+$/.test(x) ? Number(x) : null;
          const ny = /^\d+$/.test(y) ? Number(y) : null;
          if (nx !== null && ny !== null) { if (nx !== ny) return nx - ny; continue; }
          if (nx !== null) return -1;
          if (ny !== null) return 1;
          if (x !== y) return x < y ? -1 : 1;
        }
        return 0;
      };
      const candidates = Object.keys(versions)
        .filter(v => !versions[v].deprecated)
        .filter(v => parse(v))
        .filter(v => !/^0\.0\.0(-|$)/.test(v));
      if (!candidates.length) { console.error("没有可用版本"); process.exit(1); }
      candidates.sort((a, b) => {
        const c = cmp(parse(a), parse(b));
        if (c !== 0) return c;
        const ta = time[a] || "", tb = time[b] || "";
        if (ta !== tb) return ta < tb ? -1 : 1;
        return a < b ? -1 : 1;
      });
      process.stdout.write(candidates[candidates.length - 1]);
    });
  '
}

resolve_dist_tag() {
  local tag="$1"
  fetch_pkg_meta | node -e '
    let s = "";
    process.stdin.on("data", d => s += d).on("end", () => {
      const j = JSON.parse(s);
      const tag = process.argv[1];
      const v = (j["dist-tags"] || {})[tag];
      if (!v) { console.error("npm 上没有 dist-tag: " + tag); process.exit(1); }
      process.stdout.write(v);
    });
  ' "$tag"
}

version_exists() {
  local v="$1"
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 60 "$REGISTRY/$PKG/$v")"
  [ "$code" = "200" ]
}

# 该版本是否已经作为镜像发布过（GitHub 上有 dsh-v<版本> 的 tag）。
# 用于幂等：定时流水线高频触发时，若目标版本已构建发布过，就不必再烧一次构建。
# 只在 auto 通道下用于「跳过」的判断；手动指定版本时永远强制构建。
already_published() {
  local v="$1"
  local repo="${DSH_IMAGE_REPO:-${GITHUB_REPOSITORY:-}}"
  [ -n "$repo" ] || return 1
  local tag="dsh-v$v"
  # 用 git ls-remote 查远端 tag：不需要 API token，也不需要克隆。
  # pattern 是完整 ref 的精确匹配（已实测：dsh-v0.2.3-alpha.3 不会误命中
  # dsh-v0.2.3-alpha.30 或 dsh-v0.2.3-alpha.3-extra）。
  # 网络失败时命令非 0 退出且输出为空 —— 一律按「未发布」处理（保守方向：
  # 最多重复构建一次，绝不会因为一次网络抖动就漏掉新版本）。
  local out rc=0
  out="$(timeout 60 git ls-remote --tags "https://github.com/$repo.git" "refs/tags/$tag" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "::warning::查询远端 tag $tag 失败（git ls-remote 退出码 $rc），按「未发布」处理，本次会照常构建" >&2
    return 1
  fi
  printf '%s' "$out" | grep -q .
}

channel=""
dist_tag=""
published="false"

case "$input" in
  github|gh|release)
    version="$(resolve_github_release)"
    channel="github"
    ;;
  auto|latest-published|newest)
    version="$(resolve_latest)"
    channel="auto"
    ;;
  *)
    # 具体版本号（含预发布后缀）优先按版本处理
    if printf '%s' "$input" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'; then
      version="$input"
      channel="exact"
    else
      version="$(resolve_dist_tag "$input")"
      channel="dist-tag"
      dist_tag="$input"
    fi
    ;;
esac

if ! version_exists "$version"; then
  echo "::error::DSH 版本不存在：$version（$REGISTRY/$PKG 返回非 200）" >&2
  exit 1
fi

if already_published "$version"; then
  published="true"
fi

case "$channel" in
  github)   echo "上游 GitHub Release（$UPSTREAM 最新）→ $version" ;;
  auto)     echo "auto（npm 上发布最新的版本，含 alpha/beta/rc）→ $version" ;;
  dist-tag) echo "npm dist-tag '$dist_tag' → $version" ;;
  exact)    echo "指定具体版本 → $version" ;;
esac

if [ "$published" = "true" ]; then
  echo "该版本已发布过镜像（dsh-v$version 已存在）"
fi

if [ "$mode" = "github-output" ]; then
  {
    echo "version=$version"
    echo "channel=$channel"
    echo "dist_tag=$dist_tag"
    echo "published=$published"
  } >> "$GITHUB_OUTPUT"
fi

echo "$version"
