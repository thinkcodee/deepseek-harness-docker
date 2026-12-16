# deepseek-harness

[English](README_EN.md) | 中文

Docker 化部署 **DeepSeek Harness（DSH）** + **Node 反向代理**：

1. 容器内安装并启动 DSH（[deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) 的官方 npm 包 `@deepseek-ai/dsh`），默认监听容器内 `127.0.0.1:3079`（源端口）；
2. 启动 Node 代理：`0.0.0.0:3080`（代理端口）→ `127.0.0.1:3079`，提供局域网访问 + WebSocket 转发。

> 为什么要代理而不是直接暴露 DSH：
> - DSH 的 `--host 0.0.0.0` 被官方禁止（安全限制），只能监听回环地址；
> - 局域网 IP 页面属于浏览器非安全上下文，DSH 前端依赖的 `crypto.randomUUID` 不可用，
>   代理通过注入 polyfill 解决（否则实时通道/WS 一直 pending）；
> - 代理同时提供 **HTTP Basic Auth**，可给局域网访问加认证。

## 目录结构

```
deepseek-harness/
├── Dockerfile            # node:24-slim + 安装 DSH + 代理（支持 DEV_TOOLS 构建参数；admin 变体预装最新 DSH）
├── entrypoint.sh         # 先启动 DSH，等待就绪，再启动代理（检测到 admin 变体标记则改走管理服务）
├── proxy/
│   ├── index.js          # 代理（转发 + polyfill 注入 + Origin 对齐 + Basic Auth）
│   └── package.json
├── manager/              # admin 变体专用：页面安装/切换 DSH 版本、配置 npm 源、托管 DSH 进程
│   ├── index.js
│   ├── admin.html
│   └── package.json
└── README.md / README_EN.md
```

## 使用

```bash
# 进入项目目录
cd deepseek-harness

# 构建镜像（默认精简运行镜像，不带开发工具）
docker build -t smanx/deepseek-harness .

# 启动（默认：代理对外端口 3080，数据持久化到命名卷 dsh-data）
docker run -d \
  --name dsh-harness \
  -p 3080:3080 \
  -v dsh-data:/root/.dsh \
  --restart unless-stopped \
  smanx/deepseek-harness

# 查看日志
docker logs -f dsh-harness

# 停止 / 删除（卷中的数据保留）
docker stop dsh-harness
docker rm dsh-harness
```

构建会通过 npm 安装 DSH（约 250MB 依赖），首次构建较慢属正常。
Linux 下 node-pty 没有预编译产物，会从源码编译（Dockerfile 已用多阶段构建装好 python3/make/g++，
编译完成后运行镜像不保留编译工具）。

### 指定镜像内的 DSH 版本

镜像里装哪个 DSH 版本由构建参数 `DSH_VERSION` 决定：

```bash
# 默认：跟随 npm 的 next（构建那一刻的最新 next）
docker build -t smanx/deepseek-harness .

# 指定某个具体版本（可复现）
docker build --build-arg DSH_VERSION=0.2.3-alpha.2 -t smanx/deepseek-harness:0.2.3-alpha.2 .
```

GitHub Actions 流水线会自动解析版本：**定时触发时读取上游
[deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) 仓库的最新 Release**
（按发布时间取最新，剥离 `dsh-v` 前缀得到版本号），上游一发版就会自动构建发布镜像。
手动触发时除默认值 `github` 外，也可选 `auto`（npm 上发布最新的版本）、dist-tag
（`next` / `latest` / `alpha` …）或具体版本号。解析逻辑见 `scripts/resolve-dsh-version.sh`，
细节见 [MAINTENANCE.md](MAINTENANCE.md)。

