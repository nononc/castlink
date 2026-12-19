"""Tools/ci/mac-sim-trial.sh：模拟器试跑脚本「隔几秒截一张」的秒数照墙上的钟算，换过的字号、深浅色试完换回去。

脚本只在 Mac 上跑得了（模拟器、sysctl、ioreg……）。这里把它用到的那几样 Mac 上的程序换成假的，在 Linux 上把
整个脚本走一遍，只核它自己的先后和它在日志里说的话：
- 截图那一步故意慢（每张 2 秒）：后一张的点已经过了，日志里写的得是实际第几秒，不是要的那个数
  （早先是数睡了几回，截图自己花的那几秒不算，后面每一张都比写的晚，日志里看不出来）。
- 不给 SHOT_AT 的老路：等 APP_WAIT 秒截一张 home.png，不碰字号和深浅色。
- 看门触发了（这里是用户回来了）而关模拟器很慢：触发之后一张都不再截，退出码 1
  （早先「在跑」的记号留到关完才撤，等着截图的那一头看不出来，对着正在关的模拟器又截，真机器上白等过 63 秒）。
- 看门关了模拟器的那一遍，换过的字号、深浅色换不回去（模拟器关着时 simctl 不认，退出码 149）：留下记号，
  下一次试验启动完先换回去——不然下一遍没要特大字号、截出来的却是特大字号。
- 同一个设备名在两个系统版本下各有一台：不猜，要指明系统版本（SIM_OS）或者直接给设备号
  （早先是拿清单里头一台同名的，要 26.0 的那一台、试的却是 16.4 的，日志里看不出来）。
- 换字号、装 App、启动 App、截图，哪一步没成退出码都不是 0，没成之后的步骤不再做
  （早先只把各步的退出码写进日志，脚本自己照样返回 0：App 没装上，截到一张桌面，也算「试过了」）。
- App 启动成了、之后进程没了（一启动就崩的就是这样）：不再往下截，退出码不是 0
  （早先只看启动那一句的退出码，之后照样等到点截一张——截到的是桌面——返回 0）。
- 收场只收这一遍自己启动的那一台：看门触发时关的是它，不是全部模拟器；本来就开着的那一台试完不关，只把
  App 停掉（早先看门一触发就 `shutdown all`，别人开着的模拟器跟着没了）。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import os
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "mac-sim-trial.sh"))
UDID = "ABCDEF01-2345-6789-ABCD-EF0123456789"
OTHER_UDID = "0F0F0F0F-1111-2222-3333-444455556666"
# 「iPhone 16」在两个系统版本下各有一台；名字里自己带括号的那一台只有老系统下有。
OLD_UDID = "16400000-AAAA-BBBB-CCCC-DDDDEEEEFFFF"
NEW_UDID = "26500000-AAAA-BBBB-CCCC-DDDDEEEEFFFF"
BRACKETED_UDID = "5E000000-AAAA-BBBB-CCCC-DDDDEEEEFFFF"

FAKES = {
    "sysctl": """#!/bin/bash
case "$2" in
# FAKE_PRESSURE / FAKE_SWAP：这个文件一出现，内存压力到「警告」/ 交换区用到 2000 MB。
kern.memorystatus_vm_pressure_level) [ -n "${FAKE_PRESSURE:-}" ] && [ -f "$FAKE_PRESSURE" ] && echo 2 || echo 1 ;;
vm.swapusage)
    [ -n "${FAKE_SWAP:-}" ] && [ -f "$FAKE_SWAP" ] && used=2000 || used=100
    echo "total = 4096.00M  used = ${used}.00M  free = 1948.00M  (encrypted)" ;;
vm.loadavg) echo "{ 1.20 1.10 1.00 }" ;;
esac
""",
    "vm_stat": """#!/bin/bash
echo "Pages free:                               100000."
echo "Pages inactive:                           100000."
echo "Pages speculative:                        1000."
""",
    # 键鼠空闲 700 秒（脚本要 10 分钟以上才肯跑）；FAKE_USER_BACK 那个文件一出现就是用户回来了（空闲 5 秒）。
    "ioreg": """#!/bin/bash
if [ -n "${FAKE_USER_BACK:-}" ] && [ -f "$FAKE_USER_BACK" ]; then
    echo '    | |   "HIDIdleTime" = 5000000000'
else
    echo '    | |   "HIDIdleTime" = 700000000000'
fi
""",
    # 这台机器上别人多半正在编：脚本看到编译进程就不跑，这里让它看不到。
    # FAKE_BUILD_RUNNING：有别的构建在跑。
    "ps": "#!/bin/bash\n[ -z \"${FAKE_BUILD_RUNNING:-}\" ] || echo /usr/bin/swift-build --build-tests\nexit 0\n",
    "PlistBuddy": "#!/bin/bash\necho com.example.castlink\n",
    # FAKE_ALREADY_ON：这个设备号的那一台在清单里是开着的（别人开的），别的都关着。
    # 启动 App：真的 simctl 启动成了打一行「<包名>: <进程号>」。这里的「App」是一个睡着的进程（号记在
    # FAKE_APP_PIDS 里，用例收场时收掉）；FAKE_APP_GONE 时报的是一个已经退出、收过尸的进程的号（一启动就崩了）；
    # FAKE_LAUNCH_SAYS_NOTHING 时什么都不打。
    # FAKE_STATE：那一台在清单里的状态（`Booting`、`Shutting Down`、`Creating`……）。FAKE_STATE_THEN 给了的话，
    # 清单被要过 FAKE_STATE_LISTS 回之后换成它（过渡态停稳了）。
    # `list devices -j`：那一台「上一次启动」的时刻（lastBootedAt）——FAKE_LAST_BOOTED 给了就是它；不然是假的
    # bootstatus 上一回真的启动它时记在 FAKE_BOOTED 里的；都没有就不带这一项。前后各摆一台别的，时刻不一样。
    "xcrun": f"""#!/bin/bash
echo "$*" >> "$FAKE_XCRUN_LOG"
state() {{
    if [ "$1" = "{UDID}" ] && [ -n "${{FAKE_STATE:-}}" ]; then
        lists=$(grep -c '^simctl list devices available$' "$FAKE_XCRUN_LOG")
        if [ -n "${{FAKE_STATE_THEN:-}}" ] && [ "$lists" -gt "${{FAKE_STATE_LISTS:-1}}" ]; then echo "$FAKE_STATE_THEN"
        else echo "$FAKE_STATE"; fi
    elif [ "$1" = "${{FAKE_ALREADY_ON:-}}" ]; then echo Booted
    else echo Shutdown; fi
}}
if [ "$1 $2 $3 $4" = "simctl list devices -j" ]; then
    booted="${{FAKE_LAST_BOOTED:-$(cat "${{FAKE_BOOTED:-/nowhere}}" 2> /dev/null)}}"
    echo '{{'
    echo '  "devices" : {{'
    echo '    "com.apple.CoreSimulator.SimRuntime.iOS-26-5" : ['
    echo '      {{'
    echo '        "lastBootedAt" : "2031-01-01T00:00:00Z",'
    echo '        "dataPath" : "\\/Users\\/dev\\/Library\\/Developer\\/CoreSimulator\\/Devices\\/{OTHER_UDID}\\/data",'
    echo '        "udid" : "{OTHER_UDID}",'
    echo '        "state" : "Shutdown",'
    echo '        "name" : "iPhone 17 Pro"'
    echo '      }},'
    echo '      {{'
    [ -z "$booted" ] || echo '        "lastBootedAt" : "'"$booted"'",'
    echo '        "dataPath" : "\\/Users\\/dev\\/Library\\/Developer\\/CoreSimulator\\/Devices\\/{UDID}\\/data",'
    echo '        "udid" : "{UDID}",'
    echo '        "isAvailable" : true,'
    echo '        "state" : "Booted",'
    echo '        "name" : "iPhone 17e"'
    echo '      }},'
    echo '      {{'
    echo '        "udid" : "{NEW_UDID}",'
    echo '        "name" : "iPhone 16",'
    echo '        "lastBootedAt" : "2019-06-01T00:00:00Z"'
    echo '      }}'
    echo '    ]'
    echo '  }}'
    echo '}}'
