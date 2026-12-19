#!/bin/sh
# 模拟器启动试验（在 Mac 上跑，有护栏）：启动一台模拟器、装上 App、截一张图、关掉，量启动用时、内存和负载。
# 给核少、内存小的旧 Mac 用的：这样的机器上模拟器头一次启动能把负载顶到 600 以上，所以：
# - 有人正在用（键鼠空闲不到 10 分钟）或者有别的构建在跑：不做，直接退出。
# - 不打开 Simulator 的窗口（后台启动）。
# - 先起看门：每 3 秒看一次，内存压力到「警告」（2）、交换区超过 1 GB、整个试验超过 5 分钟、
#   或者用户回来了（键鼠空闲掉到 1 分钟以内）→ 关掉这一遍启动的那台模拟器。
# - 收场只收自己起的：这一遍启动的那一台试完关掉；清单里本来就开着的那一台（别人开的）不关，只把这一遍启动的
#   App 停掉。看门触发时也一样——早先是 `shutdown all`，别人开着的模拟器跟着没了。
#   「这一遍启动的」只认一种：清单里它**关着**（Shutdown），由这一遍去启动。它正在启动、正在关、正在建
#   （Booting / Shutting Down / Creating）是别人正动着它：等它停稳（最多 SETTLE_WAIT 秒，默认 60），停成关着的
#   照上面办，停成开着的算别人开的；等不到就不做（退出码 3），什么都不碰。早先除了「开着」之外的状态都算这
#   一遍的：别人正启动的那一台也被换了字号、试完关掉。
#   上一遍试验启动了它、没走到收场就被掐了的（ssh 断了），输出目录里留着 started-<设备号>，里面记着那一遍几时
#   叫它启动的。下一遍看到它开着、清单里它上一次启动（lastBootedAt）就在那之后的 BOOT_WINDOW 秒（默认 900）里：
#   这一回开机是这个脚本叫的，试完照样关。对不上的（那之后别人关了又开过、清单里说不出它几时启动的、老版本
#   留下的空记号）不算，记号拿掉——早先记号在、它开着就算自己的。
#   本来就开着的那一台也不替它换字号、深浅色（CONTENT_SIZE / APPEARANCE）：试完换不回它原来的样子，直接退出。
#   看门触发之后不再往下装、往下启动 App。
#
# 用法：[APP_WAIT=秒] mac-sim-trial.sh <模拟器版 CastLink.app 的路径> [设备名或设备号，默认 iPhone 17e] [启动参数…]
#   设备：给名字（`xcrun simctl list devices available` 里的那一个），或者直接给设备号。
#   SIM_OS=<系统版本>：同一个名字在几个系统版本下各有一台时，指明要哪一个（如 16.4）。没指明就不猜、直接退出，
#     把那几台列出来——早先是拿清单里头一台同名的，试的不是要的那一台，日志里看不出来。
#   APP_WAIT：启动 App 之后等多少秒再截图（默认 20）。
#   UI_SCENES="scan browser joining-ax"：仅限 Debug，定格真实 SwiftUI 视图，一次启动分场景截图。
#     由 App 报告就绪后再截，截完才换下一张。UI_OUTPUT 可指定一个尚不存在的目录；不清理其他试跑的图片。
#     此模式强制使用 -CastLinkDemo，忽略其他启动参数，不修改模拟器的系统语言。
#   SHOT_AT="5 12 30"：启动 App 之后第几秒各截一张（从小到大写），存成 shot-<秒>.png；给了它就不看 APP_WAIT、
#     也不出 home.png。模拟器里点不了按钮、转不了屏（simctl 没有这两样，也不开窗口去点），要看某一页就让 App
#     带着调试启动参数一起来就停在那一页，要看前后变化就多截几张。秒数照墙上的钟算；截一张图自己要三四秒，
#     两张写得比这还近的话后一张当场截，实际是第几秒写在 trial.log 里。
#     写多少秒：这样的 Mac 上 App 从启动到画出第一屏，实测 16 秒以内到 44 秒不等（三遍，那时负载 250–380），
#     早于第 45 秒的那几张可能是白屏；而启动模拟器加装 App 要 200–220 秒，5 分钟的看门只给 App 留下 80–100 秒。
#     所以要看的样子让它**停住**（一遍看一种），秒数写 45–75 之间；自己一种一种往下换的演示走不完。
#   CONTENT_SIZE=<字号>：装 App 之前把系统字号换成它（`xcrun simctl ui <设备> content_size` 认的词，
#     如 extra-extra-extra-large、accessibility-extra-extra-extra-large），试完换回 large。
#   APPEARANCE=dark|light：深浅色，试完换回 light。
#     这两样是记在模拟器上的，只有模拟器开着才换得了。看门把模拟器关了的那一遍换不回去：脚本在输出目录里留一个
#     ui-left-<设备号>，这台模拟器下一次试验启动完头一件事是照它换回去（不然下一遍没要特大字号、截出来的却是
#     特大字号）。记号是各台模拟器各一个：两种机型换着截的时候，甲机留下的不会被乙机的一遍收掉。
#   要它自己投一遍（调试构建才有）：启动参数给 -castlink.onboarded YES -CastLinkAutoCast browser.receiver。
#   头一个不能省：模拟器里是头一次打开，停在引导页上，引导没过 App 不去找接收端，自动投等 30 秒就放弃了。
# 输出在 ~/castlink-setup/sim-trial/：trial.log（过程与结论）、samples.txt（每 3 秒的读数）、home.png 或
# shot-<秒>.png（截图）。
# 退出码：0 要做的每一步都成了，截每一张图的当口 App 的进程都在；1 看门触发，或者模拟器没启动完；
#   2 用法不对、找不到设备、同名的有几台没指明、要给一台本来就开着的模拟器换字号或深浅色；
#   3 没做（有人正在用 Mac、有别的构建在跑、那台模拟器正被别人启动 / 关 / 建着等不到它停稳）；
#   4 换字号或深浅色、装 App、启动 App、截图有一步没成，或者 App 启动之后进程没了（一启动就崩的就是这样）
#   （哪一步、退出码多少在 trial.log 里「这一遍没成」那一行；换字号、装、启动没成和 App 没了的，后面的步骤不再做）。
# 退出码 0 说不了的：App 在不在前台、有没有被系统弹窗（要本地网络、蓝牙权限的那种）盖着。simctl 没有问这两样的
#   口；截图要自己看一眼。
set -u

