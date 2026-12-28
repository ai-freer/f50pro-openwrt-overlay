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
 * 5) Wi-Fi 中继（admin-network-wifi-repeater）常用记忆夹：
 *    - 在表单上方注入 32 槽位常用中继 Wi-Fi 快捷标签栏（填入免输密码 / 一键直连 / 删除）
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

	function installWifiRepeaterMemory() {
		var page = (document.body && document.body.getAttribute('data-page')) || '';
		if (page !== 'admin-network-wifi-repeater') return;
		var ssidInput = document.getElementById('f50r-sta-ssid');
		if (!ssidInput) return;
		var form = ssidInput.closest('.f50r-form');
		if (!form || !form.parentNode) return;
		if (!window.L || !window.L.env || !window.L.env.sessionid) return;

		var wrap = document.getElementById('f50app-wifi-mem');
		if (!wrap) {
			wrap = document.createElement('div');
			wrap.id = 'f50app-wifi-mem';
			form.parentNode.insertBefore(wrap, form);
		}
		if (wrap.getAttribute('data-init') === '1') return;
		wrap.setAttribute('data-init', '1');

		var lastSig = '';
		function rpcCall(method, params) {
			var body = JSON.stringify({
				jsonrpc: '2.0',
				id: Date.now(),
				method: 'call',
				params: [window.L.env.sessionid, 'f50app', method, params || {}]
			});
			return fetch('/ubus', {
				method: 'POST',
				headers: { 'Content-Type': 'application/json' },
				body: body
			}).then(function (r) { return r.json(); }).then(function (d) {
				if (d && Array.isArray(d.result) && d.result[0] === 0) return d.result[1];
				return null;
			}).catch(function () { return null; });
		}

		function esc(s) {
			return String(s == null ? '' : s)
				.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
		}

		function render(res) {
			if (!res || !res.ok) return;
			var list = res.profiles || [];
			var html = '<div class="f50r-mem-hd">常用中继记忆夹（' + esc(list.length) + ' / ' + esc(res.max || 32) + '）<span>点击名称填入免输密码；点「直连」立即切换；切回流量卡按三下后再切 Wi-Fi 会自动识网</span></div>';
			if (!list.length) {
				html += '<div class="f50r-note" style="margin:6px 0 0">暂无已保存 Wi-Fi；每次点击下方「保存并连接中继」会自动存入此列表。</div>';
			} else {
				html += '<div class="f50r-mem-list">';
				list.forEach(function (p, i) {
					var cls = 'f50r-mem-chip' + (p.connected ? ' conn' : (p.active_slot ? ' active' : ''));
					var lbl = esc(p.ssid) + (p.note ? ' · ' + esc(p.note) : '') + ' (' + (p.band === '5g' ? '5G' : '2.4G') + ')';
					html += '<div class="' + cls + '">' +
						'<button type="button" class="f50r-mem-pick" data-mi="' + i + '" title="填入表单（免输密码）">' + lbl + '</button>' +
						'<button type="button" class="f50r-mem-go" data-mg="' + i + '" title="立即直连此 Wi-Fi">直连</button>' +
						'<button type="button" class="f50r-mem-del" data-md="' + i + '" title="从记忆夹删除"' + (res.route_mode === 'wifi_only' && p.connected ? ' disabled' : '') + '>×</button>' +
						'</div>';
				});
				html += '</div>';
			}
			wrap.innerHTML = html;
			wrap._list = list;
		}

		function refresh() {
			return rpcCall('wifi_profiles', { scan: false }).then(render);
		}

		wrap.addEventListener('click', function (ev) {
			var list = wrap._list || [];
			var pick = ev.target.closest('.f50r-mem-pick');
			var go = ev.target.closest('.f50r-mem-go');
			var del = ev.target.closest('.f50r-mem-del');
			if (pick) {
				var p = list[Number(pick.getAttribute('data-mi'))];
				if (!p) return;
				var bandEl = document.getElementById('f50r-sta-band');
				var encEl = document.getElementById('f50r-sta-enc');
				var keyEl = document.getElementById('f50r-sta-key');
				var chEl = document.getElementById('f50r-sta-channel');
				ssidInput.value = p.ssid;
				ssidInput.dispatchEvent(new Event('input', { bubbles: true }));
				if (bandEl) bandEl.value = p.band === '5g' ? '5g' : '2g';
				if (encEl) { encEl.value = p.encryption || 'psk2'; encEl.dispatchEvent(new Event('change', { bubbles: true })); }
				if (chEl) chEl.value = 'auto';
				if (keyEl) {
					keyEl.value = '';
					keyEl.disabled = (p.encryption === 'none');
					keyEl.placeholder = p.has_key ? '已存记忆密码（留空直接点下方连接即可）' : '请输入密码（至少 8 位）';
				}
			} else if (go) {
				var gp = list[Number(go.getAttribute('data-mg'))];
				if (!gp) return;
				go.disabled = true;
				go.textContent = '切换中';
				rpcCall('wifi_profile_use', { ssid: gp.ssid, connect: true }).then(function () {
					setTimeout(refresh, 1500);
				}).finally(function () {
					go.disabled = false;
					go.textContent = '直连';
				});
			} else if (del && !del.disabled) {
				var dp = list[Number(del.getAttribute('data-md'))];
				if (!dp) return;
				del.disabled = true;
				rpcCall('wifi_profile_delete', { ssid: dp.ssid }).then(function () {
					return refresh();
				}).finally(function () {
					del.disabled = false;
				});
			}
		});

		window.addEventListener('f50:telemetry', function (ev) {
			var rep = ev && ev.detail && ev.detail.repeater;
			if (!rep) return;
			var sig = (rep.route_mode || '') + '|' + (rep.sta ? rep.sta.ssid : '') + '|' + (rep.sta ? rep.sta.connected : '');
			if (sig !== lastSig) {
				lastSig = sig;
				refresh();
			}
		});

		refresh();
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
				'body[data-page="admin-services-tailscale"] .f50-ts-tile-val--mono { overflow-wrap: break-word; word-break: normal; }' +

				/* Wi-Fi 中继常用记忆夹 */
				'#f50app-wifi-mem { margin: 10px 0 14px; padding: 10px 12px; border-radius: 12px; border: 1px solid var(--f50-border-subtle, #E6ECF5); background: var(--f50-bg-soft, #F3F5FA); }' +
				'.f50r-mem-hd { font-size: 12.5px; font-weight: 600; color: var(--f50-text, #141A33); display: flex; flex-wrap: wrap; align-items: baseline; gap: 4px 10px; margin-bottom: 8px; }' +
				'.f50r-mem-hd span { font-size: 11.5px; font-weight: 400; color: var(--f50-text-2, #525C72); }' +
				'.f50r-mem-list { display: flex; flex-wrap: wrap; gap: 7px; }' +
				'.f50r-mem-chip { display: inline-flex; align-items: center; border-radius: 999px; border: 1px solid var(--f50-border, #D8DFEB); background: var(--f50-card, #fff); overflow: hidden; }' +
				'.f50r-mem-chip.active { border-color: var(--f50-accent, #2B56C5); }' +
				'.f50r-mem-chip.conn { border-color: var(--f50-success, #25653C); }' +
				'.f50r-mem-chip button { font: inherit; font-size: 12px; border: 0; background: transparent; color: var(--f50-text, #141A33); cursor: pointer; padding: 5px 9px; line-height: 1.2; white-space: nowrap; }' +
				'.f50r-mem-chip button:hover { background: var(--f50-bg-soft, #F3F5FA); }' +
				'.f50r-mem-chip .f50r-mem-go { border-left: 1px solid var(--f50-border-subtle, #E6ECF5); color: var(--f50-link, #2B56C5); font-weight: 600; padding: 5px 8px; }' +
				'.f50r-mem-chip .f50r-mem-del { border-left: 1px solid var(--f50-border-subtle, #E6ECF5); color: var(--f50-text-2, #525C72); padding: 5px 7px; }' +
				'.f50r-mem-chip button:disabled { opacity: .45; cursor: default; }';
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
		installWifiRepeaterMemory();
	}
	if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', install);
	else install();
	/* LuCI 视图渲染较晚时补两次 */
	setTimeout(install, 1500);
	setTimeout(function () { fixOpenClashAnnouncement(); fixTailscaleEmailWrap(); installWifiRepeaterMemory(); }, 3500);
})();
