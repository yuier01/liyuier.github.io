# 博客构建与部署

## 当前流程

`git push origin master` 之后由 GitHub Actions 完成整个发布链路，部署机不再安装依赖、不再运行 Node/Vite 构建：

1. GitHub Actions 使用 Node 22、pnpm 10.5.2 和 `--frozen-lockfile` 构建 Valaxy 站点。
2. 构建目录被打包成 `blog-<run_id>-<run_attempt>.tar.gz`，归档内包含 `site/` 和记录提交、运行编号的 `deploy.json`。
3. 同一份构建包上传到 Actions Artifact（保留 14 天）和滚动 GitHub Release `blog-deploy`（保留最近 5 次构建）。Actions 运行页可以看构建日志、步骤摘要和产物；Release 提供部署机匿名拉取的稳定地址。
4. 构建作业成功后，`deploy` 作业用仓库 Secret `BLOG_DEPLOY_WEBHOOK_SECRET` 对 JSON 请求体做 HMAC-SHA256 签名，然后调用 `https://webhook.yuier.com/hooks/deploy-blog`。
5. 部署机校验签名后运行发布脚本：下载固定 Release 产物、核对 SHA-256、检查归档与元数据、暂存解包、同步到 `/srv/blog/nginx/html`，最后回读 `http://127.0.0.1:11451/` 校验。
6. GitHub Pages 镜像仍由同一构建作业单独构建后更新 `gh-pages` 分支，地址是 `https://yuier01.github.io/liyuier.github.io/`。因为仓库改名后成为项目站点，Pages 构建会设置 `GITHUB_PAGES=true`，使用 `/liyuier.github.io/` 作为资源 base；生产构建和部署产物不使用这个前缀。

如果构建失败，不会发送部署通知；如果签名错误、产物下载或校验失败，webhook 会返回非 2xx，Actions 的 `deploy` 作业失败并保留部署机返回的日志。

## GitHub 仓库配置

在仓库 **Settings → Secrets and variables → Actions → New repository secret** 新建：

| 名称 | 值 |
| --- | --- |
| `BLOG_DEPLOY_WEBHOOK_SECRET` | 部署机 `/srv/webhook/hooks.json` 中 `deploy-blog.trigger-rule.match.secret` 的值 |

仓库不能使用旧 ID `liyuier`；工作流、Release 地址和部署机白名单都使用 `yuier01/liyuier.github.io`。如果丢失或轮换 Secret，同时更新部署机 `hooks.json` 和 GitHub 仓库 Secret，再重试失败的 `deploy` 作业即可；不需要改代码。

## 部署机布局

| 路径 | 用途 |
| --- | --- |
| `/srv/blog/deployer/deploy-blog.sh` | 校验并发布构建产物的脚本（仅保存在部署机，不在 Git 仓库中） |
| `/srv/blog/deployer/logs/deploy.log` | 每次部署的持久化日志 |
| `/srv/blog/deployer/state/current.json` | 当前线上版本、运行编号、产物校验和与部署时间 |
| `/srv/blog/deployer/deploy.lock` | 防止并发发布的文件锁 |
| `/srv/blog/nginx/html` | `blog` 容器挂载的静态站点根目录 |
| `/srv/webhook/hooks.json` | 签名 webhook 配置（含共享密钥，权限 `600 root:root`） |
| `/srv/webhook/deploy-blog.secret` | 供管理员配置 GitHub 仓库 Secret 的本地副本（`600 root:root`） |
| `/srv/webhook/start_webhook.sh` | 启动/重启由 systemd 托管的 `webhook.service` |

统一 gateway 的配置加载链是 `/etc/nginx/nginx.conf → /srv/nginx/conf.d/*.conf`，其中 `/srv/nginx/conf.d/webhook.yuier.com.conf` 把 `webhook.yuier.com` 的 HTTPS 请求反代到 `http://localhost:9000`。证书位于 `/srv/nginx/ssl/webhook/`。更换证书后必须 `nginx -t && systemctl reload nginx`，否则仍会使用旧证书。

部署脚本是部署机本地运维文件，**不从 Git 仓库发布或更新**。仓库里不再保留 Shell 脚本，因此 GitHub 的 Languages 统计不会再把它算作主要语言。修改脚本时直接在部署机编辑 `/srv/blog/deployer/deploy-blog.sh`，先执行 `bash -n /srv/blog/deployer/deploy-blog.sh`，再重试一次部署工作流验证；建议先在同目录备份旧版本。

`/hooks/deploy-blog` 在 gateway 中使用独立的反向代理 `location`，读写超时为 450 秒；nginx 默认的 60 秒会在跨网下载较慢时返回 504（即使后端脚本仍在继续），因此不要删除这段超时配置。

部署机直连 GitHub Release 很慢，因此脚本会按顺序尝试公共加速镜像 `v4.gh-proxy.org`、`ghfast.top`、`ghproxy.vip`、`gh-proxy.com`。某个镜像下载失败、超时或返回的内容 SHA-256 不符时会自动换下一个，全部不可用时回退到 GitHub 直连的分片并行下载，最后再退回可断点续传的 `curl`。无论产物来自哪个入口，都必须通过通知中签名保护的 SHA-256 校验、归档结构检查和元数据校验。

