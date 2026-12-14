#!/bin/sh
# ============================================================
# CloudflareSpeedTest 单栈测速 + 优选脚本（v4 / v6 合并版，2026-12-14）
#
# 【用法】sh run_stack.sh v4    或    sh run_stack.sh v6
#   由总调度 run.sh 调用，也可单独手动执行（不传 GitHub）。
#   v4 / v6 共用同一份流程，只在下面 6 处按地址族（FAM=4 / 6）分支：
#     ① 段源行分类 classify        ② 段归一化（基准 /24 或 /48）
#     ③ 历史结果行解析             ④ 学习段键（/24 或 /48 前缀）
#     ⑤ 段展开（IPv4 数值运算 / IPv6 字符串运算）
#     ⑥ 快筛候选的同段键
#   v6 独有的分支保留：展开关闭时把整段 CIDR 交给 cfst 随机游走。
#
# 【按栈独立的部分】
#   开关      config.txt 的 ENABLE（通用）+ V4_ENABLE / V6_ENABLE（按栈覆盖）
#   配置      config.txt 的通用项两栈共用；仅 SELF_LAT / COLO_ALLOW 支持 V4_/V6_ 覆盖
#   段源文件  V4url.txt / V6url.txt
#   中间文件  /data/cfst/tmp/<stack>/ 统一目录（池 pool.txt/pool.ports、锁、.seg.cache 段缓存、
#             cfst_run.log、全部轮内临时文件；整目录可删，下一轮自动重建）
#   长期数据  /data/cfst/v4/ 与 /data/cfst/v6/ 只留 run.log 与 history/ 归档
#             （githubpush.sh 读取的 v4/run.log、v6/run.log 路径不变）
#
# 【段源每行写法】订阅 URL / CIDR 段 / 纯 IP / IP:端口（v6 必须写成 [IPv6]:端口）
#   订阅返回的内容按同样规则解析。结果文件每行写该 IP 实际测速用的端口。
#
# 【池构建：只有两个来源，最终都是 待地址为裸IP + 端口映射】
#   ① 明确 IP:端口（全量入池，保留各自端口）
#      · history/ 下所有 best_*.txt 的上榜 IP + 其历史端口
#      · 段源文件与订阅内容里的 显式 IP:端口（保留端口）/ 纯 IP（补 BEST_PORT）
#   ② CIDR 展开（展开出的 IP 一律 BEST_PORT）
#      CIDR 池 = 历史所有上榜 IP 的所在段（归一化后取 LEARN_MAX 个）
#              + 订阅 CIDR（归一化后随机取 SEG_PICK - 历史段数 个）
#              + 段源文件 CIDR（归一化后全取，不参与随机抽取）
#      三类去重后，每段展开 IPS_PER_SEG 个随机 IP
#   最终 pool.txt = ①的 IP + ②展开的 IP 去重；pool.ports 记录每个 IP 的端口。
#
# 【流程】
# 1. 构建池 pool.txt / pool.ports（明确 IP:端口 通道 + CIDR 展开通道）
# 2. HTTPing 延迟测速两段式：t=1 粗扫（上限 SELF_LAT+60）→ 幸存者 t=LAT_TRYS 次取平均
#    + 丢包上限 LAT_LOSS（上限 SELF_LAT）；失败则等 429 解除后重扫
# 3. 下载闸门 → 候选筛选（机场白名单 + 段/机场配额，取 DL_TOPN 个）
#    → 快筛（每个 1 次 x 1MB，低于中位数 60% 剔除）→ 精测（每个 DL_RUNS 次 x 9.1MB）
# 4. 按速度降序取前 TOPN 写入合并结果文件（v6 先写并带头部，v4 追加）+ history/ 归档
# 详细说明见 readme.md。
# ============================================================
PATH=/usr/sbin:/usr/bin:/sbin:/bin:$PATH

# ---- 栈选择：v4 / v6 ----
S="${1:-}"
case "$S" in
    v4) U=V4; FAM=4; SEGBITS=24; LABEL=IPv4
        ARE='^[0-9]+[.]'                      # 本栈地址在 CSV / 历史里的行首特征（经 -v 传给 awk，用 [.] 不用 \.）
        SEGRE='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]+$'      # CIDR 行
        POOLRE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'            # 裸 IP 行
        HFS='[-#]'; HIP=2; HPORT=3; HLAT=4     # 历史行：ip:端口#ip-端口-延迟ms-速度-地区
        IPS_DEFAULT=5; SEGMIN=20; CURL6=""
        ;;
    v6) U=V6; FAM=6; SEGBITS=48; LABEL=IPv6
        ARE='^[0-9a-f]*:'
        SEGRE='^[0-9a-fA-F:]+:/[0-9]+$'
        POOLRE='^([0-9a-fA-F:]+:[0-9a-fA-F]*|[0-9a-fA-F:]+:/[0-9]+)$'
        HFS='[][#-]'; HIP=2; HPORT=5; HLAT=6    # 历史行：[ip]:端口#ip-端口-延迟ms-速度-地区
        IPS_DEFAULT=200; SEGMIN=44; CURL6="-6"
        ;;
    *) echo "用法：sh run_stack.sh v4|v6（收到：${S:-空}）" >&2; exit 1 ;;
esac

DIR="${CFST_DIR:-/data/cfst}"   # 测试时可覆盖；路由器上保持默认
SDIR="$DIR/$S"
URLFILE="$DIR/${U}url.txt"
LOG="$SDIR/run.log"
# 中间文件统一目录（池/锁/段缓存/轮内临时文件全在这里，整目录可删，下一轮自动重建）
TMP="$DIR/tmp/$S"
LOGTMP="$TMP/run.log.tmp"
mkdir -p "$TMP"
mkdir -p "$SDIR"
cd "$DIR" || exit 1

# ---- 配置加载：所有参数统一在 config.txt 维护 ----
CFG="$DIR/config.txt"
if [ ! -f "$CFG" ] || ! sh -n "$CFG" 2>/dev/null; then
    echo "[$(date '+%m-%d %H:%M:%S')]$S 退出：config.txt 缺失或语法错误，拒绝加载" >> "$LOG" 2>/dev/null
    exit 1
fi
. "$CFG"

# cfg <脚本变量名> <配置项名> [默认值]
#   先读通用项 <配置项名>；仅 ENABLE / SELF_LAT / COLO_ALLOW 三项再读本栈前缀项覆盖
#   （这三项两栈取值确实不同，config.txt 里仍写 V4_/V6_；其余一律读通用值）
cfg() {
    eval "_v=\${$2}"
    [ -z "$_v" ] && _v="$3"
    case "$2" in
        ENABLE|SELF_LAT|COLO_ALLOW) eval "_p=\${${U}_$2}"; [ -n "$_p" ] && _v="$_p" ;;
    esac
    eval "$1=\$_v"
}
# 总开关双保险：本栈未启用时静默退出（通用 ENABLE 为 1，按栈项可单独关掉）
cfg SW ENABLE 0
[ "$SW" = "1" ] || exit 0

cfg KEEP KEEP 48; cfg TOPN TOPN 15; cfg DL_TOPN DL_TOPN 24; cfg FAST_TOPN FAST_TOPN 16
RESULT_FILE="${RESULT_FILE:-best_ip_dianxin.txt}"
cfg SEG_PICK SEG_PICK 20; cfg LEARN_MAX LEARN_MAX 8; cfg SELF_LAT SELF_LAT 200
cfg LAT_URL LAT_URL "https://cp.cloudflare.com/generate_204"
cfg FAST_URL FAST_URL "https://cdnjs.cloudflare.com/ajax/libs/echarts/5.4.3/echarts.min.js"
cfg DL_URL DL_URL "https://testingcf.jsdelivr.net/npm/typescript@5.4.5/lib/typescript.js"
cfg DL_MAXTIME DL_MAXTIME 10; cfg DL_RETRY DL_RETRY 3
cfg DL_RUNS DL_RUNS 2
cfg WAIT_MAX WAIT_MAX 600
cfg IPS_PER_SEG IPS_PER_SEG "$IPS_DEFAULT"
cfg LAT_TIMEOUT LAT_TIMEOUT 1
cfg LAT_THREAD LAT_THREAD 48
cfg DIV_SEG_MAX DIV_SEG_MAX 5
cfg DIV_COLO_MAX DIV_COLO_MAX 10
cfg COLO_ALLOW COLO_ALLOW
cfg COLO_BACKFILL COLO_BACKFILL 1
cfg LAT_TRYS LAT_TRYS 4
cfg LAT_LOSS LAT_LOSS 0.2
unset _v _p SW

