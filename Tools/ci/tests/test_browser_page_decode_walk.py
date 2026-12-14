"""浏览器接收页 WebCodecs 这条路上「解出来的帧怎么画、落后了怎么追」的那一段，照种子随便走。

那一段有四件事缠在一起：解出来的帧先放着、每个刷新周期只画最新一幅（约刷新的同时挂一只 250 毫秒的闹钟，
刷新迟迟不来就自己画）；解码器换掉、关掉的时候放着的那一幅要关掉；等着解的落后半秒的量、过了一秒没缓过来就
自己追一次（解码器清空重配、等关键帧、向手机要一个，最快十秒一次）；攒到 300 帧整条连接重来。页面的用例只钉了
写法，真 Chrome 的端到端只走得到几条固定的路。

这里不起浏览器：把页面脚本里那一段原样抠出来（`Sources/Sinks/BrowserReceiver/BrowserReceiverPage.swift`），拿
node 配假的解码器、假的刷新、假的闹钟和钟，照种子把这些事随便排——帧到、解码器吐帧（有快有慢）、刷新到、钟往前
走、页面进后台回前台、连接重来——每一步核：
- 解码器吐出来的每一帧都关了、只关一次（一帧不漏、不关两回）；换下来的解码器晚吐出来的当场关掉；关解码器、
  追的那一下放着的那一幅当场关掉。
- 画上去的那一帧画的时候没关、是现在这只解码器吐的，同一只解码器上越画越新。
- 追不追，和另写的一份照规矩算的对得上：一次不多、一次不少；手上这一帧是关键帧的不向手机要，不是的要一个。
- 解码器清空、新起之后送进去的头一帧是关键帧。
- 帧不来了之后，最后吐出来的那一幅画上去了——刷新一次都不来的浏览器上也是（等闹钟）。闹钟只管「约了刷新、
  四分之一秒还没来」的那一回，不提前画后面约着的；页面在后台时出一帧当场画一帧。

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
const seeds = Number(process.argv[2]), steps = Number(process.argv[3]), base = Number(process.argv[4]);

function dice(seed) {
  let a = (seed * 2654435761 + 0x9E3779B9) >>> 0;
  return function (bound) {
    a = (a + 0x6D2B79F5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return (((t ^ (t >>> 14)) >>> 0) % bound);
  };
}

function walk(seed, refreshWorks, pauseForAMinute = false) {
  const roll = dice(seed);
  const problems = [];
  const seen = { catchUps: 0, catchUpsOnAKey: 0, drawn: 0, skipped: 0, recovers: 0, drawnByTimer: 0, hiddenDraws: 0, lateFrames: 0 };
  function wrong(text) { if (problems.length < 5) problems.push('种子 ' + seed + '：' + text); }

  // ---- 假的浏览器 ----
  let now = 1000, refreshQueue = [], timers = [], timerIds = 0, inTimer = false;
  const frames = [];
  const document = { hidden: false };
  let askedAt = 0, refreshID = 0;
  const window = {
    requestAnimationFrame(callback) {
      askedAt = now;
      const id = refreshID++;
      refreshQueue.push({ id, callback });
      return id;
    },
    cancelAnimationFrame(id) { refreshQueue = refreshQueue.filter((item) => item.id !== id); }
  };
  if (['legacy', 'legacy-lost'].includes(process.argv[5])) delete window.cancelAnimationFrame;
  const performance = { now() { return now; } };
  function setTimeout(callback, delay) { timerIds += 1; timers.push({ id: timerIds, at: now + delay, callback }); return timerIds; }
  function clearTimeout(id) { timers = timers.filter((timer) => timer.id !== id); }
  function advance(ms) {
    const until = now + ms;
    while (true) {
      const due = timers.filter((timer) => timer.at <= until).sort((x, y) => x.at - y.at)[0];
      if (!due) break;
      timers = timers.filter((timer) => timer.id !== due.id);
      now = Math.max(now, due.at);
      inTimer = true; due.callback(); inTimer = false;
    }
    now = until;
  }
  function refresh() {
    if (!refreshWorks || document.hidden) return;
    const due = refreshQueue; refreshQueue = [];
    due.forEach((item) => item.callback(now));
  }
  let decoders = 0;
  const made = [];
  class VideoDecoder {
    constructor(init) { this.init = init; this.state = 'unconfigured'; this.queue = []; this.number = ++decoders; this.fresh = true; this.out = 0; this.resets = 0; made.push(this); }
    get decodeQueueSize() { return this.queue.length; }
    configure() { this.state = 'configured'; }
    decode(chunk) {
      if (this.state !== 'configured') throw new Error('没配好就送帧');
      if (this.fresh && chunk.type !== 'key') wrong('清空 / 新起之后送进去的头一帧不是关键帧');
      this.fresh = false;
      this.queue.push(chunk);
    }
    reset() { if (this.state === 'closed') throw new Error('已经关了'); this.queue = []; this.state = 'unconfigured'; this.fresh = true; this.resets += 1; }
    close() { this.queue = []; this.state = 'closed'; }
    // 吐出一帧（有等着解的才吐）。
    produce() {
      if (this.state !== 'configured' || !this.queue.length) return false;
      this.queue.shift();
      const frame = { decoder: this, id: ++this.out, resets: this.resets, closed: false, displayWidth: 64, displayHeight: 48,
        close() { if (this.closed) wrong('一帧关了两回'); this.closed = true; } };
      frames.push(frame);
      this.init.output(frame);
      // 页面在后台时浏览器不叫刷新：出一帧当场画一帧，不等。
      if (document.hidden && page.peek().dec === this && lastDrawn !== frame) wrong('页面在后台：出一帧没有当场画');
      return true;
    }
  }
  function EncodedVideoChunk(init) { this.type = init.type; }

  // ---- 页面那一段要的别的东西 ----
  const stats = { framesShown: 0, framesSkipped: 0, keysAsked: 0 };
  const sent = [];
  let lastDrawn = null, gone = 0, recovers = 0;
  const ctx = { drawImage(frame) {
    if (frame.closed) wrong('画了一帧已经关掉的');
    if (frame.decoder !== page.peek().dec) wrong('画了换下来的解码器吐的帧');
    if (lastDrawn && lastDrawn.decoder === frame.decoder && lastDrawn.id >= frame.id) wrong('越画越旧');
    lastDrawn = frame; seen.drawn += 1;
    // 闹钟是给「约了刷新、四分之一秒还没来」的：刷新来过了的那一回的闹钟要撤掉，不能回头把后面约着的那一幅提前画了。
    if (inTimer && now - askedAt < 250) wrong('闹钟提前画了：约刷新才过了 ' + (now - askedAt) + ' 毫秒');
    if (inTimer) seen.drawnByTimer += 1;
    if (document.hidden) seen.hiddenDraws += 1;
  } };
  const page = new Function(
    'window', 'document', 'performance', 'setTimeout', 'clearTimeout', 'VideoDecoder', 'EncodedVideoChunk', 'stats', 'ctx',
    'cv', 'fit', 'painted', 'gotLive', 'drew', 'decoderGone', 'wsSend', 'fail', 'recover', 'cannotPlay', 'T', 'hvcCodec', 'avcCodec',
    "var dec=null, needKey=true, fmt={fps:60,codec:'h264'}, wcCodec='', notice='';\n" + source +
    '\nreturn { decodeVideo: decodeVideo, closeDecoder: closeDecoder, peek: function(){ return { dec: dec, needKey: needKey, newest: newest }; } };'
  )(window, document, performance, setTimeout, clearTimeout, VideoDecoder, EncodedVideoChunk, stats, ctx,
    { width: 64, height: 48 }, function () {}, function () {}, function () {}, function () {}, function () { gone += 1; },
    function (message) { sent.push(message); }, function () {}, function () { recovers += 1; }, function () { wrong('解码器起不来'); }, {},
    function () { return 'hvc1.1.6.L93.B0'; }, function () { return 'avc1.42E01F'; });

  // ---- 另写的一份「追不追」----
  const limit = 30;
  let behindSince = 0, caughtUpAt = 0;
  function arrive(isKey) {
    const before = page.peek();
    const decoder = before.dec;
    // 页面只在「解码器配好了、不在等关键帧（或者这一帧就是关键帧）」的时候看落没落后。
    const looks = !!decoder && decoder.state === 'configured' && (!before.needKey || isKey);
    let shouldCatchUp = false;
    if (looks) {
      if (decoder.decodeQueueSize <= limit) behindSince = 0;
      else {
        if (!behindSince) behindSince = now;
        shouldCatchUp = now - behindSince >= 1000 && (!caughtUpAt || now - caughtUpAt >= 10000);
      }
    }
    const caught = stats.catchUps, asked = sent.length, goneBefore = gone, recoversBefore = recovers;
    page.decodeVideo(new Uint8Array(8), isKey, 0);
    const did = stats.catchUps - caught;
    if (did !== (shouldCatchUp ? 1 : 0)) wrong('追不追对不上：该追 ' + shouldCatchUp + '，追了 ' + did + ' 次（钟 ' + now + '）');
    if (did) {
      caughtUpAt = now; behindSince = 0; seen.catchUps += 1;
      if (isKey) seen.catchUpsOnAKey += 1;
      const requests = sent.slice(asked).filter((message) => message.type === 'keyframe').length;
      if (requests !== (isKey ? 0 : 1)) wrong('追的那一下向手机要了 ' + requests + ' 个关键帧（这一帧' + (isKey ? '是' : '不是') + '关键帧）');
      if (gone !== goneBefore + 1) wrong('追的那一下没有撤下操作');
      const after = page.peek();
      if (isKey && (after.needKey || !after.dec || after.dec.decodeQueueSize !== 1)) wrong('追的那一下手上是关键帧，没有从它接上');
      if (after.newest) wrong('追的那一下，放着的那一幅没有当场关掉');
      if (!isKey && !after.needKey) wrong('追了之后没有等关键帧');
    } else if (sent.length !== asked) wrong('没追却向手机要了东西');
    if (recovers !== recoversBefore) {
      // 攒到 300 帧：整条连接重来（新连接连上时页面关解码器）。
      seen.recovers += 1;
      closeDecoder();
    }
  }

  // 连接重来（新连接连上时页面关解码器）：放着的那一幅当场关掉，不留到下一次刷新。
  function closeDecoder() {
    page.closeDecoder(); behindSince = 0;
    if (page.peek().newest) wrong('关解码器的时候，放着的那一幅没有当场关掉');
  }

  if (['lost', 'late', 'legacy-lost'].includes(process.argv[5])) {
    // 浏览器丢掉首个预约（编号 0），随后恢复。已撤销的回调即便迟到也不能动下一轮。
    arrive(true); page.peek().dec.produce();
    const lost = refreshQueue.shift();
    advance(250);
    const first = seen.drawn;
    refreshWorks = true;
    let premature = 0, peak = 0;
    for (let i = 0; i < 60; i++) {
      arrive(false); page.peek().dec.produce();
      if (i === 0 && process.argv[5] === 'late') lost.callback(now);
      if (seen.drawn !== first + i) premature++;
      peak = Math.max(peak, refreshQueue.length);
      advance(16); refresh();
    }
    const resumed = seen.drawn - first;
    advance(500);
    return { first, resumed, premature, peak, byTimer: seen.drawnByTimer, drawn: seen.drawn, problems };
  }

  if (pauseForAMinute) {
    // 页面仍可见，刷新请求被保留但不执行；定时器应能继续画，不积累每次兜底的回调。
    for (let i = 0; i < 240; i++) {
      arrive(i === 0);
      page.peek().dec.produce();
      advance(250);
    }
    const pending = refreshQueue.length;
    refreshWorks = true;
    arrive(false);
    page.peek().dec.produce();
    refresh();
    const afterResume = seen.drawn;
    advance(500);
    return { pending, afterResume, drawn: seen.drawn, byTimer: seen.drawnByTimer, problems };
  }

  for (let step = 0; step < steps; step += 1) {
    const kind = roll(100);
    if (kind < 45) arrive(roll(40) === 0 || !page.peek().dec);
    else if (kind < 70) { const decoder = page.peek().dec; if (decoder) for (let n = roll(4); n > 0; n -= 1) decoder.produce(); }
    else if (kind < 82) refresh();
    else if (kind < 92) advance([3, 16, 40, 300, 1200][roll(5)]);
    else if (kind < 95) document.hidden = !document.hidden;
    else if (kind < 96) closeDecoder();
    else if (kind < 98) {
      // 换下来的解码器已经在解的那一帧晚一步才出来：关掉，不画、不放着。
      const retired = made.filter((decoder) => decoder !== page.peek().dec);
      if (retired.length) {
        const decoder = retired[roll(retired.length)];
        const frame = { decoder, id: ++decoder.out, resets: decoder.resets, closed: false, displayWidth: 64, displayHeight: 48,
          close() { if (this.closed) wrong('一帧关了两回'); this.closed = true; } };
        frames.push(frame);
        decoder.init.output(frame);
        if (!frame.closed) wrong('换下来的解码器晚吐出来的一帧没有当场关掉');
        seen.lateFrames += 1;
      }
    }
    else {
      // 一阵只收不解（解码器慢）：落后的量涨起来。
      for (let n = 20 + roll(60); n > 0; n -= 1) { arrive(false); if (roll(8) === 0) advance(16); }
    }
  }

  // 帧不来了：解码器把等着的都吐完，刷新到一次（到得了的话），再过半秒。
  document.hidden = false;
  const last = page.peek().dec;
  if (last) while (last.produce()) {}
  refresh();
  advance(500);
  refresh();
  // 追过一次（解码器清空过）之前吐的不算：那些是有意放掉的。
  const final = last ? frames.filter((frame) => frame.decoder === last && frame.resets === last.resets).pop() : null;
  if (final && lastDrawn !== final) wrong('帧不来了之后，最后吐出来的那一幅没画上去');
  if (page.peek().newest) wrong('收场时还放着一幅没画');
  page.closeDecoder();
  const open = frames.filter((frame) => !frame.closed).length;
  if (open) wrong('有 ' + open + ' 帧没关');
  seen.skipped = stats.framesSkipped;
  if (stats.framesShown !== seen.drawn) wrong('数的「画了几幅」和真画的对不上');
  return { problems, seen };
}

if (['paused', 'legacy', 'lost', 'late', 'legacy-lost'].includes(process.argv[5])) {
  console.log(JSON.stringify(walk(0, false, true)));
  process.exit(0);
}
const total = { catchUps: 0, catchUpsOnAKey: 0, drawn: 0, skipped: 0, recovers: 0, drawnByTimer: 0, hiddenDraws: 0, lateFrames: 0 };
const problems = [];
for (let seed = 0; seed < seeds; seed += 1) {
  for (const refreshWorks of [true, false]) {
    const result = walk(base + seed, refreshWorks);
    for (const key of Object.keys(total)) total[key] += result.seen[key];
    for (const problem of result.problems) if (problems.length < 8) problems.push((refreshWorks ? '' : '（刷新一次都不来）') + problem);
  }
}
console.log(JSON.stringify({ problems, total }));
"""


