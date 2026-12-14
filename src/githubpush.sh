#!/bin/sh
# ============================================================
# GitHub 结果上传子脚本（2026-12-04 单提交版）
# 由总调度 run.sh 在两个栈都完成后调用，也可手动单独执行：
#   sh githubpush.sh [v6退出码] [v4退出码]
#   - 退出码为 0 才上传对应栈的结果；99 = 该栈已被开关关闭
#   - 不带参数调用时视为两个栈都成功，仅检查结果文件是否存在
# 上传目标仓库与 token 均从 /data/cfst/config.txt 读取
# 中间文件（.gh_resp API 响应、.push.md5 / .status.md5 去重标记、.status.txt 本地副本）
# 统一放在 /data/cfst/tmp/，与 run.sh / run_stack.sh 共用该目录
# 通道策略：先直连 api.github.com，网络层失败自动改走
#           config.txt 中 GH_PROXY_PORT 指定的本机代理重试
# 上传失败只记日志，不影响本地结果
# 外部调用：raw.githubusercontent.com/<GH_REPO>/main/<RESULT_FILE>（两栈合并的单个文件）
#
# 【2026-12-04 改动：一轮只产生 1 个 commit】
# 旧版用 Contents API 逐个 PUT：best_ip 一次、status 一次，
# 每次 PUT 必然各自生成一个 commit，所以每轮固定 2 个提交。
# 新版改用 Git Data API：建 blob → 建 tree（base_tree = 当前 main 的 tree，
# 只覆盖本轮变化的文件）→ 建 commit（父 = 当前 main 的 commit）→ 更新 main 引用。
# 一轮无论上传几个文件都只有 1 个 commit；内容未变的文件不进本轮提交。
# 两台路由器可能并发写同一仓库：更新引用返回 409/422 时整条链用最新
# 引用重试，最多 GH_COMMIT_RETRY 次（默认 3），避免互相覆盖。
# ============================================================
PATH=/usr/sbin:/usr/bin:/sbin:/bin:$PATH

DIR=/data/cfst
cd "$DIR" || exit 1
LOG="$DIR/run.log"

# 配置加载（含语法校验，无配置或配置损坏直接退出）
if [ ! -f "$DIR/config.txt" ] || ! sh -n "$DIR/config.txt" 2>/dev/null; then
    echo "[$(date '+%m-%d %H:%M:%S')]GH push 退出：config.txt 缺失或语法错误" >> "$LOG"
    exit 1
fi
. "$DIR/config.txt"

# 中间文件统一目录（与 run.sh / run_stack.sh 共用；整目录可删，下一轮自动重建）
TMP="$DIR/tmp"
mkdir -p "$TMP"

# 顶级开关：未开启上传时静默跳过
if [ "$GH_UPLOAD_ENABLE" != "1" ]; then
    echo "[$(date '+%m-%d %H:%M:%S')]GH 上传已关闭（GH_UPLOAD_ENABLE=0），跳过" >> "$LOG"
    exit 0
fi

V6RC="${1:-0}"          # v6 子脚本退出码（总调度传入；99=已关闭）
V4RC="${2:-0}"          # v4 子脚本退出码（99=已关闭）
PROXY_PORT="$GH_PROXY_PORT"
GH_CONNECT_TIMEOUT="${GH_CONNECT_TIMEOUT:-6}"
GH_MAXTIME="${GH_MAXTIME:-25}"
GH_PURGE_TIMEOUT="${GH_PURGE_TIMEOUT:-15}"
STATUS_FILE="${STATUS_FILE:-status.txt}"
GH_RETRY="${GH_RETRY:-3}"
GH_COMMIT_RETRY="${GH_COMMIT_RETRY:-3}"
GH_BRANCH="${GH_BRANCH:-main}"
GH_API="https://api.github.com/repos/$GH_REPO"
GH_RESP="$DIR/tmp/.gh_resp"

