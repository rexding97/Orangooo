// 首屏演示：付款页 → 识别 → 确认 → 入账。
const demo = document.querySelector('.demo');
const tip = demo.querySelector('.demo-tip');
const blob = demo.querySelector('.blob');
const sheet = demo.querySelector('.sheet');
const book = demo.querySelector('.book');
const again = demo.querySelector('.again');
const tips = ['点一下团子试试', '正在认截图上的字…', '金额、分类都填好了，点一下确认', '记好了'];

function go(step) {
  demo.dataset.step = step;
  tip.textContent = tips[step];
  blob.inert = step !== 0;
  sheet.inert = step !== 2;
  book.inert = step !== 3;
  again.hidden = step !== 3;
}

blob.addEventListener('click', () => {
  go(1);
  setTimeout(() => {
    go(2);
    sheet.querySelector('button').focus({ preventScroll: true });
  }, 1100);
});
sheet.querySelector('button').addEventListener('click', () => {
  go(3);
  again.focus({ preventScroll: true });
});
again.addEventListener('click', () => {
  go(0);
  blob.focus({ preventScroll: true });
});

// 微信内置浏览器会拦下安装包，点下载时改为说明怎么做。
if (/MicroMessenger/i.test(navigator.userAgent)) {
  const hint = document.querySelector('.wechat');
  hint.hidden = false;
  for (const a of document.querySelectorAll('[data-apk]')) {
    a.addEventListener('click', (e) => {
      e.preventDefault();
      hint.scrollIntoView({ block: 'center' });
    });
  }
}
