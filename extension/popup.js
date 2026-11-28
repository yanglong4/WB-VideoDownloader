// 弹窗：列出当前页面的视频流（可能有多条），可多选后逐个推送到本地「视频下载器」
// TOKEN 从 localStorage 的 'wbdl_token' 读取；与本机下载器的 local-token.txt 保持一致。
const BASE = 'http://127.0.0.1:17890';
const TOKEN = (() => { try { return localStorage.getItem('wbdl_token') || ''; } catch (e) { return ''; } })();

let tabId = null;
let tabUrl = '';
let tabTitle = '';
let current = [];   // [{url, type}]
let rows = [];      // [{it, row, ck, btn}]

function $(sel) {
  return document.querySelector(sel);
}

function clip(s, n) {
  s = String(s || '').replace(/[\r\n\t]+/g, ' ').replace(/\s{2,}/g, ' ').trim();
  if (n && s.length > n) s = s.slice(0, n).trim();
  return s;
}

// 文件名 = 网页名-视频标题；太长就精简：网页名最多 20 字，剩余留给视频标题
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

function setStatus(kind, text) {
  const el = $('#status');
  el.className = 'pill ' + kind;
  el.textContent = text;
}

function toast(text, ok) {
  const t = $('#toast');
  t.textContent = text;
  t.className = 'toast show' + (ok ? '' : ' bad');
  setTimeout(function () { t.className = 'toast' + (ok ? '' : ' bad'); }, 3200);
}

async function ping() {
  try {
    const ac = new AbortController();
    const timer = setTimeout(function () { ac.abort(); }, 1500);
    const r = await fetch(BASE + '/ping', { signal: ac.signal, cache: 'no-store' });
    clearTimeout(timer);
    if (r.ok) {
      const j = await r.json().catch(function () { return {}; });
      const n = j && j.tasks ? j.tasks : 0;
      setStatus('ok', n ? ('已连接 · ' + n + ' 个任务') : '已连接');
      return true;
    }
    setStatus('bad', '未响应');
    return false;
  } catch (e) {
    setStatus('bad', '未运行');
    return false;
  }
}