> **为什么定时触发直接看上游 Release**：你的诉求是「上游发版才构建」。上游 Release tag 形如
> `dsh-v0.3.0-rc.2`，与镜像 tag 一一对应；按 `published_at` 取最新，能覆盖 alpha/beta/rc/正式版。
> 注意不能用 GitHub 的 `/releases/latest` 接口——上游全是预发布版时它会返回 404。
> 解析出的版本号仍会在 npm 上校验真实存在（Dockerfile 构建时需要 `npm install`）。
>
> **定时触发会判重**：若最新 Release 的版本已经发布过镜像（本仓库已有 `dsh-v<版本>` tag），
> 定时流水线会跳过构建直接退出，不重复消耗构建额度。手动触发（Actions → Run workflow）与
> push 触发一律强制构建——要重打同一个版本，走手动触发即可。
>
> **探测频率：每 2 小时一次**（cron `0 */2 * * *`，即每天检查 12 次）。因为有上面的判重，未发新版本时每次定时触发
> 只跑 `resolve` 一个 job（约 20 秒）就退出，成本可以忽略。若想改成严格每天一次，把 cron 改为 `0 1 * * *`（UTC 01:00 = 北京 09:00）。
>
> ⚠️ **定时触发的实际延迟**：GitHub Actions 的 cron 由平台排队执行，**不保证准时**。本仓库实测
> cron `0 1 * * *` 的实际落点比标称时间晚 **6~8.5 小时**（且出现过连续 10 天没触发的记录）。
> 所以「每 2 小时」是标称间隔，官方发版后镜像**通常在数小时到一天内**会被自动构建发布。
> 需要立刻拿到最新版本，走 Actions → Run workflow 手动触发（约 15 分钟出镜像）。
>
> **随时自查**：本地跑 `scripts/check-latest-version.sh` 即可立刻比对「上游 GitHub 最新 Release 版本」与
> 「本仓库已发布的镜像版本」，判据与 CI 的 `github` 通道同源，退出码 0 = 已是最新，10 = 有新版本需要构建，1 = 查询失败。
> 加 `--json` 输出机器可读结果。

## 各 tag 的区别

默认运行镜像为精简版，不保留编译工具，适合生产部署。若需要在容器内开发/调试，
构建时用 `--build-arg DEV_TOOLS=<tag前缀>` 启用开发工具；各前缀安装哪些工具
在项目根目录的 `.build-variants` 文件中定义（每行 `<tag前缀>|<apt 工具列表>|<npm 全局包列表>`，
第二列走 apt-get install，第三列走 npm install -g，可留空），
直接编辑该文件即可动态增删工具，无需改动 Dockerfile。
每个 tag 同时提供对应的**版本号 tag**（版本号与构建时实际安装的 `@deepseek-ai/dsh` 版本一致，当前 `<版本>`）：

| tag（最新） | 版本 tag | 定位 | 包含工具 |
|---|---|---|---|
| `smanx/deepseek-harness:latest` | `smanx/deepseek-harness:<版本>` | 原版精简镜像，适合生产部署 | 无开发工具 |
| `smanx/deepseek-harness:devtools-min-latest` | `smanx/deepseek-harness:devtools-min-<版本>` | 精简工具版，常用调试工具 | git、curl、wget、nano、jq、procps、ca-certificates、unzip；npm 全局包：pnpm；uv |
| `smanx/deepseek-harness:devtools-latest` | `smanx/deepseek-harness:devtools-<版本>` | 完整工具版，可在容器内开发/编译 | 精简版全部 + vim、openssh-client、zip、htop、tmux、tree、openssl、python3、build-essential(make+g++)、bash-completion；npm 全局包：pnpm；uv |
| `smanx/deepseek-harness:test-latest` | `smanx/deepseek-harness:test-<版本>` | 测试 tag：完整工具 + 自动安装 DSH 插件 | 同完整工具版（含 pnpm、uv）；DSH 安装后额外执行 `dsh plugin --profile web add github:smanx/dsh-conversation-indicator#main` |
| `smanx/deepseek-harness:admin-latest` | `smanx/deepseek-harness:admin-<版本>` | 管理版：**预装最新 DSH**，开箱即用，管理台可自选版本安装/切换 | 同完整工具版（含 pnpm、uv）+ 管理服务；保留 python3/build-essential 供运行时编译 node-pty |

```bash
# 精简工具版（DEV_TOOLS=前缀与 .build-variants 第一列一致）
docker build -t smanx/deepseek-harness:devtools-min-<版本> --build-arg DEV_TOOLS=devtools-min .

# 完整工具版
docker build -t smanx/deepseek-harness:devtools-<版本> --build-arg DEV_TOOLS=devtools .
```

