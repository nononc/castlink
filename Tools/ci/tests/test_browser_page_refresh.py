"""浏览器接收页数「上屏了几帧」的那一圈（WebCodecs 这条路）：有画才约刷新，画面停了它跟着停。

页面每画一帧叫一次 `painted()`；「上屏了的」要照刷新周期数——一个周期里画了好几帧，上屏的只有最后一帧——所以它
约 `requestAnimationFrame`，在回调（`refreshed`）里结算。早先画过头一帧之后这一圈就一直转：每个刷新周期约一次
自己，画面停了也不停。真 Chrome 里量过：标签页开着、停流 4 秒，一帧没来、一帧没画，这个回调照样跑了 240 回。

这里不起浏览器：把页面脚本里那两个函数原样抠出来（`Sources/Sinks/BrowserReceiver/BrowserReceiverPage.swift`），
拿 node 配一个假的 `requestAnimationFrame` 一个刷新周期一个刷新周期地推，核：
- 画面停了之后的刷新周期里回调一次都不跑；流回来照数，头一帧不漏。
- 一个周期里画几帧只约一次、只算上屏一次；每个周期都画的，每个周期算一次。
- 页面在后台（浏览器不叫刷新）时画了的照数，回到前台只补一次，之后不空转。
- 没有 `requestAnimationFrame` 的老浏览器：画一次算上屏一次。
真 Chrome 里的那一遍在 `Tools/browser-e2e/run.mjs` 的 `webcodecs-refresh-idle-when-stream-stops`。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import json
import os
import shutil
import subprocess
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PAGE = os.path.normpath(
    os.path.join(HERE, "..", "..", "..", "Sources", "Sinks", "BrowserReceiver", "BrowserReceiverPage.swift"))

HARNESS = r"""
const source = process.argv[1];
// 一台假的浏览器：约进来的回调排着，`refresh()` 是一个刷新周期——把这之前约的都叫一遍，答叫了几个。
function browser(hasRefresh) {
  let queue = [];
  const made = { asked: 0, stats: { framesDrawn: 0, framesPresented: 0 } };
  const window = hasRefresh ? { requestAnimationFrame(callback) { made.asked += 1; queue.push(callback); return made.asked; } } : {};
  const page = new Function('window', 'stats', source + '\nreturn { painted: painted, refreshed: refreshed };')(window, made.stats);
  made.painted = page.painted;
  made.refresh = () => { const due = queue; queue = []; due.forEach((callback) => callback(0)); return due.length; };
  made.idle = (cycles) => { let ran = 0; for (let i = 0; i < cycles; i += 1) ran += made.refresh(); return ran; };
  return made;
}
const out = {};
{
  // 每个刷新周期画一帧，连着 60 个周期；然后画面停了，再过 240 个周期（4 秒）；然后流回来，画一帧。
  const b = browser(true);
  for (let i = 0; i < 60; i += 1) { b.painted(); b.refresh(); }
  const streaming = { drawn: b.stats.framesDrawn, presented: b.stats.framesPresented, asked: b.asked };
  const idleCallbacks = b.idle(240);
  const afterIdle = { presented: b.stats.framesPresented, asked: b.asked };
  b.painted(); b.refresh();
  out.stops = { streaming, idleCallbacks, afterIdle, resumed: { drawn: b.stats.framesDrawn, presented: b.stats.framesPresented } };
}
{
  // 一个周期里涌出来三帧。
  const b = browser(true);
  b.painted(); b.painted(); b.painted();
  const asked = b.asked;
  b.refresh();
  out.burst = { asked, drawn: b.stats.framesDrawn, presented: b.stats.framesPresented, idleCallbacks: b.idle(10) };
}
{
  // 页面在后台：画了十帧，浏览器一个刷新都不叫；回到前台，头一个刷新周期到了；之后没有画面。
  const b = browser(true);
  for (let i = 0; i < 10; i += 1) b.painted();
  const hidden = { drawn: b.stats.framesDrawn, presented: b.stats.framesPresented, asked: b.asked };
  b.refresh();
  out.hidden = { hidden, back: b.stats.framesPresented, idleCallbacks: b.idle(240) };
}
{
  // 没有 requestAnimationFrame 的老浏览器。
  const b = browser(false);
  b.painted(); b.painted();
  out.legacy = { drawn: b.stats.framesDrawn, presented: b.stats.framesPresented };
}
console.log(JSON.stringify(out));
"""


def refresh_accounting():
    """页面脚本里数「画了的」「上屏了的」那一段：从声明那两个变量的一行，到下一段（`stats.keysAsked`）之前。"""
    with open(PAGE, encoding="utf-8") as page:
        lines = page.read().splitlines()
    first = next(index for index, line in enumerate(lines) if line.strip().startswith("var paintedSinceRefresh=0"))
    last = next(index for index, line in enumerate(lines) if line.strip().startswith("stats.keysAsked=0"))
    return "\n".join(lines[first:last])


class BrowserPageRefreshTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        node = shutil.which("node")
        if node is None:
            raise AssertionError("这条用例要 node（界面原型自检也要它）")
        source = refresh_accounting()
        assert "function painted()" in source and "function refreshed()" in source, source
        done = subprocess.run([node, "-e", HARNESS, source], capture_output=True, text=True, timeout=60)
        if done.returncode != 0:
            raise AssertionError(done.stderr)
        cls.out = json.loads(done.stdout)

    def test_nothing_is_called_back_once_the_picture_has_stopped(self):
        stops = self.out["stops"]
        self.assertEqual(stops["idleCallbacks"], 0, "画面停了：之后的刷新周期里一次都不叫")
        self.assertEqual(stops["streaming"], {"drawn": 60, "presented": 60, "asked": 60}, "每个周期画一帧：各算一次")
        self.assertEqual(stops["afterIdle"], {"presented": 60, "asked": 60}, "停着的时候不约、不多算")
        self.assertEqual(stops["resumed"], {"drawn": 61, "presented": 61}, "流回来的头一帧不漏")

    def test_frames_drawn_in_one_refresh_are_asked_for_once_and_presented_once(self):
        self.assertEqual(self.out["burst"], {"asked": 1, "drawn": 3, "presented": 1, "idleCallbacks": 0})

    def test_frames_drawn_in_the_background_are_presented_once_when_the_page_is_back(self):
        hidden = self.out["hidden"]
        self.assertEqual(hidden["hidden"], {"drawn": 10, "presented": 0, "asked": 1}, "后台画了的照数，上屏的不涨，只约一次")
        self.assertEqual(hidden["back"], 1, "回到前台补一次")
        self.assertEqual(hidden["idleCallbacks"], 0, "之后没有画面：不空转")

    def test_without_request_animation_frame_every_draw_counts_as_presented(self):
        self.assertEqual(self.out["legacy"], {"drawn": 2, "presented": 2})


if __name__ == "__main__":
    unittest.main()