# GitHub API 请求封装：直连 → 代理 为一个回合，整回合失败（传输错误 / 5xx / 429）再重试，
# 最多 GH_RETRY 个回合（默认 3），回合间隔 3 秒。
# 【v2】老实现只在"传输失败/000"时换代理，HTTP 5xx 直接判失败：
#   11-04 18:11 就因 GitHub 返回一次 502 丢掉整轮榜单（手动重跑同样的请求即 200）。
# 用法：gh_req <curl 参数...>；副作用全局变量：GH_CODE=HTTP码，GH_VIA=direct|proxy，响应体在 $GH_RESP
gh_req() {
    GH_ATTEMPT=0
    while [ "$GH_ATTEMPT" -lt "$GH_RETRY" ]; do
        GH_ATTEMPT=$((GH_ATTEMPT + 1))
        for GH_VIA in direct proxy; do
            if [ "$GH_VIA" = "proxy" ]; then
                PX="-x http://127.0.0.1:$PROXY_PORT"
            else
                PX=""
            fi
            GH_CODE=$(curl -sk $PX --connect-timeout "$GH_CONNECT_TIMEOUT" --max-time "$GH_MAXTIME" -H "Authorization: Bearer $GH_TOKEN" \
                      -o "$GH_RESP" -w '%{http_code}' "$@" 2>/dev/null)
            RC=$?
            [ "$RC" -eq 0 ] && [ "$GH_CODE" != "000" ] || continue
            case "$GH_CODE" in
                500|502|503|504|429) ;;   # 临时性错误：换通道/下一回合重试
                *) return 0 ;;
            esac
        done
        echo "[$(date '+%m-%d %H:%M:%S')]GH 请求临时失败（HTTP ${GH_CODE:-000}），第 $GH_ATTEMPT/$GH_RETRY 回合，3s 后重试" >> "$LOG"
        sleep 3
    done
    return 1
}

# 从 JSON 响应里取 sha：first = 第一个 sha；tree = "tree" 节点内的 sha。
# 先把 JSON 压成一行再把 { , } 换成换行，这样不管 API 返回紧凑还是缩进格式，
# 每个 key/value 都独占一行，awk 按行取值才不会被同一行里的其他字段带偏。
gh_json_sha() {
    JSON_FLAT=$(tr -d '\n' < "$1" 2>/dev/null | tr '{,}' '\n\n\n')
    if [ "$2" = "tree" ]; then
        echo "$JSON_FLAT" | awk -F'"' '/"tree"/{t=1} t && /"sha"/{print $4; exit}'
    else
        echo "$JSON_FLAT" | awk -F'"' '/"sha"/{print $4; exit}'
    fi
}

# 刷新 jsDelivr 缓存（失败仅记日志，raw 地址始终是权威源）
gh_purge() {  # 参数 = 仓库内路径
    JPURGE=$(curl -sk --connect-timeout "$GH_CONNECT_TIMEOUT" --max-time "$GH_PURGE_TIMEOUT" \
             "https://purge.jsdelivr.net/gh/$GH_REPO@main/$1" 2>/dev/null)
    case "$JPURGE" in
        *'"status": "finished"'*|*'"status":"finished"'*) echo "[$(date '+%m-%d %H:%M:%S')]jsDelivr 缓存已刷新：$1" >> "$LOG" ;;
        *) echo "[$(date '+%m-%d %H:%M:%S')]jsDelivr 缓存刷新失败（不影响结果，raw 地址为权威源）" >> "$LOG" ;;
    esac
}

# 为一个准备好的文件创建 blob，并把 tree 条目追加到全局 TREE_ITEMS。
# 参数1=本地文件 参数2=仓库内路径 参数3=去重标记文件 参数4=标记键(best/status)
# 返回：0=纳入本轮提交  2=内容未变跳过  1=失败
gh_add_blob() {
    [ -s "$1" ] || { echo "[$(date '+%m-%d %H:%M:%S')]GH 上传跳过：$1 不存在或为空" >> "$LOG"; return 1; }
    # 去重：比较除首行时间戳外的内容哈希，与上次成功上传一致则跳过（减少 commit 噪音）
    MD5NOW=$(tail -n +2 "$1" 2>/dev/null | md5sum | cut -d' ' -f1)
    if [ -n "$MD5NOW" ] && [ -f "$3" ] && [ "$(cat "$3" 2>/dev/null)" = "$MD5NOW" ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]GH 上传跳过：$2 内容未变" >> "$LOG"
        return 2
    fi
    CONTENT=$(base64 "$1" 2>/dev/null | tr -d '\n')
    [ -n "$CONTENT" ] || return 1
    BODY=$(printf '{"content":"%s","encoding":"base64"}' "$CONTENT")
    gh_req -X POST -d "$BODY" "$GH_API/git/blobs"
    if [ "$GH_CODE" != "201" ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]GH 建 blob 失败：$2（$GH_CODE），不影响本地结果" >> "$LOG"
        return 1
    fi
    BLOBSHA=$(gh_json_sha "$GH_RESP" first)
    [ -n "$BLOBSHA" ] || return 1
    if [ -n "$TREE_ITEMS" ]; then TREE_ITEMS="$TREE_ITEMS,"; fi
    TREE_ITEMS="$TREE_ITEMS{\"path\":\"$2\",\"mode\":\"100644\",\"type\":\"blob\",\"sha\":\"$BLOBSHA\"}"
    PATHS_UPDATED="$PATHS_UPDATED $2"
    case "$4" in
        best)   UPD_BEST=1;   BEST_MD5="$MD5NOW" ;;
        status) UPD_STATUS=1; STATUS_MD5="$MD5NOW" ;;
    esac
    return 0
}

