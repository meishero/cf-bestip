#!/bin/sh
# ============================================================
# CloudflareSpeedTest IPv4 定时测速 + 优选脚本（2026-11-03）
# 独立子脚本：由总调度 run.sh 调用，也可单独手动执行（不传 GitHub）
#
# 【池子构成】自建学习池 + baipiao.eu.org 细分 /24 段（每轮 20 条，共 6534 条）
#   段源（V4url.txt）每行支持：订阅 URL / CIDR 段 / 纯 IPv4 / IPv4:端口；订阅内容同样支持这三类
#   端口规则：CIDR（含段内展开 IP）与纯 IP 用 BEST_PORT；显式 IPv4:端口 用该端口
#   显式 IP:端口 全量入池（不参与 IP_PICK 抽样），保证指定的 IP+端口组合一定被测
#   结果文件每行写该 IP 实际测速用的端口（不再是统一 BEST_PORT）
#   注意：cfst 对 IPv4 每条段只产出 1 个随机 IP，故入池段会先被脚本展开为
#   V4_IPS_PER_SEG 个段内随机 IP（真实随机种子、段内去重），补足候选量
#   - 前缀级自学习（滑动窗口）：最近 LEARN_WINDOW 份历史 best 的 IP 按 /24 前缀计数，
#     反复产出好 IP 的优质段强制入池（利用），过时段自动滑出紧跟 CF 变化；其余名额随机抽（探索），
#     且避开最近已探索段扩大覆盖；最近一轮上榜 IP 直接复测（连续性保障）
#   - HTTPing 目标 = cp.cloudflare.com/generate_204（captive portal 检测域，无 bot 防护基本不限流；www.cloudflare.com 有 WAF 会拦 Go 客户端，勿用）
#   - 下载目标 = 公共 CDN 大文件（testingcf.jsdelivr.net 9.1MB + cdnjs.cloudflare.com 3.6MB，
#     均为 CF 边缘接入、可 --resolve 强制 IP、无测速限流）；启动时 HEAD 预检，
#     任一不可用自动回退官方 speed.cloudflare.com/__down
#
# 【流程】
# 1. 构建池 pool.txt = 自建池（最近一轮 best 的上榜 IP，延迟<SELF_LAT，直接复测保连续性）
#    + 学习段（最近 LEARN_WINDOW 份历史 best 的 /24 前缀产出好 IP >=SELF_MIN 次的优质段，最多 LEARN_MAX）
#    + 随机段（从 6534 条中随机抽补足，避开最近已探索段扩大覆盖，每条段再展开 200 个段内随机 IP）
# 1a-2 段归一化（与 v6 同构，基准 /24）：细于 /24 原样保留；/20~/23 展开为
#    对应 /24 行（最多 16 条）参与去重与学习匹配；粗于 /20（/16 /13 等）
#    展开量过大（256~65536 条）跳过并记日志
# 2. HTTPing 延迟测速两段式：t=1 粗扫（上限 SELF_LAT+60）→ 幸存者 t=LAT_TRYS 次取平均
#    + 丢包上限 LAT_LOSS（上限 SELF_LAT）；失败则等 429 解除后重扫（上限 30 轮防死转）
# 3. 下载闸门：探测下载 URL，429 等到解除才开测
# 4. 下载实测三阶段：
#    4a-1 候选筛选：延迟测速后先按机场白名单排序，再做段筛/机场筛（DIV_SEG_MAX / DIV_COLO_MAX）
#         选出 DL_TOPN 个进快筛——【v5】多样性在这一步生效，只决定"测谁"，不参与最终排名
#    4a-2 快筛：DL_TOPN 个每个下载 1 次 x 1MB，低于本轮速度中位数 60% 的剔除，
#         幸存者按 PICK_MODE 定序（lat=延迟优先 / speed=速度优先）
#    4b 精测：按顺位取前 FAST_TOPN 个，每个下载 DL_RUNS 次 x 9.1MB 取平均；全样本失败剔除
#    任何一次失败（429 / 超时 / 5xx）重试，单次样本重试上限 DL_RETRY 次
#    【v2】速度口径改为"稳态速度" = 下载量/(总耗时-首字节耗时)，剔除握手与慢启动，
#       修正原 speed_download 口径 15%~70% 的系统性低估
# 5. 排序：下载速度降序，取前 TOPN → 追加到合并结果文件（config.txt 的 RESULT_FILE）
#    行格式：ip:<实际测速端口>#ip-<端口>-延迟ms-速度MB/s-地区（IPv4 不带方括号）
#    例：104.16.10.126:2053#104.16.10.126-2053-212ms-5.45MB/s-LAX
#    history/（结果归档，反哺自建学习池 + 段级学习）
#
# 【配置】全部参数已迁移至 /data/cfst/config.txt 统一维护
#   （v6/v4 独立配置段 + 三个总开关：GH_UPLOAD_ENABLE / V6_ENABLE / V4_ENABLE）
# 【参数速查】（数量类配额已与 v6 版对齐，统一见 config.txt）
#   每轮 20 段（每段展开 200 个随机 IP ≈ 4000 个段候选）/ 延迟候选取前 DL_TOPN /
#   快筛 1MB x 1 次 / 精测 9.1MB x DL_RUNS 次
#   每轮下载流量 ≈ DL_TOPNx1MB + FAST_TOPNxDL_RUNSx9.1MB（轮末日志会打印实际值）
#   429 重试上限 3 次/样本；下载锁 = PID 存活检测（防叠跑）
# ============================================================
PATH=/usr/sbin:/usr/bin:/sbin:/bin:$PATH

DIR=/data/cfst
V4DIR="$DIR/v4"
mkdir -p "$V4DIR"
cd "$DIR" || exit 1

# ---- 配置加载：所有参数统一在 /data/cfst/config.txt 维护 ----
CFG="$DIR/config.txt"
if [ ! -f "$CFG" ] || ! sh -n "$CFG" 2>/dev/null; then
    echo "[$(date '+%m-%d %H:%M:%S')]v4 退出：config.txt 缺失或语法错误，拒绝加载" >> "$V4DIR/run.log" 2>/dev/null
    exit 1
fi
. "$CFG"
# 总开关双保险：IPv4 未启用时静默退出
[ "$V4_ENABLE" = "1" ] || exit 0

