// 后台：嗅探每个标签页里请求过的视频流地址，存到 session storage 供弹窗读取
// 一个页面里有多个视频（含 iframe 内的）都会分别记录，弹窗可多选后逐个推送
const MEDIA_RE = /\.(m3u8|mp4|m4v|flv|mpd)(\?|#|$)/i;
const SEG_RE = /\.(ts|m4s|aac|vtt|jpg|jpeg|png|webp|key)(\?|#|$)/i;
const MAX_PER_TAB = 30;

function key(tabId) {
  return 'media_' + tabId;
}

// 文件名用的裁剪：去换行、限长（下载器那边还会再保证一次）
function clip(s, n) {
  s = String(s || '').replace(/[\r\n\t]+/g, ' ').replace(/\s{2,}/g, ' ').trim();
  if (n && s.length > n) s = s.slice(0, n).trim();
  return s;
}

// 一页多视频的文件名 = 网页名-视频标题；太长就精简：网页名最多留 20 字，其余留给视频标题
function makeName(page, video, idx) {
  const BUDGET = 80;
  let p = clip(page, 120) || '视频';
  let v = clip(video, 300);
  if (!v) return clip(p, 40) + ' (' + idx + ')';
  let pp = p.length > 20 ? clip(p, 20) : p;
  let rest = BUDGET - pp.length - 1;
  if (rest < 20) { pp = clip(p, 12); rest = BUDGET - pp.length - 1; }
  let vp = v;
  if (vp.length > rest) {
    vp = clip(vp, rest).replace(/[\s,，、。：:；;!！?？\-–—|·~]+$/, '');
  }
  let name = pp + '-' + vp;
  if (name.length > BUDGET) name = clip(name, BUDGET);
  return name;
}

function typeOf(u) {
  if (/\.m3u8(\?|#|$)/i.test(u)) return 'HLS';
  if (/[?&](?:type|format|ext)=m3u8/i.test(u)) return 'HLS';
  if (/\.mpd(\?|#|$)/i.test(u)) return 'DASH';
  if (/\.flv(\?|#|$)/i.test(u)) return 'FLV';
  return 'MP4';
}

function looksLikeSegment(u) {
  return SEG_RE.test(u);
}

async function addMedia(tabId, url) {
  const k = key(tabId);
  const got = await chrome.storage.session.get(k);
  const cur = got[k] || [];
  if (cur.some((x) => x.url === url)) return;
  while (cur.length >= MAX_PER_TAB) cur.pop();
  cur.unshift({ url: url, type: typeOf(url), ts: Date.now() });
  await chrome.storage.session.set({ [k]: cur });
}

chrome.webRequest.onBeforeRequest.addListener(
  function (d) {
    if (d.tabId < 0) return;
    const u = d.url;
    if (!/^https?:/i.test(u)) return;
    if (looksLikeSegment(u)) return;
    const byName = MEDIA_RE.test(u);
    // 直接由 <video>/<audio> 发起的媒体请求，即使地址里没有扩展名也记下来
    const byType = d.type === 'media';
    if (!byName && !byType) return;
    addMedia(d.tabId, u).catch(function () {});
  },
  { urls: ['*://*/*'] }
);

// 换页就清空，避免把上一个页面的流混进来
chrome.tabs.onUpdated.addListener(function (tabId, info) {
  if (info.status === 'loading' && info.url) {
    chrome.storage.session.remove(key(tabId)).catch(function () {});
  }
});

chrome.tabs.onRemoved.addListener(function (tabId) {
  chrome.storage.session.remove(key(tabId)).catch(function () {});
});

// 收到页面里的 m3u8 / mp4 地址列表（来自内容脚本或手动），合并进列表
chrome.runtime.onMessage.addListener(function (msg, sender, sendResponse) {
  if (msg && msg.kind === 'found' && Array.isArray(msg.urls) && sender.tab && sender.tab.id >= 0) {
    msg.urls.forEach(function (u) {
      if (/^https?:/i.test(u) && !looksLikeSegment(u)) addMedia(sender.tab.id, u).catch(function () {});
    });
    sendResponse({ ok: true });
  }
  return true;
});

// ---------------- 快捷键 / 右键菜单：不打开面板也能推送 ----------------
// 开源版说明：这里的 TOKEN 需要与本机「视频下载器」生成的 local-token.txt 一致。
// 默认留空，程序会自动尝试从 localStorage 的 'wbdl_token' 读取；首次可在面板里粘贴。
const BASE = 'http://127.0.0.1:17890';
const TOKEN = (() => { try { return localStorage.getItem('wbdl_token') || ''; } catch (e) { return ''; } })();
const recentPush = new Map(); // url -> 时间戳，防止连按快捷键重复建任务

function setBadge(text, color) {
  try {
    chrome.action.setBadgeBackgroundColor({ color: color || '#168c5a' });
    chrome.action.setBadgeText({ text: String(text) });
    setTimeout(function () { chrome.action.setBadgeText({ text: '' }); }, 4000);
  } catch (e) {}
}

async function activeTab() {
  try {
    const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
    return tabs && tabs[0];
  } catch (e) { return null; }
}

// 同一资源的不同写法（多带签名参数 / 相对路径）尽量匹配上，用来把标题对上号
function sameResource(a, b) {
  try {
    const A = new URL(a);
    const B = new URL(b);
    if (A.hostname !== B.hostname) return false;
    if (A.pathname === B.pathname) return true;
    if (A.pathname.length > 6 && B.pathname.length > 6) {
      return A.pathname.endsWith(B.pathname) || B.pathname.endsWith(A.pathname);
    }
    return false;
  } catch (e) { return false; }
}

// 页面 DOM 上的视频地址 + 每个播放器自己的标题（extract.js 在页面里跑）
// 返回 { items:[{url,title}], slots:[{title,keys}] }
async function domEntries(tab) {
  const items = [];
  const slots = [];
  try {
    const got = await chrome.scripting.executeScript({
      target: { tabId: tab.id, allFrames: true },
      files: ['extract.js']
    });
    (got || []).forEach(function (f) {
      const r = f && f.result;
      if (!r) return;
      const arr = Array.isArray(r) ? r : (r.items || []);
      arr.forEach(function (x) {
        if (!x || !x.url) return;
        if (!/^https?:/i.test(x.url)) return;
        if (looksLikeSegment(x.url)) return;
        if (items.some(function (y) { return y.url === x.url; })) return;
        items.push({ url: x.url, title: x.title || '' });
      });
      if (!Array.isArray(r) && Array.isArray(r.slots)) {
        r.slots.forEach(function (s) {
          if (!s) return;
          slots.push({ title: s.title || '', keys: Array.isArray(s.keys) ? s.keys : [], live: !!s.live });
        });
      }
    });
  } catch (e) {}
  return { items: items, slots: slots };
}

// 给每条地址配上「它自己」的标题：先按地址精确对，再按路径模糊对，再按 ID 线索，最后按页面顺序
function assignTitles(list, domItems, slots) {
  list.forEach(function (o) {
    if (o.title) return;
    for (let i = 0; i < domItems.length; i++) {
      if (domItems[i].title && domItems[i].url === o.url) { o.title = domItems[i].title; return; }
    }
  });
  list.forEach(function (o) {
    if (o.title) return;
    for (let i = 0; i < domItems.length; i++) {
      if (domItems[i].title && sameResource(o.url, domItems[i].url)) { o.title = domItems[i].title; return; }
    }
  });
  // 只认「全页唯一」的编号，避免一个公共编号把同一条标题套到所有视频上
  const keyCount = {};
  (slots || []).forEach(function (s) {
    (s.keys || []).forEach(function (k) { keyCount[k] = (keyCount[k] || 0) + 1; });
  });
  list.forEach(function (o) {
    if (o.title) return;
    for (let i = 0; i < (slots || []).length; i++) {
      const s = slots[i];
      if (!s.title) continue;
      const hit = (s.keys || []).some(function (k) {
        return keyCount[k] === 1 && o.url.indexOf(k) >= 0;
      });
      if (hit) { o.title = s.title; return; }
    }
  });
  // 数量一致且每个播放器都取到了标题，就按页面上下顺序对号（hls.js 把地址藏成 blob: 时只能靠这个）
  // 顺序对号：hls.js 会把地址藏成 blob:、嗅探到的又带签名，只能靠页面上下顺序
  // 优先用「真的加载过地址」的播放器，它们的条数通常正好等于嗅探到的条数
  let order = null;
  if (slots && slots.length) {
    const live = slots.filter(function (s) { return !!s.live; });
    if (live.length > 1 && live.length === list.length && live.every(function (s) { return !!s.title; })) order = live;
    else if (slots.length > 1 && slots.length === list.length && slots.every(function (s) { return !!s.title; })) order = slots;
  }
  if (order) {
    list.forEach(function (o, i) { if (!o.title) o.title = order[i].title; });
  }
  return list;
}

// 合并「嗅探到的」和「页面 DOM 里 <video>/<audio> 的」地址，并给每条配上标题
async function collectForTab(tab) {
  const out = [];
  let stored = [];
  try {
    const got = await chrome.storage.session.get(key(tab.id));
    stored = got[key(tab.id)] || [];
  } catch (e) {}
  // stored 是「新的在前」，倒过来就是页面里加载的先后顺序，和上下排列基本一致
  stored.slice().reverse().forEach(function (x) {
    if (x && x.url) out.push({ url: x.url, title: '' });
  });

  const dom = await domEntries(tab);
  dom.items.forEach(function (d) {
    if (!out.some(function (y) { return y.url === d.url; })) out.push({ url: d.url, title: d.title });
  });
  assignTitles(out, dom.items, dom.slots);
  return {
    list: out.filter(function (o) { return /^https?:/i.test(o.url) && !looksLikeSegment(o.url); }),
    slots: dom.slots
  };
}

async function cookieFor(url) {
  try {
    const list = await chrome.cookies.getAll({ url: url });
    return list.map(function (c) { return c.name + '=' + c.value; }).join('; ');
  } catch (e) { return ''; }
}

async function pingApp() {
  try {
    const ac = new AbortController();
    const t = setTimeout(function () { ac.abort(); }, 1500);
    const r = await fetch(BASE + '/ping', { signal: ac.signal, cache: 'no-store' });
    clearTimeout(t);
    return r.ok;
  } catch (e) { return false; }
}

// 在页面顶部弹一条提示，按完快捷键能立刻看到结果
function pageToast(tabId, text, ok) {
  try {
    chrome.scripting.executeScript({
      target: { tabId: tabId },
      func: function (msg, good) {
        const id = '__wbdl_toast__';
        let el = document.getElementById(id);
        if (!el) {
          el = document.createElement('div');
          el.id = id;
          (document.body || document.documentElement).appendChild(el);
        }
        el.textContent = msg;
        el.style.cssText = [
          'position:fixed', 'z-index:2147483647', 'left:50%', 'top:18px',
          'transform:translateX(-50%)', 'padding:10px 18px', 'border-radius:10px',
          'font:14px/1.4 "Microsoft YaHei UI","Segoe UI",sans-serif', 'color:#fff',
          'box-shadow:0 6px 24px rgba(0,0,0,.28)', 'pointer-events:none',
          'background:' + (good ? '#1f9d63' : '#c0392b'), 'opacity:0',
          'transition:opacity .18s', 'max-width:80vw'
        ].join(';');
        requestAnimationFrame(function () { el.style.opacity = '1'; });
        clearTimeout(el.__wbdlT);
        el.__wbdlT = setTimeout(function () { el.style.opacity = '0'; }, 2600);
      },
      args: [text, !!ok]
    }).catch(function () {});
  } catch (e) {}
}

async function pushFromTab(tab) {
  if (!tab || !/^https?:/i.test(tab.url || '')) { setBadge('!', '#c0392b'); return; }
  if (!(await pingApp())) {
    setBadge('!', '#c0392b');
    pageToast(tab.id, '连不上下载器：请先打开桌面上的「视频下载器」', false);
    return;
  }
  const got = await collectForTab(tab);
  const all = got.list;
  const now = Date.now();
  const list = all.filter(function (x) {
    const t = recentPush.get(x.url);
    return !(t && now - t < 15000);
  });
  if (!list.length) {
    setBadge('0', '#b7791f');
    pageToast(tab.id, all.length ? '这些视频刚推送过，稍等几秒再按' : '没检测到视频：先点一下播放，再按快捷键', false);
    return;
  }
  const cookie = await cookieFor(tab.url);
  let ok = 0;
  for (let i = 0; i < list.length; i++) {
    // 一页多视频：文件名 = 网页名-视频标题（过长自动精简），取不到标题才退回「网页名 (序号)」
    const multi = all.length > 1;
    const name = multi ? makeName(tab.title || '', list[i].title || '', i + 1)
      : (clip(tab.title || '', 120) || '视频');
    const payload = {
      token: TOKEN,
      url: list[i].url,
      referer: tab.url,
      ua: navigator.userAgent,
      cookie: cookie,
      title: name
    };
    try {
      const ac = new AbortController();
      const t = setTimeout(function () { ac.abort(); }, 10000);
      const r = await fetch(BASE + '/add', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
        signal: ac.signal
      });
      clearTimeout(t);
      let j = {};
      try { j = await r.json(); } catch (e) {}
      if (j && j.ok) {
        ok++;
        recentPush.set(list[i].url, Date.now());
      }
    } catch (e) {}
  }
  setBadge(ok ? ok : 'x', ok ? '#168c5a' : '#c0392b');
  let msg = ok ? ('已推送 ' + ok + ' 个视频到下载器') : '推送失败，看下载器日志';
  if (ok && list.length > 1) {
    const titled = list.filter(function (x) { return !!x.title; }).length;
    if (titled < list.length) msg += '（认出 ' + titled + '/' + list.length + ' 条标题，其余用序号）';
  }
  pageToast(tab.id, msg, ok > 0);
  if (ok > 0) {
    try { await chrome.storage.session.remove(key(tab.id)); } catch (e) {}
  }
}

chrome.commands.onCommand.addListener(function (cmd) {
  if (cmd === 'push-all') {
    activeTab().then(function (tab) { return pushFromTab(tab); }).catch(function () {});
  }
});

function ensureMenus() {
  try {
    chrome.contextMenus.removeAll(function () {
      chrome.contextMenus.create({
        id: 'wbdl-push',
        title: '推送本页视频到「视频下载器」',
        contexts: ['page', 'video', 'audio', 'frame']
      });
    });
  } catch (e) {}
}
chrome.runtime.onInstalled.addListener(ensureMenus);
chrome.runtime.onStartup.addListener(ensureMenus);
ensureMenus();

chrome.contextMenus.onClicked.addListener(function (info, tab) {
  if (info && info.menuItemId === 'wbdl-push') {
    pushFromTab(tab || null).catch(function () {});
  }
});