# ---- 准备本轮要提交的文件（建 blob，不立即提交）----
TREE_ITEMS=""
PATHS_UPDATED=""
UPD_BEST=0
UPD_STATUS=0
BEST_MD5=""
STATUS_MD5=""

UPNOTE=""
# 栈状态（用于 status.txt 里说明本轮是哪个栈产出的）
[ "$V6RC" = "0" ]  && UPNOTE="${UPNOTE}v6✓ "
[ "$V6RC" = "99" ] && UPNOTE="${UPNOTE}v6✗(已关闭) "
[ "$V6RC" != "0" ] && [ "$V6RC" != "99" ] && UPNOTE="${UPNOTE}v6✗(失败/无结果) "
[ "$V4RC" = "0" ]  && UPNOTE="${UPNOTE}v4✓ "
[ "$V4RC" = "99" ] && UPNOTE="${UPNOTE}v4✗(已关闭) "
[ "$V4RC" != "0" ] && [ "$V4RC" != "99" ] && UPNOTE="${UPNOTE}v4✗(失败/无结果) "

# 合并结果文件（v6 写头部 + v4 追加）
if { [ "$V6RC" = "0" ] || [ "$V4RC" = "0" ]; } && [ -s "$DIR/$RESULT_FILE" ]; then
    gh_add_blob "$DIR/$RESULT_FILE" "$RESULT_FILE" "$DIR/tmp/.push.md5" best
    case "$?" in
        0) UPNOTE="${UPNOTE}best_ip✓ " ;;
        2) UPNOTE="${UPNOTE}best_ip(内容未变) " ;;
        *) UPNOTE="${UPNOTE}best_ip✗(建 blob 失败) " ;;
    esac
else
    UPNOTE="${UPNOTE}best_ip✗(本轮无结果) "
fi

# 状态文件：一次往返即可掌握整套系统健康状态
# 内容 = 两栈各自的"测速完成/放弃原因"+"池构建摘要（学习段/学习复测是否生效）"+ 本轮上传结果
ST_V6=$(grep -E '测速完成|放弃本轮|延迟测速连续|池为空' "$DIR/v6/run.log" 2>/dev/null | tail -1)
ST_V4=$(grep -E '测速完成|放弃本轮|延迟测速连续|池为空' "$DIR/v4/run.log" 2>/dev/null | tail -1)
PB_V6=$(grep -E '池构建' "$DIR/v6/run.log" 2>/dev/null | tail -1 | sed 's/^\[[^]]*\]//')
PB_V4=$(grep -E '池构建' "$DIR/v4/run.log" 2>/dev/null | tail -1 | sed 's/^\[[^]]*\]//')
{
    echo "# updated: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "v6(rc=${V6RC}): ${ST_V6:-本轮无关键日志}"
    echo "   ${PB_V6:-无池构建记录}"
    echo "v4(rc=${V4RC}): ${ST_V4:-本轮无关键日志}"
    echo "   ${PB_V4:-无池构建记录}"
    echo "gh: $UPNOTE"
} > "$DIR/tmp/.status.txt"

gh_add_blob "$DIR/tmp/.status.txt" "$STATUS_FILE" "$DIR/tmp/.status.md5" status
case "$?" in
    0) UPNOTE="${UPNOTE}status✓" ;;
    2) UPNOTE="${UPNOTE}status(内容未变)" ;;
    *) UPNOTE="${UPNOTE}status✗(建 blob 失败)" ;;
esac

# 本轮两个文件都没变化：直接结束，不产生空提交
if [ -z "$TREE_ITEMS" ]; then
    echo "[$(date '+%m-%d %H:%M:%S')]GH push 完成（本轮无内容变化，跳过提交）" >> "$LOG"
    rm -f "$GH_RESP"
    exit 0
fi