# 将 config.txt 的 v4 配置映射到脚本内部变量
KEEP="$V4_KEEP"; TOPN="$V4_TOPN"; DL_TOPN="$V4_DL_TOPN"; FAST_TOPN="$V4_FAST_TOPN"
RESULT_FILE="${RESULT_FILE:-best_ip_dianxin.txt}"
SEG_PICK="$V4_SEG_PICK"; LEARN_MAX="$V4_LEARN_MAX"; SELF_MIN="$V4_SELF_MIN"; SELF_LAT="$V4_SELF_LAT"
LEARN_WINDOW="$V4_LEARN_WINDOW"; [ -z "$LEARN_WINDOW" ] && LEARN_WINDOW=24
AVOID_KEEP="$V4_AVOID_KEEP"; [ -z "$AVOID_KEEP" ] && AVOID_KEEP=48
MAX_SCAN_ROUNDS="$V4_MAX_SCAN_ROUNDS"; LAT_URL="$V4_LAT_URL"; FAST_URL="$V4_FAST_URL"
DL_URL="$V4_DL_URL"; DL_MAXTIME="$V4_DL_MAXTIME"; DL_RETRY="$V4_DL_RETRY"; IP_PICK="$V4_IP_PICK"
DL_RUNS="$V4_DL_RUNS"; [ -z "$DL_RUNS" ] && DL_RUNS=2
WAIT_MAX="$V4_429_WAIT_MAX"; BACKOFF_ENABLE="$V4_BACKOFF_ENABLE"
BACKOFF_BASE="$V4_BACKOFF_BASE"; [ -z "$BACKOFF_BASE" ] && BACKOFF_BASE=120
BACKOFF_CAP="$V4_BACKOFF_CAP"; [ -z "$BACKOFF_CAP" ] && BACKOFF_CAP=600
IPS_PER_SEG="$V4_IPS_PER_SEG"; [ -z "$IPS_PER_SEG" ] && IPS_PER_SEG=5
LOCAL_IPS_PER_SEG="$V4_LOCAL_IPS_PER_SEG"; [ -z "$LOCAL_IPS_PER_SEG" ] && LOCAL_IPS_PER_SEG=20
LAT_TIMEOUT="$V4_LAT_TIMEOUT"; [ -z "$LAT_TIMEOUT" ] && LAT_TIMEOUT=1
LAT_THREAD="$V4_LAT_THREAD"; [ -z "$LAT_THREAD" ] && LAT_THREAD=32
DIV_SEG_MAX="$V4_DIV_SEG_MAX"; [ -z "$DIV_SEG_MAX" ] && DIV_SEG_MAX=2
DIV_COLO_MAX="$V4_DIV_COLO_MAX"; [ -z "$DIV_COLO_MAX" ] && DIV_COLO_MAX=3
COLO_ALLOW="$V4_COLO_ALLOW"
COLO_BACKFILL="$V4_COLO_BACKFILL"; [ -z "$COLO_BACKFILL" ] && COLO_BACKFILL=1
# 学习复测每学习段最多复测的精确 IP 数（v4 复用 v6 定向值；config 无 V4_TGT_PER_IP 时默认 25）
TGT_PER_IP="${V4_TGT_PER_IP:-25}"; [ -z "$TGT_PER_IP" ] && TGT_PER_IP=25
SPEED_PASS="$V4_SPEED_PASS"; [ -z "$SPEED_PASS" ] && SPEED_PASS=8
LAT_TRYS="$V4_LAT_TRYS"; [ -z "$LAT_TRYS" ] && LAT_TRYS=4
LAT_LOSS="$V4_LAT_LOSS"; [ -z "$LAT_LOSS" ] && LAT_LOSS=0.2
PICK_MODE="$V4_PICK_MODE"; [ -z "$PICK_MODE" ] && PICK_MODE=lat
OOM_THREAD="$V4_OOM_THREAD"; [ -z "$OOM_THREAD" ] && OOM_THREAD=24
SRC_CONNECT_TIMEOUT="${SRC_CONNECT_TIMEOUT:-8}"
SRC_FETCH_TIMEOUT="${SRC_FETCH_TIMEOUT:-30}"
SRC_RETRY="${SRC_RETRY:-2}"
PRECHECK_TIMEOUT="${PRECHECK_TIMEOUT:-12}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-15}"
DL_CONNECT_TIMEOUT="${DL_CONNECT_TIMEOUT:-5}"
LOG_KEEP_LINES="${LOG_KEEP_LINES:-500}"

LOG="$V4DIR/run.log"
START_TS=$(date +%s)

# 默认测速端口：只接受单个合法端口（纯数字、1~65535）；留空或非法一律回退 443。
# 用于所有"未显式指定端口"的条目（CIDR 段、段内展开 IP、纯 IP、订阅里的纯 IP）。
# 显式写 IP:端口 的条目按各自端口测速，不受此值影响；结果文件写实际测速端口。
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
# 匹配用 basename（run_v4\.sh）：绝对路径与相对路径启动都认，避免误判死锁。
LOCK="$V4DIR/.run.lock"
if [ -f "$LOCK" ]; then
    OLD_PID=$(cat "$LOCK" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null \
       && grep -q "run_v4\.sh" "/proc/$OLD_PID/cmdline" 2>/dev/null; then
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
# 退避：BACKOFF_ENABLE=1 时重探间隔 120→240→480→600(封顶)秒，否则固定 120 秒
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
        if [ "$BACKOFF_ENABLE" = "1" ]; then
            case $WT in 1) SLP=$BACKOFF_BASE;; 2) SLP=$((BACKOFF_BASE*2));; 3) SLP=$((BACKOFF_BASE*4));; *) SLP=$BACKOFF_CAP;; esac
        else
            SLP=$BACKOFF_BASE
        fi
        echo "[$(date '+%m-%d %H:%M:%S')]  目标 $1 被 429 限流，等待 ${SLP}s 后重探（累计 ${WELAPSED}s/${WAIT_MAX}s）" >> "$LOG"
        sleep "$SLP"
    done
}

# 单次下载（429 与网络失败都重试，上限 DL_RETRY 次）：参数1=URL 参数2=IP
# 【v2】输出"稳态速度"(B/s) = 下载量 / (总耗时 - 首字节耗时)：curl 的 %{speed_download}
#   把 TCP/TLS 握手与首包等待算进分母，实测系统性低估 15%（9MB 样本）~70%（1MB 快筛样本）。
# 【v2】除 429 外的失败（000 超时 / 5xx）也重试，不再当成 0 MB/s 样本写进榜单。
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
        RESP=$(curl -k -o /dev/null -s \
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
                if [ "$BACKOFF_ENABLE" = "1" ]; then
                    case $TRY in 1) SLP=$BACKOFF_BASE;; 2) SLP=$((BACKOFF_BASE*2));; *) SLP=$((BACKOFF_BASE*4));; esac
                else
                    SLP=$BACKOFF_BASE
                fi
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
        [ -n "$SIZE" ] && echo "$SIZE" >> "$V4DIR/.bytes"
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
        awk -v p="$GRP_P" '$2==p{print $1}' "$PP" > "$V4DIR/.grp.ips"
        [ -s "$V4DIR/.grp.ips" ] || continue
        rm -f "$V4DIR/.grp.csv"
        if [ -n "$TLR" ]; then
            "$DIR/cfst" -f "$V4DIR/.grp.ips" -httping -tp "$GRP_P" -n "$LAT_THREAD" -t "$TRYS" -dd -p 0 \
                -url "$LAT_URL" -httping-code 204 -tl "$TL" -tlr "$TLR" -o "$V4DIR/.grp.csv" \
                >> "$CLOG" 2>&1
        else
            "$DIR/cfst" -f "$V4DIR/.grp.ips" -httping -tp "$GRP_P" -n "$LAT_THREAD" -t "$TRYS" -dd -p 0 \
                -url "$LAT_URL" -httping-code 204 -tl "$TL" -o "$V4DIR/.grp.csv" \
                >> "$CLOG" 2>&1
        fi
        awk -F, -v p="$GRP_P" 'NR>1 && $1 ~ /^[0-9]+\./ {print $0","p}' "$V4DIR/.grp.csv" >> "$OUTCSV" 2>/dev/null
        [ -s "$V4DIR/.grp.csv" ] && GRP_OK=0
        rm -f "$V4DIR/.grp.csv" "$V4DIR/.grp.ips"
    done
    return $GRP_OK
}

echo "[$(date '+%m-%d %H:%M:%S')]===== 开始 IPv4 测速（/24 段级学习/两阶段下载/Top10） =====" >> "$LOG"

