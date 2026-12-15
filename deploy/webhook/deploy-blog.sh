#!/usr/bin/env bash
#
# 部署机上的博客发布脚本，由 adnanh/webhook 的 deploy-blog hook 调用。
#
# 用法：
#   deploy-blog.sh <repository> <source_sha> <run_id> <run_attempt> <artifact_url> <artifact_sha256>
#
# 安全边界：
#   - 只接受 yuier01/liyuier.github.io 的固定 Release 资产地址；
#   - 校验证书保护的 GitHub HTTPS 下载内容、SHA-256、归档结构与构建元数据；
#   - 用 flock 避免并发写入，拒绝比当前版本更旧的 Webhook 重放；
#   - 下载和校验都在服务目录之外完成，失败时不会污染线上内容。

set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

readonly EXPECTED_REPOSITORY="yuier01/liyuier.github.io"
readonly RELEASE_TAG="blog-deploy"
readonly BASE_DIR="/srv/blog/deployer"
readonly DEPLOY_DIR="/srv/blog/nginx/html"
readonly LOG_DIR="$BASE_DIR/logs"
readonly LOG_FILE="$LOG_DIR/deploy.log"
readonly STATE_DIR="$BASE_DIR/state"
readonly STATE_FILE="$STATE_DIR/current.json"
readonly LOCK_FILE="$BASE_DIR/deploy.lock"
readonly MAX_ARCHIVE_BYTES=$((512 * 1024 * 1024))
readonly MIRROR_TIMEOUT_SECONDS=30

# 公共 GitHub 加速入口仅搬运公开的 Release 构建包；任何返回内容都必须通过
# 下面同一份 SHA-256 校验，镜像无法伪造或篡改最终上线的文件。
# 顺序按 2026-12-16 从部署机实测的速度排列，全部失败时回退到 GitHub 直连。
readonly MIRROR_PREFIXES=(
  "https://v4.gh-proxy.org/"
  "https://ghfast.top/"
  "https://ghproxy.vip/"
  "https://gh-proxy.com/"
)