# ---- 单提交：tree（基于 main 当前 tree）→ commit（父 = main 当前 commit）→ 更新 main ----
# 409/422 = 另一台路由器在期间推了新提交，用最新引用重做整条链
MSG="cfst bestip+status $(date '+%m-%d %H:%M')"
ATTEMPT=0
COMMIT_OK=0
while [ "$ATTEMPT" -lt "$GH_COMMIT_RETRY" ]; do
    ATTEMPT=$((ATTEMPT + 1))

    # 1. 取 main 当前提交 sha
    gh_req "$GH_API/git/ref/heads/$GH_BRANCH"
    if [ "$GH_CODE" != "200" ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]GH 取分支引用失败（$GH_CODE），第 $ATTEMPT/$GH_COMMIT_RETRY 次" >> "$LOG"
        sleep 3
        continue
    fi
    BASE_SHA=$(gh_json_sha "$GH_RESP" first)
    [ -n "$BASE_SHA" ] || { echo "[$(date '+%m-%d %H:%M:%S')]GH 分支引用无 sha，重试" >> "$LOG"; continue; }

    # 2. 取该提交的 tree sha（作为 base_tree，保证未改动文件不丢失）
    gh_req "$GH_API/git/commits/$BASE_SHA"
    if [ "$GH_CODE" != "200" ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]GH 取基提交失败（$GH_CODE），第 $ATTEMPT/$GH_COMMIT_RETRY 次" >> "$LOG"
        sleep 3
        continue
    fi
    BASE_TREE=$(gh_json_sha "$GH_RESP" tree)
    [ -n "$BASE_TREE" ] || { echo "[$(date '+%m-%d %H:%M:%S')]GH 基提交无 tree sha，重试" >> "$LOG"; continue; }

    # 3. 建新 tree：只覆盖本轮变化的文件，其余沿用 base_tree
    TREE_BODY=$(printf '{"base_tree":"%s","tree":[%s]}' "$BASE_TREE" "$TREE_ITEMS")
    gh_req -X POST -d "$TREE_BODY" "$GH_API/git/trees"
    if [ "$GH_CODE" != "201" ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]GH 建 tree 失败（$GH_CODE），第 $ATTEMPT/$GH_COMMIT_RETRY 次" >> "$LOG"
        sleep 3
        continue
    fi
    NEW_TREE=$(gh_json_sha "$GH_RESP" first)
    [ -n "$NEW_TREE" ] || { echo "[$(date '+%m-%d %H:%M:%S')]GH 新 tree 无 sha，重试" >> "$LOG"; continue; }

    # 4. 建 commit（一条提交包含全部变化文件）
    COMMIT_BODY=$(printf '{"message":"%s","tree":"%s","parents":["%s"]}' "$MSG" "$NEW_TREE" "$BASE_SHA")
    gh_req -X POST -d "$COMMIT_BODY" "$GH_API/git/commits"
    if [ "$GH_CODE" != "201" ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]GH 建 commit 失败（$GH_CODE），第 $ATTEMPT/$GH_COMMIT_RETRY 次" >> "$LOG"
        sleep 3
        continue
    fi
    NEW_COMMIT=$(gh_json_sha "$GH_RESP" first)
    [ -n "$NEW_COMMIT" ] || { echo "[$(date '+%m-%d %H:%M:%S')]GH 新 commit 无 sha，重试" >> "$LOG"; continue; }

    # 5. 更新 main 引用；并发冲突则用最新引用重来
    REF_BODY=$(printf '{"sha":"%s"}' "$NEW_COMMIT")
    gh_req -X PATCH -d "$REF_BODY" "$GH_API/git/refs/heads/$GH_BRANCH"
    case "$GH_CODE" in
        200)
            COMMIT_OK=1
            break ;;
        409|422)
            echo "[$(date '+%m-%d %H:%M:%S')]GH 并发冲突（$GH_CODE），第 $ATTEMPT/$GH_COMMIT_RETRY 次，用最新引用重试" >> "$LOG"
            sleep 2 ;;
        *)
            ERRMSG=$(tr -d '\n' < "$GH_RESP" 2>/dev/null | sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
            echo "[$(date '+%m-%d %H:%M:%S')]GH 更新引用失败（$GH_CODE ${ERRMSG:-无错误详情}），第 $ATTEMPT/$GH_COMMIT_RETRY 次" >> "$LOG"
            sleep 3 ;;
    esac
done

if [ "$COMMIT_OK" = "1" ]; then
    # 只有确认提交成功后才推进去重标记
    [ "$UPD_BEST" = "1" ]   && [ -n "$BEST_MD5" ]   && echo "$BEST_MD5"   > "$DIR/tmp/.push.md5"
    [ "$UPD_STATUS" = "1" ] && [ -n "$STATUS_MD5" ] && echo "$STATUS_MD5" > "$DIR/tmp/.status.md5"
    echo "[$(date '+%m-%d %H:%M:%S')]GH 上传成功：1 个 commit（$MSG，包含：${PATHS_UPDATED# }，$GH_VIA）" >> "$LOG"
    for P in $PATHS_UPDATED; do gh_purge "$P"; done
else
    echo "[$(date '+%m-%d %H:%M:%S')]GH 上传失败：单提交未成功（$GH_CODE），不影响本地结果" >> "$LOG"
fi

rm -f "$GH_RESP"
echo "[$(date '+%m-%d %H:%M:%S')]GH push 完成（$UPNOTE）" >> "$LOG"
exit 0
