/* F50 伴侣界面：
 * 1) 在高级页面（除简洁首页外的所有 LuCI 页）顶栏右侧加「简洁 / 高级」切换。
 * 2) 高级运行看板（admin/dashboard）排版收口：
 *    - 快捷控制按钮单行不折行；固件版本等长值自然换行
 *    - 默认数据卡预设：窄宽度下状态徽标换至标题下一行，标题单行完整显示
 *    - 系统资源三块小卡纵向 flex，进度条贴底对齐
 * 3) OpenClash（admin-services-openclash*）排版收口：
 *    - 公告条在禁动画/窄屏下保持静态可读；若内容为空则隐藏整条
 *    - 「大陆 / 海外 / 关」与「清理 DNS 缓存」保持单行不折行
 *    - 右下角悬浮按钮避开卡片并留出底部留白
 * 4) Tailscale（admin-services-tailscale）排版收口：
 *    - 桌面端调整 4 格列宽比例，让 Tailnet 邮箱单行显示
 *    - 窄屏在 `@` 后插入 <wbr>，避免末尾单字母掉行
 * 由主题模板 header.ut 末尾的 <script defer> 引入（apply-companion.sh 幂等补丁）。 */
(function () {
	'use strict';

	function fixOpenClashAnnouncement() {
		var page = (document.body && document.body.getAttribute('data-page')) || '';
		if (page.indexOf('admin-services-openclash') !== 0) return;
		function syncBanner() {
			var card = document.querySelector('.announcement-card');
			var content = document.getElementById('announcement-content');
			if (!card) return;
			var txt = content ? (content.textContent || '').trim() : '';
			if (!txt) {
				card.style.display = 'none';
			} else {
				card.style.display = '';
			}
		}
		syncBanner();
		if (!window._f50OcBannerObs && typeof MutationObserver === 'function') {
			var target = document.getElementById('announcement-banner') || document.querySelector('.announcement-card');
			if (target) {
				window._f50OcBannerObs = new MutationObserver(syncBanner);
				window._f50OcBannerObs.observe(target, { childList: true, characterData: true, subtree: true });
			}
		}
	}

	function fixTailscaleEmailWrap() {
		var page = (document.body && document.body.getAttribute('data-page')) || '';
		if (page !== 'admin-services-tailscale') return;
		var vals = document.querySelectorAll('.f50-ts-tile-val');
		for (var i = 0; i < vals.length; i++) {
			var el = vals[i];
			if (el.getAttribute('data-f50-wbr') === '1') continue;
			var txt = el.textContent || '';
			var at = txt.indexOf('@');
			if (at > 0 && at < txt.length - 1 && el.children.length === 0) {
				el.textContent = '';
				el.appendChild(document.createTextNode(txt.slice(0, at + 1)));
				el.appendChild(document.createElement('wbr'));
				el.appendChild(document.createTextNode(txt.slice(at + 1)));
				el.setAttribute('data-f50-wbr', '1');
			}
		}
	}

	function install() {
		var root = document.documentElement;
		if (root.classList.contains('f50-simple') || root.classList.contains('f50-embed-modal')) return;
		if (location.pathname.indexOf('/cgi-bin/luci/admin') !== 0) return;

		if (!document.getElementById('f50app-mode-css')) {
			var st = document.createElement('style');
			st.id = 'f50app-mode-css';
			st.textContent =
				/* 简洁 / 高级切换 */
				'#f50app-mode { display: inline-flex; align-items: center; background: var(--f50-ch-tray, #E3E8F0); border-radius: 999px; padding: 3px; flex: none; }' +
				'#f50app-mode a { padding: 5px 12px; border-radius: 999px; font-size: 13px; line-height: 18px; color: var(--f50-text-2, #525C72); text-decoration: none; white-space: nowrap; }' +
				'#f50app-mode a:hover { color: var(--f50-text, #141A33); }' +
				'#f50app-mode a.on { background: var(--f50-card, #fff); color: var(--f50-text, #141A33); font-weight: 600; box-shadow: 0 1px 3px rgba(20,26,51,.12); }' +
				'html[data-theme="dark"] #f50app-mode a.on { background: #33415F; }' +
				'@media (max-width: 640px) { #f50app-mode a { padding: 4px 9px; font-size: 12px; } }' +

				/* admin/dashboard */
				'body[data-page="admin-dashboard"] .mud-ctl .mud-btn { white-space: nowrap; font-size: 12.5px; padding-left: 10px; padding-right: 10px; }' +
				'@media (max-width: 640px) { body[data-page="admin-dashboard"] .mud-ctl .mud-btn { font-size: 12px; padding-left: 9px; padding-right: 9px; } }' +
				'body[data-page="admin-dashboard"] .mud-rows .mud-r .mud-v { overflow-wrap: anywhere; word-break: normal; }' +
				'body[data-page="admin-dashboard"] .f50-quick-sim-top { flex-wrap: wrap; align-items: flex-start; gap: 4px 6px; }' +
				'body[data-page="admin-dashboard"] .f50-quick-sim-top > span:first-child { flex: 1 1 100%; }' +
				'body[data-page="admin-dashboard"] .f50-quick-sim-badge { align-self: flex-start; }' +
				'body[data-page="admin-dashboard"] .mud-kpis > .mud-kpi { display: flex; flex-direction: column; }' +
				'body[data-page="admin-dashboard"] .mud-kpis > .mud-kpi .mud-meter { margin-top: auto; }' +

				/* OpenClash */
				'body[data-page^="admin-services-openclash"] .announcement-banner { height: auto !important; min-height: 36px !important; width: 100% !important; max-width: 100% !important; display: flex !important; align-items: center !important; gap: 8px !important; padding: 8px 14px !important; }' +
				'body[data-page^="admin-services-openclash"] .announcement-banner:before { display: none !important; }' +
				'body[data-page^="admin-services-openclash"] .megaphone-container { position: static !important; flex: none !important; width: auto !important; height: auto !important; margin: 0 !important; }' +
				'body[data-page^="admin-services-openclash"] .announcement-content { position: static !important; left: auto !important; top: auto !important; transform: none !important; opacity: 1 !important; animation: none !important; white-space: normal !important; padding: 0 !important; font-size: 12.5px !important; line-height: 1.45 !important; color: var(--f50-text, #141A33) !important; }' +
				'html[data-theme="dark"] body[data-page^="admin-services-openclash"] .announcement-content { color: var(--f50-text, #E8EEF9) !important; }' +
				'body[data-page^="admin-services-openclash"] #oc-setting-oversea { flex-wrap: nowrap !important; }' +
				'body[data-page^="admin-services-openclash"] #oc-setting-oversea .cbi-button-option { white-space: nowrap !important; flex: 1 1 auto !important; padding: 4px 6px !important; font-size: 11.5px !important; width: auto !important; }' +
				'body[data-page^="admin-services-openclash"] .quick-actions-buttons { flex-wrap: wrap !important; gap: 8px !important; }' +
				'body[data-page^="admin-services-openclash"] .dashboard-btn { white-space: nowrap !important; padding-left: 8px !important; padding-right: 8px !important; font-size: 12px !important; }' +
				'body[data-page^="admin-services-openclash"] .f50-content { padding-bottom: 104px !important; }' +
				'body[data-page^="admin-services-openclash"] #oc-float-stack { right: 10px !important; bottom: 14px !important; transform: scale(0.88); transform-origin: right bottom; }' +
				'@media (max-width: 640px) {' +
				'  body[data-page^="admin-services-openclash"] .quick-actions-buttons > .dashboard-btn { font-size: 12px !important; padding-left: 8px !important; padding-right: 8px !important; flex: 1 1 calc(50% - 8px) !important; min-width: 0 !important; }' +
				'  body[data-page^="admin-services-openclash"] #oc-float-stack { right: 8px !important; bottom: 72px !important; transform: scale(0.82); }' +
				'}' +

				/* Tailscale */
				'@media (min-width: 1100px) {' +
				'  body[data-page="admin-services-tailscale"] .f50-ts-kpis { grid-template-columns: minmax(170px, 0.9fr) minmax(150px, 0.85fr) minmax(245px, 1.35fr) minmax(265px, 1.5fr) !important; }' +
				'}' +
				'body[data-page="admin-services-tailscale"] .f50-ts-tile-val--mono { overflow-wrap: break-word; word-break: normal; }';
			document.head.appendChild(st);
		}
		var right = document.querySelector('.f50-header-right');
		if (right && !document.getElementById('f50app-mode')) {
			var nav = document.createElement('nav');
			nav.id = 'f50app-mode';
			nav.setAttribute('aria-label', '显示模式');
			nav.innerHTML = '<a href="/cgi-bin/luci/admin/home" title="回到简洁首页">简洁</a><a class="on" aria-current="page">高级</a>';
			right.insertBefore(nav, right.firstChild);
		}
		fixOpenClashAnnouncement();
		fixTailscaleEmailWrap();
	}
	if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', install);
	else install();
	/* LuCI 视图渲染较晚时补两次 */
	setTimeout(install, 1500);
	setTimeout(function () { fixOpenClashAnnouncement(); fixTailscaleEmailWrap(); }, 3500);
})();