elif [ "$1 $2 $3 $4" = "simctl list devices available" ]; then
    echo "== Devices =="
    echo "-- iOS 16.4 --"
    echo "    iPhone 16 ({OLD_UDID}) ($(state {OLD_UDID}))"
    echo "    iPhone SE (3rd generation) ({BRACKETED_UDID}) ($(state {BRACKETED_UDID}))"
    echo "-- iOS 26.0 --"
    echo "    iPhone 16 ({NEW_UDID}) ($(state {NEW_UDID}))"
    echo "    iPhone 17e ({UDID}) ($(state {UDID})) "
    echo "    iPhone 17 Pro ({OTHER_UDID}) ($(state {OTHER_UDID}))"
elif [ "$1 $2" = "simctl bootstatus" ]; then
    # FAKE_USER_BACK_AT_BOOT：启动的当中用户回来了；FAKE_BOOT_SECONDS：启动要多久；FAKE_BOOT_CODE：启动的退出码。
    # 清单里它关着的才是真的启动一回：记下这一刻（`list devices -j` 的 lastBootedAt）。本来开着的不算。
    if [ -n "${{FAKE_BOOTED:-}}" ] && [ "$(state "$3")" = Shutdown ]; then
        date -u '+%Y-%m-%dT%H:%M:%SZ' > "$FAKE_BOOTED"
    fi
    [ -z "${{FAKE_USER_BACK_AT_BOOT:-}}" ] || : > "$FAKE_USER_BACK"
    sleep "${{FAKE_BOOT_SECONDS:-0}}"
    exit "${{FAKE_BOOT_CODE:-0}}"
elif [ "$1 $2" = "simctl io" ] && [ "$4" = "screenshot" ]; then
    [ -z "${{FAKE_USER_BACK_AT_SHOT:-}}" ] || : > "$FAKE_USER_BACK"
    sleep "${{FAKE_SHOT_SECONDS:-0}}"
    [ -z "${{FAKE_USER_BACK_AT_SHOT:-}}" ] || echo "screenshot finished" >> "$FAKE_XCRUN_LOG"
    [ "${{FAKE_SHOT_CODE:-0}}" = 0 ] || exit "$FAKE_SHOT_CODE"
    : > "$5"
elif [ "$1 $2" = "simctl install" ]; then
    # FAKE_USER_BACK_AT_INSTALL：装的当中用户回来了；FAKE_INSTALL_SECONDS：这一装要多久。
    [ -z "${{FAKE_USER_BACK_AT_INSTALL:-}}" ] || : > "$FAKE_USER_BACK"
    sleep "${{FAKE_INSTALL_SECONDS:-0}}"
    exit "${{FAKE_INSTALL_CODE:-0}}"
elif [ "$1 $2" = "simctl get_app_container" ]; then
    mkdir -p "$HOME/demo/tmp"
    echo "$HOME/demo"
elif [ "$1 $2" = "simctl launch" ]; then
    if [ -n "${{SIMCTL_CHILD_CASTLINK_UI_BATCH:-}}" ]; then
        dir="$HOME/demo/tmp/$SIMCTL_CHILD_CASTLINK_UI_BATCH"
        i=0
        for page in $UI_SCENES; do
            echo "${{FAKE_WRONG_SCENE:-$page}}" > "$dir/$i.ready"
            i=$((i+1))
        done
    fi
    [ -z "${{FAKE_USER_BACK:-}}" ] || [ -n "${{FAKE_USER_BACK_AT_SHOT:-}}" ] || : > "$FAKE_USER_BACK"
    sleep "${{FAKE_LAUNCH_SECONDS:-0}}"
    [ "${{FAKE_LAUNCH_CODE:-0}}" = 0 ] || exit "$FAKE_LAUNCH_CODE"
    if [ -n "${{FAKE_LAUNCH_OUTPUT:-}}" ]; then
        printf '%s\\n' "$FAKE_LAUNCH_OUTPUT"
    elif [ -n "${{FAKE_APP_GONE:-}}" ]; then
        (exit 0) &
        app=$!
        wait "$app"
        echo "$4: $app"
    elif [ -z "${{FAKE_LAUNCH_SAYS_NOTHING:-}}" ]; then
        # FAKE_APP_LIVES：这个「App」活多少秒（默认 600）；FAKE_LAUNCH_FORMAT：启动那一句打什么（printf 的格式，
        # 两个 %s 依次是包名和进程号），不给就是真的 simctl 的那一行。
        sleep "${{FAKE_APP_LIVES:-600}}" < /dev/null > /dev/null 2>&1 &
        echo $! >> "$FAKE_APP_PIDS"
        printf "${{FAKE_LAUNCH_FORMAT:-%s: %s\\n}}" "$4" "$!"
    fi
    # FAKE_RAISE_AT_LAUNCH：App 一启动这个文件就出现（配 FAKE_PRESSURE / FAKE_SWAP）。
    [ -z "${{FAKE_RAISE_AT_LAUNCH:-}}" ] || : > "$FAKE_RAISE_AT_LAUNCH"
elif [ "$1 $2" = "simctl ui" ] && [ -n "${{FAKE_USER_BACK_AT_UI:-}}" ] && [ ! -f "$FAKE_USER_BACK" ]; then
    # 换字号的当中用户回来了：这一换自己是成的，要 4 秒（看门 3 秒看一次，换完时已经触发）。
    : > "$FAKE_USER_BACK"
    sleep 4
elif [ "$1 $2" = "simctl ui" ] && [ -n "${{FAKE_USER_BACK:-}}" ] && [ -f "$FAKE_USER_BACK" ]; then
    # 用户回来了、看门把模拟器关了：真的 simctl 这时说 Unable to lookup in current state: Shutdown。
    exit 149
elif [ "$1 $2" = "simctl ui" ] && [ "$5" = "${{FAKE_REFUSED_SETTING:-}}" ]; then
    # 不认得的字号、深浅色：真的 simctl 报用法错。
    exit 64
elif [ "$1 $2" = "simctl shutdown" ] || [ "$1 $2" = "simctl terminate" ]; then
    if [ "$2" = shutdown ] && [ -n "${{FAKE_SLOW_SHUTDOWN:-}}" ] && [ ! -f "$FAKE_SLOW_SHUTDOWN" ]; then
        # 头一回关模拟器很慢（FAKE_SLOW_SHUTDOWN 是个记号文件的路径，慢过一回就留下它）。
        : > "$FAKE_SLOW_SHUTDOWN"
        sleep "${{FAKE_SLOW_SHUTDOWN_SECONDS:-0}}"
    fi
    # 模拟器关了、App 被停了：那个进程就没了。
    [ ! -f "$FAKE_APP_PIDS" ] || kill $(cat "$FAKE_APP_PIDS") 2> /dev/null
