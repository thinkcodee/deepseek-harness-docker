# 上游同步与 DSH 版本维护

本文件记录**打包进镜像的 DSH 版本**与**与上游的同步状态**，并给出落后时的处理步骤。
每日自动化会运行 `scripts/sync-upstream.sh` 检查这两件事。

## 当前状态

| 项目 | 值 |
| --- | --- |
| 上游仓库 | https://github.com/smanx/deepseek-harness-docker （`main`） |
| 本仓库 | https://github.com/thinkcodee/deepseek-harness-docker （fork） |
| 同步状态 | 与上游一致：**behind 0**（上游 HEAD `9e87934`）；ahead 均为本仓库自有提交（Docker Hub 流水线改造、CI 版本回填），不参与上游比对 |
| 上游最后提交 | 2026-09-09 |
| 已核对版本 | 0.4.0-alpha.1（2026-12-25 CI 构建） |
| npm 标签 | `next` = 0.3.0-rc.5，`latest` = 0.3.0-rc.4，`auto`（发布最新） = 0.4.0-alpha.1 |
| 官方最新 Release | `dsh-v0.3.0-rc.2`（deepseek-harness 仓库，2026-12-14 发布）—— 已构建为镜像 ✅ |

> **定时触发直接读上游 GitHub Release**：CI 定时触发走 `github` 通道，按 `published_at` 取
> deepseek-ai/deepseek-harness 的最新 Release，剥离 `dsh-v` 前缀得到版本号。这样严格以「上游发版」
> 为准。不能用 `/releases/latest` 接口（上游全是预发布版时返回 404）。解析后仍在 npm 校验版本存在。
> `auto` 通道（按 npm 发布时间取最新）保留作手动触发的备用选项。
>
> **幂等**：定时触发时若最新 Release 的版本已经发布过镜像（本仓库已有 `dsh-v<版本>` tag），
> 流水线会跳过构建并原样退出，不重复烧构建机额度。手动触发与 push 触发一律强制构建，
> 需要重打同一版本请走手动触发（Actions → Build & Push → Run workflow）。
>
> **探测频率**：定时任务每 2 小时跑一次（cron `0 */2 * * *`，每天 12 次）。因为有上面的幂等判重，
> 未发新版本时每次只跑 `resolve` 一个 job（约 20 秒）就退出。如需严格每天一次，改 cron 为 `0 1 * * *`。
>
> ⚠️ **定时触发会延迟**：GitHub Actions 的 cron 由平台排队执行，不保证准时。本仓库实测
> cron `0 1 * * *` 的实际落点比标称时间晚 6~8.5 小时，也出现过连续 10 天没触发的记录。
> 因此「每 2 小时」是标称间隔，官方发版后镜像通常在数小时到一天内被自动构建发布。
> 要立刻拿到最新版本，走 Actions → Build & Push → Run workflow 手动触发（约 15 分钟出镜像）。
>
> **随时自查**：`scripts/check-latest-version.sh` 比对「上游 GitHub 最新 Release 版本」与「本仓库已发布的镜像版本」，
> 退出码 0 = 已是最新，10 = 有新版本需要构建，1 = 查询失败；`--json` 输出机器可读结果。
> 判据与 CI 的 `github` 通道同源（都走 `scripts/resolve-dsh-version.sh`），结论不会打架。

## 为什么会「打包版本落后」

`Dockerfile` 以往固定写 `@deepseek-ai/dsh@next`：**镜像里的 DSH 版本由构建那一刻的 npm `next` 决定**，
仓库本身不记录版本。因此只要不在官方发版后重新构建，已有镜像里的 DSH 就一定落后于官方最新，
而仓库里也看不出它落后——这是「版本无锚点」造成的，不是代码本身陈旧。

现在 `Dockerfile` 增加了 `ARG DSH_VERSION`：

- 不传参 → 默认 `next`，行为与原来完全一致（构建即取当时最新）；
- 传参 → 精确锁定，构建可复现。

## 升级到官方新版本

```bash
# 1) 先查官方最新发布版本（也可跑 scripts/sync-upstream.sh 自动报告）
scripts/resolve-dsh-version.sh auto
# 或直接看各 dist-tag：
curl -sS https://registry.npmjs.org/@deepseek-ai/dsh | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s)["dist-tags"]))'

# 2) 重建镜像并锁定版本（例：0.2.3-alpha.2）
docker build \
  --build-arg DSH_VERSION=0.2.3-alpha.2 \
  -t <你的仓库>/deepseek-harness:0.2.3-alpha.2 \
  -t <你的仓库>/deepseek-harness:latest \
  .

# admin 变体（预装进 /opt/dsh，tag 位数即 DSH 版本）
docker build --build-arg DEV_TOOLS=admin --build-arg DSH_VERSION=0.2.3-alpha.2 \
  -t <你的仓库>/deepseek-harness:admin-0.2.3-alpha.2 .

# 3) 推送
docker push <你的仓库>/deepseek-harness:0.2.3-alpha.2
docker push <你的仓库>/deepseek-harness:latest

# 4) 回填本文件的「已核对版本」与核对日期
```

## 与上游保持同步