# 以下常数来自原 config.txt，实机从未调整过，写死在脚本内保持行为不变：
MAX_SCAN_ROUNDS=30        # 延迟测速重扫上限
OOM_THREAD=24             # cfst 启动期 OOM 时降到的并发数
# 429 退避间隔已直接写死在 wait_429_clear / dl_once：120→240→480→600s
SRC_RETRY="${SRC_RETRY:-2}"   # 段源拉取重试次数（唯一保留的通用网络项）
SRC_CONNECT_TIMEOUT=8
SRC_FETCH_TIMEOUT=30
PRECHECK_TIMEOUT=12
PROBE_TIMEOUT=15
DL_CONNECT_TIMEOUT=5
LOG_KEEP_LINES=1000

START_TS=$(date +%s)

# 默认测速端口：只接受单个合法端口（纯数字、1~65535）；留空或非法一律回退 443。
# 用于所有"未显式指定端口"的条目（CIDR 段、段内展开 IP、纯 IP、订阅里的纯 IP）。
_RAW_PORT="$BEST_PORT"
BEST_PORT="${BEST_PORT:-443}"
case "$BEST_PORT" in
    ''|*[!0-9]*) BEST_PORT=443 ;;
esac
if [ "$BEST_PORT" -lt 1 ] || [ "$BEST_PORT" -gt 65535 ]; then BEST_PORT=443; fi
[ "$BEST_PORT" != "$_RAW_PORT" ] && \
    echo "[$(date '+%m-%d %H:%M:%S')] 优选端口配置（${_RAW_PORT:-空}）无效，已回退 443" >> "$LOG"
unset _RAW_PORT

# ---- 0. 锁文件：PID 存活检测（进程活着本轮退出；死锁自动接管） ----
# 锁文件在各自的数据目录里，所以只需确认持锁进程是本脚本即可（绝对/相对路径启动都认）。
LOCK="$TMP/.run.lock"
if [ -f "$LOCK" ]; then
    OLD_PID=$(cat "$LOCK" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null \
       && grep -q "run_stack\.sh" "/proc/$OLD_PID/cmdline" 2>/dev/null; then
        exit 0   # 上一轮确实还在跑，本轮让位
    fi
    echo "[$(date '+%m-%d %H:%M:%S')] 锁残留（PID ${OLD_PID:-空} 已不存在或非本脚本），接管" >> "$LOG"
fi
echo $$ > "$LOCK"
trap 'rm -f "$LOCK"' EXIT INT TERM

# ---- 0.5 下载源预检：社区公共 CDN 任一不可用则整体回退官方 __down ----
FB_FAST="https://speed.cloudflare.com/__down?bytes=5242880"
FB_DL="https://speed.cloudflare.com/__down?bytes=10485760"
CODE_F=$(curl -sk -o /dev/null -w "%{http_code}" --connect-timeout "$SRC_CONNECT_TIMEOUT" --max-time "$PRECHECK_TIMEOUT" -I "$FAST_URL" 2>/dev/null)
CODE_D=$(curl -sk -o /dev/null -w "%{http_code}" --connect-timeout "$SRC_CONNECT_TIMEOUT" --max-time "$PRECHECK_TIMEOUT" -I "$DL_URL" 2>/dev/null)
if [ "$CODE_F" != "200" ] || [ "$CODE_D" != "200" ]; then
    echo "[$(date '+%m-%d %H:%M:%S')] 社区下载源预检失败（快筛 $CODE_F / 精测 $CODE_D），回退 speed.cloudflare.com/__down" >> "$LOG"
    FAST_URL="$FB_FAST"
    DL_URL="$FB_DL"
fi

# 429 探测：参数1 = URL；参数2 = 1 表示用 HEAD 探测（下载源专用，几乎零流量）
# 退避：重探间隔固定 120→240→480→600(封顶)秒
# 上限：累计等待 WAIT_MAX 秒仍未解除则返回 1（调用方放弃本轮）；解除返回 0
wait_429_clear() {
    WSTART=$(date +%s); WT=0
    while :; do
        if [ "$2" = "1" ]; then
            CODE=$(curl -k -I -o /dev/null -s -w "%{http_code}" --connect-timeout "$SRC_CONNECT_TIMEOUT" --max-time "$PROBE_TIMEOUT" "$1" 2>/dev/null)
        else
            CODE=$(curl -k -o /dev/null -s -w "%{http_code}" --connect-timeout "$SRC_CONNECT_TIMEOUT" --max-time "$PROBE_TIMEOUT" "$1" 2>/dev/null)
        fi
        [ "$CODE" != "429" ] && return 0
        WELAPSED=$(( $(date +%s) - WSTART ))
        if [ "$WELAPSED" -ge "$WAIT_MAX" ]; then
            echo "[$(date '+%m-%d %H:%M:%S')]  429 累计等待 ${WELAPSED}s 超过上限 ${WAIT_MAX}s，放弃本轮" >> "$LOG"
            return 1
        fi
        WT=$((WT + 1))
        case $WT in 1) SLP=120;; 2) SLP=240;; 3) SLP=480;; *) SLP=600;; esac
        echo "[$(date '+%m-%d %H:%M:%S')]  目标 $1 被 429 限流，等待 ${SLP}s 后重探（累计 ${WELAPSED}s/${WAIT_MAX}s）" >> "$LOG"
        sleep "$SLP"
    done
}

# 单次下载（429 与网络失败都重试，上限 DL_RETRY 次）：参数1=URL 参数2=IP 参数3=端口（可省略）
# 输出"稳态速度"(B/s) = 下载量 / (总耗时 - 首字节耗时)：curl 的 %{speed_download}
#   把 TCP/TLS 握手与首包等待算进分母，实测系统性低估 15%（9MB 样本）~70%（1MB 快筛样本）。
# 除 429 外的失败（000 超时 / 5xx）也重试，不再当成 0 MB/s 样本写进榜单。
# 成功输出速度（B/s），重试超限输出空串；累计下载字节数写 .bytes 供轮末统计流量。
dl_once() {
    DU="$1"; DIP="$2"; DPORT="${3:-$BEST_PORT}"
    DH=$(echo "$DU" | sed -E 's|^https?://([^/]+)/.*|\1|' | sed -E 's|:[0-9]+$||')
    # IPv6 目标地址需方括号，IPv4 不需要
    if echo "$DIP" | grep -q ':'; then TGT="[$DIP]"; else TGT="$DIP"; fi
    # URL 必须显式带端口，否则 curl 会连默认 443、--resolve 不生效
    DURL=$(echo "$DU" | sed -E "s|^https?://[^/]+/|https://$DH:$DPORT/|")
    TRY=0
    while :; do
        RESP=$(curl -k $CURL6 -o /dev/null -s \
               -w "%{http_code} %{size_download} %{time_starttransfer} %{time_total}" \
               --connect-timeout "$DL_CONNECT_TIMEOUT" --max-time $DL_MAXTIME \
               -H "Host: $DH" \
               --resolve "$DH:$DPORT:$TGT" "$DURL" 2>/dev/null)
        CODE=${RESP%% *}; REST1=${RESP#* }
        SIZE=${REST1%% *}; REST2=${REST1#* }
        TTFB=${REST2%% *}; TOT=${REST2##* }
        case "$CODE" in
            2*) ;;
            429)
                TRY=$((TRY + 1))
                if [ "$TRY" -gt "$DL_RETRY" ]; then
                    echo "[$(date '+%m-%d %H:%M:%S')]   下载 $DIP 连续 429 超过 $DL_RETRY 次重试，放弃该次样本" >> "$LOG"
                    echo ""
                    return 1
                fi
                case $TRY in 1) SLP=120;; 2) SLP=240;; *) SLP=480;; esac
                echo "[$(date '+%m-%d %H:%M:%S')]   下载 $DIP 撞 429 限流，等待 ${SLP}s 后重试（$TRY/$DL_RETRY）" >> "$LOG"
                sleep "$SLP"
                continue
                ;;
            *)
                TRY=$((TRY + 1))
                if [ "$TRY" -gt "$DL_RETRY" ]; then
                    echo "[$(date '+%m-%d %H:%M:%S')]   下载 $DIP 失败（HTTP ${CODE:-000}）超过 $DL_RETRY 次重试，放弃该次样本" >> "$LOG"
                    echo ""
                    return 1
                fi
                echo "[$(date '+%m-%d %H:%M:%S')]   下载 $DIP 失败（HTTP ${CODE:-000}），3s 后重试（$TRY/$DL_RETRY）" >> "$LOG"
                sleep 3
                continue
                ;;
        esac
        [ -n "$SIZE" ] && echo "$SIZE" >> "$TMP/.bytes"
        awk -v s="$SIZE" -v a="$TTFB" -v b="$TOT" 'BEGIN{d=b-a; if(d<0.2) d=b*0.2; printf "%.0f\n", (b>0 ? s/d : 0)}'
        return 0
    done
}

