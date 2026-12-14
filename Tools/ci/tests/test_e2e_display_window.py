"""Tools/browser-e2e/display-window.mjs：真 Chrome 端到端里「这一窗显示了多少」怎么数。

页面分开数画了的（`framesDrawn`）和上屏了的（`framesPresented`）；老口径的 `framesShown` 在 WebCodecs 上就是
画了的。看快慢的用例（`demo-*`）早先拿 `framesShown` 当上屏的帧数去过门槛：解码器一口气吐出来的几帧画在同一个
刷新周期里，屏上只换了一次，也照画的次数算——真 Chrome 里量到过 10 秒的窗口报「上屏 641、收到 634」。

这里核这一个模块：
- 上屏的帧数、每秒上屏多少，照 `framesPresented` 算；画了的另列；老口径的数留着但不拿来判。
- 窗口两头的积压各自列出来（窗口开头排着的帧会算进这一窗画了的，不能据此说凭空多了帧）。
- MSE 上的上屏数是视频元素报的合成帧数，标成估的。
再核端到端脚本里看快慢、和像素对数的那几处用的是它，不是老口径。

跑法：python3 -m unittest discover -s Tools/ci/tests
"""
import json
import os
import re
import shutil
import subprocess
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
E2E = os.path.normpath(os.path.join(HERE, "..", "..", "browser-e2e"))

HARNESS = r"""
const { displayWindow, presentedBetween, describeWindow, backlog } = await import(process.argv[1]);
const page = (decoder, framesIn, drawn, presented, decodeQueue, queue) =>
  ({ decoder, framesIn, framesDrawn: drawn, framesPresented: presented,
     framesShown: decoder === 'mse' ? presented : drawn, decodeQueue, queue });
const out = {};
{
  // WebCodecs，10 秒：收到 634 帧，开头解码器里排着 7 帧所以画了 641，屏上换了 566 次。
  const first = page('webcodecs', 100, 90, 88, 7, 0), last = page('webcodecs', 734, 731, 654, 0, 0);
  out.burst = displayWindow(first, last, 10);
  out.burstText = describeWindow(out.burst);
  out.burstTextWithPixels = describeWindow(out.burst, 561);
  // 其中一秒：画了 60 帧，屏上只换了 20 次。
  out.second = presentedBetween(page('webcodecs', 0, 300, 280, 0, 0), page('webcodecs', 60, 360, 300, 0, 0));
}
{
  // 页面在后台的 4 秒：帧照来照画，一帧都没上屏。
  out.hidden = displayWindow(page('webcodecs', 200, 200, 200, 0, 0), page('webcodecs', 320, 320, 200, 0, 0), 4);
}
{
  // MSE，8 秒：收到 240 帧，视频元素解了 238 帧、报合成了 196 帧；结尾还有 2 段等着追加。
  out.mse = displayWindow(page('mse', 50, 50, 44, 0, 1), page('mse', 290, 288, 240, 0, 2), 8);
  out.mseText = describeWindow(out.mse);
}
out.backlog = backlog({ decodeQueue: 3, queue: 5 });
console.log(JSON.stringify(out));
"""


class DisplayWindowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        node = shutil.which("node")
        if node is None:
            raise AssertionError("这台机器上没有 node：真 Chrome 的端到端验证跑不了，这一段也核不了")
        module = "file://" + os.path.join(E2E, "display-window.mjs")
        done = subprocess.run(
            [node, "--input-type=module", "-e", HARNESS, module], capture_output=True, text=True, timeout=60)
        if done.returncode != 0:
            raise AssertionError(done.stderr)
        cls.out = json.loads(done.stdout)

    def test_presented_is_counted_by_refreshes_not_by_draws(self):
        burst = self.out["burst"]
        self.assertEqual(
            [burst["received"], burst["drawn"], burst["presented"], burst["legacyShown"]], [634, 641, 566, 641],
            "收到的、画了的、上屏了的各是各的；老口径的数就是画了的")
        self.assertAlmostEqual(burst["presentedRate"], 56.6)
        self.assertAlmostEqual(burst["receivedRate"], 63.4)
        self.assertEqual(self.out["second"], 20, "这一秒画了 60 帧，屏上只换了 20 次")

    def test_frames_drawn_in_the_background_are_not_presented(self):
        hidden = self.out["hidden"]
        self.assertEqual([hidden["received"], hidden["drawn"], hidden["presented"]], [120, 120, 0])
        self.assertEqual(hidden["presentedRate"], 0)

    def test_the_backlog_at_both_ends_is_listed(self):
        burst = self.out["burst"]
        self.assertEqual(burst["backlogAtStart"], {"decode": 7, "append": 0})
        self.assertEqual(burst["backlogAtEnd"], {"decode": 0, "append": 0})
        self.assertEqual(self.out["backlog"], {"decode": 3, "append": 5})
        self.assertEqual(
            self.out["burstText"], "收到 634，画了 641，上屏 566；积压：开头 解码 7 / 追加 0，结尾 解码 0 / 追加 0")
        self.assertEqual(
            self.out["burstTextWithPixels"],
            "收到 634，画了 641，上屏 566，像素换了 561 次；积压：开头 解码 7 / 追加 0，结尾 解码 0 / 追加 0")

    def test_on_mse_presented_is_marked_as_an_estimate(self):
        mse = self.out["mse"]
        self.assertEqual([mse["received"], mse["drawn"], mse["presented"]], [240, 238, 196])
        self.assertTrue(mse["presentedIsEstimate"], "MSE 没有每一帧的合成回调")
        self.assertFalse(self.out["burst"]["presentedIsEstimate"])
        self.assertEqual(
            self.out["mseText"], "收到 240，画了 238，上屏 196（估的）；积压：开头 解码 0 / 追加 1，结尾 解码 0 / 追加 2")

    def test_the_runner_judges_display_rate_through_this_module(self):
        with open(os.path.join(E2E, "run.mjs"), encoding="utf-8") as script:
            source = script.read()
        self.assertIn("from './display-window.mjs'", source)

        def body(name):
            start = source.index("async function %s(" % name)
            return source[start:source.index("\nasync function ", start + 1)]

        demo = body("demoStream")
        # 看快慢的两条：每秒够不够、整窗够不够，都从这个模块来；老口径只剩等出画面的那一句。
        self.assertIn("presentedBetween(previous, s) < fps * slowShare", demo)
        self.assertIn("displayWindow(first, s, elapsed)", demo)
        self.assertIn("describeWindow(", demo)
        self.assertEqual(len(re.findall(r"framesShown", demo)), 1, "只剩「等出画面」那一句")
        # 和像素对数的两处（放一遍、长跑）比的是上屏了的。
        self.assertIn("s.framesPresented >= FRAMES * 0.8 && s.framesPresented <= FRAMES", body("playOnce"))
        long_run = body("longRun")
        self.assertIn("presentedBetween(first.page, s)", long_run)
        self.assertNotIn("s.framesShown - first.shown", long_run)


if __name__ == "__main__":
    unittest.main()