> GitHub Actions（`docker-build/.github/workflows/projects.yml`）按各项目目录下的 `.build-variants`
> 清单自动打包并推送全部 tag（Docker Hub 与 GHCR 各一组）。

> 完整工具版含 `python3` + `build-essential`，可在容器内直接编译原生模块（如 node-pty），
> 相当于把多阶段构建里 `dsh-builder` 阶段的编译工具也带进了运行镜像。
> 版本号随 `@deepseek-ai/dsh` 实际版本更新，例如升级到 `0.2.0` 后 tag 应改为
> `devtools-0.2.0` / `devtools-min-0.2.0`。

> 工具版（devtools / devtools-min / test）内置 **pnpm**（npm 全局安装），
> DSH 的 `dsh plugin` 命令依赖 pnpm 管理插件，社区插件市场 [dsh-market](https://github.com/dsh-market/dsh-market)
> （`dsh plugin --profile web add dshmarket`）也需要它；精简版 `latest` 不内置，首次使用插件时
> dsh-market 会检测缺失并提供一键自动安装。
>
> 工具版还内置 **uv**（Python 包管理器，静态二进制，不依赖系统 Python）。
> 不少社区 MCP server 以 `uvx` / `uv run` 方式启动（DSH 的 MCP 客户端配置中常见
> `"command": "uvx"`），缺少 uv 时这类 MCP 无法运行；uv 会在首次使用时按需下载 Python 解释器。

### admin 变体（管理版，预装最新 DSH）

`admin` 变体**随镜像预装最新 DSH（@next）**，容器启动后管理服务自动识别并拉起 DSH，直接访问 `/` 即可进入 DSH 界面；
访问 `/__admin/` 进入管理台，你可以在页面上：

- 查看 npm 包 `@deepseek-ai/dsh` 的可用版本（`latest`/`next` 等 dist-tag + 全部版本列表），
  选择并**安装 / 切换** DSH 版本，安装进度实时显示；
- 手动配置 **npm 源（NPM_CONFIG_REGISTRY）**：输入框会**自动回显默认值**（环境变量
  `NPM_CONFIG_REGISTRY` 或官方源 `https://registry.npmjs.org/`）与**上次配置的值**，
  并显示当前生效值，可一键「使用默认值」或清空恢复默认；
  优先级：**页面配置 > 环境变量 `NPM_CONFIG_REGISTRY` > 默认值**；
- 一键**重启** DSH；安装完成后 DSH 自动启动，页面右下角悬浮「⚙ 管理」按钮可随时回到管理台调整版本。

启动命令（需要两个命名卷：`dsh-data` 保存 DSH 配置/会话、`dsh-install` 保存 DSH 安装文件与配置状态，
容器重建后升级/源配置依然有效）：

```bash
docker run -d \
  --name dsh-harness \
  -p 3080:3080 \
  -v dsh-data:/root/.dsh \
  -v dsh-install:/opt/dsh \
  --restart unless-stopped \
  smanx/deepseek-harness:admin-latest
```

> admin 变体保留了 `python3` + `build-essential`：node-pty 在 Linux 上没有预编译产物，
> 在管理台安装其他版本 DSH 时需要容器内从源码编译原生模块，因此该镜像比精简版略大。
> admin 变体预装最新 DSH，版本号 tag 即为 DSH 版本（如 `admin-0.1.1`）。

## 端口配置

源端口（DSH）和代理端口（对外）都可通过环境变量配置，默认值：

| 环境变量 | 含义 | 默认值 |
|---|---|---|
| `DSH_PORT` | 源端口：DSH 监听（容器内 `127.0.0.1`） | `3079` |
| `PROXY_PORT` | 代理端口：代理对外监听（局域网入口） | `3080` |

> 两者必须不同（同一端口只能被一个进程监听）。

admin 变体另有以下环境变量：

| 环境变量 | 含义 | 默认值 |
|---|---|---|
| `NPM_CONFIG_REGISTRY` | admin 管理页「npm 源」的默认值（页面未配置时使用；优先级低于页面配置） | `https://registry.npmjs.org/` |
| `DSH_INSTALL_DIR` | admin 变体中 DSH 的安装目录（页面安装的 DSH 及状态文件都在这，建议挂载命名卷） | `/opt/dsh` |

例如改为「DSH 内部 3082、代理对外 3080」：

```bash
docker run -d \
  --name dsh-harness \
  -p 3080:3080 \
  -v dsh-data:/root/.dsh \
  -e DSH_PORT=3082 \
  --restart unless-stopped \
  smanx/deepseek-harness
```

## 访问

- 本机：`http://127.0.0.1:3080/`
- 局域网：`http://<服务器局域网IP>:3080/`（如 `http://192.168.1.100:3080/`）
- WebSocket 实时通道由代理自动转发（`/api/events.mux`、`/api/events.host`）

## Basic Auth（可选）

在启动前设置环境变量，两个都设置才启用认证：

```bash
docker run -d \
  --name dsh-harness \
  -p 3080:3080 \
  -v dsh-data:/root/.dsh \
  -e PROXY_USERNAME=yourname \
  -e PROXY_PASSWORD=yourpass \
  --restart unless-stopped \
  smanx/deepseek-harness
```

- 认证对 HTTP 和 WebSocket 都生效；未通过认证返回 `401` + `WWW-Authenticate`，
  浏览器会弹出认证框；
- 不设置（或只设置一个）则完全放行，无需认证；
- 公开静态资源 `/manifest.webmanifest`、`/favicon.svg`、`/favicon.ico` 不参与认证
  （只含应用名/图标等非敏感数据）。浏览器抓取 `<link rel="manifest">` 时不会携带
  Basic Auth 凭据，若强制认证，控制台会持续报 `/manifest.webmanifest` 401。

## 数据持久化

DSH 的会话/配置数据保存在命名卷 `dsh-data`（容器内 `/root/.dsh`）。
`docker stop/start` 与删除容器后卷仍在，数据不丢；彻底清除需先停容器再 `docker volume rm dsh-data`。

## 架构支持

镜像默认发布两个架构：`linux/amd64`（x86_64）与 `linux/arm64`（ARM 64 位，即 ARMv8）。

- **不提供 32 位 ARM（`linux/arm/v7` / ARMv7）**：DSH 要求 Node ≥ 24.9.0，而官方 `node` 镜像（24/26/27）只发布 amd64、arm64v8、ppc64le、s390x，**没有 armv7 变体**，基础镜像在解析阶段就会报 `no match for platform in manifest`，因此无法构建。32 位设备（如 32 位树莓派系统）请先升级到 64 位系统，或换用 arm64 机器。
- **实验架构 `ppc64le`**：手动触发工作流时可选 `linux/amd64,linux/arm64,linux/ppc64le`（未纳入默认发布，部分原生依赖可能编译失败）。
- 手动触发时若填入 `linux/arm/v7`，工作流会在「解析版本与变体」阶段直接拦下并提示上述原因，不会白跑一次构建。

## 说明

- DSH 官方禁止 `--host 0.0.0.0`，因此容器内 DSH 保持默认回环监听，代理负责对外；
- 若 `node:24-slim` 下 DSH 因缺少系统库启动失败，可将 Dockerfile 两个阶段的基础镜像都改为 `node:24` 再构建；
- 代理逻辑与独立版 [dsh-proxy](https://github.com/smanx/dsh-proxy) 一致（polyfill 注入、Origin 对齐、Basic Auth、WS 转发）。
- DSH 前端用 `connection.isLoopback` 决定设置类功能是否可用（设置里的插件配置卡片、设置文件按钮等），
  且只把 `localhost`/`127.x.x.x` 等回环主机名算作 loopback。通过主机名/局域网 IP 访问时这些功能会被隐藏
  （例如「插件配置」页从 3 个卡片变成空列表）。代理在转发 JS 时把
  `isLoopbackHostname(pageLocation.hostname)` 判定改写为恒真，使局域网访问也能正常使用设置功能。