# ---- 按端口分组的 cfst HTTPing 延迟测速 ----------------------------------
# cfst 的 -tp 是"全局单端口"，同一个池里无法给不同 IP 指定不同端口。
# 因此按 pool.ports 的端口分组：每组生成独立地址列表、以 -tp 该端口调用 cfst，
# 再把各组 CSV 合并，并在每行末尾追加一列"测速端口"，让端口随数据流一路传到结果文件。
# $1=地址→端口映射  $2=-t 次数  $3=-tl 上限  $4=-tlr（空=不传）  $5=合并 CSV  $6=日志
lat_scan() {
    PP="$1"; TRYS="$2"; TL="$3"; TLR="$4"; OUTCSV="$5"; CLOG="$6"
    echo "IP 地址,已发送,已接收,丢包率,平均延迟,下载速度(MB/s),地区码,测速端口" > "$OUTCSV"
    GRP_OK=1
    for GRP_P in $(awk '{print $2}' "$PP" | sort -un); do
        awk -v p="$GRP_P" '$2==p{print $1}' "$PP" > "$TMP/.grp.ips"
        [ -s "$TMP/.grp.ips" ] || continue
        rm -f "$TMP/.grp.csv"
        if [ -n "$TLR" ]; then
            "$DIR/cfst" -f "$TMP/.grp.ips" -httping -tp "$GRP_P" -n "$LAT_THREAD" -t "$TRYS" -dd -p 0 \
                -url "$LAT_URL" -httping-code 204 -tl "$TL" -tlr "$TLR" -o "$TMP/.grp.csv" \
                >> "$CLOG" 2>&1
        else
            "$DIR/cfst" -f "$TMP/.grp.ips" -httping -tp "$GRP_P" -n "$LAT_THREAD" -t "$TRYS" -dd -p 0 \
                -url "$LAT_URL" -httping-code 204 -tl "$TL" -o "$TMP/.grp.csv" \
                >> "$CLOG" 2>&1
        fi
        # 只收本栈地址开头的行（are 由栈决定）
        awk -F, -v p="$GRP_P" -v are="$ARE" 'NR>1 && $1 ~ are {print $0","p}' "$TMP/.grp.csv" >> "$OUTCSV" 2>/dev/null
        [ -s "$TMP/.grp.csv" ] && GRP_OK=0
        rm -f "$TMP/.grp.csv" "$TMP/.grp.ips"
    done
    return $GRP_OK
}

echo "[$(date '+%m-%d %H:%M:%S')]===== 开始 ${LABEL} 测速（/${SEGBITS} 段级学习/两阶段下载/Top10） =====" >> "$LOG"

# ---- 1. 构建测速池 pool.txt / pool.ports ----
# 只有两类来源：① 明确 IP:端口（保留各自端口）② CIDR 展开（统一 BEST_PORT）
HIST_FILES=$(ls -t "$SDIR"/history/best_*.txt 2>/dev/null)

# 1a. 段源拉取：URL → .sub.raw；本地行 → .local.raw
: > "$TMP/.seg.file"; : > "$TMP/.ips.file"; : > "$TMP/.pp.file"
: > "$TMP/.seg.sub";  : > "$TMP/.ips.sub";  : > "$TMP/.pp.sub"
: > "$TMP/.local.raw"; : > "$TMP/.sub.raw"
rm -f "$TMP/.fetch.ok"
if [ -f "$URLFILE" ]; then
    grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$URLFILE" | while read SU; do
        [ -n "$SU" ] || continue
        case "$SU" in
            http://*|https://*)
                r=0
                while [ "$r" -le "$SRC_RETRY" ]; do
                    curl -s -k --connect-timeout "$SRC_CONNECT_TIMEOUT" --max-time "$SRC_FETCH_TIMEOUT" "$SU" > "$TMP/.fetch.raw" 2>/dev/null
                    [ -s "$TMP/.fetch.raw" ] && break
                    r=$((r + 1))
                    [ "$r" -le "$SRC_RETRY" ] && sleep 2
                done
                if [ -s "$TMP/.fetch.raw" ]; then
                    cat "$TMP/.fetch.raw" >> "$TMP/.sub.raw"
                    touch "$TMP/.fetch.ok"
                else
                    echo "[$(date '+%m-%d %H:%M:%S')]  订阅源拉取失败（重试 $SRC_RETRY 次后仍空）：$SU" >> "$LOG"
                fi
                rm -f "$TMP/.fetch.raw"
                ;;
            *) echo "$SU" >> "$TMP/.local.raw" ;;
        esac
    done
fi
# 统一分类（分支①）：$1=输入 $2=CIDR输出 $3=纯IP输出 $4=IP:端口输出
classify() {
    awk -v segf="$2" -v ipf="$3" -v ppf="$4" -v def="$BEST_PORT" -v fam="$FAM" '
    {
        line = $0
        sub(/\r$/, "", line)
        gsub(/^[ \t]+/, "", line); gsub(/[ \t]+$/, "", line)
        if (line == "" || substr(line, 1, 1) == "#") next
        if (fam == 4) {
            if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+#/) sub(/#.*$/, "", line)
            if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) { print line >> segf; next }
            if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/) {
                split(line, a, ":"); p = a[2] + 0
                if (p < 1 || p > 65535) p = def
                print a[1], p >> ppf; next
            }
            if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { print line >> ipf; next }
        } else {
            if (line ~ /^\[[0-9a-fA-F:]+\]:[0-9]+#/) sub(/#.*$/, "", line)
            if (line ~ /^[0-9a-fA-F:]+\/[0-9]+$/) { print line >> segf; next }
            if (line ~ /^\[[0-9a-fA-F:]+\]:[0-9]+$/) {
                ip = line; sub(/^\[/, "", ip); sub(/\]:[0-9]+$/, "", ip)
                q = line; sub(/^.*\]:/, "", q); p = q + 0
                if (p < 1 || p > 65535) p = def
                print ip, p >> ppf; next
            }
            if (line ~ /^[0-9a-fA-F:]+$/ && index(line, ":") > 0 && line !~ /^:+$/) { print line >> ipf; next }
        }
    }
    END { close(segf); close(ipf); close(ppf) }
    ' "$1"
}
classify "$TMP/.local.raw" "$TMP/.seg.file" "$TMP/.ips.file" "$TMP/.pp.file"
[ -s "$TMP/.sub.raw" ] && classify "$TMP/.sub.raw" "$TMP/.seg.sub" "$TMP/.ips.sub" "$TMP/.pp.sub"
rm -f "$TMP/.local.raw" "$TMP/.sub.raw" "$TMP/.fetch.raw"

# 学习段键程序（1b 历史段 / 3a 快筛同段键共用）：IP → 所在段
#   v4：x.y.z.0/24（本身就是 CIDR）；v6：前 3 组 a:b:c（历史段处再补 ::/48）
SEGKEYAWK='
function segkey(ip,   p,nl,nr,L,R,o) {
    if (fam == 4) { split(ip, o, "."); return o[1] "." o[2] "." o[3] ".0/24" }
    p = index(ip, "::")
    if (p > 0) { nl = split(substr(ip,1,p-1), L, ":"); nr = split(substr(ip,p+2), R, ":") }
    else { nl = split(ip, L, ":"); nr = 0 }
    return ((nl>=1)?tolower(L[1]):"0") ":" ((nl>=2)?tolower(L[2]):"0") ":" ((nl>=3)?tolower(L[3]):"0")
}
'
# 历史行字段位置见 HIP / HPORT / HLAT：v4 FS=[-#] $2=ip $3=端口；v6 FS=[][#-] $2=ip $5=端口

