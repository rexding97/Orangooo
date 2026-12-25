const $ = (sel, root = document) => root.querySelector(sel);
const wait = (ms) => new Promise((done) => setTimeout(done, ms));
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;

// 页面不靠脚本也看得到结果：演示默认停在最后一步，有脚本时才从头放一遍。
function whenSeen(el, run) {
  const watch = new IntersectionObserver((seen) => {
    if (!seen.some((s) => s.isIntersecting)) return;
    watch.disconnect();
    run();
  }, { threshold: 0.5 });
  watch.observe(el);
}

// 首屏：付款页 → 识别 → 确认 → 入账。自己会放，也可以抢先点。
const demo = $('.demo');
const tip = $('.demo-tip');
const blob = $('.blob');
const sheet = $('.sheet');
const book = $('.book');
const again = $('.again');
const tips = ['付完款，点一下团子', '正在看截图…', '都填好了，点一下确认', '记好了'];
let turn = 0; // 有人点了，正在自动放的那一遍就作废。

function go(step) {
  demo.dataset.step = step;
  tip.textContent = tips[step];
  blob.inert = step !== 0;
  sheet.inert = step !== 2;
  book.inert = step !== 3;
  again.hidden = step !== 3;
}

async function play(from) {
  const mine = ++turn;
  for (const [step, ms] of [[0, 1500], [1, 1300], [2, 2000], [3, 0]].slice(from)) {
    go(step);
    await wait(ms);
    if (mine !== turn) return;
  }
}

blob.addEventListener('click', () => play(1));
$('button', sheet).addEventListener('click', () => {
  play(3);
  again.focus({ preventScroll: true });
});
again.addEventListener('click', () => play(0));
if (still) go(3);
else {
  go(0);
  whenSeen($('.phone'), () => play(0));
}

// 两台手机直接同步：左边记一笔，传过去，右边也有了。
const link = $('.link');
const more = $('.replay button');
const totals = [...link.querySelectorAll('.total b')];

function sync(step) {
  link.dataset.step = step;
  totals.forEach((el, i) => {
    el.textContent = step >= (i ? 3 : 1) ? el.dataset.after : el.dataset.before;
  });
}

async function send() {
  more.disabled = true;
  sync(0);
  await wait(700);
  sync(1);
  await wait(800);
  sync(2);
  await wait(900);
  sync(3);
  more.disabled = false;
}

if (!still) {
  sync(0);
  more.hidden = false;
  more.addEventListener('click', send);
  whenSeen(link, send);
}

// 助手：点一句话，看它怎么办。
const chat = $('.chat');
const asks = [...document.querySelectorAll('.asks button')];

for (const ask of asks) {
  ask.addEventListener('click', () => {
    for (const other of asks) other.setAttribute('aria-pressed', other === ask);
    for (const one of chat.children) one.hidden = one.id !== `turn-${ask.dataset.turn}`;
    chat.classList.toggle('dark', ask.dataset.turn === 'dark');
  });
}
for (const button of chat.querySelectorAll('[data-done]')) {
  button.addEventListener('click', () => {
    button.parentElement.textContent = button.dataset.done;
  });
}
$('[data-undo]').addEventListener('click', (e) => {
  const dark = chat.classList.toggle('dark');
  e.target.textContent = dark ? '撤销' : '再换回深色';
});

// 微信内置浏览器会拦下安装包，点下载时改为说明怎么做。
if (/MicroMessenger/i.test(navigator.userAgent)) {
  const hint = $('.wechat');
  hint.hidden = false;
  for (const a of document.querySelectorAll('[data-apk]')) {
    a.addEventListener('click', (e) => {
      e.preventDefault();
      hint.scrollIntoView({ block: 'center' });
    });
  }
}