公共镜像属于第三方服务，没有可用性保证，也只应用于公开的 Release 构建包（不会发送共享密钥、仓库凭据或通知正文；下载地址本来就是公开 Release URL）。如果要求完全不经过第三方，可删除部署机上脚本顶部的 `MIRROR_PREFIXES` 条目；如果希望长期稳定，建议在腾讯云 COS 建一个同地域的公共读存储桶，由 Actions 上传构建包、部署机从 COS 内网下载，这需要额外配置腾讯云凭据和存储桶。

## 发布脚本的安全与一致性

- 只允许 `yuier01/liyuier.github.io` 的 `blog-deploy` Release，且 URL 必须与 `run_id`、`run_attempt` 对应的固定文件名完全一致，防止任意 URL 下载。
- 使用 HTTPS 下载，核对通知中的 SHA-256、归档内 `deploy.json` 的仓库/提交/分支/运行编号。归档只允许普通文件和目录，入口只允许 `deploy.json` 和 `site/`，有大小上限。
- 在 `/srv/blog/deployer/.work.*` 暂存，完全校验通过后才同步到服务目录；同步或回读失败会尝试恢复上一份文件，失败不会记录为当前版本。
- `flock` 保证同一时间只有一个部署；`run_id` 小于当前版本的旧通知会直接忽略，已部署的同一运行重复通知是幂等成功。需要回滚到旧提交时，重新运行该提交的 GitHub Actions 工作流（会生成更大的新 `run_id`），不要手动重放旧 webhook。

## 验证与排障

```bash
# GitHub Actions 是否运行：Actions → Build and Deploy Blog
# 部署日志
tail -n 80 /srv/blog/deployer/logs/deploy.log
# 当前线上版本
cat /srv/blog/deployer/state/current.json
# webhook 进程与端口
systemctl status webhook.service --no-pager
journalctl -u webhook.service -n 80 --no-pager
ss -lntp | grep ':9000 '
# nginx gateway 与容器
nginx -t && systemctl is-active nginx
docker ps --filter name=blog
curl -fsS http://127.0.0.1:11451/ | sha256sum
sha256sum /srv/blog/nginx/html/index.html
curl -fsS -o /dev/null -w '%{http_code}\n' https://yuier.com/
# 证书有效期和域名
echo | openssl s_client -servername webhook.yuier.com -connect 127.0.0.1:443 2>/dev/null \
  | openssl x509 -noout -subject -dates
```

常见情况：

- **deploy 作业报缺少 Secret**：按上表在 GitHub 仓库添加 `BLOG_DEPLOY_WEBHOOK_SECRET` 后重跑该作业。
- **webhook 返回 500 且响应中有 `Error occurred while evaluating hook rules`**：多为签名错误，例如两端 Secret 不一致。adnanh/webhook 2.8.0 会把 HMAC 校验失败视为规则求值错误，所以返回 500 而不是 403；错误签名不会执行部署脚本。核对 `hooks.json` 与仓库 Secret，并查看 `journalctl -u webhook.service` 的验签记录。
- **webhook 返回 500 且响应中有部署脚本日志**：执行脚本失败或正在部署。查看 `deploy.log` 和 `journalctl -u webhook.service`；脚本非零退出会把日志包含在响应中。
- **部署作业约 60 秒时报 504，但脚本稍后完成**：gateway 的 `location = /hooks/deploy-blog` 缺少长超时，或只改了旧 `location /`。恢复 `proxy_read_timeout 450s; proxy_send_timeout 450s;` 后执行 `nginx -t && systemctl reload nginx`。
- **webhook HTTPS 证书错误**：确认 `/srv/nginx/ssl/webhook/` 的证书未过期且和私钥匹配，然后 `nginx -t && systemctl reload nginx`。私钥权限应为 `600 root:root`。
- **线上首页与 `current.json` 不一致**：检查 `curl http://127.0.0.1:11451/` 与 `/srv/blog/nginx/html/index.html`。`blog` 容器需保持运行并使 `/srv/blog/nginx/html` 挂载在 `/usr/share/nginx/html`。
- **旧 Git 推送钩子**：部署机 `/home/git/repos/liyuier.github.io.git/hooks/post-receive` 已停用并保留备份。不要重新启用它；旧方案会在部署机安装依赖并构建，且不经过 GitHub Actions。

## 手工验收（可选）

在本地把 `BLOG_DEPLOY_WEBHOOK_SECRET` 设置为 `hooks.json` 中的密钥，把下面的值替换为一次成功构建的产物信息（也可从 Actions 摘要或 Release 的 `blog-<run_id>-<run_attempt>.tar.gz.sha256` 获取），然后执行：

```bash
payload='{"repository":"yuier01/liyuier.github.io","source_sha":"<40位提交SHA>","run_id":"<run_id>","run_attempt":"<run_attempt>","artifact_name":"blog-<run_id>-<run_attempt>.tar.gz","artifact_url":"https://github.com/yuier01/liyuier.github.io/releases/download/blog-deploy/blog-<run_id>-<run_attempt>.tar.gz","artifact_sha256":"<64位SHA256>"}'
signature=$(printf '%s' "$payload" | openssl dgst -sha256 -hmac "$BLOG_DEPLOY_WEBHOOK_SECRET" | awk '{print $NF}')
curl --fail-with-body --max-time 420 -X POST https://webhook.yuier.com/hooks/deploy-blog \
  -H 'Content-Type: application/json' \
  -H "X-Hub-Signature-256: sha256=$signature" \
  --data-binary "$payload"
```

这只应用于排障或重试一次已经成功构建的产物；正常发布直接推送 `master`。