# 1b. 历史数据（唯一的历史通道）：所有 best_*.txt 的上榜 IP + 其端口，以及所在段
: > "$TMP/.hist.pp"
: > "$TMP/.seg.hist"
if [ -n "$HIST_FILES" ]; then
    # ① 明确 IP:端口：每个 IP 保留最新文件里的端口（ls -t 从新到旧，first-wins）
    awk -F"$HFS" -v are="$ARE" -v hip="$HIP" -v hport="$HPORT" \
        '{ ip=$hip; p=$hport; if (ip ~ are && p ~ /^[0-9]+$/ && p+0>0 && p+0<65536) print ip, p }' \
        $HIST_FILES 2>/dev/null \
      | awk '{ if (!($1 in m)) m[$1]=$2 } END { for (i in m) print i, m[i] }' > "$TMP/.hist.pp"
    # ② 历史段：上榜 IP 的所在段归一化后按出现次数降序取 LEARN_MAX 个
    awk -F"$HFS" -v fam="$FAM" -v are="$ARE" -v hip="$HIP" "$SEGKEYAWK"'
        { ip=$hip; if (ip ~ are) { k=segkey(ip); if (fam==6) k=k"::/48"; print k } }' \
        $HIST_FILES 2>/dev/null \
      | sort | uniq -c | sort -rn | head -n "$LEARN_MAX" | awk '{print $2}' > "$TMP/.seg.hist"
fi
HISTIPCNT=$(grep -c . "$TMP/.hist.pp" 2>/dev/null); [ -z "$HISTIPCNT" ] && HISTIPCNT=0
HISTSEGCNT=$(grep -c . "$TMP/.seg.hist" 2>/dev/null); [ -z "$HISTSEGCNT" ] && HISTSEGCNT=0

# 段归一化程序（订阅段 / 文件段共用）：v4→/24 基准，v6→/48 基准，粗段跳过
NORMAWK='
function h2d(s,   i,c,r) { r=0; for(i=1;i<=length(s);i++){c=index("0123456789abcdef",tolower(substr(s,i,1)))-1; r=r*16+c} return r }
function d2h(n,   r) { if(n==0) return "0"; r=""; while(n>0){r=substr("0123456789abcdef",n%16+1,1) r; n=int(n/16)} return r }
{
    plen = $2 + 0; addr = $1
    if (fam == 4) {
        if (plen >= 24) { print addr "/" plen; next }
        if (plen < 20) { if (mark) print "SKIP_COARSE " $0; next }
        split(addr, o, ".")
        q = 2 ^ (24 - plen)
        s3 = int(o[3] / q) * q
        for (k = 0; k < q; k++) printf "%s.%s.%d.0/24\n", o[1], o[2], s3 + k
    } else {
        if (plen >= 48) { print tolower(addr) "/" plen; next }
        if (plen < 44) { if (mark) print "SKIP_COARSE " $0; next }
        for (i=1;i<=8;i++) g[i]="0"
        p = index(addr, "::")
        if (p > 0) {
            left = substr(addr, 1, p-1); right = substr(addr, p+2)
            nl = split(left, L, ":"); nr = split(right, R, ":")
            for (i=1;i<=nl;i++) g[i] = tolower(L[i])
            for (i=1;i<=nr;i++) g[8-nr+i] = tolower(R[i])
        } else {
            m = split(addr, G, ":")
            for (i=1;i<=m;i++) g[i] = tolower(G[i])
        }
        vary = 48 - plen; cnt = 2 ^ vary
        b3 = h2d(g[3])
        for (k=0; k<cnt; k++) print g[1] ":" g[2] ":" d2h(b3+k) "::/48"
    }
}'
# 1c. 段归一化 + 去重
: > "$TMP/.seg.sub.norm"; : > "$TMP/.seg.file.norm"
if [ -s "$TMP/.seg.sub" ]; then
    awk -F'/' -v fam="$FAM" -v mark=1 "$NORMAWK" "$TMP/.seg.sub" 2>/dev/null \
        | grep -v '^SKIP_COARSE ' | sort -u > "$TMP/.seg.sub.norm"
    SKIPN=$(awk -F'/' -v m="$SEGMIN" '$2+0<m' "$TMP/.seg.sub" 2>/dev/null | grep -c .)
    [ -z "$SKIPN" ] && SKIPN=0
    [ "$SKIPN" -gt 0 ] && echo "[$(date '+%m-%d %H:%M:%S')]  归一化：$SKIPN 条粗于 /$SEGMIN 的段展开量过大已跳过" >> "$LOG"
fi
if [ -s "$TMP/.seg.file" ]; then
    awk -F'/' -v fam="$FAM" -v mark=0 "$NORMAWK" "$TMP/.seg.file" 2>/dev/null \
        | sort -u > "$TMP/.seg.file.norm"
fi
# 段源缓存兜底：订阅成功刷新缓存，订阅失败且本轮无订阅段时用缓存并入
if [ -f "$TMP/.fetch.ok" ] && [ -s "$TMP/.seg.sub.norm" ]; then
    cp "$TMP/.seg.sub.norm" "$TMP/.seg.cache" 2>/dev/null
elif [ ! -f "$TMP/.fetch.ok" ] && [ -s "$TMP/.seg.cache" ]; then
    cat "$TMP/.seg.sub.norm" "$TMP/.seg.cache" 2>/dev/null | sort -u > "$TMP/.seg.sub.norm.tmp"
    mv "$TMP/.seg.sub.norm.tmp" "$TMP/.seg.sub.norm"
    echo "[$(date '+%m-%d %H:%M:%S')]  订阅源拉取失败，已用段源缓存兜底" >> "$LOG"
fi
SUBSEGCNT=$(grep -c . "$TMP/.seg.sub.norm" 2>/dev/null); [ -z "$SUBSEGCNT" ] && SUBSEGCNT=0
FILESEGCNT=$(grep -c . "$TMP/.seg.file.norm" 2>/dev/null); [ -z "$FILESEGCNT" ] && FILESEGCNT=0

# 1d. 订阅段随机抽段补足到 SEG_PICK：名额 = SEG_PICK - 历史段数，排除历史段与文件段
PICKED=0
: > "$TMP/.seg.pick"
REMAIN=$((SEG_PICK - HISTSEGCNT)); [ "$REMAIN" -lt 0 ] && REMAIN=0
if [ "$REMAIN" -gt 0 ] && [ "$SUBSEGCNT" -gt 0 ]; then
    cat "$TMP/.seg.hist" "$TMP/.seg.file.norm" 2>/dev/null | sort -u > "$TMP/.seg.excl"
    grep -Fvxf "$TMP/.seg.excl" "$TMP/.seg.sub.norm" 2>/dev/null > "$TMP/.seg.rest"
    RESTN=$(grep -c . "$TMP/.seg.rest" 2>/dev/null); [ -z "$RESTN" ] && RESTN=0
    [ "$RESTN" -lt "$REMAIN" ] && cp "$TMP/.seg.sub.norm" "$TMP/.seg.rest"
    RSEED=$(head -c 8 /dev/urandom 2>/dev/null | md5sum 2>/dev/null | cut -c1-8)
    [ -z "$RSEED" ] && RSEED="1a2b3c4d"
    awk -v hx="$RSEED" 'function h2d(s,  i,c,r){r=0;for(i=1;i<=length(s);i++){c=index("0123456789abcdef",tolower(substr(s,i,1)))-1;r=r*16+c}return r}
         BEGIN{srand(h2d(hx))}{print rand()"\t"$0}' "$TMP/.seg.rest" 2>/dev/null \
        | sort -n | head -n "$REMAIN" | cut -f2- > "$TMP/.seg.pick"
    PICKED=$(grep -c . "$TMP/.seg.pick" 2>/dev/null); [ -z "$PICKED" ] && PICKED=0
fi