# ---- 1. 构建测速池 pool.txt = 自建池 + 学习段 + 随机段 ----
SEGCNT=0; PICKED=0; LEARNED=0; SCNT=0; LOCALCNT=0
# 1a. 段源处理：V4url.txt 每行可以是 订阅 URL / CIDR 段 / 纯 IPv4 / IPv4:端口；
#     订阅拉回来的内容同样按这三类分流（支持 IP:端口#备注，如 1.2.3.4:443#JP）
#     端口规则：CIDR 与纯 IP → BEST_PORT；IP:端口 → 该显式端口
#     IP:端口 全量入池（不参与 IP_PICK 抽样），保证显式组合一定被测
: > "$V4DIR/.seg.all"; : > "$V4DIR/.seg.local"; : > "$V4DIR/.ips.all"
: > "$V4DIR/.ips.explicit"; : > "$V4DIR/.local.raw"; : > "$V4DIR/.sub.raw"
rm -f "$V4DIR/.fetch.ok"
if [ -f "$DIR/V4url.txt" ]; then
    grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$DIR/V4url.txt" | while read SU; do
        [ -n "$SU" ] || continue
        case "$SU" in
            http://*|https://*)
                r=0
                while [ "$r" -le "$SRC_RETRY" ]; do
                    curl -s -k --connect-timeout "$SRC_CONNECT_TIMEOUT" --max-time "$SRC_FETCH_TIMEOUT" "$SU" > "$V4DIR/.fetch.raw" 2>/dev/null
                    [ -s "$V4DIR/.fetch.raw" ] && break
                    r=$((r + 1))
                    [ "$r" -le "$SRC_RETRY" ] && sleep 2
                done
                if [ -s "$V4DIR/.fetch.raw" ]; then
                    cat "$V4DIR/.fetch.raw" >> "$V4DIR/.sub.raw"
                    touch "$V4DIR/.fetch.ok"
                else
                    echo "[$(date '+%m-%d %H:%M:%S')]  订阅源拉取失败（重试 $SRC_RETRY 次后仍空）：$SU" >> "$LOG"
                fi
                rm -f "$V4DIR/.fetch.raw"
                ;;
            *)
                echo "$SU" >> "$V4DIR/.local.raw"
                ;;
        esac
    done
fi
# 统一分类：$1=输入文件 $2=CIDR 输出 $3=纯 IP 输出 $4=显式 IP:端口 输出
classify_v4() {
    awk -v segf="$2" -v ipf="$3" -v ppf="$4" -v def="$BEST_PORT" '
    {
        line = $0
        sub(/\r$/, "", line)
        gsub(/^[ \t]+/, "", line); gsub(/[ \t]+$/, "", line)
        if (line == "" || substr(line, 1, 1) == "#") next
        # 行内备注：IP:端口#JP 这类，剥掉 # 及其后内容
        if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+#/)
            sub(/#.*$/, "", line)
        if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) { print line >> segf; next }
        if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$/) {
            split(line, a, ":"); p = a[2] + 0
            if (p < 1 || p > 65535) p = def
            print a[1], p >> ppf; next
        }
        if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { print line >> ipf; next }
    }
    END { close(segf); close(ipf); close(ppf) }
    ' "$1"
}
# 本地直写：CIDR → .seg.local（确定性进池）；纯 IP / IP:端口 → IP 通道
classify_v4 "$V4DIR/.local.raw" "$V4DIR/.seg.local" "$V4DIR/.ips.all" "$V4DIR/.ips.explicit"
# 订阅内容：CIDR → .seg.all（参与随机抽段）；纯 IP / IP:端口 → IP 通道
if [ -s "$V4DIR/.sub.raw" ]; then
    classify_v4 "$V4DIR/.sub.raw" "$V4DIR/.seg.all" "$V4DIR/.ips.all" "$V4DIR/.ips.explicit"
fi
rm -f "$V4DIR/.local.raw" "$V4DIR/.sub.raw" "$V4DIR/.fetch.raw"
# 1a-2. 段归一化：以 /24 为基准（与 v6 的 /48 归一化逻辑一致）
#   - 细于 /24（/25 /26 ... /32）：原样保留（覆盖 IP 少，cfst 段内随机取样自然变少）
#   - 粗于 /24 且 >= /20（/20 /21 /22 /23）：展开为对应的 /24 行（最多 16 条），与其他源自然去重
#   - 粗于 /20（/16 /13 /8 等）：展开量过大（256~65536 条），跳过并记日志
#   - 展开时按对齐网络地址计算（int(第三段/q)*q），容错源里未对齐的写法；sort -u 去重
if [ -s "$V4DIR/.seg.all" ]; then
    awk -F'/' '
    {
        plen = $2 + 0; addr = $1
        if (plen >= 24) { print addr "/" plen; next }
        if (plen < 20) { next }
        split(addr, o, ".")
        q = 2 ^ (24 - plen)
        s3 = int(o[3] / q) * q
        for (k = 0; k < q; k++) printf "%s.%s.%d.0/24\n", o[1], o[2], s3 + k
    }' "$V4DIR/.seg.all" 2>/dev/null > "$V4DIR/.seg.norm"
    # 统计被跳过的粗段数量（进日志）
    SKIPN=$(awk -F'/' '$2+0<20' "$V4DIR/.seg.all" 2>/dev/null | grep -c .)
    [ -z "$SKIPN" ] && SKIPN=0
    mv "$V4DIR/.seg.norm" "$V4DIR/.seg.all" 2>/dev/null
    sort -u "$V4DIR/.seg.all" > "$V4DIR/.seg.all.u" && mv "$V4DIR/.seg.all.u" "$V4DIR/.seg.all"
    [ "$SKIPN" -gt 0 ] && echo "[$(date '+%m-%d %H:%M:%S')]  归一化：$SKIPN 条粗于 /20 的段（如 /16 /13）展开量过大已跳过" >> "$LOG"
fi
# 1a-2b. 本地优选段归一化（手写 CIDR 段 = 人工优选段，与订阅段同规则归一化）
#        归一化后单独展开、确定性进池（不参与随机抽段）
if [ -s "$V4DIR/.seg.local" ]; then
    awk -F'/' '
    {
        plen = $2 + 0; addr = $1
        if (plen >= 24) { print addr "/" plen; next }
        if (plen < 20) { next }
        split(addr, o, ".")
        q = 2 ^ (24 - plen)
        s3 = int(o[3] / q) * q
        for (k = 0; k < q; k++) printf "%s.%s.%d.0/24\n", o[1], o[2], s3 + k
    }' "$V4DIR/.seg.local" 2>/dev/null | sort -u > "$V4DIR/.seg.local.norm"
    LOCALCNT=$(grep -c . "$V4DIR/.seg.local.norm" 2>/dev/null); [ -z "$LOCALCNT" ] && LOCALCNT=0
    [ "$LOCALCNT" -gt 0 ] && echo "[$(date '+%m-%d %H:%M:%S')]  本地优选段：$LOCALCNT 段（确定性进池）" >> "$LOG"
fi
# 1a-3. 段源缓存兜底：订阅源全部失败时，用上次成功拉取的缓存兜底，保持探索面稳定
#       （订阅源成功则更新缓存 .seg.cache；失败且缓存存在则合并缓存段入池）
# 只有本轮确实解析出 CIDR 段才刷新缓存；订阅全是 IP / IP:端口 时保留旧缓存，
# 避免用空段列表把上次成功的缓存覆盖掉
if [ -f "$V4DIR/.fetch.ok" ] && [ -s "$V4DIR/.seg.all" ]; then
    cp "$V4DIR/.seg.all" "$V4DIR/.seg.cache" 2>/dev/null