if [[ $# -ne 6 ]]; then
  echo "usage: $0 <repository> <source_sha> <run_id> <run_attempt> <artifact_url> <artifact_sha256>" >&2
  exit 64
fi

readonly REPOSITORY="$1"
readonly SOURCE_SHA="$2"
readonly RUN_ID="$3"
readonly RUN_ATTEMPT="$4"
readonly ARTIFACT_URL="$5"
readonly ARTIFACT_SHA256="$6"

mkdir -p "$LOG_DIR" "$STATE_DIR"

log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

# 同一个文件描述符上的非阻塞锁：已有部署流程时直接报错，避免乱序覆盖。
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  log "refused: another deployment is still running" | tee -a "$LOG_FILE" >&2
  exit 75
fi

# 同时写入持久化日志并返回给 webhook 调用方。
exec > >(tee -a "$LOG_FILE") 2>&1

work_dir=""
on_exit() {
  local status=$?
  if [[ -n "$work_dir" ]]; then
    rm -rf "$work_dir" || true
  fi
  if (( status != 0 )); then
    log "FAILED exit=$status run_id=$RUN_ID attempt=$RUN_ATTEMPT source_sha=$SOURCE_SHA"
  fi
  exit "$status"
}
trap on_exit EXIT

log "start run_id=$RUN_ID attempt=$RUN_ATTEMPT source_sha=$SOURCE_SHA"

artifact_name="blog-${RUN_ID}-${RUN_ATTEMPT}.tar.gz"
expected_url="https://github.com/${EXPECTED_REPOSITORY}/releases/download/${RELEASE_TAG}/${artifact_name}"

if [[ "$REPOSITORY" != "$EXPECTED_REPOSITORY" ]]; then
  log "invalid repository: $REPOSITORY"
  exit 65
fi
[[ "$SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]] || { log "invalid source SHA"; exit 65; }
[[ "$RUN_ID" =~ ^[1-9][0-9]{0,17}$ ]] || { log "invalid run id"; exit 65; }
[[ "$RUN_ATTEMPT" =~ ^[0-9]{1,6}$ ]] || { log "invalid run attempt"; exit 65; }
[[ "$ARTIFACT_SHA256" =~ ^[0-9a-f]{64}$ ]] || { log "invalid artifact SHA-256"; exit 65; }
if [[ "$ARTIFACT_URL" != "$expected_url" ]]; then
  log "artifact URL is outside the allow-listed repository release"
  exit 65
fi

current_run_id=0
if [[ -f "$STATE_FILE" ]]; then
  current_run_id="$(jq -r '.run_id // "0"' "$STATE_FILE")"
  if ! [[ "$current_run_id" =~ ^[1-9][0-9]{0,17}$ ]]; then
    log "invalid current deployment state: $STATE_FILE"
    exit 66
  fi
  if jq -e \
    --arg source_sha "$SOURCE_SHA" \
    --arg artifact_sha256 "$ARTIFACT_SHA256" \
    --arg run_id "$RUN_ID" \
    --arg run_attempt "$RUN_ATTEMPT" \
    '.source_sha == $source_sha and .artifact_sha256 == $artifact_sha256
      and .run_id == $run_id and .run_attempt == $run_attempt' \
    "$STATE_FILE" >/dev/null; then
    log "already current; deployment is idempotent"
    exit 0
  fi
fi

# 旧通知重放不能把生产回退。需要回滚旧提交时，重新运行对应提交的工作流即可，
# 新运行会得到更大的 run_id，并重新发布属于该次运行的产物。
if (( RUN_ID < current_run_id )); then
  log "stale notification ignored: run_id=$RUN_ID current_run_id=$current_run_id"
  exit 0
fi

work_dir="$(mktemp -d "$BASE_DIR/.work.XXXXXX")"
chmod 700 "$work_dir"
archive="$work_dir/$artifact_name"
stage="$work_dir/stage"
mkdir -p "$stage"

download_via_mirrors() {
  local prefix host mirror_url actual
  for prefix in "${MIRROR_PREFIXES[@]}"; do
    host="${prefix#https://}"
    host="${host%/}"
    mirror_url="${prefix}${ARTIFACT_URL}"
    rm -f "$archive" "$archive.part"
    log "trying mirror=$host"
    if curl --proto '=https' --proto-redir '=https' \
      --fail --location --silent --show-error \
      --max-filesize "$MAX_ARCHIVE_BYTES" \
      --connect-timeout 5 --max-time "$MIRROR_TIMEOUT_SECONDS" \
      --output "$archive" "$mirror_url"; then
      actual="$(sha256sum "$archive" | awk '{print $1}')"
      if [[ "$actual" == "$ARTIFACT_SHA256" ]]; then
        log "mirror=$host checksum verified"
        return 0
      fi
      log "mirror=$host checksum mismatch; discarding response"
    else
      log "mirror=$host download failed"
    fi
  done
  return 1
}

log "downloading $artifact_name"
if ! download_via_mirrors; then
  log "all mirrors unavailable; falling back to GitHub direct ranged download"
  rm -f "$archive" "$archive.part"

  # GitHub 的 release-assets 到这台机器是单连接限速的；分片并行下载可把
  # 3 MB 左右的产物从约 4 分钟降到约 30 秒，最终仍由 SHA-256 整体校验。
  if ! python3 - "$ARTIFACT_URL" "$archive" "$MAX_ARCHIVE_BYTES" <<'PY'
import concurrent.futures
import os
import sys
import time
import urllib.request

url, dest, max_size = sys.argv[1], sys.argv[2], int(sys.argv[3])
chunk_size = 128 * 1024
workers = 12
part = dest + ".part"


def open_range(start, end):
    request = urllib.request.Request(
        url,
        headers={
            "User-Agent": "yuier-blog-deployer/1.0",
            "Range": f"bytes={start}-{end}",
        },
    )
    return urllib.request.urlopen(request, timeout=30)


total = None
last_error = None
for attempt in range(5):
    try:
        with open_range(0, 0) as response:
            if response.status != 206:
                raise RuntimeError(f"expected HTTP 206, got {response.status}")
            content_range = response.headers.get("Content-Range", "")
            total = int(content_range.rsplit("/", 1)[1])
        if total <= 0 or total > max_size:
            raise RuntimeError(f"invalid artifact size: {total}")
        break
    except Exception as exc:  # 网络抖动时重试；大小和最终摘要仍由后续步骤把关
        last_error = exc
        time.sleep(min(2 * (attempt + 1), 10))
else:
    raise SystemExit(f"cannot determine artifact size: {last_error}")

print(
    f"artifact_bytes={total} chunks={(total + chunk_size - 1) // chunk_size} "
    f"workers={workers}",
    flush=True,
)
with open(part, "wb") as handle:
    handle.truncate(total)


def fetch(start, end):
    pos = start
    failures = 0
    with open(part, "r+b", buffering=0) as out:
        while pos <= end:
            try:
                with open_range(pos, end) as response:
                    if response.status != 206:
                        raise RuntimeError(f"expected HTTP 206, got {response.status}")
                    content_range = response.headers.get("Content-Range", "")
                    if not content_range.startswith(f"bytes {pos}-{end}/"):
                        raise RuntimeError(f"unexpected Content-Range: {content_range}")
                    while pos <= end:
                        data = response.read(min(65536, end - pos + 1))
                        if not data:
                            raise RuntimeError("unexpected EOF")
                        out.seek(pos)
                        out.write(data)
                        pos += len(data)
                failures = 0
            except Exception as exc:
                failures += 1
                if failures > 8:
                    raise RuntimeError(f"range {start}-{end} failed: {exc}")
                time.sleep(min(failures, 5))
    return start, end


ranges = [
    (start, min(start + chunk_size - 1, total - 1))
    for start in range(0, total, chunk_size)
]
started = time.monotonic()
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
    futures = [pool.submit(fetch, start, end) for start, end in ranges]
    done = 0
    for future in concurrent.futures.as_completed(futures):
        future.result()
        done += 1
        if done == len(ranges) or done % 5 == 0:
            print(
                f"downloaded_chunks={done}/{len(ranges)} "
                f"elapsed={time.monotonic() - started:.1f}s",
                flush=True,
            )
os.replace(part, dest)
print(f"parallel_download_seconds={time.monotonic() - started:.1f}", flush=True)
PY
  then
    log "parallel download failed; retrying direct GitHub with curl"
    rm -f "$archive.part"
    if ! curl --proto '=https' --proto-redir '=https' \
      --fail --location --silent --show-error \
      --max-filesize "$MAX_ARCHIVE_BYTES" \
      --retry 5 --retry-delay 3 --continue-at - \
      --connect-timeout 15 --max-time 300 \
      --output "$archive" "$ARTIFACT_URL"; then
      log "artifact download failed"
      exit 67
    fi
  fi
fi

actual_sha256="$(sha256sum "$archive" | awk '{print $1}')"
if [[ "$actual_sha256" != "$ARTIFACT_SHA256" ]]; then
  log "artifact SHA-256 mismatch: expected=$ARTIFACT_SHA256 actual=$actual_sha256"
  exit 68
fi
log "artifact checksum verified"

# 仅接受普通文件和目录，只允许 deploy.json 与 site/ 两个顶层条目。
python3 - "$archive" "$stage" "$MAX_ARCHIVE_BYTES" <<'PY'
import pathlib
import sys
import tarfile

archive, stage, max_size = sys.argv[1], sys.argv[2], int(sys.argv[3])
seen = set()
total = 0

with tarfile.open(archive, "r:gz") as bundle:
    members = bundle.getmembers()
    for member in members:
        name = member.name.rstrip("/")
        path = pathlib.PurePosixPath(name)
        if not name or path.is_absolute() or ".." in path.parts:
            raise SystemExit(f"unsafe archive path: {member.name!r}")
        if not (member.isfile() or member.isdir()):
            raise SystemExit(f"non-regular archive entry: {member.name!r}")
        if not path.parts or path.parts[0] not in {"deploy.json", "site"}:
            raise SystemExit(f"unexpected top-level archive entry: {member.name!r}")
        if path.parts[0] == "deploy.json" and (len(path.parts) != 1 or not member.isfile()):
            raise SystemExit("deploy.json must be a regular file at archive root")
        if name in seen:
            raise SystemExit(f"duplicate archive entry: {member.name!r}")
        seen.add(name)
        total += member.size
        if total > max_size:
            raise SystemExit("archive expands beyond the allowed size")
    bundle.extractall(stage, filter="data")
PY

if [[ ! -s "$stage/site/index.html" || ! -s "$stage/site/404.html" ]]; then
  log "artifact is missing index.html or 404.html"
  exit 69
fi

if ! jq -e \
  --arg repository "$REPOSITORY" \
  --arg source_sha "$SOURCE_SHA" \
  --arg run_id "$RUN_ID" \
  --arg run_attempt "$RUN_ATTEMPT" \
  '.repository == $repository and .source_sha == $source_sha
    and .run_id == $run_id and .run_attempt == $run_attempt
    and .ref == "refs/heads/master"' \
  "$stage/deploy.json" >/dev/null; then
  log "artifact metadata does not match this deployment notification"
  exit 70
fi
if find "$stage/site" -type l -print -quit | grep -q .; then
  log "artifact contains a symbolic link"
  exit 70
fi

if [[ "$(docker inspect --format '{{.State.Running}}' blog 2>/dev/null || true)" != "true" ]]; then
  log "blog nginx container is not running"
  exit 71
fi

# 保留上一份线上文件，供后续回读失败时回滚。
mkdir -p "$work_dir/previous"
cp -a "$DEPLOY_DIR/." "$work_dir/previous/"

log "syncing verified site to $DEPLOY_DIR"
if ! rsync --archive --delete --delay-updates \
  --chmod=D755,F644 "$stage/site/" "$DEPLOY_DIR/"; then
  log "rsync failed; restoring previous site"
  rsync --archive --delete "$work_dir/previous/" "$DEPLOY_DIR/" || log "ROLLBACK FAILED"
  exit 72
fi
chmod 755 "$DEPLOY_DIR"

# 回读容器内 nginx 实际提供的首页，确认 bind mount 已看到完整新版本。
expected_index_sha="$(sha256sum "$stage/site/index.html" | awk '{print $1}')"
served_index_sha="$(curl --fail --silent --show-error --max-time 15 http://127.0.0.1:11451/ | sha256sum | awk '{print $1}')" || served_index_sha=""
if [[ "$served_index_sha" != "$expected_index_sha" ]]; then
  log "served index checksum mismatch; restoring previous site"
  if rsync --archive --delete "$work_dir/previous/" "$DEPLOY_DIR/"; then
    log "previous site restored"
  else
    log "ROLLBACK FAILED"
  fi
  exit 73
fi
log "nginx serves the new index.html (sha256=$expected_index_sha)"

tmp_state="$STATE_DIR/.current.json.$$"
jq -n \
  --arg repository "$REPOSITORY" \
  --arg source_sha "$SOURCE_SHA" \
  --arg run_id "$RUN_ID" \
  --arg run_attempt "$RUN_ATTEMPT" \
  --arg artifact_name "$artifact_name" \
  --arg artifact_url "$ARTIFACT_URL" \
  --arg artifact_sha256 "$ARTIFACT_SHA256" \
  --arg deployed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{repository: $repository, source_sha: $source_sha, run_id: $run_id,
    run_attempt: $run_attempt, artifact_name: $artifact_name,
    artifact_url: $artifact_url, artifact_sha256: $artifact_sha256,
    deployed_at: $deployed_at}' > "$tmp_state"
chmod 600 "$tmp_state"
mv -f "$tmp_state" "$STATE_FILE"

log "deployed run_id=$RUN_ID source_sha=$SOURCE_SHA"
exit 0
