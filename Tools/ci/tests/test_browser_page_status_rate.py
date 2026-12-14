"""浏览器接收页左上角那一行状态里的「每秒多少帧」数的是上屏了的，不是画了的（WebCodecs 这条路）。

页面有三个数（见 `Sources/Sinks/BrowserReceiver/BrowserReceiverPage.swift`）：画了的（`drawn()`，画一次加一）、
上屏了的（`presented()`，一个刷新周期里画了几帧只算一次）、老口径的 `shown()`（WebCodecs 上就是画了的）。
状态行早先拿 `shown()` 算每秒帧数：解码器一口气吐出来的几帧画在同一个刷新周期里，屏上只换了一次，状态行却照
画的次数报——真 Chrome 里量到过 166 次绘制只落在 94 个刷新周期里。页面在后台时浏览器不叫刷新，一帧都没上屏，
状态行照样报三十帧。

这里不起浏览器：把页面脚本里那三个函数和每秒算一次状态行的那一段原样抠出来，拿 node 配上假的计数和时钟，
一秒一秒地推，看状态行写了什么。MSE 这条路上三个数本来就走视频元素报的合成帧数（估的），不变。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import json
import os
import re
import shutil
import subprocess
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PAGE = os.path.normpath(
    os.path.join(HERE, "..", "..", "..", "Sources", "Sinks", "BrowserReceiver", "BrowserReceiverPage.swift"))

HARNESS = r"""
const source = process.argv[1];
// 一张假的页面：`second(...)` 是过了一秒——这一秒里画了几帧、上屏了几帧（MSE：视频元素报多了几帧），然后每秒
// 一次的那个定时器到点。答这一下状态行写了什么。
function page(decoderKind) {
  let now = 0, tick = null, written = null, composited = 0;
  const stats = { framesShown: 0, framesDrawn: 0, framesPresented: 0 };
  const env = {
    decoderKind, stats,
    mseFrames: () => composited, mseDecoded: () => composited,
    performance: { now: () => now },
    setInterval: (callback) => { tick = callback; },
    render: () => {}, status: (text) => { written = text; },
    ws: { readyState: 1 }, notice: false, haveVideo: true, audioBlocked: false,
    cv: { width: 1280, height: 720 }, mv: { videoWidth: 1280, videoHeight: 720 },
  };
  new Function(...Object.keys(env), source)(...Object.values(env));
  return {
    second(drawn, presented) {
      stats.framesShown += drawn; stats.framesDrawn += drawn; stats.framesPresented += presented;
      composited += presented;
      now += 1000; written = null; tick();
      return written;
    },
  };
}
const out = {};
{
  // 每个刷新周期画一帧：画了的和上屏了的一样多。然后涌出来一串：一秒里画了 60 帧，屏上只换了 31 次。
  const p = page('webcodecs');
  out.steady = p.second(30, 30);
  out.burst = p.second(60, 31);
  out.afterBurst = p.second(30, 30);
}
{
  // 页面在后台：帧照来照画，浏览器一个刷新都不叫，一帧都没上屏。
  const p = page('webcodecs');
  p.second(30, 30);
  out.hidden = p.second(30, 0);
}
{
  const p = page('mse');
  out.mse = p.second(60, 25);
}
console.log(JSON.stringify(out));
"""


def status_line():
    """页面脚本里的三个计数函数，和每秒算一次状态行的那一段（从记上一次的数的那一行，到定时器收尾）。"""
    with open(PAGE, encoding="utf-8") as page:
        lines = page.read().splitlines()
    counters = [
        next(line for line in lines if line.strip().startswith("function %s(){" % name))
        for name in ("shown", "drawn", "presented")
    ]
    first = next(
        index for index, line in enumerate(lines)
        if re.match(r"var last\w+=0, lastTick=performance\.now\(\);", line.strip()))
    last = next(index for index in range(first, len(lines)) if lines[index].strip() == "},1000);")
    return "\n".join(counters + lines[first:last + 1])


class BrowserPageStatusRateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        node = shutil.which("node")
        if node is None:
            raise AssertionError("这条用例要 node（界面原型自检也要它）")
        source = status_line()
        assert "status('CastLink '" in source, source
        done = subprocess.run([node, "-e", HARNESS, source], capture_output=True, text=True, timeout=60)
        if done.returncode != 0:
            raise AssertionError(done.stderr)
        cls.out = json.loads(done.stdout)

    def test_a_burst_drawn_within_fewer_refreshes_reads_as_what_reached_the_screen(self):
        self.assertEqual(self.out["steady"], "CastLink 1280x720 30fps WebCodecs")
        self.assertEqual(self.out["burst"], "CastLink 1280x720 31fps WebCodecs", "画了 60 帧、屏上只换了 31 次")
        self.assertEqual(self.out["afterBurst"], "CastLink 1280x720 30fps WebCodecs")

    def test_frames_drawn_while_the_page_is_hidden_do_not_read_as_shown(self):
        self.assertEqual(self.out["hidden"], "CastLink 1280x720 0fps WebCodecs", "后台画的 30 帧一帧都没上屏")

    def test_mse_keeps_reading_what_the_video_element_says_it_composited(self):
        self.assertEqual(self.out["mse"], "CastLink 1280x720 25fps MSE")


if __name__ == "__main__":
    unittest.main()