elif [ ! -f "$V4DIR/.fetch.ok" ] && [ -s "$V4DIR/.seg.cache" ]; then
    cat "$V4DIR/.seg.all" "$V4DIR/.seg.cache" 2>/dev/null | sort -u > "$V4DIR/.seg.all.u"
    mv "$V4DIR/.seg.all.u" "$V4DIR/.seg.all"
    echo "[$(date '+%m-%d %H:%M:%S')]  订阅源拉取失败，已用段源缓存兜底（缓存段并入池）" >> "$LOG"
fi
[ -s "$V4DIR/.seg.all" ] && SEGCNT=$(grep -c . "$V4DIR/.seg.all")
# 1b. 自建池：最近一轮 best 的上榜 IP（延迟<SELF_LAT）直接复测。
#     随机生成下 IP 不会跨轮重复，旧的"精确 IP 出现>=3 次"计数永远为 0（机制失效）；
#     连续性改为"上轮赢家直接回测"——已证明的好 IP 不丢失
#     best_*.txt 行格式：ip:<实际端口>#ip-<端口>-延迟ms-速度MB/s-地区（IPv4 无方括号）
#     用 FS="[-#]" 切分后：$2=ip、$4=延迟(ms)、$5=速度、$6=地区码
: > "$V4DIR/.p3"
LASTHIST=$(ls -t "$V4DIR"/history/best_*.txt 2>/dev/null | head -1)
[ -n "$LASTHIST" ] && \
awk -F'[-#]' -v slat="$SELF_LAT" \
    '{ ip=$2; lat=$4; sub(/ms$/, "", lat); if (ip ~ /^[0-9]+\./ && lat+0>0 && lat+0<slat) print ip }' \
    "$LASTHIST" > "$V4DIR/.p3" 2>/dev/null
[ -s "$V4DIR/.p3" ] && SCNT=$(grep -c . "$V4DIR/.p3")
# 1b-1. 前缀级段学习（滑动窗口）：只统计最近 LEARN_WINDOW 份历史（ls -t 时间倒序），
#       过时段自动滑出学习池、紧跟 CF 优选变化（不被历史累计次数软固化）。
#       按"轮次去重"——同一 /24 在同一轮最多计 1 次（避免单轮刷满污染学习）；
#       累计上榜轮次 >=SELF_MIN 的 /24 视为优质段 → 供 1c 强制入池。
#       按上榜轮次降序取 LEARN_MAX（确定性排序，取代哈希序 head）
#       WIN_FILES 供 1b-1 / 1b-2 共用（学习段统计与精确 IP 复测都只看窗口内历史）
: > "$V4DIR/.seg.learn.raw"
WIN_FILES=$(ls -t "$V4DIR"/history/best_*.txt 2>/dev/null | head -n "$LEARN_WINDOW")
# 历史 best 里记的是"当时实际测速的端口"，回读用于自建池/学习复测的端口连续性
: > "$V4DIR/.hist.ports"
[ -n "$WIN_FILES" ] && \
awk -F'[-#]' '{ ip=$2; p=$3; if (ip ~ /^[0-9]+\./ && p ~ /^[0-9]+$/ && p+0>0 && p+0<65536) print ip, p }' \
    $WIN_FILES 2>/dev/null \
    | awk '{ m[$1]=$2 } END { for (i in m) print i, m[i] }' > "$V4DIR/.hist.ports"
[ -n "$WIN_FILES" ] && \
awk -F'[-#]' -v smin="$SELF_MIN" -v slat="$SELF_LAT" '
FNR==1 { fid++ }
{ ip=$2; lat=$4; sub(/ms$/, "", lat)
  if (ip ~ /^[0-9]+\./ && lat+0>0 && lat+0<slat) {
      split(ip, o, "."); k = o[1] "." o[2] "." o[3] ".0/24"
      if (seen[k] != fid) { seen[k] = fid; cnt[k]++ }
  } }
END { for (k in cnt) if (cnt[k] >= smin) print cnt[k] " " k }' \
    $WIN_FILES > "$V4DIR/.seg.learn.raw" 2>/dev/null
sort -rn "$V4DIR/.seg.learn.raw" 2>/dev/null | head -n "$LEARN_MAX" | awk '{print $2}' > "$V4DIR/.seg.learn"
rm -f "$V4DIR/.seg.learn.raw"
# 1b-1s. 短期记忆（冷启动加速）：上轮 best 上榜 IP 的 /24 前缀直接并入学习段，
#        让"上轮赢家"下轮立刻复用，不等跨轮计数；短期记忆排前（优先），长期学习段补足到 LEARN_MAX
if [ -s "$V4DIR/.p3" ]; then
    awk '{ split($1, o, "."); print o[1] "." o[2] "." o[3] ".0/24" }' "$V4DIR/.p3" | sort -u > "$V4DIR/.seg.recent"
    cat "$V4DIR/.seg.recent" "$V4DIR/.seg.learn" 2>/dev/null \
        | awk '!seen[$0]++' | head -n "$LEARN_MAX" > "$V4DIR/.seg.learn.tmp"
    mv "$V4DIR/.seg.learn.tmp" "$V4DIR/.seg.learn"
    rm -f "$V4DIR/.seg.recent"
fi
# 1b-2. 学习段历史精确 IP 复测：命中学习段的 /24 里，历史上真实上榜过的 IP 直接复测
#      （已证明的地址比重新随机更稳）；每个学习段最多 TGT_PER_IP 个
: > "$V4DIR/.learn.ips"
if [ -s "$V4DIR/.seg.learn" ]; then
    [ -n "$WIN_FILES" ] && \
    awk -F'[-#]' -v slat="$SELF_LAT" -v maxper="$TGT_PER_IP" '
    NR==FNR { lk[$1]=1; next }
    { ip=$2; lat=$4; sub(/ms$/, "", lat)
      if (ip ~ /^[0-9]+\./ && lat+0>0 && lat+0<slat) {
          split(ip, o, "."); k = o[1] "." o[2] "." o[3] ".0/24"
          if ((k in lk) && !(ip in seen) && gotc[k] < maxper) { gotc[k]++; seen[ip]=1; print ip }
      } }
    ' "$V4DIR/.seg.learn" $WIN_FILES > "$V4DIR/.learn.ips" 2>/dev/null
fi
LIPCNT=$(grep -c . "$V4DIR/.learn.ips" 2>/dev/null); [ -z "$LIPCNT" ] && LIPCNT=0
[ "$LIPCNT" -gt 0 ] && echo "[$(date '+%m-%d %H:%M:%S')]  学习复测：$LIPCNT 个历史精确好 IP 直接入池" >> "$LOG"
# 1c. 段级学习：1b-1 的学习 key（x.y.z.0/24）本身就是 CIDR → 直接成段
#     【v3 修正】原实现只在订阅段池里"找同款"，订阅一断学习段就整体消失；
#     而学习段的语义是"历史反复上榜的段"，必须独立于订阅存在。
#     现在：① 学习 key 直接入池；② 订阅池里若也有同段（更细粒度）则合并去重。
#     注意：grep -f 空文件会匹配全部行，必须先确保模式文件非空
if [ -s "$V4DIR/.seg.learn" ]; then
    cp "$V4DIR/.seg.learn" "$V4DIR/.seg.keep"
    if [ "$SEGCNT" -gt 0 ]; then
        grep -Fxf "$V4DIR/.seg.learn" "$V4DIR/.seg.all" 2>/dev/null >> "$V4DIR/.seg.keep"
    fi
    sort -u "$V4DIR/.seg.keep" > "$V4DIR/.seg.keep.u" 2>/dev/null && mv "$V4DIR/.seg.keep.u" "$V4DIR/.seg.keep"
    LEARNED=$(grep -c . "$V4DIR/.seg.keep" 2>/dev/null); [ -z "$LEARNED" ] && LEARNED=0
    if [ "$LEARNED" -gt "$LEARN_MAX" ]; then
        head -n "$LEARN_MAX" "$V4DIR/.seg.keep" > "$V4DIR/.seg.keep.tmp"
        mv "$V4DIR/.seg.keep.tmp" "$V4DIR/.seg.keep"
        LEARNED=$LEARN_MAX
    fi