def decode_section():
    """页面脚本里 WebCodecs 画帧、追帧、解码的那一段：从声明「放着的那一幅」的一行，到 MSE 那一段之前。"""
    with open(PAGE, encoding="utf-8") as page:
        lines = page.read().splitlines()
    start = next(i for i, line in enumerate(lines) if "var newest=null, newestOf=null," in line)
    end = next(i for i, line in enumerate(lines) if i > start and "// ---- MSE 路径" in line)
    return "\n".join(lines[start:end])


class DecodeWalkTests(unittest.TestCase):
    def run_walk(self, seeds, steps, mode="walk"):
        node = shutil.which("node")
        self.assertIsNotNone(node, "这台机器上没有 node")
        base = int(os.environ.get("CASTLINK_FUZZ_SEED", "0") or 0)
        done = subprocess.run(
            [node, "-e", HARNESS, decode_section(), str(seeds), str(steps), str(base), mode],
            capture_output=True, text=True, timeout=300)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return json.loads(done.stdout)

    def test_paused_refresh_does_not_accumulate_drawing_callbacks(self):
        for mode in ("paused", "legacy"):
            with self.subTest(mode=mode):
                result = self.run_walk(0, 0, mode)
                self.assertEqual(result["problems"], [])
                self.assertEqual(result["byTimer"], 240)
                self.assertLessEqual(result["pending"], 1, "一分钟不能欠下 240 次刷新回调")
                self.assertEqual(result["afterResume"], 241)
                self.assertEqual(result["drawn"], 241, "恢复后旧定时器不得重复画")

    def test_lost_or_late_refresh_cannot_take_over_the_following_frames(self):
        for mode in ("lost", "late"):
            with self.subTest(mode=mode):
                result = self.run_walk(0, 0, mode)
                self.assertEqual(result["problems"], [])
                self.assertEqual(result["first"], 1)
                self.assertEqual(result["resumed"], 60, "恢复后每次刷新都要画，不应一直靠闹钟")
                self.assertEqual(result["premature"], 0, "旧回调不能抢画新一轮")
                self.assertLessEqual(result["peak"], 1)
                self.assertEqual(result["byTimer"], 1)
                self.assertEqual(result["drawn"], 61)

    def test_losing_a_refresh_without_a_cancel_api_does_not_limit_playback_to_four_fps(self):
        result = self.run_walk(0, 0, "legacy-lost")
        self.assertEqual(result["problems"], [])
        self.assertEqual(result["first"], 1)
        self.assertEqual(result["resumed"], 60)
        self.assertLessEqual(result["peak"], 1)
        self.assertEqual(result["drawn"], 61)

    def test_however_it_goes_every_frame_is_closed_once_and_catching_up_follows_the_rule(self):
        result = self.run_walk(seeds=200, steps=400)
        self.assertEqual(result["problems"], [], "\n".join(result["problems"]))
        seen = result["total"]
        # 各种要紧的情形都得撞到，不然这条用例是瞎的。
        self.assertGreater(seen["drawn"], 2000, seen)
        self.assertGreater(seen["skipped"], 500, seen)
        self.assertGreater(seen["catchUps"], 50, seen)
        self.assertGreater(seen["catchUpsOnAKey"], 0, seen)
        self.assertGreater(seen["drawnByTimer"], 100, seen)
        self.assertGreater(seen["hiddenDraws"], 100, seen)
        self.assertGreater(seen["recovers"], 0, seen)
        self.assertGreater(seen["lateFrames"], 100, seen)


if __name__ == "__main__":
    unittest.main()