app="${1:?用法：mac-sim-trial.sh <模拟器版 CastLink.app 的路径> [设备名] [启动参数…]}"
device_name="${2:-iPhone 17e}"
[ $# -ge 2 ] && shift 2 || shift 1
state_dir="$HOME/castlink-setup/sim-trial"
mkdir -p "$state_dir" || exit 2
out="$state_dir"
if [ -n "${UI_SCENES:-}" ]; then
    case "$UI_SCENES" in
        *[!a-zA-Z0-9\ -]* | " "* | *" " | *"  "*) echo "无效的界面场景列表" >&2; exit 2 ;;
    esac
    out=${UI_OUTPUT:-"$HOME/castlink-setup/ui-shots-$(date +%s)-$$"}
    mkdir "$out" || exit 2
    # UIKit 的返回、取消等系统控件只在进程启动时取一次语言。全英文批次一起切换。
    languages='(en)'
    locale=en_US
    for page in $UI_SCENES; do
        case "-$page-" in
            *-en-*) ;;
            *) languages='(zh-Hans)'; locale=zh_CN; break ;;
        esac
    done
    set -- -CastLinkDemo -CastLinkScene "$UI_SCENES" -AppleLanguages "$languages" -AppleLocale "$locale"
fi
log="$out/trial.log"
: > "$log"
rm -f "$out/tripped" "$out/samples.txt" "$out/home.png" "$out"/shot-*.png

say() { echo "$(date '+%H:%M:%S') $*" | tee -a "$log"; }
pressure() { sysctl -n kern.memorystatus_vm_pressure_level; }
swap_used() { sysctl -n vm.swapusage | sed -E 's/.*used = ([0-9]+)\.[0-9]*M.*/\1/'; }
free_megabytes() {
    vm_stat | awk '/Pages free|Pages inactive|Pages speculative/ {gsub("\\.", "", $NF); n += $NF}
        END {print int(n * 4096 / 1048576)}'
}
load_now() { sysctl -n vm.loadavg | awk '{print $2}'; }
idle_seconds() { ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}'; }
state() { echo "压力 $(pressure)，交换区 $(swap_used) MB，可用约 $(free_megabytes) MB，负载 $(load_now)"; }