function typeOf(u) {
  if (/\.m3u8(\?|#|$)/i.test(u)) return 'HLS';
  if (/[?&](?:type|format|ext)=m3u8/i.test(u)) return 'HLS';
  if (/\.mpd(\?|#|$)/i.test(u)) return 'DASH';
  if (/\.flv(\?|#|$)/i.test(u)) return 'FLV';
  return 'MP4';
}

function shortUrl(u) {
  try {
    const x = new URL(u);
    const seg = x.pathname.split('/').filter(Boolean).pop() || '/';
    return x.hostname + '/…/' + seg.slice(0, 26);
  } catch (e) {
    return u.slice(0, 46);
  }
}

async function getCookie() {
  try {
    let list = [];
    if (tabUrl) list = await chrome.cookies.getAll({ url: tabUrl });
    if (!list.length) return '';
    return list.map(function (c) { return c.name + '=' + c.value; }).join('; ');
  } catch (e) {
    return '';
  }
}

// 推送单条；titleSuffix 用于同页多个视频时区分文件名
async function pushOne(item, titleSuffix, btn, useOwn) {
  if (btn) { btn.disabled = true; btn.textContent = '…'; btn.className = ''; }
  const cookie = await getCookie();
  // 一页多视频：文件名 = 网页名-视频标题（过长自动精简）；取不到才用「网页名 (序号)」。单视频仍用网页名
  const own = (useOwn && item && item.title ? String(item.title).trim() : '');
  const pageName = clip(tabTitle, 120) || '视频';
  const title = own ? makeName(tabTitle, own, 1)
    : (titleSuffix ? (clip(tabTitle, 20) + ' ' + titleSuffix) : pageName);
  const payload = {
    token: TOKEN,
    url: item.url,
    referer: tabUrl,
    ua: navigator.userAgent,
    cookie: cookie,
    title: title
  };
  try {
    const ac = new AbortController();
    const timer = setTimeout(function () { ac.abort(); }, 10000);
    const r = await fetch(BASE + '/add', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
      signal: ac.signal
    });
    clearTimeout(timer);
    let j = {};
    try { j = await r.json(); } catch (e) {}
    if (btn) {
      if (j && j.ok) { btn.textContent = '✓'; btn.className = 'ok'; }
      else { btn.textContent = '✗'; btn.className = ''; }
    }
    return !!(j && j.ok);
  } catch (e) {
    if (btn) { btn.textContent = '✗'; btn.className = ''; }
    return false;
  } finally {
    if (btn) { btn.disabled = false; }
  }
}

async function pushMany(items) {
  if (!items.length) { toast('先勾选要下载的视频', false); return; }
  const online = await ping();
  if (!online) { toast('连不上下载器，请先打开桌面上的「视频下载器」', false); return; }
  $('#btnPushSel').disabled = true;
  let ok = 0;
  const total = items.length;
  for (let i = 0; i < total; i++) {
    const rec = items[i];
    // 只有「这一页本身就有多个视频」时才用各自标题；单个视频仍用网页标题
    const multi = current.length > 1;
    const hasOwn = !!(multi && rec.it && rec.it.title && String(rec.it.title).trim());
    const suffix = ((multi || total > 1) && !hasOwn) ? '(' + (i + 1) + ')' : '';
    const good = await pushOne(rec.it, suffix, rec.btn, multi);
    if (good) ok++;
  }
  $('#btnPushSel').disabled = false;
  if (ok === total) {
    const noTitle = items.filter(function (r) {
      return !(r.it && r.it.title && String(r.it.title).trim());
    }).length;
    let m = '✓ 已推送 ' + ok + ' 个视频，下载器会分别建任务';
    if (current.length > 1 && noTitle) {
      m += '（认出 ' + (items.length - noTitle) + '/' + items.length + ' 条标题）';
    }
    toast(m, true);
  } else {
    toast('推送完成：成功 ' + ok + ' / ' + total + '，失败的看下载器日志', false);
  }
  ping();
}

function renderList(items) {
  const box = $('#list');
  box.innerHTML = '';
  rows = [];
  $('#count').textContent = items.length ? (items.length + ' 个') : '';
  if (!items.length) {
    const d = document.createElement('div');
    d.className = 'empty';
    d.innerHTML = '还没检测到视频流<br>先播放一下视频，再点「重新检测」';
    box.appendChild(d);
    $('#btnPushSel').disabled = true;
    return;
  }
  $('#btnPushSel').disabled = false;

  items.forEach(function (it, idx) {
    const row = document.createElement('div');
    row.className = 'row on';

    const ck = document.createElement('input');
    ck.type = 'checkbox';
    ck.className = 'ck';
    ck.checked = true;
    ck.onchange = function () {
      row.className = 'row' + (ck.checked ? ' on' : '');
    };

    const badge = document.createElement('span');
    badge.className = 'badge ' + String(it.type).toLowerCase();
    badge.textContent = it.type;

    const name = document.createElement('span');
    name.className = 'u';
    const ttl = (it.title || '').trim();
    if (ttl) {
      const b = document.createElement('b');
      b.textContent = (items.length > 1 ? '#' + (idx + 1) + '  ' : '') + ttl;
      const i2 = document.createElement('i');
      i2.textContent = shortUrl(it.url);
      name.appendChild(b);
      name.appendChild(i2);
    } else {
      name.textContent = (items.length > 1 ? '#' + (idx + 1) + '  ' : '') + shortUrl(it.url);
    }
    name.title = (ttl ? ttl + '\n' : '') + it.url;

    const btn = document.createElement('button');
    btn.textContent = '推送';
    btn.onclick = function () {
      pushMany([{ it: it, btn: btn }]);
    };

    row.appendChild(ck);
    row.appendChild(badge);
    row.appendChild(name);
    row.appendChild(btn);
    box.appendChild(row);
    rows.push({ it: it, row: row, ck: ck, btn: btn });
  });
}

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

// 页面里的视频地址 + 每个播放器自己的标题
async function scanDom() {
  const items = [];
  const slots = [];
  try {
    const got = await chrome.scripting.executeScript({
      target: { tabId: tabId, allFrames: true },
      files: ['extract.js']
    });
    (got || []).forEach(function (frame) {
      const r = frame && frame.result;
      if (!r) return;
      const arr = Array.isArray(r) ? r : (r.items || []);
      arr.forEach(function (x) {
        if (!x || !x.url) return;
        if (!/^https?:/i.test(x.url)) return;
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

// 给每条地址配上它自己的标题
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
  // 顺序对号：优先用「真的加载过地址」的播放器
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

async function refresh() {
  const k = 'media_' + tabId;
  let stored = [];
  try {
    const got = await chrome.storage.session.get(k);
    stored = got[k] || [];
  } catch (e) {}
  const dom = await scanDom();
  // 倒过来 = 页面里加载的先后顺序，和上下排列一致
  const merged = stored.slice().reverse().map(function (x) {
    return { url: x.url, type: x.type, title: x.title || '', ts: x.ts };
  });
  dom.items.forEach(function (d) {
    if (!merged.some(function (x) { return x.url === d.url; })) {
      merged.push({ url: d.url, type: typeOf(d.url), title: d.title || '', ts: Date.now() });
    }
  });
  assignTitles(merged, dom.items, dom.slots);
  current = merged;
  renderList(merged);
}

document.addEventListener('DOMContentLoaded', async function () {
  const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
  const tab = tabs && tabs[0];
  if (!tab) { setStatus('bad', '无标签页'); return; }
  tabId = tab.id;
  tabUrl = tab.url || '';
  tabTitle = tab.title || '';
  $('#pageTitle').textContent = tabTitle || tabUrl;

  await ping();
  await refresh();

  try {
    const cmds = await chrome.commands.getAll();
    const c = cmds.find(function (x) { return x.name === 'push-all'; });
    if (c && c.shortcut) {
      $('#hotkey').textContent = c.shortcut + ' 一键推送本页全部视频（不用打开面板）';
    }
  } catch (e) {}

  $('#btnRescan').addEventListener('click', async function () {
    await ping();
    await refresh();
  });

  $('#btnAll').addEventListener('click', function () {
    const anyOff = rows.some(function (r) { return !r.ck.checked; });
    rows.forEach(function (r) {
      r.ck.checked = anyOff;
      r.row.className = 'row' + (anyOff ? ' on' : '');
    });
    $('#btnAll').textContent = anyOff ? '取消全选' : '全选';
  });

  $('#btnPushSel').addEventListener('click', function () {
    const sel = rows.filter(function (r) { return r.ck.checked; });
    pushMany(sel);
  });

  $('#btnPage').addEventListener('click', function () {
    if (!/^https?:/i.test(tabUrl)) {
      toast('这个页面地址下载器解析不了', false);
      return;
    }
    pushMany([{ it: { url: tabUrl, type: 'PAGE' }, btn: null }]);
  });
});
