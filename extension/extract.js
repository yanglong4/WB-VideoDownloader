// 页面内提取器 v2：给每个 <video>/<audio> 找「它自己那一条标题」
// 返回：{ items:[{url,title}], slots:[{title,keys}] }
//   items = 页面里能直接读到的地址（mp4/直链等），blob: 地址读不到就靠 slots
//   slots = 按 DOM 顺序一个播放器一条，含标题和 ID 线索，用于「地址来自网络嗅探、只能按顺序对号」
(function () {
  var MAXT = 110;

  // 纯控件文字，不是标题
  var CTRL_ONLY = /^(播放|播放视频|暂停|下载|下载视频|全屏|网页全屏|查看|更多|展开|详情|分享|收藏|举报|下一集|上一集|选集|刷新|重试|关闭|静音|音量|设置|投屏|截图|倍速|play|pause|download|fullscreen|watch|more|share|mute|settings|hd|uhd|4k|8k|sd|超清|高清|标清|蓝光|流畅|\d{1,2}:\d{2}(:\d{2})?|\d+s?|×|✕|[<>«»|·•])$/i;
  var CTRL_SUB = /^(点击|立即|开始|免费|继续)(播放|下载|观看|试看)/;
  var PUNCT_ONLY = /^[\s\d.,:;\-–—|/\\()[\]{}<>«»·•…~!@#$%^&*+=_"'`?]+$/;
  // 明显的页面杂项，不是某个视频的标题
  var JUNK = /(登录|注册|广告|客户端|APP下载|版权|免责声明|意见反馈|版权所有|友情链接|相关推荐|热门推荐|猜你喜欢|更多视频|上一页|下一页|返回列表|首页|分类|标签|评论区|展开全部)/i;
  var HEAD_SEL = 'h1,h2,h3,h4,h5,h6,figcaption,caption,dt,strong,b,' +
    '[class*="title"],[class*="Title"],[class*="name"],[class*="Name"],[class*="subject"],' +
    '[itemprop="name"],[data-title]';

  function clean(s) {
    if (s === null || s === undefined) return '';
    s = String(s).replace(/\u00a0/g, ' ').replace(/[\r\n\t]+/g, ' ').replace(/\s{2,}/g, ' ').trim();
    // 头尾常挂的分隔符/箭头
    s = s.replace(/^[|·•>\-–—»\s]+/, '').replace(/[|·•<\-–—«\s]+$/, '');
    // 尾巴上跟着的控件词（同一个条里既放标题又放按钮的情况）
    var g = 0;
    while (g++ < 3) {
      var s2 = s.replace(/[\s|·\-–—]*(播放|下载|全屏|收藏|分享|举报|更多|查看|play|download)$/i, '').trim();
      if (s2 === s) break;
      s = s2;
    }
    if (s.length > MAXT) s = s.slice(0, MAXT).trim();
    return s;
  }

  function usable(s) {
    if (!s || s.length < 3 || s.length > MAXT) return false;
    if (CTRL_ONLY.test(s)) return false;
    if (CTRL_SUB.test(s)) return false;
    if (PUNCT_ONLY.test(s)) return false;
    if (JUNK.test(s) && s.length < 30) return false;
    return true;
  }

  function ownText(el) {
    if (!el) return '';
    var a = '';
    try {
      a = el.getAttribute('title') || el.getAttribute('aria-label') || el.getAttribute('data-title') || '';
    } catch (e) {}
    a = clean(a);
    if (a && usable(a)) return a;
    var t = '';
    try { t = el.innerText; } catch (e2) { t = ''; }
    if (!t) { try { t = el.textContent; } catch (e3) { t = ''; } }
    return clean(t);
  }

  function rectOf(el) {
    try {
      var r = el.getBoundingClientRect();
      if (!r) return null;
      return { top: r.top, bottom: r.bottom, left: r.left, right: r.right, width: r.width, height: r.height };
    } catch (e) { return null; }
  }

  function hasMedia(el) {
    try { return !!(el.querySelector && el.querySelector('video,audio')); } catch (e) { return false; }
  }

  function posterTitle(v) {
    var poster = '';
    try { poster = v.getAttribute('poster') || ''; } catch (e) {}
    if (!poster) return '';
    try {
      var p = new URL(poster, location.href).pathname.split('/').pop() || '';
      p = decodeURIComponent(p).replace(/\.[a-z0-9]{2,5}$/i, '');
      p = clean(p.replace(/[_\-+.]+/g, ' '));
      if (p && p.length >= 4 && !/^(video|movie|thumb|poster|cover|img|image|default)$/i.test(p)) return p;
    } catch (e2) {}
    return '';
  }

  // ---------- 打分：判断一个元素像不像「这个视频的标题」 ----------
  function scoreOf(el, v, hops, vr, adj) {
    var txt = ownText(el);
    if (!usable(txt)) return -1e9;
    if (hasMedia(el)) return -1e9;           // 里面装着播放器，是另一个块
    var s = 0;
    var tag = String(el.tagName || '').toLowerCase();
    if (/^h[1-6]$/.test(tag)) s += 34;
    else if (tag === 'figcaption' || tag === 'caption' || tag === 'dt' || tag === 'p') s += 22;
    else if (tag === 'strong' || tag === 'b') s += 12;

    var meta = '';
    try { meta = String(el.className || '') + ' ' + String(el.id || ''); } catch (e) { meta = ''; }
    if (/(title|name|heading|subject|caption|desc|txt)/i.test(meta)) s += 14;
    if (/(btn|button|control|toolbar|operate|action|menu|nav|tab|pager|crumb|footer|sidebar|comment)/i.test(meta)) s -= 34;

    if (txt.length >= 6) s += 6;
    // "NO1：xxx" / "12、xxx" / "3. xxx" 这种带序号的标题，命中率很高
    if (/^\s*(?:NO|No|no|Ep|EP|E|Part|P|第)?\s*[\d一二三四五六七八九十]{1,3}\s*[：:.、,)）】]/.test(txt)) s += 18;
    if (/[：:]/.test(txt) && txt.length >= 8) s += 4;

    var kids = 0;
    try { kids = el.childElementCount; } catch (e2) { kids = 0; }
    if (kids > 6) s -= 12;
    try { if (el.querySelector('button,input,select,textarea')) s -= 14; } catch (e3) {}

    // 视觉位置：标题基本都在视频正上方
    if (vr && (vr.width > 0 || vr.height > 0)) {
      var er = rectOf(el);
      if (er && (er.width > 0 || er.height > 0)) {
        if (er.bottom <= vr.top + 12) {
          s += 30;
          var gap = vr.top - er.bottom;
          s += Math.max(0, 14 - gap / 8);
          if (gap > 240) s -= 18;
        } else if (er.top < vr.top && er.bottom > vr.top + 4) {
          s -= 34;                          // 压在画面上，是控件/字幕
        } else if (er.top >= vr.bottom - 4) {
          s -= 10;                          // 在视频下面，也有站点这么排
          if (er.top - vr.bottom > 200) s -= 12;
        }
        if (vr.width > 120 && Math.abs(er.width - vr.width) <= vr.width * 0.2) s += 6;
        if (er.right < vr.left - 30 || er.left > vr.right + 30) s -= 10;
      }
    }
    s -= hops * 3;
    // 紧贴在视频前/后的那一块，即使只是普通 <div>、字数又不多，也最可能是标题
    if (adj) s += 16;
    return s;
  }

  function pushCands(arr, el, hops, adj) {
    if (!el || el.nodeType !== 1) return;
    arr.push({ el: el, hops: hops, adj: !!adj });
    var inner = [];
    try { inner = el.querySelectorAll(HEAD_SEL); } catch (e) { inner = []; }
    for (var i = 0; i < inner.length && i < 5; i++) arr.push({ el: inner[i], hops: hops + 1, adj: !!adj });
  }

  function nearTitle(v) {
    // 0) 播放器自己的属性
    var at = '';
    try { at = clean(v.getAttribute('title') || v.getAttribute('aria-label') || v.getAttribute('data-title')); } catch (e) {}
    if (usable(at) && !/^(video|audio|player|media|hls|mp4)$/i.test(at)) return at;

    var vr = rectOf(v);
    var cands = [];
    var node = v, depth = 0;
    while (node && node !== document.body && node !== document.documentElement && depth < 7) {
      // 外层节点自己带 title/aria-label（常见于 <a title="标题"><video></video></a>）
      if (node !== v) {
        var at2 = '';
        try {
          at2 = clean(node.getAttribute('title') || node.getAttribute('aria-label') || node.getAttribute('data-title'));
        } catch (ea) {}
        if (usable(at2) && !/^(video|audio|player|media|hls)$/i.test(at2)) return at2;
      }
      // 前面的兄弟：截图里那种「深色标题条」就在视频正上方
      var sib = node.previousElementSibling, g = 0;
      while (sib && g++ <= 5) {
        if (hasMedia(sib)) break;           // 越过上一个播放器就别再往上找了
        pushCands(cands, sib, depth + g, g === 1);
        sib = sib.previousElementSibling;
      }
      // 后面的兄弟：少数站点把标题放在视频下面
      var nx = node.nextElementSibling, g2 = 0;
      while (nx && g2++ <= 2) {
        if (hasMedia(nx)) break;
        pushCands(cands, nx, depth + g2 + 2, g2 === 1 && depth === 0);
        nx = nx.nextElementSibling;
      }
      node = node.parentElement;
      depth++;
    }

    var best = '', bs = 8, seen = {};
    for (var i = 0; i < cands.length; i++) {
      var el = cands[i].el, t = '';
      try { t = ownText(el); } catch (e4) { t = ''; }
      if (!usable(t) || seen[t]) continue;
      var sc = 0;
      try { sc = scoreOf(el, v, cands[i].hops, vr, cands[i].adj); } catch (e5) { sc = 0; }
      if (sc > bs) { bs = sc; best = t; seen[t] = 1; }
    }
    if (best) return best;
    return posterTitle(v);
  }

  // ---------- ID 线索：容器上的 data-id / 链接里的数字，常和 m3u8 地址里的编号一致 ----------
  function keysOf(v) {
    var out = [];
    function add(x) {
      if (!x) return;
      var m = String(x).match(/\d{5,}/g);
      if (!m) return;
      for (var i = 0; i < m.length && out.length < 6; i++) {
        if (/^(?:\d)\1+$/.test(m[i])) continue;
        if (out.indexOf(m[i]) < 0) out.push(m[i]);
      }
    }
    var el = v, d = 0;
    while (el && el !== document.body && el !== document.documentElement && d < 5) {
      try { if (el.dataset) { for (var k in el.dataset) add(el.dataset[k]); } } catch (e) {}
      try {
        add(el.getAttribute('data-id'));
        add(el.getAttribute('data-vid'));
        add(el.getAttribute('data-video-id'));
        add(el.getAttribute('data-key'));
        add(el.getAttribute('id'));
      } catch (e2) {}
      try {
        var as = el.querySelectorAll('a[href]');
        for (var i = 0; i < as.length && i < 6; i++) add(as[i].getAttribute('href'));
      } catch (e3) {}
      el = el.parentElement; d++;
    }
    return out;
  }

  // ---------- 收尾 ----------
  var out = [];
  function push(url, title) {
    if (!url) return;
    if (url.indexOf('blob:') === 0 || url.indexOf('data:') === 0) return;
    for (var i = 0; i < out.length; i++) { if (out[i].url === url) return; }
    out.push({ url: url, title: title || '' });
  }

  var vids = [];
  try { vids = document.querySelectorAll('video,audio'); } catch (e) {}

  // 被 CSS 藏起来的播放器（预加载/备用源）不参与「按顺序对号」，否则标题会整体错位
  function hiddenByCss(el) {
    var n = el, d = 0;
    while (n && n.nodeType === 1 && d < 4) {
      var cs = null;
      try { cs = getComputedStyle(n); } catch (e) {}
      if (cs) {
        if (cs.display === 'none' || cs.visibility === 'hidden') return true;
        if (d > 0 && cs.opacity === '0') return true;
      }
      n = n.parentElement; d++;
    }
    return false;
  }

  var slots = [];
  for (var k = 0; k < vids.length; k++) {
    var v = vids[k];
    var skip = false;
    try { skip = hiddenByCss(v); } catch (e0) {}
    if (skip) continue;

    var t = '';
    try { t = nearTitle(v); } catch (e1) { t = ''; }
    var ks = [];
    try { ks = keysOf(v); } catch (e2) { ks = []; }
    // live：这个播放器真的加载过地址（blob: 也算）。网络嗅探到的条数通常等于 live 播放器的条数
    var isLive = false;
    try { isLive = !!(v.currentSrc || v.src); } catch (e3) { isLive = false; }
    slots.push({ title: t || '', keys: ks, live: isLive });

    try { push(v.currentSrc, t); } catch (e4) {}
    try { push(v.src, t); } catch (e5) {}
    var srcs = [];
    try { srcs = v.querySelectorAll('source'); } catch (e6) {}
    for (var m = 0; m < srcs.length; m++) { try { push(srcs[m].src, t); } catch (e7) {} }
  }

  // 页面里散落的 <source>（播放器还没挂到 video 上时）
  var allSrc = [];
  try { allSrc = document.querySelectorAll('source'); } catch (e7) {}
  for (var n = 0; n < allSrc.length; n++) {
    var s = allSrc[n];
    var pv = null;
    try { pv = s.closest('video,audio'); } catch (e8) {}
    try { push(s.src, pv ? nearTitle(pv) : ''); } catch (e9) {}
  }

  return { items: out, slots: slots };
})();