fi
# 1d. 随机抽段补足名额（排除已学习段 + 最近已探索段，扩大探索覆盖）
if [ "$SEGCNT" -gt 0 ]; then
    REMAIN=$((SEG_PICK - LEARNED))
    [ "$REMAIN" -lt 0 ] && REMAIN=0
    if [ "$REMAIN" -gt 0 ]; then
        # 先排除已学习段 → .seg.rest0
        if [ -s "$V4DIR/.seg.keep" ]; then
            grep -Fvxf "$V4DIR/.seg.keep" "$V4DIR/.seg.all" 2>/dev/null > "$V4DIR/.seg.rest0"
        else
            cp "$V4DIR/.seg.all" "$V4DIR/.seg.rest0" 2>/dev/null
        fi
        # 再排除最近 AVOID_KEEP 条已探索段（探索去重）；若排除后剩余不足 REMAIN，
        # 回退到仅排除学习段（允许重抽保量，避免段源不足导致抽样卡死）
        cp "$V4DIR/.seg.rest0" "$V4DIR/.seg.rest" 2>/dev/null
        if [ "$AVOID_KEEP" -gt 0 ] && [ -s "$V4DIR/.seg.avoid" ]; then
            grep -Fvxf "$V4DIR/.seg.avoid" "$V4DIR/.seg.rest0" 2>/dev/null > "$V4DIR/.seg.rest"
            RESTCNT=$(grep -c . "$V4DIR/.seg.rest" 2>/dev/null); [ -z "$RESTCNT" ] && RESTCNT=0
            [ "$RESTCNT" -lt "$REMAIN" ] && cp "$V4DIR/.seg.rest0" "$V4DIR/.seg.rest" 2>/dev/null
        fi
        awk -v n="$REMAIN" 'BEGIN{srand()}{print rand()"\t"$0}' "$V4DIR/.seg.rest" 2>/dev/null \
            | sort -k1,1n | head -n "$REMAIN" | cut -f2- > "$V4DIR/.seg.pick"
        PICKED=$(grep -c . "$V4DIR/.seg.pick" 2>/dev/null); [ -z "$PICKED" ] && PICKED=0
    fi
fi
SEGTOTAL=$((LEARNED + PICKED))
# 1d-3. 探索去重记录：本轮抽中的随机段追加进 .seg.avoid，保留最近 AVOID_KEEP 条
#       （滑动窗口，段被抽中后约停留 AVOID_KEEP/每轮随机段量 轮后重新可抽，扩大探索面）
if [ "$AVOID_KEEP" -gt 0 ] && [ -s "$V4DIR/.seg.pick" ]; then
    { cat "$V4DIR/.seg.avoid" "$V4DIR/.seg.pick" 2>/dev/null; } | tail -n "$AVOID_KEEP" > "$V4DIR/.seg.avoid.tmp"
    mv "$V4DIR/.seg.avoid.tmp" "$V4DIR/.seg.avoid"
fi
# 1d-2. 段展开为随机 IP：cfst 的 IPv4 算法对每条段只产出 1 个随机 IP（/24 恰好 1 个），
#       这里把每条入池段（学习段+随机段，均已被归一化为 /24 或更细）预先展开为
#       IPS_PER_SEG 个段内随机 IP（urandom 真随机种子、段内去重、避开 .0/.255），
#       让每条段贡献多个候选；粗于 /24 的段（正常已被归一化展开，此处兜底）在全段范围随机
EXPCNT=0
# 订阅段展开：学习段 + 随机段，每条 IPS_PER_SEG 个段内随机 IP
cat "$V4DIR/.seg.keep" "$V4DIR/.seg.pick" 2>/dev/null \
    | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]+$' | sort -u > "$V4DIR/.seg.exp.in"
if [ "$IPS_PER_SEG" -gt 0 ] && [ -s "$V4DIR/.seg.exp.in" ]; then
    RSEED2=$(head -c 8 /dev/urandom 2>/dev/null | md5sum 2>/dev/null | cut -c1-8)
    [ -z "$RSEED2" ] && RSEED2="4d3c2b1a"
    awk -v n="$IPS_PER_SEG" -v hx="$RSEED2" '
    function h2d(s,  i,c,r){r=0;for(i=1;i<=length(s);i++){c=index("0123456789abcdef",tolower(substr(s,i,1)))-1;r=r*16+c}return r}
    function emit(key) { printf "%d.%d.%d.%d\n", int(key/16777216)%256, int(key/65536)%256, int(key/256)%256, key%256 }
    BEGIN{srand(h2d(hx))}
    {
        split($0, a, "/")
        plen = a[2] + 0
        if (plen >= 32) { print a[1]; next }   # /32 原样保留
        split(a[1], o, ".")
        size = 2 ^ (32 - plen)
        base = o[1]*16777216 + o[2]*65536 + o[3]*256 + o[4]
        base = int(base / size) * size          # 对齐网络地址（容错未对齐写法）
        if (plen == 24) { lo = 1; hi = 254 }    # /24 避开网络地址 .0 与广播 .255
        else if (plen > 24) { lo = 0; hi = size - 1 }
        else { lo = 0; hi = size - 1 }          # 粗段兜底：全段随机
        cnt = 0; seen = 0
        while (cnt < n && seen < n * 10) {
            seen++
            key = base + int(rand() * (hi - lo + 1)) + lo
            if ((NR "." key) in got) continue
            got[NR "." key] = 1; cnt++
            emit(key)
        }
    }' "$V4DIR/.seg.exp.in" 2>/dev/null > "$V4DIR/.seg.exp"
    EXPCNT=$(grep -c . "$V4DIR/.seg.exp" 2>/dev/null); [ -z "$EXPCNT" ] && EXPCNT=0
fi
# 本地优选段展开：手写 CIDR 段（.seg.local.norm），每条 LOCAL_IPS_PER_SEG 个段内随机 IP。
# 手写段 = 人工优选段，无需大量撒网；/24 单段天然封顶 254，但多条叠加仍靠此值控制总量
LEXPCNT=0
cat "$V4DIR/.seg.local.norm" 2>/dev/null \
    | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]+$' | sort -u > "$V4DIR/.seg.exp.in.local"