idle=$(idle_seconds)
if [ "${idle:-0}" -lt 600 ]; then
    say "有人正在用 Mac（键鼠空闲 ${idle} 秒，不到 10 分钟）：不做"
    exit 3
fi
busy=$(ps axo command | grep -E "swift-build|swift-frontend|xcodebuild" | grep -v grep | wc -l | tr -d ' ')
if [ "$busy" -ne 0 ]; then
    say "有别的构建在跑：不做"
    exit 3
fi

# 清单一行一台：「系统<TAB>名字<TAB>设备号<TAB>状态」。系统是它上面那一行「-- iOS 26.0 --」里的；设备号是括号里五段
# 十六进制的那一个（名字自己也可能带括号，如「iPhone SE (3rd generation)」）；状态是设备号后面括号里的那个词
# （Shutdown、Booted……，里面的空格去掉）。
tab=$(printf '\t')
list_devices() {
    xcrun simctl list devices available | awk '
        /^-- .* --[ \t]*$/ { runtime = $0; sub(/^-- /, "", runtime); sub(/ --[ \t]*$/, "", runtime); next }
        match($0, /\([0-9A-F]+-[0-9A-F]+-[0-9A-F]+-[0-9A-F]+-[0-9A-F]+\)/) {
            id = substr($0, RSTART + 1, RLENGTH - 2)
            name = substr($0, 1, RSTART - 1); sub(/^ +/, "", name); sub(/ +$/, "", name)
            state = substr($0, RSTART + RLENGTH); gsub(/[() \t]/, "", state)
            printf "%s\t%s\t%s\t%s\n", runtime, name, id, state
        }'
}
devices=$(list_devices)
# 名字或者设备号对得上的；指明了系统版本的只留那个版本下的（「16.4」「iOS 16.4」都认）。
matches=$(printf '%s\n' "$devices" | awk -F "$tab" -v want="$device_name" -v os="${SIM_OS:-}" '
    ($2 == want || $3 == want) && (os == "" || $1 == os || $1 == "iOS " os)')
count=$(printf '%s\n' "$matches" | grep -c .)
if [ "$count" -eq 0 ]; then
    say "找不到设备「${device_name}」${SIM_OS:+（系统版本 ${SIM_OS}）}"
    exit 2
fi
if [ "$count" -gt 1 ]; then
    say "「${device_name}」有 ${count} 台，不知道要哪一台：用 SIM_OS=<系统版本> 指明，或者直接给设备号"
    printf '%s\n' "$matches" | while IFS="$tab" read -r system name id status; do say "  ${system}（${id}）"; done
    exit 2
fi
device_system=$(printf '%s\n' "$matches" | cut -f 1)
device_name=$(printf '%s\n' "$matches" | cut -f 2)
udid=$(printf '%s\n' "$matches" | cut -f 3)
# PLIST_BUDDY：读 Info.plist 用的那个程序；只有用例把它换成假的（它在 Mac 上是个写死的路径）。
bundle=$("${PLIST_BUDDY:-/usr/libexec/PlistBuddy}" -c "Print :CFBundleIdentifier" "$app/Info.plist") || exit 2

# 这台模拟器归不归这一遍收（开头说过）。清单里它关着：这一遍去启动，归。开着、留着的记号对得上这一回开机
# （`boot_is_ours`）：上一遍没走到收场，也归。开着、别的：是别人开的，不归——试完不关它。正在启动 / 关 / 建：
# 先等它停稳。
mark="$state_dir/started-$udid"
state_now=$(printf '%s\n' "$matches" | cut -f 4)
settled=0
while [ "$state_now" != "Shutdown" ] && [ "$state_now" != "Booted" ]; do
    if [ "$settled" -ge "${SETTLE_WAIT:-60}" ]; then
        say "「${device_name}」这会儿是 ${state_now:-说不出的状态}：别人正启动 / 关 / 建着它，等了 ${settled} 秒没停稳：不做"
        exit 3
    fi
    sleep 2
    settled=$((settled + 2))
    state_now=$(list_devices | awk -F "$tab" -v id="$udid" '$3 == id { print $4; exit }')
done

# 记号里记着那一遍几时叫它启动的（`asked=` 自 1970 年起的秒数）。清单里它上一次启动的时刻（`simctl list -j` 的
# lastBootedAt，世界时）落在那之后的 BOOT_WINDOW 秒里：这一回开机是那一遍叫的。说不出来的一律不算：没有记号、
# 记号里没有那个数（老版本留下的空记号）、清单里没有那一项、不是世界时的写法。
boot_is_ours() {
    local asked
    asked=$(sed -n 's/^asked=\([0-9][0-9]*\)$/\1/p' "$mark" 2> /dev/null | head -n 1)
    [ -n "$asked" ] || return 1
    xcrun simctl list devices -j 2> /dev/null | awk -v id="$udid" -v asked="$asked" -v window="${BOOT_WINDOW:-900}" '
        # 「2026-12-13T00:37:51Z」是自 1970 年起的第几秒；别的写法是 -1。
        function epoch(s,    y, m, d, a, days) {
            if (s !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/) return -1
            y = substr(s, 1, 4) + 0; m = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
            a = int((14 - m) / 12); y = y + 4800 - a; m = m + 12 * a - 3
            days = d + int((153 * m + 2) / 5) + 365 * y + int(y / 4) - int(y / 100) + int(y / 400) - 32045 - 2440588
            return days * 86400 + substr(s, 12, 2) * 3600 + substr(s, 15, 2) * 60 + substr(s, 18, 2)
        }
        # 一台一段（到它的右花括号为止）：只看带着这个设备号的那一段。
        BEGIN { RS = "}"; verdict = 1 }
        index($0, "\"" id "\"") && match($0, /"lastBootedAt"[ \t]*:[ \t]*"[^"]*"/) {
            said = substr($0, RSTART, RLENGTH); sub(/^"lastBootedAt"[ \t]*:[ \t]*"/, "", said); sub(/"$/, "", said)
            at = epoch(said)
            if (at >= asked - 5 && at <= asked + window) verdict = 0
        }
        END { exit verdict }'
}