# 段展开程序（分支⑤）：每段生成 n 个段内随机 IP
#   v4 数值运算（/24 避开 .0/.255）；v6 纯字符串运算（128 位超 awk 精度）
EXPAWK='
function h2d(s,   i,c,r) { r=0; for(i=1;i<=length(s);i++){c=index("0123456789abcdef",tolower(substr(s,i,1)))-1; r=r*16+c} return r }
function pad4(s) { while (length(s) < 4) s = "0" s; return s }
function expand6(a,   p,nl,nr,i,out) {
    for (i=1;i<=8;i++) g[i]="0000"
    p = index(a, "::")
    if (p > 0) {
        nl = split(substr(a,1,p-1), L, ":"); nr = split(substr(a,p+2), R, ":")
        for (i=1;i<=nl;i++) g[i] = pad4(tolower(L[i]))
        for (i=1;i<=nr;i++) g[8-nr+i] = pad4(tolower(R[i]))
    } else {
        nl = split(a, L, ":")
        if (nl != 8) return ""
        for (i=1;i<=nl;i++) g[i] = pad4(tolower(L[i]))
    }
    out = ""
    for (i=1;i<=8;i++) out = out g[i]
    return (length(out) == 32) ? out : ""
}
BEGIN { srand(h2d(hx)) }
{
    split($0, a, "/")
    plen = a[2] + 0
    if (fam == 4) {
        if (plen >= 32) { print a[1]; next }
        split(a[1], o, ".")
        size = 2 ^ (32 - plen)
        base = o[1]*16777216 + o[2]*65536 + o[3]*256 + o[4]
        base = int(base / size) * size
        if (plen == 24) { lo = 1; hi = 254 }
        else { lo = 0; hi = size - 1 }
        cnt = 0; seen = 0
        while (cnt < n && seen < n * 10) {
            seen++
            key = base + int(rand() * (hi - lo + 1)) + lo
            if ((NR "." key) in got) continue
            got[NR "." key] = 1; cnt++
            printf "%d.%d.%d.%d\n", int(key/16777216)%256, int(key/65536)%256, int(key/256)%256, key%256
        }
        next
    }
    full = expand6(a[1])
    if (full == "" || plen > 128 || plen < 48) next
    keep = int(plen / 4); part = plen % 4
    cnt = 0; tries = 0
    while (cnt < n && tries < n * 10) {
        tries++
        out = substr(full, 1, keep)
        for (j = keep + 1; j <= 32; j++) {
            d = int(rand() * 16)
            if (j == keep + 1 && part > 0) {
                pow = 2 ^ part
                d = int(h2d(substr(full, j, 1)) / pow) * pow + int(rand() * pow)
            }
            out = out substr("0123456789abcdef", d + 1, 1)
        }
        key = ""
        for (j = 1; j <= 8; j++) key = key substr(out, (j-1)*4+1, 4) ":"
        if (key in got) continue
        got[key] = 1; cnt++
        res = ""
        for (j = 1; j <= 8; j++) res = res substr(out, (j-1)*4+1, 4) (j < 8 ? ":" : "")
        print res
    }
}'
expand_segs() {
    : > "$3"; EXPOUT=0
    [ "$2" -gt 0 ] && [ -s "$1" ] || return 0
    RSEEDX=$(head -c 8 /dev/urandom 2>/dev/null | md5sum 2>/dev/null | cut -c1-8)
    [ -z "$RSEEDX" ] && RSEEDX="1a2b3c4d"
    grep -E "$SEGRE" "$1" 2>/dev/null | sort -u \
        | awk -v fam="$FAM" -v n="$2" -v hx="$RSEEDX" "$EXPAWK" > "$3" 2>/dev/null
    EXPOUT=$(grep -c . "$3" 2>/dev/null); [ -z "$EXPOUT" ] && EXPOUT=0
}

# 1e. 总 CIDR 池 = 历史段 + 订阅抽段 + 文件段，去重后整池统一展开 IPS_PER_SEG 个 IP
cat "$TMP/.seg.hist" "$TMP/.seg.pick" "$TMP/.seg.file.norm" 2>/dev/null \
    | grep -E "$SEGRE" | sort -u > "$TMP/.seg.all"
SEGALL=$(grep -c . "$TMP/.seg.all" 2>/dev/null); [ -z "$SEGALL" ] && SEGALL=0
expand_segs "$TMP/.seg.all" "$IPS_PER_SEG" "$TMP/.seg.exp"
EXPCNT=$EXPOUT

# 1f. 明确 IP:端口 通道：纯 IP 补 BEST_PORT 打底 → 历史端口 → 文件/订阅显式端口（后者覆盖前者）
awk -v p="$BEST_PORT" '{print $1, p}' "$TMP/.ips.file" "$TMP/.ips.sub" 2>/dev/null > "$TMP/.fixed.pp"
cat "$TMP/.hist.pp" >> "$TMP/.fixed.pp"
cat "$TMP/.pp.file" "$TMP/.pp.sub" >> "$TMP/.fixed.pp"
FIXEDCNT=$(grep -c . "$TMP/.fixed.pp" 2>/dev/null); [ -z "$FIXEDCNT" ] && FIXEDCNT=0

# 1g. 池组装 + 端口映射
{ cat "$TMP/.seg.exp" 2>/dev/null; awk '{print $1}' "$TMP/.fixed.pp" 2>/dev/null; } \
    | grep -E "$POOLRE" | sort -u > "$TMP/pool.txt"
PCNT=$(grep -c . "$TMP/pool.txt" 2>/dev/null); [ -z "$PCNT" ] && PCNT=0
: > "$TMP/.ports.raw"
awk -v p="$BEST_PORT" '{print $0, p}' "$TMP/pool.txt" >> "$TMP/.ports.raw"
cat "$TMP/.fixed.pp" >> "$TMP/.ports.raw"
awk '{ m[$1]=$2 } END { for (i in m) print i, m[i] }' "$TMP/.ports.raw" | sort > "$TMP/pool.ports"
PGRPS=$(awk '{print $2}' "$TMP/pool.ports" | sort -u | grep -c .)
[ -z "$PGRPS" ] && PGRPS=0
PGRP_DIST=$(awk '{print $2}' "$TMP/pool.ports" | sort | uniq -c | awk '{printf "%s:%s条 ", $2, $1}')
echo "[$(date '+%m-%d %H:%M:%S')]池构建：明确IP $FIXEDCNT 个（历史 $HISTIPCNT + 文件/订阅显式与纯IP $((FIXEDCNT - HISTIPCNT))）｜ CIDR 池 $SEGALL 段（历史段 $HISTSEGCNT + 订阅抽段 $PICKED + 文件段 $FILESEGCNT）→ 展开 $EXPCNT 个 IP ｜ pool.txt 共 $PCNT 行 ｜ 端口组 $PGRPS 个（默认 $BEST_PORT）：$PGRP_DIST" >> "$LOG"
rm -f "$TMP/.seg.file" "$TMP/.ips.file" "$TMP/.pp.file" "$TMP/.seg.sub" "$TMP/.ips.sub" \
      "$TMP/.pp.sub" "$TMP/.seg.sub.norm" "$TMP/.seg.sub.norm.tmp" "$TMP/.seg.file.norm" \
      "$TMP/.seg.excl" "$TMP/.seg.rest" "$TMP/.seg.pick" "$TMP/.seg.hist" "$TMP/.seg.all" \
      "$TMP/.seg.exp" "$TMP/.hist.pp" "$TMP/.fixed.pp" "$TMP/.ports.raw"

if [ "$PCNT" -eq 0 ]; then
    echo "[$(date '+%m-%d %H:%M:%S')]池为空（细分段源失效且无历史），本轮退出，$RESULT_FILE 保留上次值" >> "$LOG"
    tail -"$LOG_KEEP_LINES" "$LOG" > "$LOGTMP" 2>/dev/null && mv "$LOGTMP" "$LOG"
    exit 1
fi