if [ "$LOCAL_IPS_PER_SEG" -gt 0 ] && [ -s "$V4DIR/.seg.exp.in.local" ]; then
    RSEEDL=$(head -c 8 /dev/urandom 2>/dev/null | md5sum 2>/dev/null | cut -c1-8)
    [ -z "$RSEEDL" ] && RSEEDL="4d3c2b1a"
    awk -v n="$LOCAL_IPS_PER_SEG" -v hx="$RSEEDL" '
    function h2d(s,  i,c,r){r=0;for(i=1;i<=length(s);i++){c=index("0123456789abcdef",tolower(substr(s,i,1)))-1;r=r*16+c}return r}
    function emit(key) { printf "%d.%d.%d.%d\n", int(key/16777216)%256, int(key/65536)%256, int(key/256)%256, key%256 }
    BEGIN{srand(h2d(hx))}
    {
        split($0, a, "/")
        plen = a[2] + 0
        if (plen >= 32) { print a[1]; next }   # /32 原样保留
        split(a[1], o, ".")
        size = 2 ^ (32 - plen)
        base = o[1]*16777216 + o[2]*65536 + o[3]*256 + o[4]
        base = int(base / size) * size          # 对齐网络地址（容错未对齐写法）
        if (plen == 24) { lo = 1; hi = 254 }    # /24 避开网络地址 .0 与广播 .255
        else if (plen > 24) { lo = 0; hi = size - 1 }
        else { lo = 0; hi = size - 1 }          # 粗段兜底：全段随机
        cnt = 0; seen = 0
        while (cnt < n && seen < n * 10) {
            seen++
            key = base + int(rand() * (hi - lo + 1)) + lo
            if ((NR "." key) in got) continue
            got[NR "." key] = 1; cnt++
            emit(key)
        }
    }' "$V4DIR/.seg.exp.in.local" 2>/dev/null > "$V4DIR/.seg.exp.local"
    LEXPCNT=$(grep -c . "$V4DIR/.seg.exp.local" 2>/dev/null); [ -z "$LEXPCNT" ] && LEXPCNT=0
fi
# 1e. 外部 IP 抽样：IP 通道候选去重后随机抽 IP_PICK 条直接入池（cfst 按 /32 原样测）
IPCNT=0
if [ "$IP_PICK" -gt 0 ] && [ -s "$V4DIR/.ips.all" ]; then
    sort -u "$V4DIR/.ips.all" 2>/dev/null > "$V4DIR/.ips.u"
    RSEED=$(head -c 8 /dev/urandom 2>/dev/null | md5sum 2>/dev/null | cut -c1-8)
    [ -z "$RSEED" ] && RSEED="1a2b3c4d"
    awk -v n="$IP_PICK" -v hx="$RSEED" \
        'function h2d(s,  i,c,r){r=0;for(i=1;i<=length(s);i++){c=index("0123456789abcdef",tolower(substr(s,i,1)))-1;r=r*16+c}return r}
         BEGIN{srand(h2d(hx))}{print rand()"\t"$0}' "$V4DIR/.ips.u" 2>/dev/null \
        | sort -k1,1n | head -n "$IP_PICK" | cut -f2- > "$V4DIR/.ips.pick"
    IPCNT=$(grep -c . "$V4DIR/.ips.pick" 2>/dev/null); [ -z "$IPCNT" ] && IPCNT=0
    rm -f "$V4DIR/.ips.u"
fi
# 1e-2. 显式 IP:端口 全量入池（不抽样）：用户明确指定的 IP+端口组合必须被测
EXPLCNT=0
: > "$V4DIR/.ips.exp"
if [ -s "$V4DIR/.ips.explicit" ]; then
    awk '{print $1}' "$V4DIR/.ips.explicit" | sort -u > "$V4DIR/.ips.exp"
    EXPLCNT=$(grep -c . "$V4DIR/.ips.exp" 2>/dev/null); [ -z "$EXPLCNT" ] && EXPLCNT=0
fi
cat "$V4DIR/.seg.exp" "$V4DIR/.seg.exp.local" "$V4DIR/.learn.ips" "$V4DIR/.p3" "$V4DIR/.ips.pick" "$V4DIR/.ips.exp" 2>/dev/null \
    | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' \
    | sort -u > "$V4DIR/pool.txt"
PCNT=$(grep -c . "$V4DIR/pool.txt" 2>/dev/null)
[ -z "$PCNT" ] && PCNT=0
# 端口映射：默认端口打底 → 历史端口 → 显式端口（后写覆盖，显式优先）
: > "$V4DIR/.ports.raw"
awk -v p="$BEST_PORT" '{ print $0, p }' "$V4DIR/pool.txt" >> "$V4DIR/.ports.raw"
[ -s "$V4DIR/.hist.ports" ] && cat "$V4DIR/.hist.ports" >> "$V4DIR/.ports.raw"
[ -s "$V4DIR/.ips.explicit" ] && cat "$V4DIR/.ips.explicit" >> "$V4DIR/.ports.raw"
awk '{ m[$1]=$2 } END { for (i in m) print i, m[i] }' "$V4DIR/.ports.raw" | sort > "$V4DIR/pool.ports"
PGRPS=$(awk '{print $2}' "$V4DIR/pool.ports" | sort -u | grep -c .)
[ -z "$PGRPS" ] && PGRPS=0
PGRP_DIST=$(awk '{print $2}' "$V4DIR/pool.ports" | sort | uniq -c | awk '{printf "%s:%s条 ", $2, $1}')
echo "[$(date '+%m-%d %H:%M:%S')]池构建：订阅段池 $SEGCNT 条 ｜ 学习段 $LEARNED 段（历史，独立于订阅）+ 随机段 $PICKED 段 = $SEGTOTAL 段 ｜ 本地优选段 $LOCALCNT 段 → 展开 $EXPCNT 个段内随机 IP + 本地段展开 $LEXPCNT 个 + 学习复测 $LIPCNT 个 + 自建池 $SCNT 条 + 外部IP $IPCNT 条 + 显式端口IP $EXPLCNT 条 → pool.txt 共 $PCNT 行 ｜ 端口组 $PGRPS 个（默认 $BEST_PORT）：$PGRP_DIST" >> "$LOG"
rm -f "$V4DIR/.seg.all" "$V4DIR/.seg.local" "$V4DIR/.seg.local.norm" "$V4DIR/.seg.learn" "$V4DIR/.seg.keep" "$V4DIR/.seg.rest" "$V4DIR/.seg.rest0" "$V4DIR/.seg.pick" "$V4DIR/.seg.exp.in" "$V4DIR/.seg.exp" "$V4DIR/.seg.exp.in.local" "$V4DIR/.seg.exp.local" "$V4DIR/.learn.ips" "$V4DIR/.p3" "$V4DIR/.ips.all" "$V4DIR/.ips.pick" "$V4DIR/.ips.exp" "$V4DIR/.ports.raw"

if [ "$PCNT" -eq 0 ]; then
    echo "[$(date '+%m-%d %H:%M:%S')]池为空（细分段源失效且无历史），本轮退出，$RESULT_FILE 保留上次值" >> "$LOG"
    tail -"$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
    exit 1
fi