ours=1
# 这一遍去不去启动它：清单里它关着才去。开着的（哪怕归这一遍收）不再启动，记号也不改写——改了就对不上那一回
# 开机了。
boots=1
already=""
if [ "$state_now" = "Booted" ]; then
    boots=0
    if boot_is_ours; then
        already="；这台模拟器是上一遍试验启动的、没收场：这一遍试完关掉"
    else
        ours=0
        already="；这台模拟器本来就开着：试完不关它，只把 App 停掉"
        if [ -f "$mark" ]; then
            rm -f "$mark"
            already="${already}（留着的记号对不上它这一回开机，拿掉了）"
        fi
    fi
fi
app_pid=""
left="$state_dir/ui-left-$udid"
if [ -n "${UI_SCENES:-}" ] && [ "$boots" -ne 1 ]; then
    say "定格截图只用原本关着的模拟器，不接管已有窗口。"
    exit 3
fi
# 别人开着的那一台不替它换字号、深浅色：这两样记在模拟器上，试完只会换成默认的那一种（large / light），换不回
# 它原来的样子。上次留下的还原请求也等下一遍由脚本自己启动时处理。
if [ "$ours" -eq 0 ] && { [ -f "$left" ] || [ -n "${CONTENT_SIZE:-}" ] || [ -n "${APPEARANCE:-}" ]; }; then
    say "「${device_name}」本来就开着（不是这一遍启动的）：不替它换字号 / 深浅色，试完换不回它原来的样子。先把它关掉再来，或者不带 CONTENT_SIZE / APPEARANCE"
    [ ! -f "$left" ] || say "还有上次的设置需要还原，保留记号 ${left}，请在模拟器关机后重试"
    exit 2
fi

# 看门在子进程里，读不到父进程后写的 shell 变量。只有 launch 成功后才发布本次启动的记号。
# 父进程收场与看门同时到时，只有成功取走记号的一边能 terminate，不碰别人的模拟器进程。
app_mark="$out/launched-$udid-$$"
rm -f "$app_mark"
stop_this_app() {
    local pid
    pid=$(cat "$app_mark" 2> /dev/null) || return 0
    rm "$app_mark" 2> /dev/null || return 0
    # 原进程已经没有了，再按包名停可能停到别人刚启动的同名 App。
    if [ -n "$pid" ] && ! kill -0 "$pid" 2> /dev/null; then return 0; fi
    xcrun simctl terminate "$udid" "$bundle" > /dev/null 2>&1
}