# ---- 2. HTTPing 延迟测速（两段式）：先 t=1 剔死 IP，再对幸存者做 t=LAT_TRYS 次取平均 ----
# 第一段用放宽上限（SELF_LAT+60）避免单次探测抖动误杀，第二段用严格上限 + -tlr 丢包门槛。
# -p 0：只是"控制台显示条数"（不是端口探测间隔），0 = 不打印表格，CSV 照常写入。
# 内存兜底：路由器常驻进程占大部分内存，cfst 大规模启动时 Go runtime
# 可能 "out of memory allocating heap arena map" 崩溃；每轮扫描前先释放 page cache。
PASS1_LAT=$((SELF_LAT + 60))
ROUND=0
CNT=0
FATAL=0
OOMHIT=0
while :; do
    ROUND=$((ROUND + 1))
    sync 2>/dev/null; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
    rm -f "$TMP/.lat.csv" "$TMP/.lat1.csv" "$TMP/.lat1.ports"
    : > "$TMP/cfst_run.log"
    # 第一段：按端口分组粗筛（组内 -tp 该端口；合并 CSV 末列记录端口）
    lat_scan "$TMP/pool.ports" "$LAT_TIMEOUT" "$PASS1_LAT" "" "$TMP/.lat1.csv" "$TMP/cfst_run.log"
    RC=$?
    # 启动期 OOM：Go runtime 拿不到堆内存时二进制会立刻带栈退出，此时轮转 30 次毫无意义
    if [ "$RC" -ne 0 ] && grep -q "out of memory" "$TMP/cfst_run.log" 2>/dev/null; then
        OOMHIT=$((OOMHIT + 1))
        echo "[$(date '+%m-%d %H:%M:%S')]cfst 启动期内存不足（heap arena map），第 $OOMHIT 次；并发 $LAT_THREAD → $OOM_THREAD 后重试" >> "$LOG"
        [ "$OOMHIT" -ge 2 ] && {
            echo "[$(date '+%m-%d %H:%M:%S')]内存不足连续 $OOMHIT 次，放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
            tail -30 "$TMP/cfst_run.log" >> "$LOG" 2>/dev/null
            tail -"$LOG_KEEP_LINES" "$LOG" > "$LOGTMP" 2>/dev/null && mv "$LOGTMP" "$LOG"
            exit 1
        }
        LAT_THREAD="$OOM_THREAD"
        sleep 10
        continue
    fi
    awk -F, -v are="$ARE" 'NR>1 && $1 ~ are {print $1" "$NF}' "$TMP/.lat1.csv" 2>/dev/null > "$TMP/.lat1.ports"
    P1CNT=$(grep -c . "$TMP/.lat1.ports" 2>/dev/null); [ -z "$P1CNT" ] && P1CNT=0
    # 第二段：幸存者复测（t=LAT_TRYS 次取平均 + 丢包上限 LAT_LOSS）
    if [ "$RC" -eq 0 ] && [ "$P1CNT" -gt 0 ]; then
        lat_scan "$TMP/.lat1.ports" "$LAT_TRYS" "$SELF_LAT" "$LAT_LOSS" "$TMP/.lat.csv" "$TMP/cfst_run.log"
        RC=$?
    fi
    CNT=$(awk -F, -v are="$ARE" 'NR>1 && $1 ~ are {n++} END{print n+0}' "$TMP/.lat.csv" 2>/dev/null)
    [ -z "$CNT" ] && CNT=0
    [ $RC -eq 0 ] && [ "$CNT" -gt 0 ] && break
    if [ "$ROUND" -ge "$MAX_SCAN_ROUNDS" ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]延迟测速连续 $ROUND 轮失败，放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
        tail -30 "$TMP/cfst_run.log" >> "$LOG" 2>/dev/null
        tail -"$LOG_KEEP_LINES" "$LOG" > "$LOGTMP" 2>/dev/null && mv "$LOGTMP" "$LOG"
        exit 1
    fi
    echo "[$(date '+%m-%d %H:%M:%S')]第 $ROUND 轮延迟测速无结果（第一段 $P1CNT 个候选、退出码 $RC），探测 429 状态" >> "$LOG"
    if ! wait_429_clear "$LAT_URL"; then
        echo "[$(date '+%m-%d %H:%M:%S')]429 等待超限，放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
        tail -"$LOG_KEEP_LINES" "$LOG" > "$LOGTMP" 2>/dev/null && mv "$LOGTMP" "$LOG"
        exit 1
    fi
    FATAL=$((FATAL + 1))
    if [ "$FATAL" -ge 3 ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]端点无 429 仍连续 $FATAL 轮失败，疑似致命问题（二进制/段源/网络），放弃本轮" >> "$LOG"
        tail -30 "$TMP/cfst_run.log" >> "$LOG" 2>/dev/null
        tail -"$LOG_KEEP_LINES" "$LOG" > "$LOGTMP" 2>/dev/null && mv "$LOGTMP" "$LOG"
        exit 1
    fi
    echo "[$(date '+%m-%d %H:%M:%S')]端点未被限流，开始第 $((ROUND + 1)) 轮重扫" >> "$LOG"
done
# 多端口组时 .lat.csv 的组间顺序是端口号序而非延迟序（组内 cfst 已按延迟升序），
# 这里按延迟列做全局升序重排，保证 3a 候选挑选（跳超额凑 DL_TOPN）严格按延迟优先级进行。
# busybox 的 sort -k 静默无效，沿用"字段换位 + sort -n 再换回"的写法
LAT_SORTED="$TMP/.lat.sorted"
awk -F, 'NR==1{print;next}{print $5"|"$0}' "$TMP/.lat.csv" 2>/dev/null \
    | sort -t"|" -n \
    | awk -F"|" '{sub(/^[^|]*\|/,"");print}' > "$LAT_SORTED" 2>/dev/null \
    && [ -s "$LAT_SORTED" ] && mv "$LAT_SORTED" "$TMP/.lat.csv"
rm -f "$LAT_SORTED"
echo "[$(date '+%m-%d %H:%M:%S')]延迟测速完成（第 $ROUND 轮，两段式 t=1→t=$LAT_TRYS、丢包≤$LAT_LOSS）：粗筛幸存 $P1CNT 个 → 精测延迟 $CNT 个候选（<$SELF_LAT ms），按段≤$DIV_SEG_MAX/机场≤$DIV_COLO_MAX 上限挑 $DL_TOPN 个进入快筛" >> "$LOG"
rm -f "$TMP/.lat1.csv" "$TMP/.lat1.ports"
# cfst 进度条用 \r 覆写无换行，两段式会让 cfst_run.log 涨到 ~100KB/轮；只保留最后 20KB
tail -c 20000 "$TMP/cfst_run.log" > "$TMP/.c.tmp" 2>/dev/null && mv "$TMP/.c.tmp" "$TMP/cfst_run.log"


# ---- 3. 下载闸门 + 4a 快筛：每个候选 1 次 x 1MB（只做淘汰门槛，不参与定序） ----
if ! wait_429_clear "$DL_URL" 1; then
    echo "[$(date '+%m-%d %H:%M:%S')]下载源 429 等待超限，放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
    tail -"$LOG_KEEP_LINES" "$LOG" > "$LOGTMP" 2>/dev/null && mv "$LOGTMP" "$LOG"
    exit 1
fi
FASTTMP="$TMP/.fast.tmp"
: > "$FASTTMP"
: > "$TMP/.bytes"   # 流量计数从快筛开始（含快筛 + 精测 + 重试），轮末统计后删除
N=0
# ---- 3a. 快筛候选（两步）----
# ① 机场白名单 = 硬闸门：候选拆成"白名单内"和"白名单外"两份（各自保持延迟序），
#    只有白名单内的参与挑选；白名单外的仅当白名单内凑不满 DL_TOPN 时才按延迟补位
# ② 段筛 + 机场筛（只在白名单内做）：同一段（v4 /24、v6 /48）最多 DIV_SEG_MAX 条、
#    同机场最多 DIV_COLO_MAX 条，三级放宽（严格 → 段+1/机场+2 → 无条件）先在白名单内凑满——
#    不会因为"某个机场被上限卡住"就把白名单外的机场放进来
WLSEL="$TMP/.fast.wl"
REST="$TMP/.fast.rest"
# 先无条件清空两份候选文件：awk 的 `print > file` 只在首次写入该文件时截断，
# 若本轮某一类候选为 0（如白名单内一个都没有），文件会残留上一轮内容，
# 段筛就会把上一轮的 IP 当成候选
: > "$WLSEL"
: > "$REST"
awk -F, -v are="$ARE" 'NR>1 && $1 ~ are {print $1"|"$5"|"$7"|"$NF}' "$TMP/.lat.csv" \
    | awk -F'|' -v allow="$COLO_ALLOW" -v wf="$WLSEL" -v rf="$REST" '
    BEGIN {
        wn = 0
        if (allow != "") {
            n = split(allow, a, ",")
            for (i = 1; i <= n; i++) {
                gsub(/^[ \t]+/, "", a[i]); gsub(/[ \t]+$/, "", a[i])
                if (a[i] == "") continue
                wl[toupper(a[i])] = 1; wn++
            }
        }
    }
    { if (wn == 0 || toupper($3) in wl) print > wf; else print > rf }
    END { close(wf); close(rf) }
    '