# ---- 2. HTTPing 延迟测速（两段式）：先 t=1 剔死 IP，再对幸存者做 t=LAT_TRYS 次取平均 ----
# 【v2】原实现 -t 1 只有单样本；-tl 300 的通过率很高，等于没筛。两段式代约为"全量 4 次"的 1/3。
#   第一段用放宽上限（SELF_LAT+60）避免单次探测抖动误杀，第二段用严格上限 + -tlr 丢包门槛。
# -p 0：只是"控制台显示条数"（不是端口探测间隔），0 = 不打印表格，CSV 照常写入。
# 内存兜底：路由器常驻进程（CrashCore 等）占 ~288MB，cfst 大规模启动时 Go runtime
# 可能 "out of memory allocating heap arena map" 崩溃；每轮扫描前先释放 page cache。
PASS1_LAT=$((SELF_LAT + 60))
ROUND=0
CNT=0
FATAL=0
OOMHIT=0
while :; do
    ROUND=$((ROUND + 1))
    sync 2>/dev/null; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
    rm -f "$V4DIR/.lat.csv" "$V4DIR/.lat1.csv" "$V4DIR/.lat1.ports"
    : > "$V4DIR/cfst_run.log"
    # 第一段：按端口分组粗筛（组内 -tp 该端口；合并 CSV 末列记录端口）
    lat_scan "$V4DIR/pool.ports" "$LAT_TIMEOUT" "$PASS1_LAT" "" "$V4DIR/.lat1.csv" "$V4DIR/cfst_run.log"
    RC=$?
    # 启动期 OOM：Go runtime 拿不到堆内存时二进制会立刻带栈退出，此时轮转 30 次毫无意义
    if [ "$RC" -ne 0 ] && grep -q "out of memory" "$V4DIR/cfst_run.log" 2>/dev/null; then
        OOMHIT=$((OOMHIT + 1))
        echo "[$(date '+%m-%d %H:%M:%S')]cfst 启动期内存不足（heap arena map），第 $OOMHIT 次；并发 $LAT_THREAD → $OOM_THREAD 后重试" >> "$LOG"
        [ "$OOMHIT" -ge 2 ] && {
            echo "[$(date '+%m-%d %H:%M:%S')]内存不足连续 $OOMHIT 次，放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
            tail -30 "$V4DIR/cfst_run.log" >> "$LOG" 2>/dev/null
            tail -"$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
            exit 1
        }
        LAT_THREAD="$OOM_THREAD"
        sleep 10
        continue
    fi
    awk -F, 'NR>1 && $1 ~ /^[0-9]+\./ {print $1" "$NF}' "$V4DIR/.lat1.csv" 2>/dev/null > "$V4DIR/.lat1.ports"
    P1CNT=$(grep -c . "$V4DIR/.lat1.ports" 2>/dev/null); [ -z "$P1CNT" ] && P1CNT=0
    # 第二段：幸存者复测（t=LAT_TRYS 次取平均 + 丢包上限 LAT_LOSS）
    if [ "$RC" -eq 0 ] && [ "$P1CNT" -gt 0 ]; then
        lat_scan "$V4DIR/.lat1.ports" "$LAT_TRYS" "$SELF_LAT" "$LAT_LOSS" "$V4DIR/.lat.csv" "$V4DIR/cfst_run.log"
        RC=$?
    fi
    CNT=$(awk -F, 'NR>1 && $1 ~ /^[0-9]+\./ {n++} END{print n+0}' "$V4DIR/.lat.csv" 2>/dev/null)
    [ -z "$CNT" ] && CNT=0
    [ $RC -eq 0 ] && [ "$CNT" -gt 0 ] && break
    if [ "$ROUND" -ge "$MAX_SCAN_ROUNDS" ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]延迟测速连续 $ROUND 轮失败，放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
        tail -30 "$V4DIR/cfst_run.log" >> "$LOG" 2>/dev/null
        tail -"$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
        exit 1
    fi
    echo "[$(date '+%m-%d %H:%M:%S')]第 $ROUND 轮延迟测速无结果（第一段 $P1CNT 个候选、退出码 $RC），探测 429 状态" >> "$LOG"
    if ! wait_429_clear "$LAT_URL"; then
        echo "[$(date '+%m-%d %H:%M:%S')]429 等待超限，放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
        tail -"$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
        exit 1
    fi
    FATAL=$((FATAL + 1))
    if [ "$FATAL" -ge 3 ]; then
        echo "[$(date '+%m-%d %H:%M:%S')]端点无 429 仍连续 $FATAL 轮失败，疑似致命问题（二进制/段源/网络），放弃本轮" >> "$LOG"
        tail -30 "$V4DIR/cfst_run.log" >> "$LOG" 2>/dev/null
        tail -"$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
        exit 1
    fi
    echo "[$(date '+%m-%d %H:%M:%S')]端点未被限流，开始第 $((ROUND + 1)) 轮重扫" >> "$LOG"
done
echo "[$(date '+%m-%d %H:%M:%S')]延迟测速完成（第 $ROUND 轮，两段式 t=1→t=$LAT_TRYS、丢包≤$LAT_LOSS）：粗筛幸存 $P1CNT 个 → 精测延迟 $CNT 个候选（<$SELF_LAT ms），取前 $DL_TOPN 名进入快筛" >> "$LOG"
rm -f "$V4DIR/.lat1.csv" "$V4DIR/.lat1.ports"
# cfst 进度条用 \r 覆写无换行，两段式会让 cfst_run.log 涨到 ~100KB/轮；只保留最后 20KB
tail -c 20000 "$V4DIR/cfst_run.log" > "$V4DIR/.c.tmp" 2>/dev/null && mv "$V4DIR/.c.tmp" "$V4DIR/cfst_run.log"

# ---- 3. 下载闸门 + 4a 快筛：每个候选 1 次 x 1MB（只做淘汰门槛，不参与定序） ----
if ! wait_429_clear "$DL_URL" 1; then
    echo "[$(date '+%m-%d %H:%M:%S')]下载源 429 等待超限，放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
    tail -"$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
    exit 1
fi
FASTTMP="$V4DIR/.fast.tmp"
: > "$FASTTMP"
: > "$V4DIR/.bytes"   # 流量计数从快筛开始（含快筛 + 精测 + 重试），轮末统计后删除
N=0
# ---- 3a. 快筛候选（两步）----
# ① 机场白名单 = 硬闸门：候选拆成"白名单内"和"白名单外"两份（各自保持延迟序），
#    只有白名单内的参与挑选；白名单外的仅当白名单内凑不满 DL_TOPN 时才按延迟补位
# ② 段筛 + 机场筛（只在白名单内做）：同一 /24 最多 DIV_SEG_MAX 条、同机场最多 DIV_COLO_MAX 条，
#    三级放宽（严格 → 段+1/机场+2 → 无条件）先在白名单内凑满——不会因为"某个机场被上限卡住"
#    就把白名单外的机场放进来（2026-11-06 12:22 那轮 HKG 顶掉 MAA/BOM 的坑）
WLSEL="$V4DIR/.fast.wl"
REST="$V4DIR/.fast.rest"
# 先无条件清空两份候选文件：awk 的 `print > file` 只在首次写入该文件时截断，
# 若本轮某一类候选为 0（如白名单内一个都没有），文件会残留上一轮内容，
# 段筛就会把上一轮的 IP 当成候选（2026-12-07 代码审查实测复现）
: > "$WLSEL"
: > "$REST"
awk -F, 'NR>1 && $1 ~ /^[0-9]+\./ {print $1"|"$5"|"$7"|"$NF}' "$V4DIR/.lat.csv" \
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