say "开始：${device_name}，${device_system}（${udid}）；$(state)${already}"
# 「在跑」的记号里写着这一次试验的进程号：看门只认自己这一次的，上一次试验的看门晚收几秒也不会管到这一次头上。
echo $$ > "$out/running"
(
    started=$(date +%s)
    while [ "$(cat "$out/running" 2> /dev/null)" = "$$" ]; do
        level=$(pressure)
        swap=$(swap_used)
        idle_now=$(idle_seconds)
        elapsed=$(( $(date +%s) - started ))
        echo "$elapsed 压力=$level 交换区=${swap}MB 可用=$(free_megabytes)MB 负载=$(load_now) 键鼠空闲=${idle_now}s" \
            >> "$out/samples.txt"
        if [ "$level" -ge 2 ] || [ "$swap" -gt 1024 ] || [ "$elapsed" -gt 300 ] || [ "${idle_now:-0}" -lt 60 ]; then
            [ "$(cat "$out/running" 2> /dev/null)" = "$$" ] || break
            [ "$ours" -eq 1 ] && does="关掉模拟器" || does="只收本次启动的 App（模拟器本来就开着，不关）"
            echo "$(date '+%H:%M:%S') 看门触发：压力 ${level}，交换区 ${swap} MB，已 ${elapsed} 秒，键鼠空闲 ${idle_now} 秒 → ${does}" \
                >> "$log"
            touch "$out/tripped"
            # 先撤「在跑」的记号再关：关模拟器自己要一会儿（实测十几秒到一分多钟），记号留到关完的话，
            # 等着截图的那一头看不出已经触发了，会对着正在关的模拟器再截（实测一张白等了 63 秒，退出码 60）。
            rm -f "$out/running"
            # 只收这一遍自己起的（见开头）：不是 `shutdown all`。
            if [ "$ours" -eq 1 ]; then
                xcrun simctl shutdown "$udid" > /dev/null 2>&1
            else
                stop_this_app
            fi
            break
        fi
        sleep 3
    done
) &

tripped() { [ -f "$out/tripped" ] && echo 是 || echo 否; }
finish() {
    rm -f "$out/running"
    # 字号、深浅色是记在这台模拟器上的：换过就换回去，不留给下一次试验。模拟器已经关了的话换不了
    # （simctl 说 Unable to lookup in current state: Shutdown，退出码 149）：留个记号，下一次试验来换。
    if [ -n "${CONTENT_SIZE:-}" ]; then
        xcrun simctl ui "$udid" content_size large > /dev/null 2>&1 || echo content_size >> "$left"
    fi
    if [ -n "${APPEARANCE:-}" ]; then
        xcrun simctl ui "$udid" appearance light > /dev/null 2>&1 || echo appearance >> "$left"
    fi
    [ -f "$left" ] && say "字号 / 深浅色没换回去（模拟器已经关了）：记在 ${left}，下一次试验启动完先换回去"
    if [ "$ours" -eq 1 ]; then
        xcrun simctl shutdown "$udid" > /dev/null 2>&1
        rm -f "$mark"
        say "已关掉模拟器；整个试验 $(( $(date +%s) - begin )) 秒；看门触发：$(tripped)"
    else
        stop_this_app
        say "模拟器本来就开着，没关它；整个试验 $(( $(date +%s) - begin )) 秒；看门触发：$(tripped)"
    fi
}

# 看门已经触发了（用户回来了、内存吃紧、到点了）：不再往下装、往下启动，照旧收场、退出码 1。
# 不这样的话，本来就开着的那台模拟器上（看门不关它）装完照样把 App 起起来——人已经回来了。
stop_if_tripped() {
    [ -f "$out/tripped" ] || return 0
    finish
    exit 1
}

# 要做的一步没成：这一遍到此为止，退出码 4。看门已经触发的不算在这里（模拟器是被关掉的，后面的步骤跟着
# 没成不是它们自己的事）：照旧收场、退出码 1。
# 不这样的话 App 没装上、没启动起来，后面照样截图——截到的是桌面，脚本还返回 0。
# 第二个参数是那一步的退出码；不是哪一句命令没成的（App 的进程没了）不给。
give_up() {
    if [ -f "$out/tripped" ]; then
        finish
        exit 1
    fi
    say "这一遍没成：$1${2:+（退出码 $2）}，后面的步骤不做"
    finish
    exit 4
}