FAST_SEL="$TMP/.fast.sel"
awk -F"|" -v fam="$FAM" -v sm="$DIV_SEG_MAX" -v cm="$DIV_COLO_MAX" -v tn="$DL_TOPN" "$SEGKEYAWK"'
{
    if (picked < tn) {
        k = segkey($1); c = $3
        if (!((k in sc) && sc[k] >= sm) && !((c in cc) && cc[c] >= cm)) {
            sc[k]++; cc[c]++; s2[k]++; c2[c]++; print; picked++; next
        }
    }
    r[++nr] = $0; rk[nr] = segkey($1); rc[nr] = $3
}
END {
    sm2 = sm + 1; cm2 = cm + 2
    for (i = 1; i <= nr && picked < tn; i++)
        if (!((rk[i] in s2) && s2[rk[i]] >= sm2) && !((rc[i] in c2) && c2[rc[i]] >= cm2)) {
            s2[rk[i]]++; c2[rc[i]]++; print r[i]; picked++; taken[i] = 1
        }
    for (i = 1; i <= nr && picked < tn; i++)
        if (!(i in taken)) { print r[i]; picked++ }
}
    ' "$WLSEL" > "$FAST_SEL" 2>/dev/null
PICKED=$(grep -c . "$FAST_SEL" 2>/dev/null); [ -z "$PICKED" ] && PICKED=0

# 白名单内凑不满时才补位（COLO_BACKFILL=0 则不补，宁缺毋滥）
FB=0
if [ "$PICKED" -lt "$DL_TOPN" ] && [ "$COLO_BACKFILL" != "0" ]; then
    NEED=$((DL_TOPN - PICKED))
    head -n "$NEED" "$REST" 2>/dev/null >> "$FAST_SEL"
    NOW=$(grep -c . "$FAST_SEL" 2>/dev/null); [ -z "$NOW" ] && NOW=0
    FB=$((NOW - PICKED))
fi
rm -f "$WLSEL" "$REST"
COLOSEL=$(cut -d'|' -f3 "$FAST_SEL" 2>/dev/null | sort | uniq -c | awk '{printf "%s×%s ", $2, $1}')
[ -z "$COLOSEL" ] && COLOSEL="（无）"
# 实际覆盖多少个不同的段：取 IP 的前 3 组（v4 用 . 分隔，v6 用 : 分隔）
if [ "$FAM" = 4 ]; then SEGDELIM=.; else SEGDELIM=:; fi
SEGSEL=$(cut -d'|' -f1 "$FAST_SEL" 2>/dev/null | cut -d"$SEGDELIM" -f1-3 | sort -u | grep -c .)
echo "[$(date '+%m-%d %H:%M:%S')]快筛候选 $((PICKED + FB)) 个（白名单：${COLO_ALLOW:-不限}；段≤$DIV_SEG_MAX、同机场≤$DIV_COLO_MAX；实际 ${SEGSEL} 个 /$SEGBITS；白名单外补位 ${FB} 个）：${COLOSEL}" >> "$LOG"
for entry in $(cat "$FAST_SEL" 2>/dev/null | grep .); do
    N=$((N + 1))
    ip="${entry%%|*}"; rest="${entry#*|}"; lat="${rest%%|*}"; rest2="${rest#*|}"
    colo="${rest2%%|*}"; port="${rest2##*|}"
    S1=$(dl_once "$FAST_URL" "$ip" "$port")
    if [ -z "$S1" ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]   快筛 [$N/$DL_TOPN] $ip：下载失败（延迟 ${lat}ms ${colo}），剔除" >> "$LOG"
        continue
    fi
    S1I=$(awk -v v="$S1" 'BEGIN{printf "%.0f", v+0}')
    MB=$(awk -v v="$S1I" 'BEGIN{printf "%.2f", v/1048576}')
    echo "[$(date '+%m-%d %H:%M:%S')]   快筛 [$N/$DL_TOPN] $ip：${MB} MB/s（延迟 ${lat}ms ${colo}）" >> "$LOG"
    # 竖线连接为单个 token（busybox 的 for/命令替换按空白分词，字段内不能有空格）
    echo "$S1I|$lat|$ip|$colo|$port" >> "$FASTTMP"
done
rm -f "$TMP/.lat.csv" "$FAST_SEL"
FCNT=$(grep -c . "$FASTTMP" 2>/dev/null); [ -z "$FCNT" ] && FCNT=0

# ---- 4a-2. 淘汰赛：快筛只做门槛、不参与定序 ----
# 规则：低于本轮快筛速度中位数 60% 的剔除；幸存不足 FAST_TOPN 时按速度补足；
#   幸存者固定按延迟优先定序（旧的 speed 模式已移除）。
# 依据：1MB 快筛与 9.1MB 精测相关性有限且系统性低估，用它排名等于让噪声决定谁进精测
MED=0; FLOOR=0
if [ "$FCNT" -gt 0 ]; then
    MED=$(awk -F'|' '{print $1}' "$FASTTMP" | sort -n \
          | awk '{a[NR]=$1} END{if(NR==0)print 0; else if(NR%2)print a[(NR+1)/2]; else print int((a[NR/2]+a[NR/2+1])/2)}')
    [ -z "$MED" ] && MED=0
    FLOOR=$((MED * 6 / 10))
fi
awk -F'|' -v f="$FLOOR" '($1 + 0) >= f' "$FASTTMP" 2>/dev/null > "$FASTTMP.pass"
KCNT=$(grep -c . "$FASTTMP.pass" 2>/dev/null); [ -z "$KCNT" ] && KCNT=0
if [ "$KCNT" -lt "$FAST_TOPN" ]; then
    sort -t"|" -rn "$FASTTMP" 2>/dev/null | head -n "$FAST_TOPN" > "$FASTTMP.pass"
    KCNT=$(grep -c . "$FASTTMP.pass" 2>/dev/null); [ -z "$KCNT" ] && KCNT=0
fi
# 固定按延迟优先定序。注意：本机 busybox v1.25 的 sort 不支持 -k 键
# （-k2,2n 静默无效），这里把延迟换到第 1 字段，用 sort -n 按整行首个数字排序，再换回来。
awk -F'|' '{print $2"|"$1"|"$3"|"$4"|"$5}' "$FASTTMP.pass" 2>/dev/null \
    | sort -t"|" -n \
    | awk -F'|' '{print $2"|"$1"|"$3"|"$4"|"$5}' > "$FASTTMP.s" 2>/dev/null
mv "$FASTTMP.s" "$FASTTMP" 2>/dev/null; rm -f "$FASTTMP.pass"
echo "[$(date '+%m-%d %H:%M:%S')]快筛淘汰：$FCNT 个有效样本，中位数 $(awk -v v="$MED" 'BEGIN{printf "%.2f", v/1048576}') MB/s，门槛 $(awk -v v="$FLOOR" 'BEGIN{printf "%.2f", v/1048576}') MB/s → 幸存 $KCNT 个，按延迟定序" >> "$LOG"

# ---- 4b. 精测：按延迟顺位取前 FAST_TOPN 名（多样性已在 3a 候选阶段生效）----
FSEL="$TMP/.fast.sel"
head -n "$FAST_TOPN" "$FASTTMP" > "$FSEL" 2>/dev/null
FSELC=$(grep -c . "$FSEL" 2>/dev/null); [ -z "$FSELC" ] && FSELC=0
echo "[$(date '+%m-%d %H:%M:%S')]快筛完成：$FCNT 个有效样本 → 按延迟顺位取 $FSELC 个进入精测（${DL_RUNS}次x9.1MB）" >> "$LOG"
if [ "$FSELC" -eq 0 ]; then
    echo "[$(date '+%m-%d %H:%M:%S')]无候选进入精测（快筛全失败），放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
    tail -"$LOG_KEEP_LINES" "$LOG" > "$LOGTMP" 2>/dev/null && mv "$LOGTMP" "$LOG"
    exit 1
