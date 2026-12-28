// 每一页都用。放在 <head> 里同步执行，旧地址能在页面画出来之前就转走。
// App 和以前的二维码还在用 /#download、/#upgrade，这两段现在在下载页。
if (location.hash === '#download' && document.documentElement.dataset.page === 'index.html') location.replace('download.html');
if (location.hash === '#upgrade' && document.documentElement.dataset.page === 'index.html') location.replace('download.html#upgrade');

// 微信内置浏览器会拦下安装包，点下载时改为说明怎么做。
if (/MicroMessenger/i.test(navigator.userAgent)) {
  addEventListener('DOMContentLoaded', () => {
    const hint = document.querySelector('.wechat');
    if (!hint) return;
    hint.hidden = false;
    for (const a of document.querySelectorAll('[data-apk]')) {
      a.addEventListener('click', (e) => {
        e.preventDefault();
        hint.scrollIntoView({ block: 'center' });
      });
    }
  });
}