# App 的进程还在不在。不在了（一启动就崩、被系统收了）这一遍到此为止：再截，截到的是桌面。
# 模拟器里的 App 就是 Mac 上的一个进程，号是启动那一句报的。
app_must_be_running() {
    kill -0 "$app_pid" 2> /dev/null && return 0
    give_up "App 的进程没了（进程号 ${app_pid}，启动 App 后第 $(( $(date +%s) - launched )) 秒）"
}

begin=$(date +%s)
# 是这一遍启动的：先留记号（记下这一刻）再启动。走不到收场的话（ssh 断了），下一遍看到它开着、上一次启动就在
# 这一刻之后不久，认得出是这个脚本留下的（`boot_is_ours`）。
[ "$boots" -eq 1 ] && echo "asked=$(date +%s)" > "$mark"
xcrun simctl bootstatus "$udid" -b > "$out/boot.txt" 2>&1
boot_code=$?
if [ -f "$out/tripped" ] || [ $boot_code -ne 0 ]; then
    say "启动没完成（退出码 ${boot_code}），用了 $(( $(date +%s) - begin )) 秒"
    finish
    exit 1
fi
say "启动完成：$(( $(date +%s) - begin )) 秒；$(state)"

if [ -f "$left" ]; then
    xcrun simctl ui "$udid" content_size large >> "$out/boot.txt" 2>&1
    size_code=$?
    xcrun simctl ui "$udid" appearance light >> "$out/boot.txt" 2>&1
    look_code=$?
    say "上一次试验没换回去的字号 / 深浅色：现在换回 large / light，退出码 ${size_code} / ${look_code}"
    [ $size_code -eq 0 ] && [ $look_code -eq 0 ] && rm -f "$left"
fi
# 上一遍留下的没换回去：这一遍截出来的字号、深浅色就不是要的那一种，不往下做。
if [ -f "$left" ]; then give_up "把上一次试验留下的字号 / 深浅色换回去" "${size_code} / ${look_code}"; fi

if [ -n "${CONTENT_SIZE:-}" ]; then
    xcrun simctl ui "$udid" content_size "$CONTENT_SIZE" >> "$out/boot.txt" 2>&1
    code=$?
    say "字号换成 ${CONTENT_SIZE}：退出码 ${code}"
    [ $code -eq 0 ] || give_up "换字号" $code
fi
if [ -n "${APPEARANCE:-}" ]; then
    xcrun simctl ui "$udid" appearance "$APPEARANCE" >> "$out/boot.txt" 2>&1
    code=$?
    say "深浅色换成 ${APPEARANCE}：退出码 ${code}"
    [ $code -eq 0 ] || give_up "换深浅色" $code
fi
stop_if_tripped
xcrun simctl install "$udid" "$app" >> "$out/boot.txt" 2>&1
code=$?
say "安装：退出码 ${code}，累计 $(( $(date +%s) - begin )) 秒"
[ $code -eq 0 ] || give_up "安装" $code
stop_if_tripped
if [ -n "${UI_SCENES:-}" ]; then
    container=$(xcrun simctl get_app_container "$udid" "$bundle" data 2>> "$out/boot.txt") || give_up "取得演示 App 目录" $?
    [ -n "$container" ] && [ -d "$container/tmp" ] || give_up "演示 App 临时目录不存在"
    frames=$(mktemp -d "$container/tmp/CastLinkUI.XXXXXXXX") || give_up "建立本次截图标记目录" $?
    export SIMCTL_CHILD_CASTLINK_UI_BATCH="${frames##*/}"