fi
RANKED="$TMP/.ranked.tmp"
: > "$RANKED"
M=0
for entry in $(cat "$FSEL" | grep .); do
    M=$((M + 1))
    rest="${entry#*|}"; lat="${rest%%|*}"; rest2="${rest#*|}"; rest3="${rest2#*|}"
    ip="${rest2%%|*}"; colo="${rest3%%|*}"; port="${rest3##*|}"
    SUM=0; NS=0; FAILNOTE=""
    RUN=1
    while [ "$RUN" -le "$DL_RUNS" ]; do
        S=$(dl_once "$DL_URL" "$ip" "$port")
        if [ -z "$S" ]; then
            [ -n "$FAILNOTE" ] && FAILNOTE="$FAILNOTE "
            FAILNOTE="${FAILNOTE}样本${RUN}失败跳过"
        else
            SVAL=${S%%.*}
            [ -z "$SVAL" ] && SVAL=0
            SUM=$((SUM + SVAL)); NS=$((NS + 1))
        fi
        RUN=$((RUN + 1))
    done
    if [ "$NS" -gt 0 ]; then AVG=$((SUM / NS)); else AVG=0; fi
    MB=$(awk -v v="$AVG" 'BEGIN{printf "%.2f", v/1048576}')
    [ -n "$FAILNOTE" ] && FAILNOTE="（$FAILNOTE）"
    # 全样本失败（AVG=0）的候选不写榜
    if [ "$AVG" -le 0 ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]   精测 [$M/$FAST_TOPN] $ip：全部样本失败$FAILNOTE，剔除不写榜" >> "$LOG"
        continue
    fi
    echo "[$(date '+%m-%d %H:%M:%S')]   精测 [$M/$FAST_TOPN] $ip：${MB} MB/s（延迟 ${lat}ms ${colo}）$FAILNOTE" >> "$LOG"
    echo "$AVG $lat $ip $colo $port" >> "$RANKED"
done
rm -f "$FASTTMP" "$FSEL"
RCNT0=$(grep -c . "$RANKED" 2>/dev/null); [ -z "$RCNT0" ] && RCNT0=0
if [ "$RCNT0" -eq 0 ]; then
    echo "[$(date '+%m-%d %H:%M:%S')]精测无任何有效结果，放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
    tail -"$LOG_KEEP_LINES" "$LOG" > "$LOGTMP" 2>/dev/null && mv "$LOGTMP" "$LOG"
    exit 1
fi

# ---- 5. 排序（速度降序）→ TopN → 合并结果文件（$RESULT_FILE）+ 归档 ----
# 两栈合并模式：v6 先写（截断 + "# updated" 头部 + v6 条目），v4 追加（带 "# --- IPv4 ---" 分隔行）
# 先把本栈的条目写到临时文件，统计完再合并——避免追加后把 v6 的条目当成"自己的第 1 名"
sort -rn "$RANKED" 2>/dev/null > "$RANKED.s" && mv "$RANKED.s" "$RANKED"

# 行格式：v4  ip:端口#ip-端口-延迟ms-速度MB/s-地区
#         v6  [ip]:端口#ip-端口-延迟ms-速度MB/s-地区
# 端口取该 IP 的测速端口（显式 IP:端口 > 历史端口 > BEST_PORT），不再统一写 BEST_PORT
TMPOUT="$TMP/.out.tmp"
{
    head -$TOPN "$RANKED" | while read sp lat ip colo port; do
        mb=$(awk -v v="$sp" 'BEGIN{printf "%.2f", v/1048576}')
        [ -z "$port" ] && port="$BEST_PORT"
        if [ "$FAM" = 4 ]; then
            echo "$ip:$port#$ip-$port-${lat}ms-${mb}MB/s-$colo"
        else
            echo "[$ip]:$port#$ip-$port-${lat}ms-${mb}MB/s-$colo"
        fi
    done
} > "$TMPOUT"
rm -f "$RANKED"

RANKCNT=$(grep -c . "$TMPOUT" 2>/dev/null)
[ -z "$RANKCNT" ] && RANKCNT=0

# 第 1 名信息（用于完成日志）：只看本栈自己的条目
FIRST=$(head -1 "$TMPOUT")
if [ -n "$FIRST" ]; then
    BESTIP=$(echo "$FIRST" | awk -F"$HFS" -v f="$HIP" '{print $f}')
    BESTLAT=$(echo "$FIRST" | awk -F"$HFS" -v f="$HLAT" '{lat=$f; sub(/ms$/, "", lat); print lat}')
    BESTMB=$(echo "$FIRST" | awk -F"$HFS" -v f="$((HLAT + 1))" '{mb=$f; sub(/MB\/s$/, "", mb); print mb}')
    BESTCOLO=$(echo "$FIRST" | awk -F"$HFS" -v f="$((HLAT + 2))" '{print $f}')
fi

# 合并到结果文件：
#   v6：直接截断重写（带头部）
#   v4：本轮 v6 已写过（文件存在且 2 小时内）→ 追加；否则自建（带头部）
if [ "$FAM" = 6 ]; then
    {
        echo "# updated: $(date '+%Y-%m-%d %H:%M:%S')"
        cat "$TMPOUT"
    } > "$DIR/$RESULT_FILE"
else
    FRESH=0
    if [ -s "$DIR/$RESULT_FILE" ]; then
        FMT=$(date -r "$DIR/$RESULT_FILE" +%s 2>/dev/null || echo 0)
        AGE=$(( $(date +%s) - ${FMT:-0} ))
        [ "$AGE" -ge 0 ] && [ "$AGE" -lt 7200 ] && FRESH=1
    fi
    if [ "$FRESH" = "1" ]; then
        {
            echo "# --- IPv4 ---"
            cat "$TMPOUT"
        } >> "$DIR/$RESULT_FILE"
    else
        {
            echo "# updated: $(date '+%Y-%m-%d %H:%M:%S')"
            cat "$TMPOUT"
        } > "$DIR/$RESULT_FILE"
    fi
fi

# 归档：只存本栈自己的条目（学习机制按栈独立，不吃对方的段）
STAMP=$(date "+%Y%m%d_%H%M%S")
mkdir -p "$SDIR/history"
{
    echo "# updated: $(date '+%Y-%m-%d %H:%M:%S')"
    cat "$TMPOUT"
} > "$SDIR/history/best_$STAMP.txt"
rm -f "$TMPOUT"
ls -t "$SDIR"/history/best_*.txt 2>/dev/null | tail -n +$((KEEP + 1)) | while read f; do rm -f "$f"; done

DUR=$(( $(date +%s) - START_TS ))
# 上榜机场分布（观测多样性是否生效）：如 "LAX×3 SEA×3 LHR×3 PDX×1 "
COLO_DIST=$(grep -v '^#' "$DIR/$RESULT_FILE" 2>/dev/null | grep -oE '\-[A-Z]{3}$' | sort | uniq -c | awk '{printf "%s×%s ", substr($2,2), $1}')
# 本轮下载流量（快筛+精测实际消耗，用于观察每轮成本）
DLMB=$(awk '{s+=$1} END{printf "%.0f", s/1048576}' "$TMP/.bytes" 2>/dev/null)
[ -z "$DLMB" ] && DLMB=0
rm -f "$TMP/.bytes"
echo "[$(date '+%m-%d %H:%M:%S')]测速完成（耗时 ${DUR}s）：最优 $BESTIP（${BESTCOLO} 延迟 ${BESTLAT}ms 实测 ${BESTMB}MB/s），粗筛幸存 $P1CNT 个，延迟候选 $CNT 个，快筛 $N 个，精测 $M 个，上榜 $RANKCNT 个，下载流量 ${DLMB}MB，机场分布 ${COLO_DIST}" >> "$LOG"

# ---- 6. 日志瘦身 ----
tail -"$LOG_KEEP_LINES" "$LOG" > "$LOGTMP" 2>/dev/null && mv "$LOGTMP" "$LOG"
exit 0