fi
exit 0
""",
}


class MacSimTrialTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="mac-sim-trial-test-")
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.bin = os.path.join(self.root, "bin")
        os.mkdir(self.bin)
        for name, body in FAKES.items():
            path = os.path.join(self.bin, name)
            with open(path, "w", encoding="utf-8") as fake:
                fake.write(body)
            os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        self.home = os.path.join(self.root, "home")
        os.mkdir(self.home)
        self.out = os.path.join(self.home, "castlink-setup", "sim-trial")
        self.calls = os.path.join(self.root, "xcrun.log")
        self.apps = os.path.join(self.root, "app-pids")
        self.booted = os.path.join(self.root, "booted-at")
        self.mark = os.path.join(self.out, f"started-{UDID}")
        self.addCleanup(self.stop_the_fake_apps)

    def write_mark(self, asked):
        """留一个「这个脚本启动的」记号：`asked` 是那一遍叫它启动的时刻（自 1970 年的秒数）；None 是老版本留下的空记号。"""
        os.makedirs(self.out, exist_ok=True)
        with open(self.mark, "w", encoding="utf-8") as mark:
            if asked is not None:
                mark.write(f"asked={asked}\n")

    @staticmethod
    def utc(epoch):
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(epoch))

    def stop_the_fake_apps(self):
        """假的「App」是睡着的进程：用例收场时收掉，不留到十分钟后自己醒。"""
        if not os.path.exists(self.apps):
            return
        with open(self.apps, encoding="utf-8") as pids:
            for pid in pids.read().split():
                try:
                    os.kill(int(pid), signal.SIGKILL)
                except ProcessLookupError:
                    pass

    def trial(self, device="iPhone 17e", **settings):
        environment = {
            "PATH": self.bin + os.pathsep + os.environ["PATH"],
            "HOME": self.home,
            "PLIST_BUDDY": os.path.join(self.bin, "PlistBuddy"),
            "FAKE_XCRUN_LOG": self.calls,
            "FAKE_APP_PIDS": self.apps,
            "FAKE_BOOTED": self.booted,
        }
        environment.update(settings)
        # 输出写到文件里：脚本后台那只看门的还要再转一圈才收，接着管道的话这里就得陪它等。
        with open(os.path.join(self.root, "stdout.txt"), "w", encoding="utf-8") as output:
            done = subprocess.run(
                ["bash", SCRIPT, "/nowhere/CastLink.app", device, "-CastLinkDemo"],
                env=environment, stdout=output, stderr=subprocess.STDOUT, timeout=120)
        with open(os.path.join(settings.get("UI_OUTPUT", self.out), "trial.log"), encoding="utf-8") as log:
            said = log.read()
        with open(self.calls, encoding="utf-8") as calls:
            called = calls.read().splitlines()
        return done.returncode, said, called

    def test_native_scene_batch_uses_one_boot_and_never_reuses_an_old_screenshot(self):
        os.makedirs(self.out)
        old = os.path.join(self.out, "home.png")
        with open(old, "wb") as marker:
            marker.write(b"previous")
        output = os.path.join(self.root, "fresh")
        code, said, calls = self.trial(UI_SCENES="scan joining-ax", UI_OUTPUT=output)
        self.assertEqual(code, 0, said)
        self.assertEqual(sum("simctl bootstatus " in line for line in calls), 1)
        self.assertTrue(any("-CastLinkDemo -CastLinkScene scan joining-ax" in line for line in calls))
        self.assertTrue(any("-AppleLanguages (zh-Hans) -AppleLocale zh_CN" in line for line in calls))
        for name in ["scan", "joining-ax"]:
            self.assertIn(f"simctl io {UDID} screenshot {output}/{name}.png", calls)
        self.assertTrue(os.path.exists(old))
        self.assertIn(f"simctl shutdown {UDID}", calls)

    def test_english_scene_batch_uses_english_system_navigation_too(self):
        code, said, calls = self.trial(
            UI_SCENES="single-ax-en studio-en-dark", UI_OUTPUT=os.path.join(self.root, "fresh"))
        self.assertEqual(code, 0, said)
        self.assertTrue(any("-AppleLanguages (en) -AppleLocale en_US" in line for line in calls))

    def test_native_batch_will_not_publish_a_different_scene_under_the_requested_name(self):
        code, said, calls = self.trial(
            UI_SCENES="browser", UI_OUTPUT=os.path.join(self.root, "fresh"), FAKE_WRONG_SCENE="settings")
        self.assertEqual(code, 4, said)
        self.assertFalse(any(" screenshot " in line for line in calls))
        self.assertIn(f"simctl shutdown {UDID}", calls)

    def test_shots_follow_the_wall_clock_and_the_log_says_when_each_was_really_taken(self):
        code, said, called = self.trial(
            SHOT_AT="1 2", FAKE_SHOT_SECONDS="2", CONTENT_SIZE="accessibility-extra-large", APPEARANCE="dark")
        self.assertEqual(code, 0, said)
        shots = re.findall(r"shot-(\d+)\.png），要的是启动 App 后第 (\d+) 秒，实际是第 (\d+) 秒", said)
        self.assertEqual([shot[:2] for shot in shots], [("1", "1"), ("2", "2")], said)
        # 头一张自己截了 2 秒：第二张的点（第 2 秒）已经过了，实际最早也是第 3 秒，日志里照实写。
        self.assertGreaterEqual(int(shots[0][2]), 1, said)
        self.assertGreaterEqual(int(shots[1][2]), 3, said)
        for second in ("1", "2"):
            self.assertTrue(os.path.exists(os.path.join(self.out, f"shot-{second}.png")), second)
        self.assertFalse(os.path.exists(os.path.join(self.out, "home.png")), "给了 SHOT_AT 就不出 home.png")
        # 先后：换字号、换深浅色 → 装 → 启动（启动参数原样带过去）→ 两张图 → 字号、深浅色换回去 → 关模拟器。
        order = [
            f"simctl ui {UDID} content_size accessibility-extra-large",
            f"simctl ui {UDID} appearance dark",
            f"simctl install {UDID} /nowhere/CastLink.app",
            f"simctl launch {UDID} com.example.castlink -CastLinkDemo",
            f"simctl io {UDID} screenshot {self.out}/shot-1.png",
            f"simctl io {UDID} screenshot {self.out}/shot-2.png",
            f"simctl ui {UDID} content_size large",
            f"simctl ui {UDID} appearance light",
            f"simctl shutdown {UDID}",
        ]
        self.assertEqual([call for call in called if call in order], order, called)

    def test_without_the_options_it_waits_and_takes_the_one_home_shot(self):
        code, said, called = self.trial(APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertIn(f"（{self.out}/home.png），启动 App 后 2 秒", said)
        self.assertTrue(os.path.exists(os.path.join(self.out, "home.png")))
        self.assertEqual([name for name in os.listdir(self.out) if name.startswith("shot-")], [])
        self.assertEqual([call for call in called if call.startswith("simctl ui ")], [], "没给字号、深浅色就不碰")
        self.assertIn(f"simctl shutdown {UDID}", called)

    def test_once_the_watchdog_trips_no_more_shots_are_taken_even_while_the_shutdown_is_slow(self):
        # App 一启动用户就回来了：看门 3 秒内看到、去关模拟器，这一关要 12 秒。要的那张图在第 8 秒——
        # 模拟器正在关的当中。
        code, said, called = self.trial(
            SHOT_AT="8", FAKE_USER_BACK=os.path.join(self.root, "user-back"),
            FAKE_SLOW_SHUTDOWN=os.path.join(self.root, "shut-down-once"), FAKE_SLOW_SHUTDOWN_SECONDS="12")
        self.assertEqual(code, 1, said)
        self.assertRegex(said, r"看门触发：压力 1，交换区 100 MB，已 \d+ 秒，键鼠空闲 5 秒 → 关掉模拟器")
        self.assertIn("看门触发：是", said)
        self.assertNotIn("截图：", said)
        self.assertNotIn("截完了", said)
        self.assertEqual([call for call in called if call.startswith("simctl io ")], [], "触发之后不再截图")
        self.assertEqual([name for name in os.listdir(self.out) if name.endswith(".png")], [])
        self.assertTrue(os.path.exists(os.path.join(self.out, "tripped")))
        # 关的是这一遍启动的那一台：别的模拟器（别人开着的）不归它管。
        shutdowns = [call for call in called if call.startswith("simctl shutdown")]
        self.assertEqual(set(shutdowns), {f"simctl shutdown {UDID}"}, called)

    def test_settings_the_watchdog_left_changed_are_put_back_by_the_next_trial(self):
        left = os.path.join(self.out, f"ui-left-{UDID}")
        code, said, called = self.trial(
            SHOT_AT="8", CONTENT_SIZE="accessibility-extra-large", APPEARANCE="dark",
            FAKE_USER_BACK=os.path.join(self.root, "user-back"))
        self.assertEqual(code, 1, said)
        self.assertIn("字号换成 accessibility-extra-large：退出码 0", said)
        self.assertIn(f"字号 / 深浅色没换回去（模拟器已经关了）：记在 {left}，下一次试验启动完先换回去", said)
        with open(left, encoding="utf-8") as marks:
            self.assertEqual(marks.read().split(), ["content_size", "appearance"])
        before = len(called)

        # 中间插一遍另一台模拟器的（两种机型换着截）：记号是各台各一个，这一遍不替那一台换、也不收它的记号。
        code, said, called = self.trial(device="iPhone 17 Pro", APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertNotIn("上一次试验没换回去", said)
        self.assertEqual([call for call in called[before:] if call.startswith("simctl ui ")], [])
        self.assertIn(f"simctl install {OTHER_UDID} /nowhere/CastLink.app", called[before:])
        self.assertTrue(os.path.exists(left), "那一台的记号还在")
        before = len(called)

        # 那一台的下一遍什么都没要：启动完先把上一遍留下的换回去，再装 App；记号收掉。
        code, said, called = self.trial(APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertIn("上一次试验没换回去的字号 / 深浅色：现在换回 large / light，退出码 0 / 0", said)
        self.assertNotIn("没换回去（", said)
        order = [
            f"simctl ui {UDID} content_size large",
            f"simctl ui {UDID} appearance light",
            f"simctl install {UDID} /nowhere/CastLink.app",
        ]
        self.assertEqual([call for call in called[before:] if call in order], order, called[before:])
        self.assertFalse(os.path.exists(left))
        self.assertTrue(os.path.exists(os.path.join(self.out, "home.png")))
        self.assertFalse(os.path.exists(os.path.join(self.out, "tripped")), "上一遍的看门没管到这一遍头上")

        # 再下一遍：没有记号了，没要字号、深浅色就不碰。
        before = len(called)
        code, said, called = self.trial(APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertEqual([call for call in called[before:] if call.startswith("simctl ui ")], [])

    def started(self, called):
        """这一遍动过哪一台模拟器（等它启动完的那一句里的设备号）。一台都没动过为空。"""
        return [call.split()[2] for call in called if call.startswith("simctl bootstatus ")]

    def test_a_name_found_under_two_systems_is_refused_until_the_system_is_named(self):
        code, said, called = self.trial(device="iPhone 16", APP_WAIT="1")
        self.assertEqual(code, 2, said)
        self.assertIn("「iPhone 16」有 2 台", said)
        self.assertIn(f"iOS 16.4（{OLD_UDID}）", said)
        self.assertIn(f"iOS 26.0（{NEW_UDID}）", said)
        self.assertIn("SIM_OS", said)
        self.assertEqual(self.started(called), [], "不知道要哪一台就一台都不动")

    def test_the_named_system_picks_the_device_under_it(self):
        for system, udid in (("16.4", OLD_UDID), ("26.0", NEW_UDID)):
            code, said, called = self.trial(device="iPhone 16", SIM_OS=system, APP_WAIT="1")
            self.assertEqual(code, 0, said)
            self.assertIn(f"开始：iPhone 16，iOS {system}（{udid}）", said)
            self.assertEqual(self.started(called)[-1], udid)
            self.assertIn(f"simctl install {udid} /nowhere/CastLink.app", called)

    def test_a_device_identifier_is_taken_as_it_is(self):
        code, said, called = self.trial(device=NEW_UDID, APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertIn(f"开始：iPhone 16，iOS 26.0（{NEW_UDID}）", said)
        self.assertEqual(self.started(called), [NEW_UDID])

    def test_a_name_with_brackets_of_its_own_is_still_found(self):
        code, said, called = self.trial(device="iPhone SE (3rd generation)", APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertEqual(self.started(called), [BRACKETED_UDID])

    def test_a_device_that_is_not_there_is_said_so(self):
        for device, system in (("iPhone 99", None), ("iPhone 17e", "16.4"), (UDID.replace("A", "B"), None)):
            settings = {"SIM_OS": system} if system else {}
            code, said, called = self.trial(device=device, **settings)
            self.assertEqual(code, 2, said)
            self.assertIn("找不到设备", said)
            self.assertEqual(self.started(called), [])

    def test_an_install_that_fails_ends_the_trial_and_the_exit_code_says_so(self):
        code, said, called = self.trial(APP_WAIT="1", FAKE_INSTALL_CODE="70")
        self.assertEqual(code, 4, said)
        self.assertIn("安装：退出码 70", said)
        self.assertIn("这一遍没成：安装", said)
        self.assertEqual([call for call in called if call.startswith(("simctl launch ", "simctl io "))], [])
        self.assertEqual([name for name in os.listdir(self.out) if name.endswith(".png")], [])
        self.assertIn(f"simctl shutdown {UDID}", called, "没成也照样把这一台关掉")

    def test_a_launch_that_fails_takes_no_shot_of_the_home_screen(self):
        code, said, called = self.trial(SHOT_AT="1", FAKE_LAUNCH_CODE="3")
        self.assertEqual(code, 4, said)
        self.assertIn("：退出码 3", said)
        self.assertIn("这一遍没成：启动 App", said)
        self.assertEqual([call for call in called if call.startswith("simctl io ")], [])
        self.assertIn(f"simctl shutdown {UDID}", called)

    def test_a_shot_that_fails_is_not_a_trial_that_passed(self):
        for settings in ({"SHOT_AT": "1 2"}, {"APP_WAIT": "1"}):
            code, said, called = self.trial(FAKE_SHOT_CODE="60", **settings)
            self.assertEqual(code, 4, said)
            self.assertIn("截图：退出码 60", said)
            self.assertIn("这一遍没成：截图", said)
            self.assertEqual([name for name in os.listdir(self.out) if name.endswith(".png")], [])
        # 两张都要：头一张没截成，第二张照样去截（后面的可能截得成）。
        code, said, called = self.trial(FAKE_SHOT_CODE="60", SHOT_AT="1 2")
        self.assertEqual(len([call for call in called if call.startswith("simctl io ")][-2:]), 2)
        self.assertEqual(said.count("截图：退出码 60"), 2, said)

    def test_a_setting_the_simulator_refuses_ends_the_trial_before_the_app_is_installed(self):
        code, said, called = self.trial(APP_WAIT="1", CONTENT_SIZE="huge", FAKE_REFUSED_SETTING="huge")
        self.assertEqual(code, 4, said)
        self.assertIn("字号换成 huge：退出码 64", said)
        self.assertIn("这一遍没成：换字号", said)
        self.assertEqual([call for call in called if call.startswith(("simctl install ", "simctl io "))], [])

    def test_the_watchdog_still_wins_over_a_step_that_failed(self):
        # 用户回来了、看门关了模拟器：这一遍的退出码照旧是 1，不因为后面的步骤跟着没成而变成别的。
        code, said, called = self.trial(
            SHOT_AT="8", FAKE_USER_BACK=os.path.join(self.root, "user-back"), FAKE_SHOT_CODE="60")
        self.assertEqual(code, 1, said)

    def test_an_app_that_is_gone_after_launching_is_not_a_trial_that_passed(self):
        # 启动那一句成了、报了进程号，进程随后就没了（一启动就崩）。两种截法都不再往下截。
        for settings in ({"SHOT_AT": "2 4"}, {"APP_WAIT": "2"}):
            code, said, called = self.trial(FAKE_APP_GONE="1", **settings)
            self.assertEqual(code, 4, said)
            self.assertIn("启动 App（com.example.castlink -CastLinkDemo）：退出码 0", said)
            self.assertRegex(said, r"这一遍没成：App 的进程没了（进程号 \d+，启动 App 后第 \d+ 秒）")
            self.assertEqual([call for call in called if call.startswith("simctl io ")], [], "不对着桌面截图")
            self.assertEqual([name for name in os.listdir(self.out) if name.endswith(".png")], [])
            self.assertIn(f"simctl shutdown {UDID}", called, "没成也照样把这一台关掉")

    def test_an_app_that_stays_up_is_named_by_its_process_in_the_log(self):
        code, said, called = self.trial(APP_WAIT="1")
        self.assertEqual(code, 0, said)
        with open(self.apps, encoding="utf-8") as pids:
            started = pids.read().split()
        self.assertEqual(len(started), 1)
        self.assertIn(f"App 的进程号 {started[0]}", said)
        self.assertNotIn("App 的进程没了", said)

    def test_a_launch_that_names_no_process_is_not_taken_on_trust(self):
        # 启动那一句返回 0，可没报进程号：App 还在不在没法看，不当成「起来了」。
        code, said, called = self.trial(APP_WAIT="1", FAKE_LAUNCH_SAYS_NOTHING="1")
        self.assertEqual(code, 4, said)
        self.assertIn("这一遍没成：启动 App 没报进程号", said)
        self.assertEqual([call for call in called if call.startswith("simctl io ")], [])

    def test_the_watchdog_shutting_the_simulator_down_is_not_read_as_the_app_crashing(self):
        # 看门关了模拟器，App 自然跟着没了（假的 simctl 关模拟器时把那个进程收掉）：退出码照旧是 1。
        code, said, called = self.trial(SHOT_AT="8", FAKE_USER_BACK=os.path.join(self.root, "user-back"))
        self.assertEqual(code, 1, said)
        self.assertIn("看门触发：是", said)
        self.assertNotIn("App 的进程没了", said)

    def test_a_simulator_that_was_already_on_is_left_on(self):
        # 这台模拟器是别人开着的（清单里它是 Booted）：试完不关它，只把这一遍启动的 App 停掉。
        code, said, called = self.trial(APP_WAIT="1", FAKE_ALREADY_ON=UDID)
        self.assertEqual(code, 0, said)
        self.assertIn("本来就开着", said)
        self.assertEqual([call for call in called if call.startswith("simctl shutdown")], [], called)
        self.assertIn(f"simctl terminate {UDID} com.example.castlink", called)
        self.assertTrue(os.path.exists(os.path.join(self.out, "home.png")))
        self.assertEqual([name for name in os.listdir(self.out) if name.startswith("started-")], [])

    def test_the_settings_of_a_simulator_that_was_already_on_are_not_touched(self):
        # 字号、深浅色是记在模拟器上的；别人开着的那一台换了，试完只会换成默认的那一种，换不回它原来的样子。
        # 所以不换：说清楚，一样都不动。
        for settings in ({"CONTENT_SIZE": "accessibility-extra-large"}, {"APPEARANCE": "dark"}):
            code, said, called = self.trial(APP_WAIT="1", FAKE_ALREADY_ON=UDID, **settings)
            self.assertEqual(code, 2, said)
            self.assertIn("本来就开着", said)
            self.assertIn("CONTENT_SIZE / APPEARANCE", said)
            self.assertEqual(self.started(called), [], "一样都不动")
            self.assertEqual([call for call in called if call.startswith(("simctl ui ", "simctl install "))], [])

    def test_the_watchdog_leaves_a_simulator_that_was_already_on_running(self):
        code, said, called = self.trial(
            SHOT_AT="8", FAKE_USER_BACK=os.path.join(self.root, "user-back"), FAKE_ALREADY_ON=UDID)
        self.assertEqual(code, 1, said)
        self.assertIn("看门触发：是", said)
        self.assertEqual([call for call in called if call.startswith("simctl shutdown")], [], called)
        self.assertEqual(called.count(f"simctl terminate {UDID} com.example.castlink"), 1, called)
        self.assertEqual([call for call in called if call.startswith("simctl io ")], [])

    def test_an_app_started_on_a_simulator_that_was_already_on_is_stopped_even_if_its_process_is_unknown(self):
        # 启动那一句成了、没报进程号，这一遍到此为止——可 App 是起来了的，别人开着的那台模拟器上不留着它。
        code, said, called = self.trial(APP_WAIT="1", FAKE_ALREADY_ON=UDID, FAKE_LAUNCH_SAYS_NOTHING="1")
        self.assertEqual(code, 4, said)
        self.assertIn(f"simctl terminate {UDID} com.example.castlink", called)
        self.assertEqual([call for call in called if call.startswith("simctl shutdown")], [], called)

    def test_once_the_watchdog_trips_while_installing_the_app_is_not_launched(self):
        # 装的当中用户回来了（这一装 5 秒，看门 3 秒看一次）：装完不再启动 App。早先照样往下启动——这一遍启动的
        # 模拟器正在被关，启动自然不成；本来就开着的那一台上却会真把 App 起起来，人已经回来了。
        for settings in ({}, {"FAKE_ALREADY_ON": UDID}):
            code, said, called = self.trial(
                APP_WAIT="1", FAKE_USER_BACK=os.path.join(self.root, "user-back"),
                FAKE_USER_BACK_AT_INSTALL="1", FAKE_INSTALL_SECONDS="5", **settings)
            self.assertEqual(code, 1, said)
            self.assertIn("看门触发：是", said)
            self.assertEqual([call for call in called if call.startswith("simctl launch ")], [], called)
            self.assertFalse(any(call.startswith("simctl terminate ") for call in called), called)
            self.assertEqual([call for call in called if call.startswith("simctl io ")], [])
            os.remove(os.path.join(self.root, "user-back"))
            os.remove(self.calls)

    # MARK: 不做的那两种、启动没完成

    def test_it_does_nothing_while_someone_is_at_the_mac(self):
        back = os.path.join(self.root, "user-back")
        with open(back, "w", encoding="utf-8"):
            pass
        environment = {
            "PATH": self.bin + os.pathsep + os.environ["PATH"], "HOME": self.home,
            "PLIST_BUDDY": os.path.join(self.bin, "PlistBuddy"), "FAKE_XCRUN_LOG": self.calls,
            "FAKE_APP_PIDS": self.apps, "FAKE_USER_BACK": back,
        }
        done = subprocess.run(
            ["bash", SCRIPT, "/nowhere/CastLink.app"], env=environment, capture_output=True, timeout=60)
        self.assertEqual(done.returncode, 3, done.stdout.decode("utf-8", "replace"))
        self.assertIn("有人正在用 Mac（键鼠空闲 5 秒，不到 10 分钟）：不做", done.stdout.decode("utf-8", "replace"))
        self.assertFalse(os.path.exists(self.calls), "一句 simctl 都没叫")

    def test_it_does_nothing_while_another_build_is_running(self):
        environment = {
            "PATH": self.bin + os.pathsep + os.environ["PATH"], "HOME": self.home,
            "PLIST_BUDDY": os.path.join(self.bin, "PlistBuddy"), "FAKE_XCRUN_LOG": self.calls,
            "FAKE_APP_PIDS": self.apps, "FAKE_BUILD_RUNNING": "1",
        }
        done = subprocess.run(
            ["bash", SCRIPT, "/nowhere/CastLink.app"], env=environment, capture_output=True, timeout=60)
        self.assertEqual(done.returncode, 3, done.stdout.decode("utf-8", "replace"))
        self.assertIn("有别的构建在跑：不做", done.stdout.decode("utf-8", "replace"))
        self.assertFalse(os.path.exists(self.calls), "一句 simctl 都没叫")

    def test_a_simulator_that_does_not_finish_booting_ends_the_trial(self):
        code, said, called = self.trial(APP_WAIT="1", FAKE_BOOT_CODE="149")
        self.assertEqual(code, 1, said)
        self.assertIn("启动没完成（退出码 149）", said)
        self.assertEqual([call for call in called if call.startswith(("simctl install ", "simctl launch "))], [])
        self.assertIn(f"simctl shutdown {UDID}", called, "没启动完也照样关")
        self.assertEqual([name for name in os.listdir(self.out) if name.startswith("started-")], [], "记号收掉")

    def test_the_watchdog_tripping_while_the_simulator_boots_ends_the_trial(self):
        code, said, called = self.trial(
            APP_WAIT="1", FAKE_USER_BACK=os.path.join(self.root, "user-back"),
            FAKE_USER_BACK_AT_BOOT="1", FAKE_BOOT_SECONDS="5")
        self.assertEqual(code, 1, said)
        self.assertIn("看门触发：是", said)
        self.assertEqual([call for call in called if call.startswith(("simctl install ", "simctl launch "))], [])

    def test_a_step_that_fails_after_the_watchdog_tripped_is_still_the_watchdogs_doing(self):
        # 装的当中看门触发（模拟器被它关了），这一装跟着没成：退出码照旧是 1，日志里不把它说成「安装没成」。
        code, said, called = self.trial(
            APP_WAIT="1", FAKE_USER_BACK=os.path.join(self.root, "user-back"),
            FAKE_USER_BACK_AT_INSTALL="1", FAKE_INSTALL_SECONDS="5", FAKE_INSTALL_CODE="70")
        self.assertEqual(code, 1, said)
        self.assertIn("安装：退出码 70", said)
        self.assertNotIn("这一遍没成", said)
        self.assertIn("看门触发：是", said)

    # MARK: 看门的另外两样

    def test_memory_pressure_and_swap_trip_the_watchdog_too(self):
        for what, expected in (("FAKE_PRESSURE", "压力 2，交换区 100 MB"), ("FAKE_SWAP", "压力 1，交换区 2000 MB")):
            with self.subTest(what):
                raised = os.path.join(self.root, "raised")
                code, said, called = self.trial(SHOT_AT="8", FAKE_RAISE_AT_LAUNCH=raised, **{what: raised})
                os.remove(raised)
                self.assertEqual(code, 1, said)
                self.assertIn(f"看门触发：{expected}", said)
                self.assertIn("→ 关掉模拟器", said)
                self.assertEqual([call for call in called if call.startswith("simctl io ")], [])
                self.assertIn(f"simctl shutdown {UDID}", called)
                os.remove(self.calls)

    # MARK: 进程号是哪一行、App 半路没了

    def test_the_process_is_read_from_the_line_that_names_the_app(self):
        # 真的 simctl 打的是「<包名>: <进程号>」。别的行里带冒号和数字的（警告、提示）不当成它；行尾带回车、
        # 冒号后面没有空格的照认。
        formats = (
            "warning: 3 things: 99999\\n%s: %s\\n", "%s: %s\\nnote: 99999\\n", "%s:%s\\n", "%s: %s \\r\\n",
            "  2027-01-15 00:00:00.000 xcrun[1:2] hint\\n%s: %s\\n",
            # 另一个包名（和这个一样长）的那一行排在后面：不是它。
            "%s: %s\\nabc.example.castlinX: 99999\\n",
        )
        for layout in formats:
            with self.subTest(layout):
                code, said, called = self.trial(APP_WAIT="1", FAKE_LAUNCH_FORMAT=layout)
                with open(self.apps, encoding="utf-8") as pids:
                    started = pids.read().split()
                self.assertEqual(code, 0, said)
                self.assertIn(f"App 的进程号 {started[-1]}", said)
                os.remove(self.calls)

    def test_a_launch_line_that_names_something_else_is_not_the_apps_process(self):
        # `%.0s` 把包名那一个参数吃掉不打出来（假的 simctl 拿 printf 照这个格式打，参数依次是包名、进程号）。
        for layout in ("another.app%.0s: %s\\n", "%s: not-a-number\\n", "%s\\n", "pid%.0s %s\\n"):
            with self.subTest(layout):
                code, said, called = self.trial(APP_WAIT="1", FAKE_LAUNCH_FORMAT=layout)
                self.assertEqual(code, 4, said)
                self.assertIn("这一遍没成：启动 App 没报进程号", said)
                self.assertEqual([call for call in called if call.startswith("simctl io ")], [])
                os.remove(self.calls)

    def test_an_app_that_dies_between_two_shots_keeps_the_first_and_fails_the_trial(self):
        code, said, called = self.trial(SHOT_AT="1 7", FAKE_APP_LIVES="3")
        self.assertEqual(code, 4, said)
        self.assertIn("shot-1.png），要的是启动 App 后第 1 秒", said)
        self.assertRegex(said, r"这一遍没成：App 的进程没了（进程号 \d+，启动 App 后第 [3-5] 秒）")
        self.assertTrue(os.path.exists(os.path.join(self.out, "shot-1.png")), "先截到的那一张留着")
        self.assertFalse(os.path.exists(os.path.join(self.out, "shot-7.png")))
        self.assertEqual(len([call for call in called if call.startswith("simctl io ")]), 1)
        self.assertNotIn("截完了", said)

    def test_an_app_that_dies_while_the_single_shot_is_awaited_takes_no_shot(self):
        code, said, called = self.trial(APP_WAIT="8", FAKE_APP_LIVES="2")
        self.assertEqual(code, 4, said)
        self.assertRegex(said, r"这一遍没成：App 的进程没了（进程号 \d+，启动 App 后第 [2-5] 秒）")
        self.assertEqual([call for call in called if call.startswith("simctl io ")], [])
        self.assertFalse(os.path.exists(os.path.join(self.out, "home.png")))

    def test_an_app_already_gone_when_a_shot_is_due_at_once_is_not_shot(self):
        # 要的那一张的点已经到了（第 0 秒），等的那一圈一回都不转：截之前照样先看一眼 App 在不在。
        for settings in ({"SHOT_AT": "0"}, {"APP_WAIT": "0"}):
            with self.subTest(str(settings)):
                code, said, called = self.trial(FAKE_APP_GONE="1", **settings)
                self.assertEqual(code, 4, said)
                self.assertIn("这一遍没成：App 的进程没了", said)
                self.assertEqual([call for call in called if call.startswith("simctl io ")], [], "不对着桌面截")
                os.remove(self.calls)

    def test_an_app_that_dies_while_a_shot_is_being_taken_fails_the_trial(self):
        # 截这一张要 3 秒，App 在这当中没了：截完再看一眼，不在了——这一张不作数，退出码不是 0。
        for settings in ({"SHOT_AT": "1"}, {"APP_WAIT": "0"}):
            with self.subTest(str(settings)):
                code, said, called = self.trial(FAKE_APP_LIVES="2", FAKE_SHOT_SECONDS="3", **settings)
                self.assertEqual(code, 4, said)
                self.assertIn("截图：退出码 0", said)
                self.assertIn("这一遍没成：App 的进程没了", said)
                self.assertNotIn("截完了", said)
                os.remove(self.calls)

    def test_the_watchdog_tripping_before_the_install_means_nothing_is_installed(self):
        # 换字号的当中用户回来了（这一换自己是成的）：看门已经触发，不再往下装。
        code, said, called = self.trial(
            APP_WAIT="1", CONTENT_SIZE="accessibility-extra-large",
            FAKE_USER_BACK=os.path.join(self.root, "user-back"), FAKE_USER_BACK_AT_UI="1")
        self.assertEqual(code, 1, said)
        self.assertIn("字号换成 accessibility-extra-large：退出码 0", said)
        self.assertIn("看门触发：是", said)
        self.assertEqual([call for call in called if call.startswith(("simctl install ", "simctl launch "))], [])

    def test_the_watchdog_stops_the_app_on_a_simulator_that_was_already_on_without_waiting_for_the_trial(self):
        # 在截图开始后才让用户回来。看门必须在截图结束之前停掉 App，收场不能再按包名停第二次。
        code, said, called = self.trial(
            SHOT_AT="1", FAKE_SHOT_SECONDS="8", FAKE_ALREADY_ON=UDID, FAKE_USER_BACK_AT_SHOT="1",
            FAKE_USER_BACK=os.path.join(self.root, "user-back"))
        self.assertEqual(code, 1, said)
        self.assertIn("看门触发：是", said)
        stops = [index for index, call in enumerate(called) if call == f"simctl terminate {UDID} com.example.castlink"]
        self.assertEqual(len(stops), 1, called)
        self.assertIn("screenshot finished", called)
        self.assertLess(stops[0], called.index("screenshot finished"), called)
        self.assertIn("→ 只收本次启动的 App（模拟器本来就开着，不关）", said)
        self.assertEqual([call for call in called if call.startswith("simctl shutdown")], [])

    # MARK: 那台模拟器归不归这一遍收

    def test_a_simulator_that_is_starting_or_stopping_and_never_settles_is_left_alone(self):
        # 有人正在启动它、关它、建它（不是这一遍动的），等了也没停稳：不做——不启动、不换设置、不装、不关，
        # 也不留「这个脚本启动的」记号。早先除了「开着」之外的状态都算这一遍的：照样启动、试完关掉。
        for state in ("Shutting Down", "Booting", "Creating"):
            with self.subTest(state):
                code, said, called = self.trial(
                    APP_WAIT="1", FAKE_STATE=state, SETTLE_WAIT="2", CONTENT_SIZE="extra-large")
                self.assertEqual(code, 3, said)
                self.assertIn("没停稳：不做", said)
                self.assertEqual([call for call in called if not call.startswith("simctl list ")], [], called)
                self.assertEqual([name for name in os.listdir(self.out) if name.startswith("started-")], [])
                os.remove(self.calls)

    def test_a_simulator_that_finishes_shutting_down_or_being_created_is_then_this_trials_to_start(self):
        for state in ("Shutting Down", "Creating"):
            with self.subTest(state):
                code, said, called = self.trial(
                    APP_WAIT="1", FAKE_STATE=state, FAKE_STATE_THEN="Shutdown", FAKE_STATE_LISTS="1")
                self.assertEqual(code, 0, said)
                self.assertNotIn("本来就开着", said)
                self.assertIn(f"simctl shutdown {UDID}", called)
                self.assertFalse(os.path.exists(self.mark), "关了，记号收掉")
                os.remove(self.calls)

    def test_a_simulator_someone_else_is_starting_is_used_once_it_is_on_but_never_shut_down_or_changed(self):
        code, said, called = self.trial(
            APP_WAIT="1", FAKE_STATE="Booting", FAKE_STATE_THEN="Booted", FAKE_STATE_LISTS="1")
        self.assertEqual(code, 0, said)
        self.assertIn("这台模拟器本来就开着：试完不关它，只把 App 停掉", said)
        self.assertEqual([call for call in called if call.startswith("simctl shutdown")], [], called)
        self.assertEqual(called.count(f"simctl terminate {UDID} com.example.castlink"), 1)
        self.assertFalse(os.path.exists(self.mark))
        os.remove(self.calls)
        # 要换字号的：不替它换，直接退出，什么都不碰。
        code, said, called = self.trial(
            APP_WAIT="1", CONTENT_SIZE="extra-large", FAKE_STATE="Booting", FAKE_STATE_THEN="Booted",
            FAKE_STATE_LISTS="1")
        self.assertEqual(code, 2, said)
        self.assertEqual([call for call in called if not call.startswith("simctl list ")], [], called)

    def test_a_mark_only_counts_for_the_boot_it_was_written_for(self):
        # 上一遍留下了记号（没收场）。那之后别人把它关了又开、它上一次启动在记号之前、清单里说不出它几时启动的：
        # 这一回开机都不是这个脚本叫的——不关它，对不上的记号拿掉。早先记号在、它开着就算自己的，试完关掉。
        asked = int(time.time()) - 7200
        cases = (
            ("那之后一小时又启动过", self.utc(asked + 3600)), ("超出时限一秒", self.utc(asked + 901)),
            ("上一次启动在记号之前", self.utc(asked - 60)), ("清单里没有上一次启动的时刻", None),
            ("时刻不是世界时写法", self.utc(asked + 10).replace("Z", "+08:00")),
        )
        for why, booted in cases:
            with self.subTest(why):
                self.write_mark(asked)
                settings = {} if booted is None else {"FAKE_LAST_BOOTED": booted}
                code, said, called = self.trial(APP_WAIT="1", FAKE_ALREADY_ON=UDID, **settings)
                self.assertEqual(code, 0, said)
                self.assertIn("这台模拟器本来就开着：试完不关它，只把 App 停掉", said)
                self.assertNotIn("上一遍试验启动的", said)
                self.assertEqual([call for call in called if call.startswith("simctl shutdown")], [], called)
                self.assertFalse(os.path.exists(self.mark), "对不上的记号拿掉")
                os.remove(self.calls)

    def test_a_mark_that_does_not_say_when_it_was_written_proves_nothing(self):
        # 老版本留下的空记号：说不出是哪一回开机的。
        self.write_mark(None)
        code, said, called = self.trial(
            APP_WAIT="1", FAKE_ALREADY_ON=UDID, FAKE_LAST_BOOTED=self.utc(int(time.time())))
        self.assertEqual(code, 0, said)
        self.assertEqual([call for call in called if call.startswith("simctl shutdown")], [], called)
        self.assertFalse(os.path.exists(self.mark))

    def test_the_window_in_which_a_boot_counts_as_this_scripts_can_be_set(self):
        asked = int(time.time()) - 7200
        for window, booted, ours in (("60", asked + 60, True), ("60", asked + 61, False), (None, asked + 900, True)):
            with self.subTest(f"{window} {booted - asked}"):
                self.write_mark(asked)
                settings = {} if window is None else {"BOOT_WINDOW": window}
                code, said, called = self.trial(
                    APP_WAIT="1", FAKE_ALREADY_ON=UDID, FAKE_LAST_BOOTED=self.utc(booted), **settings)
                self.assertEqual(code, 0, said)
                self.assertEqual(f"simctl shutdown {UDID}" in called, ours, called)
                os.remove(self.calls)

    def test_a_stale_mark_on_a_simulator_that_is_off_changes_nothing(self):
        os.makedirs(self.out)
        for udid in (UDID, OTHER_UDID):
            with open(os.path.join(self.out, f"started-{udid}"), "w", encoding="utf-8"):
                pass
        code, said, called = self.trial(APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertNotIn("上一遍试验启动的", said)
        self.assertIn(f"simctl shutdown {UDID}", called)
        self.assertFalse(os.path.exists(os.path.join(self.out, f"started-{UDID}")))
        self.assertTrue(os.path.exists(os.path.join(self.out, f"started-{OTHER_UDID}")), "另一台的记号不归这一遍管")

    def cut_short(self, **settings):
        """跑一遍，走到启动 App 之后连同它的看门一起掐掉（ssh 断了）：收场没走到。"""
        environment = {
            "PATH": self.bin + os.pathsep + os.environ["PATH"], "HOME": self.home,
            "PLIST_BUDDY": os.path.join(self.bin, "PlistBuddy"), "FAKE_XCRUN_LOG": self.calls,
            "FAKE_APP_PIDS": self.apps, "FAKE_BOOTED": self.booted, "APP_WAIT": "60",
        }
        environment.update(settings)
        with open(os.path.join(self.root, "cut.txt"), "w", encoding="utf-8") as output:
            running = subprocess.Popen(
                ["bash", SCRIPT, "/nowhere/CastLink.app", "iPhone 17e"], env=environment, stdout=output,
                stderr=subprocess.STDOUT, start_new_session=True)
        try:
            for _ in range(200):
                if os.path.exists(self.calls):
                    with open(self.calls, encoding="utf-8") as calls:
                        if any(call.startswith("simctl launch ") for call in calls.read().splitlines()):
                            break
                time.sleep(0.05)
            else:
                self.fail("那一遍没走到启动 App")
        finally:
            os.killpg(running.pid, signal.SIGKILL)
            running.wait()
        os.remove(self.calls)

    def test_a_trial_cut_off_midway_leaves_its_mark_and_the_next_one_shuts_the_simulator_down(self):
        # ssh 断了：这一遍连同它的看门一起没了，收场没走到。记号留着（里面记着几时叫它启动的）；下一遍看到那一台
        # 开着、它上一次启动就是那一刻：认得出，试完关掉。
        self.cut_short()
        self.assertTrue(os.path.exists(self.mark), "没收场：记号留着")
        with open(self.mark, encoding="utf-8") as mark:
            written = mark.read()
        self.assertRegex(written, r"^asked=\d+\n$")

        # 下一遍又被掐了：记号还是原来那一个（它开着，这一遍没有再启动它——改写的话就对不上那一回开机了）。
        time.sleep(1.1)
        self.cut_short(FAKE_ALREADY_ON=UDID)
        with open(self.mark, encoding="utf-8") as mark:
            self.assertEqual(mark.read(), written)

        code, said, called = self.trial(APP_WAIT="1", FAKE_ALREADY_ON=UDID)
        self.assertEqual(code, 0, said)
        self.assertIn("这台模拟器是上一遍试验启动的、没收场：这一遍试完关掉", said)
        self.assertIn(f"simctl shutdown {UDID}", called)
        self.assertFalse(os.path.exists(self.mark))

    def test_whatever_goes_wrong_on_a_simulator_that_was_already_on_it_is_never_shut_down(self):
        cases = (
            ({"FAKE_INSTALL_CODE": "70"}, 4, False), ({"FAKE_LAUNCH_CODE": "3"}, 4, False),
            ({"FAKE_SHOT_CODE": "60"}, 4, True), ({"FAKE_APP_GONE": "1"}, 4, False), ({"FAKE_BOOT_CODE": "149"}, 1, False),
        )
        for settings, expected, app_stopped in cases:
            with self.subTest(str(settings)):
                code, said, called = self.trial(APP_WAIT="1", FAKE_ALREADY_ON=UDID, **settings)
                self.assertEqual(code, expected, said)
                self.assertEqual([call for call in called if call.startswith("simctl shutdown")], [], called)
                self.assertEqual(
                    called.count(f"simctl terminate {UDID} com.example.castlink"), int(app_stopped),
                    "仅当本次启动的 App 还在时停一次")
                self.assertIn("模拟器本来就开着，没关它", said)
                os.remove(self.calls)

    def test_a_leftover_restore_never_changes_a_device_someone_else_has_opened(self):
        os.makedirs(self.out)
        left = os.path.join(self.out, f"ui-left-{UDID}")
        with open(left, "w", encoding="utf-8") as mark:
            mark.write("appearance\n")
        code, said, calls = self.trial(APP_WAIT="0", FAKE_ALREADY_ON=UDID)
        self.assertEqual(code, 2, said)
        self.assertTrue(os.path.isfile(left))
        self.assertFalse(any(c.startswith(("simctl ui ", "simctl install ", "simctl launch ",
                                          "simctl terminate ", "simctl shutdown ")) for c in calls), calls)
        # 该设备下一次确实由脚本启动时再还原，不把责任丢掉。
        code, said, next_calls = self.trial(APP_WAIT="0")
        self.assertEqual(code, 0, said)
        self.assertIn(f"simctl ui {UDID} appearance light", next_calls[len(calls):])
        self.assertFalse(os.path.exists(left))

    def test_watchdog_during_launch_only_stops_the_app_if_launch_succeeded(self):
        for launch_code, expected in (("0", 1), ("70", 0)):
            with self.subTest(launch_code=launch_code):
                code, said, calls = self.trial(
                    FAKE_ALREADY_ON=UDID, FAKE_USER_BACK=os.path.join(self.root, "user-back"),
                    FAKE_LAUNCH_SECONDS="4", FAKE_LAUNCH_CODE=launch_code, APP_WAIT="0")
                os.remove(os.path.join(self.root, "user-back"))
                os.remove(self.calls)
                self.assertEqual(code, 1, said)
                self.assertEqual(calls.count(f"simctl terminate {UDID} com.example.castlink"), expected, calls)
                self.assertFalse(any(c.startswith(("simctl shutdown ", "simctl io ")) for c in calls), calls)
                self.assertFalse(any(name.startswith("launched-") for name in os.listdir(self.out)))

    def test_only_a_single_positive_pid_reported_for_the_expected_bundle_is_accepted(self):
        for output in ("com.example.castlink: 0", "unrelated: 1", "com.example.castlink: 1 2",
                       "com.example.castlink: 1\ncom.example.castlink: 2",
                       "com.example.castlink:1\r\ncom.example.castlink: 2"):
            with self.subTest(output=output):
                code, said, calls = self.trial(
                    APP_WAIT="0", FAKE_ALREADY_ON=UDID, FAKE_LAUNCH_OUTPUT=output)
                os.remove(self.calls)
                self.assertEqual(code, 4, said)
                self.assertFalse(any(c.startswith("simctl io ") for c in calls))
                self.assertEqual(calls.count(f"simctl terminate {UDID} com.example.castlink"), 1)
        code, said, calls = self.trial(
            APP_WAIT="0", FAKE_ALREADY_ON=UDID, FAKE_LAUNCH_FORMAT="%s:%s\\r\\nother diagnostic: 0\\n")
        self.assertEqual(code, 0, said)
        self.assertNotIn("App 的进程号 0", said)
        self.assertEqual(calls.count(f"simctl terminate {UDID} com.example.castlink"), 1)

    def test_dead_app_does_not_terminate_a_replacement_with_the_same_bundle(self):
        code, said, calls = self.trial(APP_WAIT="0", FAKE_ALREADY_ON=UDID, FAKE_APP_GONE="1")
        self.assertEqual(code, 4, said)
        self.assertFalse(any(c.startswith(("simctl terminate ", "simctl io ", "simctl shutdown "))
                             for c in calls), calls)

    def test_a_simulator_left_on_by_a_trial_that_was_cut_short_is_shut_down_by_the_next(self):
        # 上一遍启动了这台模拟器、没走到收场就被掐了（ssh 断了）：留下「是这个脚本启动的」记号。下一遍看到它开着、
        # 记号在：是自己留下的，试完照样关——不然它一直开着，没有人收。
        # 认得出靠的是时刻对得上：记号里记着几时叫它启动的，清单里它上一次启动就在那之后不久。
        asked = int(time.time()) - 7200
        self.write_mark(asked)
        code, said, called = self.trial(
            APP_WAIT="1", FAKE_ALREADY_ON=UDID, FAKE_LAST_BOOTED=self.utc(asked + 200))
        self.assertEqual(code, 0, said)
        self.assertIn("这台模拟器是上一遍试验启动的、没收场：这一遍试完关掉", said)
        self.assertIn(f"simctl shutdown {UDID}", called)
        self.assertFalse(os.path.exists(os.path.join(self.out, f"started-{UDID}")), "关了，记号收掉")

    def test_the_mark_of_having_started_it_goes_when_the_trial_ends(self):
        code, said, called = self.trial(APP_WAIT="1")
        self.assertEqual(code, 0, said)
        self.assertEqual([name for name in os.listdir(self.out) if name.startswith("started-")], [])
        # 没成的那一遍也一样。
        code, said, called = self.trial(APP_WAIT="1", FAKE_INSTALL_CODE="70")
        self.assertEqual(code, 4, said)
        self.assertEqual([name for name in os.listdir(self.out) if name.startswith("started-")], [])


if __name__ == "__main__":
    unittest.main()