```bash
cd /root/CodeSpace/deepseek-harness-docker
git fetch upstream main
git log --oneline HEAD..upstream/main     # 看上游新增了什么
git merge --ff-only upstream/main         # 无分叉时快进；有分叉则人工处理
git push origin main                      # 推到自己的 fork
```

上游仓库是自动化同步的（提交信息形如 `Sync deepseek-harness (<sha>)`），
它跟随官方 `deepseek-harness` 仓库演进，所以「上游有新提交」通常意味着 DSH 有兼容性变化，
合并后应重点回归 `proxy/upstream-token.js`（launch token 换取会话 cookie 的链路）与 `manager/`。

## CI：GitHub Actions 自动构建并推送 Docker Hub

工作流：`.github/workflows/build-push-dockerhub.yml`

触发方式：
- **定时**：每天 01:00 UTC（= 09:00 Asia/Shanghai），自动跟随官方最新发布版本重打全部变体；
- **手动**：Actions → Build & Push (Docker Hub) → Run workflow，可指定版本来源（见下表）与架构；
- **改动触发**：`Dockerfile` / `.build-variants` / `entrypoint.sh` / `proxy/**` / `manager/**` / `scripts/resolve-dsh-version.sh` / 工作流本身变更后推送 main。

做法：先把 `dsh_version` 输入解析成**具体版本号**（见下表），并校验该版本在 npm 上真实存在，
再以 `--build-arg DSH_VERSION=<版本>` 构建，所以每个镜像的 DSH 版本可复现、可追溯，不再是「构建那一刻的 next」。

### 版本来源（`dsh_version` 输入）

| 输入 | 解析结果 | 说明 |
| --- | --- | --- |
| `github`（默认） | 上游 GitHub 仓库**最新 Release**的版本号 | 定时触发默认；按 `published_at` 取最新，剥离 `dsh-v` 前缀，覆盖 alpha/beta/rc/正式版 |
| `auto` | npm 上**发布最新**的版本 | 含 alpha / beta / rc 等所有预发布通道；按 semver 优先级 + 发布时间挑选（手动备用） |
| `next` / `latest` / `alpha` / `beta` … | 该 npm dist-tag 指向的版本 | 跟随官方推荐位；可能落后于「发布最新」 |
| `0.2.3-alpha.2` | 该具体版本 | 完全锁定，可复现 |

解析逻辑统一收敛在 `scripts/resolve-dsh-version.sh`，可单独运行：

```bash
scripts/resolve-dsh-version.sh github      # → 上游最新 Release 的版本号
scripts/resolve-dsh-version.sh auto        # → npm 发布最新的版本号
scripts/resolve-dsh-version.sh next        # → next 标签指向的版本号
scripts/resolve-dsh-version.sh 0.2.3-alpha.2
```

**为什么定时触发用 `github` 而不是 `auto`**：用户诉求是「上游 GitHub 仓库发版才构建镜像」，
直接读 Release 最贴合该定义。上游 tag 形如 `dsh-v0.3.0-rc.2`，与本仓库镜像 tag 一一对应；
按 `published_at` 排序能覆盖所有预发布通道。注意 `/releases/latest` 接口在上游全为预发布版时返回 404，
因此改用 `/releases` 列表。`auto` 保留作手动备用：dist-tag 是官方推荐位会移动，
当只给 `alpha` 打 tag 时 `next`/`latest` 会落后，`auto` 按发布时间取最新可避免漏版。

一次运行产出 5 个镜像变体（基础 + `.build-variants` 里每个前缀）：`none`、`test`、`admin`、`devtools`、`devtools-min`。
tag 规则（`<img>` = `DOCKERHUB_IMAGE`，默认 `<GitHub 仓库 owner>/deepseek-harness`）：

| 变体 | tags |
| --- | --- |
| 基础（`none`） | `<img>:<版本>`、`<img>:latest`、`<img>:sha-<短sha>` |
| 其余 | `<img>:<变体>-<版本>`、`<img>:<变体>-latest`、`<img>:<变体>-sha-<短sha>` |

构建后会回拉基础镜像，用 `cat /tmp/app_version.env` 校验镜像内版本与目标版本一致，不一致则失败。
定时/手动运行成功后会自动回填本文件「已核对版本」「npm 标签」两行并提交（`[skip ci]`）。

### 首次启用需在仓库设置里配置

`Settings → Secrets and variables → Actions`：

| 类型 | 名称 | 说明 |
| --- | --- | --- |
| Variable | `DOCKERHUB_IMAGE` | 选填，默认 `<仓库 owner>/deepseek-harness`；要换命名空间/名字就填，如 `thinkcodee/deepseek-harness` |
| Secret | `DOCKERHUB_USERNAME` | **必填**，Docker Hub 用户名 |
| Secret | `DOCKERHUB_TOKEN` | **必填**，访问令牌（Docker Hub → Account settings → Personal access tokens，权限 **Read & Write**）；不要用账号密码 |

Docker Hub 侧无需预先建仓库：首次推送会自动创建（前提是该账号/组织有可用的私有仓库配额；
如果想让镜像是私有的，请在 Docker Hub 上把该仓库设为 Private）。
Docker Hub 匿名拉取有速率限制，私有仓库需 `docker login` 后拉取。
