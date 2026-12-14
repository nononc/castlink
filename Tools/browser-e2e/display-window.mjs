// 一段时间里「显示了多少」怎么数：收到的、画了的、上屏了的分开报，窗口两头的积压单列。
//
// 页面状态（`window.__castlink.stats()`）里有四个数：
//   framesIn         收到的
//   framesDrawn      画了的（WebCodecs：画一次加一——页面在前台时一个刷新周期只画最新解出来的那一幅，没画就被
//                    顶掉的另数 framesSkipped；MSE：视频元素解出来的）
//   framesPresented  上屏了的（WebCodecs：一个刷新周期里画了几帧只算一次，页面在后台时不涨；
//                    MSE：视频元素报的合成帧数——浏览器不给每一帧的合成回调，这个数是估的）
//   framesShown      老口径：WebCodecs 上就是画了的，MSE 上就是合成帧数。留着和老的自报对照，不拿它判上屏。
//
// 判「上屏够不够」只用 framesPresented：页面在后台时出一帧画一帧，一帧都没上屏（在前台时两个数差不多）。早先看快慢的用例拿 framesShown 过门槛，真 Chrome 里量到过 10 秒的窗口报「上屏
// 641、收到 634」。窗口开头解码器里排着的帧会算进这一窗画了的，所以两头的积压单列出来，不据此说凭空多了帧。

/** 这一刻排着没处理的：解码器里的、等着追加进缓冲的。 */
export function backlog(s) {
  return { decode: s.decodeQueue || 0, append: s.queue || 0 };
}

/** 两次读到的页面状态之间上屏了几帧。 */
export function presentedBetween(previous, current) {
  return current.framesPresented - previous.framesPresented;
}

/** 窗口两头各读一次页面状态，算这一窗的数。`seconds`：窗口多长。 */
export function displayWindow(first, last, seconds) {
  const span = (name) => (last[name] || 0) - (first[name] || 0);
  const presented = presentedBetween(first, last);
  return {
    decoder: last.decoder, seconds,
    received: span('framesIn'), drawn: span('framesDrawn'), presented, legacyShown: span('framesShown'),
    presentedIsEstimate: last.decoder === 'mse',
    receivedRate: span('framesIn') / seconds, presentedRate: presented / seconds,
    backlogAtStart: backlog(first), backlogAtEnd: backlog(last),
  };
}

/** 一窗的数写成一句话。`pixelChanges`：从外面读像素看到的换帧次数（有探针的用例才有）。 */
export function describeWindow(w, pixelChanges) {
  const side = (b) => `解码 ${b.decode} / 追加 ${b.append}`;
  return `收到 ${w.received}，画了 ${w.drawn}，上屏 ${w.presented}${w.presentedIsEstimate ? '（估的）' : ''}` +
    (pixelChanges === undefined ? '' : `，像素换了 ${pixelChanges} 次`) +
    `；积压：开头 ${side(w.backlogAtStart)}，结尾 ${side(w.backlogAtEnd)}`;
}