FAST_SEL="$V4DIR/.fast.sel"
awk -F"|" -v sm="$DIV_SEG_MAX" -v cm="$DIV_COLO_MAX" -v tn="$DL_TOPN" '
function key24(ip,   n,a) { n = split(ip, a, "."); return a[1] "." a[2] "." a[3] }
{
    if (picked < tn) {
        k = key24($1); c = $3
        if (!((k in sc) && sc[k] >= sm) && !((c in cc) && cc[c] >= cm)) {
            sc[k]++; cc[c]++; s2[k]++; c2[c]++; print; picked++; next
        }
    }
    r[++nr] = $0; rk[nr] = key24($1); rc[nr] = $3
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
SEGSEL=$(cut -d'|' -f1 "$FAST_SEL" 2>/dev/null | cut -d. -f1-3 | sort -u | grep -c .)
echo "[$(date '+%m-%d %H:%M:%S')]快筛候选 $((PICKED + FB)) 个（白名单：${COLO_ALLOW:-不限}；段≤$DIV_SEG_MAX、同机场≤$DIV_COLO_MAX；实际 ${SEGSEL} 个 /24；白名单外补位 ${FB} 个）：${COLOSEL}" >> "$LOG"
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
rm -f "$V4DIR/.lat.csv" "$FAST_SEL"
FCNT=$(grep -c . "$FASTTMP" 2>/dev/null); [ -z "$FCNT" ] && FCNT=0

# ---- 4a-2. 淘汰赛（同 v6）：快筛只做门槛、不参与定序 ----
# 规则：低于本轮快筛速度中位数 60% 的剔除；幸存不足 FAST_TOPN 时按速度补足；
#   幸存者按 PICK_MODE 定序（lat=延迟优先 / speed=速度优先，旧行为）。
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
if [ "$PICK_MODE" = "speed" ]; then
    sort -t"|" -rn "$FASTTMP.pass" 2>/dev/null > "$FASTTMP.s"
else
    # 注意：本机 busybox v1.25 的 sort 不支持 -k 键（-k2,2n 静默无效），
    # 这里把延迟换到第 1 字段，用 sort -n 按整行首个数字排序，再换回来。
    awk -F'|' '{print $2"|"$1"|"$3"|"$4"|"$5}' "$FASTTMP.pass" 2>/dev/null \
        | sort -t"|" -n \
        | awk -F'|' '{print $2"|"$1"|"$3"|"$4"|"$5}' > "$FASTTMP.s" 2>/dev/null
fi
mv "$FASTTMP.s" "$FASTTMP" 2>/dev/null; rm -f "$FASTTMP.pass"
echo "[$(date '+%m-%d %H:%M:%S')]快筛淘汰：$FCNT 个有效样本，中位数 $(awk -v v="$MED" 'BEGIN{printf "%.2f", v/1048576}') MB/s，门槛 $(awk -v v="$FLOOR" 'BEGIN{printf "%.2f", v/1048576}') MB/s → 幸存 $KCNT 个，按 ${PICK_MODE} 定序" >> "$LOG"

# ---- 4b. 精测：按 PICK_MODE 顺位取前 FAST_TOPN 名（多样性已在 3a 候选阶段生效）----
FSEL="$V4DIR/.fast.sel"
head -n "$FAST_TOPN" "$FASTTMP" > "$FSEL" 2>/dev/null
FSELC=$(grep -c . "$FSEL" 2>/dev/null); [ -z "$FSELC" ] && FSELC=0
echo "[$(date '+%m-%d %H:%M:%S')]快筛完成：$FCNT 个有效样本 → 按 ${PICK_MODE} 顺位取 $FSELC 个进入精测（${DL_RUNS}次x9.1MB）" >> "$LOG"
if [ "$FSELC" -eq 0 ]; then
    echo "[$(date '+%m-%d %H:%M:%S')]无候选进入精测（快筛全失败），放弃本轮，$RESULT_FILE 保留上次值" >> "$LOG"
    tail -"$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
    exit 1
fi
RANKED="$V4DIR/.ranked.tmp"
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
    # 【v2】全样本失败（AVG=0）的候选不写榜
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
    tail -"$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
    exit 1
fi

# ---- 5. 排序（速度降序）→ TopN → 合并结果文件（$RESULT_FILE）+ 归档 ----
# 两栈合并模式：v6 先写（截断+头部），本脚本（v4）追加；文件在 /data/cfst/ 根目录
sort -rn "$RANKED" 2>/dev/null > "$RANKED.s" && mv "$RANKED.s" "$RANKED"

# 行格式：ip:<实际测速端口>#ip-<端口>-延迟ms-速度MB/s-地区（IPv4 不带方括号）
# 端口取该 IP 的测速端口（显式 IP:端口 > 历史端口 > BEST_PORT），不再统一写 BEST_PORT
# 先写到临时文件，统计完再合并——避免追加到已有文件后把 v6 的条目当成"自己的第 1 名"
TMPOUT="$V4DIR/.out.tmp"
{
    head -$TOPN "$RANKED" | while read sp lat ip colo port; do
        mb=$(awk -v v="$sp" 'BEGIN{printf "%.2f", v/1048576}')
        [ -z "$port" ] && port="$BEST_PORT"
        echo "$ip:$port#$ip-$port-${lat}ms-${mb}MB/s-$colo"
    done
} > "$TMPOUT"
rm -f "$RANKED"

RANKCNT=$(grep -c . "$TMPOUT" 2>/dev/null)
[ -z "$RANKCNT" ] && RANKCNT=0

# 第 1 名信息（用于完成日志）：只看 v4 自己的条目
FIRST=$(head -1 "$TMPOUT")
if [ -n "$FIRST" ]; then
    BESTIP=$(echo "$FIRST" | awk -F'[-#]' '{print $2}')
    BESTLAT=$(echo "$FIRST" | awk -F'[-#]' '{lat=$4; sub(/ms$/, "", lat); print lat}')
    BESTMB=$(echo "$FIRST" | awk -F'[-#]' '{mb=$5; sub(/MB\/s$/, "", mb); print mb}')
    BESTCOLO=$(echo "$FIRST" | awk -F'[-#]' '{print $6}')
fi

# 合并：本轮 v6 已写过（文件存在且 2 小时内）→ 追加；否则自建（带头部）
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

# 归档：只存 v4 自己的条目（学习机制按栈独立，不吃对方的段）
STAMP=$(date "+%Y%m%d_%H%M%S")
mkdir -p "$V4DIR/history"
{
    echo "# updated: $(date '+%Y-%m-%d %H:%M:%S')"
    cat "$TMPOUT"
} > "$V4DIR/history/best_$STAMP.txt"
rm -f "$TMPOUT"
ls -t "$V4DIR"/history/best_*.txt 2>/dev/null | tail -n +$((KEEP + 1)) | while read f; do rm -f "$f"; done

NOTE=""
awk -v m="$BESTMB" -v sp="$SPEED_PASS" 'BEGIN{exit !(m+0 >= sp)}' && NOTE="（达到 ${SPEED_PASS}MB/s 标准）"
DUR=$(( $(date +%s) - START_TS ))
# 上榜机场分布（观测多样性是否生效）：如 "LAX×3 SEA×3 LHR×3 PDX×1 "
COLO_DIST=$(grep -v '^#' "$DIR/$RESULT_FILE" 2>/dev/null | grep -oE '\-[A-Z]{3}$' | sort | uniq -c | awk '{printf "%s×%s ", substr($2,2), $1}')
# 本轮下载流量（快筛+精测实际消耗，用于观察每轮成本）
DLMB=$(awk '{s+=$1} END{printf "%.0f", s/1048576}' "$V4DIR/.bytes" 2>/dev/null)
[ -z "$DLMB" ] && DLMB=0
rm -f "$V4DIR/.bytes"
echo "[$(date '+%m-%d %H:%M:%S')]测速完成（耗时 ${DUR}s）：最优 $BESTIP（${BESTCOLO} 延迟 ${BESTLAT}ms 实测 ${BESTMB}MB/s）$NOTE，粗筛幸存 $P1CNT 个，延迟候选 $CNT 个，快筛 $N 个，精测 $M 个，上榜 $RANKCNT 个，下载流量 ${DLMB}MB，机场分布 ${COLO_DIST}" >> "$LOG"

# ---- 6. 日志瘦身 ----
tail -"$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
exit 0