fi
launch_said=$(xcrun simctl launch "$udid" "$bundle" "$@" 2>> "$out/boot.txt")
code=$?
printf '%s\n' "$launch_said" >> "$out/boot.txt"
say "启动 App（$bundle $*）：退出码 ${code}"
[ $code -eq 0 ] || give_up "启动 App" $code
launched=$(date +%s)
# 只认以指定包名开头、唯一的一条正进程号。冒号后可不带空格，行尾可带回车；
# 不把警告里的数字、两段拼起来的数字或代表进程组的 0 拿来判断 App 存活。
app_pid=$(printf '%s\n' "$launch_said" | awk -v app="$bundle:" '
    index($0, app) == 1 {
        said = substr($0, length(app) + 1)
        sub(/^[ \t]+/, "", said)
        sub(/[ \t\r]+$/, "", said)
        if (said ~ /^[1-9][0-9]*$/) { pid = said; n++ }
    }
    END { if (n == 1) print pid }')
if [ "$ours" -eq 0 ]; then
    # launch 已经成功，即使没有返回 PID，本轮也负责清理。写完再一次性让看门看到。
    if ! { printf '%s\n' "$app_pid" > "$app_mark.new" && mv "$app_mark.new" "$app_mark"; }; then
        rm -f "$app_mark.new"
        xcrun simctl terminate "$udid" "$bundle" > /dev/null 2>&1
        give_up "无法记录本次启动"
    fi
fi
stop_if_tripped
[ -n "$app_pid" ] || give_up "启动 App 没报进程号，App 起没起来没法看"
say "App 的进程号 ${app_pid}"
# 截图没截成的张数和最后一个退出码：没截成的那一张不拦后面的（下一张可能截得成），收场时一起算。
shots_failed=0
shot_code=0

# 等 App 起来再截图；看门触发了就不等了。
waited=0
if [ -n "${UI_SCENES:-}" ]; then
    index=0
    for page in $UI_SCENES; do
        started=$(date +%s)
        while [ ! -f "$frames/$index.ready" ]; do
            stop_if_tripped
            app_must_be_running
            [ ! -e "$frames/failed" ] || give_up "准备界面 $page"
            [ $(( $(date +%s) - started )) -lt 90 ] || give_up "等待界面 $page 超时"
            sleep 1
        done
        stop_if_tripped
        app_must_be_running
        [ "$(cat "$frames/$index.ready")" = "$page" ] || give_up "实际界面与 $page 不符"
        [ ! -e "$out/$page.png" ] || give_up "重复的界面名 $page"
        xcrun simctl io "$udid" screenshot "$out/$page.png" >> "$out/boot.txt" 2>&1 || give_up "截图 $page" $?
        stop_if_tripped
        app_must_be_running
        say "已截取 $out/$page.png"
        : > "$frames/$index.next" || give_up "确认截图 $page"
        index=$((index + 1))
    done
elif [ -n "${SHOT_AT:-}" ]; then
    # 「第几秒」照墙上的钟算（从启动 App 那一刻起），不是数睡了几回：截一张图自己要几秒，数睡的回数的话，
    # 后面每一张都比写的晚，日志里却还写着要的那个秒数。已经过了点的那一张当场截，日志里写实际是第几秒。
    # 等的工夫里、截每一张之前之后都看一眼 App 的进程还在不在（`app_must_be_running`）：截完还在的，截的那一刻
    # 就在。
    for at in $SHOT_AT; do
        while [ $(( $(date +%s) - launched )) -lt "$at" ] && [ -f "$out/running" ]; do
            app_must_be_running
            sleep 1
        done
        [ -f "$out/running" ] || break
        app_must_be_running
        taken=$(( $(date +%s) - launched ))
        xcrun simctl io "$udid" screenshot "$out/shot-$at.png" >> "$out/boot.txt" 2>&1
        code=$?
        say "截图：退出码 ${code}（$out/shot-$at.png），要的是启动 App 后第 ${at} 秒，实际是第 ${taken} 秒"
        [ $code -eq 0 ] || { shots_failed=$((shots_failed + 1)); shot_code=$code; }
        [ -f "$out/running" ] && app_must_be_running
    done
    [ -f "$out/running" ] && say "截完了；$(state)"
else
    while [ "$waited" -lt "${APP_WAIT:-20}" ] && [ -f "$out/running" ]; do
        app_must_be_running
        sleep 2
        waited=$((waited + 2))
    done
    if [ -f "$out/running" ]; then
        app_must_be_running
        xcrun simctl io "$udid" screenshot "$out/home.png" >> "$out/boot.txt" 2>&1
        code=$?
        say "截图：退出码 ${code}（$out/home.png），启动 App 后 ${waited} 秒；$(state)"
        [ $code -eq 0 ] || { shots_failed=1; shot_code=$code; }
        [ -f "$out/running" ] && app_must_be_running
    fi
fi
if [ "$shots_failed" -ne 0 ] && [ ! -f "$out/tripped" ]; then
    say "这一遍没成：截图 ${shots_failed} 张没截成（退出码 ${shot_code}）"
fi
finish
[ -f "$out/tripped" ] && exit 1
[ "$shots_failed" -eq 0 ] || exit 4
exit 0
