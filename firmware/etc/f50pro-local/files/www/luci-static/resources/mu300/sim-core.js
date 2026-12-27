'use strict';
'require baseclass';

/* ==========================================================================
 * F50 Pro Shared SIM Channel Mapping, VoWiFi Safety Guard & Readback Core
 * Single authoritative state machine shared by mu300-home.js and mu300-sim.js
 * so hardware board_id=6 mutex rules, stale-safe VoWiFi protection, and
 * strict outcome snapshot verification can NEVER drift between views.
 * ========================================================================== */

var SIM_ERRORS = {
	dual_sim_unavailable: '当前配置不支持双卡切换',
	invalid_sim: 'SIM 卡槽无效',
	modem_busy: '另一项模组操作正在执行，请稍候重试',
	sim_read_failed: '无法核验当前上网卡',
	sim_not_ready: '目标 SIM 尚未就绪',
	data_disconnect_failed: '旧数据连接未停止，已取消切换',
	sim_switch_failed_restored: '切换失败，已自动恢复原上网卡',
	sim_rollback_failed: '切换失败且恢复不完整，请检查 SIM 和信号',
	storage_failed: '设置保存失败',
	dual_boot_required: '双卡尚未共同初始化，请重启后检查状态',
	physical_board_unknown: '无法识别硬件卡槽版本，未更改选卡',
	physical_card_unsupported: '此功能不适用于当前机型',
	physical_card_unavailable: '此硬件版本没有所选 SIM',
	physical_mux_unavailable: 'SIM 选择驱动尚未就绪，请更新内核并重启',
	physical_card_power_failed: 'SIM 电源切换未完成',
	physical_mux_write_failed: 'SIM 硬件选择失败',
	v50_board_unknown: '无法识别 V50 硬件版本，未更改选卡',
	v50_card_unsupported: '此功能仅适用于 V50',
	v50_card_unavailable: '此硬件版本没有所选 SIM',
	v50_mux_unavailable: 'SIM 选择驱动尚未就绪，请更新内核并重启',
	v50_card_power_failed: 'SIM 电源切换未完成',
	v50_mux_write_failed: 'SIM 硬件选择失败',
	vowifi_slot_protected: '后台保护已拦截：目标通道正在运行原生 VoWiFi，请确认中断风险后再操作',
	vowifi_call_in_progress: '无法切卡：目标通道正在进行 VoWiFi 通话，请挂断后再试',
	vowifi_status_unavailable: '无法核验 VoWiFi 实时通话状态（后台服务无响应），已拒绝切卡以防误断通话'
};
SIM_ERRORS['Enable the target SIM radio before switching'] = '请先开启目标 SIM 的射频，再切换上网卡';

function simErrorMsg(M, s) {
	var text = SIM_ERRORS[s] || s || '切换失败';
	return (M && typeof M.translate === 'function') ? M.translate(text) : String(text);
}

function isUncertainBackendError(code) {
	var s = String(code || '');
	return s === 'sim_rollback_failed' || /超时|已中断|过期或不存在|incomplete/i.test(s);
}

function isValidPhysicalReadback(p) {
	return !!(p && p.ok === 1 && p.supported && p.ready === true &&
		p.active_card != null && Number.isFinite(Number(p.active_card)) &&
		Array.isArray(p.logical_cards) && p.logical_cards.length >= 2 &&
		p.logical_cards[0] != null && p.logical_cards[1] != null &&
		Number.isFinite(Number(p.logical_cards[0])) && Number.isFinite(Number(p.logical_cards[1])));
}

function isValidSnapshotData(snap) {
	return !!(snap && typeof snap === 'object' &&
		snap.active_card != null && Number.isFinite(Number(snap.active_card)) &&
		Array.isArray(snap.logical_cards) && snap.logical_cards.length >= 2 &&
		snap.logical_cards[0] != null && snap.logical_cards[1] != null &&
		Number.isFinite(Number(snap.logical_cards[0])) && Number.isFinite(Number(snap.logical_cards[1])));
}

function parseCardId(val) {
	if (val == null || val === '') return null;
	var n = Number(val);
	return Number.isFinite(n) ? n : null;
}

// Exact hardware channel mapping: F50 Pro board_id=6 has cards [1,2,3,4]
// where Channel A / Slot 0 (IMEI1) = {2, 3} and Channel B / Slot 1 (IMEI2) = {1, 4}.
function isBoard6(phys) {
	if (!phys || phys.model !== 'f50pro') return false;
	if (phys.board_id != null && Number.isFinite(Number(phys.board_id))) {
		return Number(phys.board_id) === 6;
	}
	var cards = phys.cards || [];
	return cards.indexOf(0) < 0 && cards.indexOf(1) >= 0 && cards.indexOf(2) >= 0;
}

function slotForCard(phys, cid) {
	cid = Number(cid);
	if (isBoard6(phys)) return (cid === 2 || cid === 3) ? 0 : 1;
	return (cid === 0 || cid === 3) ? 0 : 1;
}

function withCardAlias(phys, cid, baseName) {
	var alias = phys && phys.aliases && phys.aliases[String(cid)];
	if (typeof alias === 'string' && alias.trim()) return baseName + ' · ' + alias.trim();
	return baseName;
}

function cardDisplayName(phys, cid) {
	cid = Number(cid);
	var baseName;
	if (phys && phys.model === 'f50pro') {
		if (cid === 4) baseName = '外置卡 1';
		else if (cid === 3) baseName = '外置卡 2';
		else if (isBoard6(phys) && cid === 1) baseName = '内置卡 1（eSIM）';
		else if (isBoard6(phys) && cid === 2) baseName = '内置卡 2（eSIM）';
		else baseName = '内置卡 ' + (cid + 1);
	} else {
		baseName = cid === 3 ? '外置卡 1' : ('内置卡 ' + (cid + 1));
	}
	return withCardAlias(phys, cid, baseName);
}

function cardShortName(phys, cid) {
	cid = Number(cid);
	var baseName;
	if (phys && phys.model === 'f50pro') {
		if (cid === 4) baseName = '外置卡 1';
		else if (cid === 3) baseName = '外置卡 2';
		else if (isBoard6(phys) && cid === 1) baseName = '内置卡 1';
		else if (isBoard6(phys) && cid === 2) baseName = '内置卡 2';
		else baseName = '内置卡 ' + (cid + 1);
	} else {
		return cardDisplayName(phys, cid);
	}
	return withCardAlias(phys, cid, baseName);
}

function isExternalCard(phys, cid) {
	cid = Number(cid);
	if (phys && phys.model === 'f50pro') return cid === 3 || cid === 4;
	return cid === 3;
}

function getVowifiSlotInfo(vw, slotIdx) {
	if (!vw || !vw.ok) return null;
	var key = 'slot' + slotIdx;
	var rt = (vw.runtime && vw.runtime.slots && vw.runtime.slots[key]) || null;
	var cfg = (vw.config && vw.config[key]) || null;
	if (!rt && !cfg) return null;
	var sim = (rt && rt.sim) || null;
	var running = !!vw.running;
	var stale = !!vw.stale;
	var enabled = !!(cfg && cfg.enabled) || !!(running && rt && rt.enabled);
	var registered = !!(running && !stale && rt && (rt.registered || rt.status === 'registered'));
	var status = !running ? 'stopped' : (stale ? 'stale' : ((rt && rt.status) || 'idle'));
	return {
		running: running,
		stale: stale,
		enabled: enabled,
		registered: registered,
		status: status,
		spn: (sim && sim.spn) || '',
		mcc: (sim && sim.mcc) || '',
		mnc: (sim && sim.mnc) || '',
		hasProfile: (sim && sim.has_profile != null) ? !!sim.has_profile : null,
		simReady: (sim && sim.ready != null) ? !!sim.ready : null,
		iccidMasked: (sim && sim.iccid_masked) || '',
		lastError: (rt && rt.last_error) || '',
		msisdn: (rt && (rt.msisdn_masked || rt.msisdn)) || ''
	};
}

// Stale, expired (>maxAgeMs client-side), or missing VoWiFi status is ALWAYS unknown (null) — NEVER send -force when stale!
function vowifiSlotProtected(vw, slotIdx, maxAgeMs) {
	var limit = (typeof maxAgeMs === 'number' && maxAgeMs > 0) ? maxAgeMs : 15000;
	if (!vw || !vw.ok || vw.stale) return null;
	if (vw._fetchedAt == null || !Number.isFinite(Number(vw._fetchedAt)) || (Date.now() - Number(vw._fetchedAt)) > limit) return null;
	var k = 'slot' + slotIdx;
	var cfg = vw.config && vw.config[k];
	var rt = vw.runtime && vw.runtime.slots && vw.runtime.slots[k];
	if ((cfg && cfg.enabled) || (vw.running && rt && (rt.enabled || rt.registered || rt.connecting || rt.reconnecting))) {
		return {
			protected: true,
			registered: !!(vw.running && !vw.stale && rt && (rt.registered || rt.status === 'registered')),
			running: !!vw.running,
			msisdn: (rt && (rt.msisdn_masked || '')) || '',
			spn: (rt && rt.sim && rt.sim.spn) || '',
			hasProfile: (rt && rt.sim && rt.sim.has_profile != null) ? !!rt.sim.has_profile : null,
			mcc: (rt && rt.sim && rt.sim.mcc) || '',
			mnc: (rt && rt.sim && rt.sim.mnc) || ''
		};
	}
	return { protected: false };
}

function verifyOutcomeSnapshot(doneRes, callPhysicalSim, matcher) {
	var snap = doneRes && doneRes.snapshot;
	if (snap && typeof snap === 'object') {
		if (!isValidSnapshotData(snap)) {
			return Promise.resolve({ verified: false, reason: '硬件状态快照字段缺失或不合法' });
		}
		return Promise.resolve(matcher(snap)
			? { verified: true }
			: { verified: false, reason: '硬件状态回读与目标不一致' });
	}
	return callPhysicalSim().then(function (p) {
		if (isValidPhysicalReadback(p) && matcher(p)) {
			return { verified: true };
		}
		return { verified: false, reason: '硬件状态回读未就绪、缺失或与目标不一致' };
	}).catch(function () {
		return { verified: false, reason: '硬件状态回读失败' };
	});
}

function pollDataSimJob(callStatus, jobId, opts) {
	opts = opts || {};
	var timeoutMs = opts.timeoutMs || 180000;
	var M = opts.M || null;
	var isAlive = opts.isAlive || function () { return true; };
	var onProgress = opts.onProgress || null;
	var onRegisterCancel = opts.onRegisterCancel || null;
	var onTimer = opts.onTimer || null;
	var recheckHint = opts.recheckHint || '重新核对状态';

	return new Promise(function (resolve, reject) {
		var settled = false;
		if (onRegisterCancel) {
			onRegisterCancel(function () {
				if (!settled) {
					settled = true;
					reject({ structured: true, message: '页面已关闭' });
				}
			});
		}
		var deadline = performance.now() + timeoutMs;
		function step() {
			if (settled) return;
			if (!isAlive()) {
				settled = true;
				return reject({ structured: true, message: '页面已关闭' });
			}
			if (performance.now() > deadline) {
				settled = true;
				return reject({ uncertain: true, message: '结果待确认：切卡耗时较长，请勿重复提交，点击「' + recheckHint + '」确认硬件实际状态。' });
			}
			callStatus(jobId).then(function (r) {
				if (settled) return;
				if (!r || r.id !== jobId) {
					settled = true;
					return reject({ uncertain: true, message: '结果待确认：状态回读异常，请勿重复提交，点击「' + recheckHint + '」确认实际卡槽。' });
				}
				if (r.state === 'error') {
					settled = true;
					if (isUncertainBackendError(r.error)) {
						return reject({ uncertain: true, message: '结果待确认：' + simErrorMsg(M, r.error) });
					}
					return reject({ structured: true, message: simErrorMsg(M, r.error) });
				}
				if (r.state === 'done') {
					settled = true;
					if (r.ok) return resolve(r);
					if (isUncertainBackendError(r.error)) {
						return reject({ uncertain: true, message: '结果待确认：' + simErrorMsg(M, r.error) });
					}
					return reject({ structured: true, message: simErrorMsg(M, r.error || '切换未成功完成') });
				}
				if (onProgress) onProgress(r.state || 'running');
				var tid = setTimeout(step, 1000);
				if (onTimer) onTimer(tid);
			}).catch(function () {
				if (settled) return;
				settled = true;
				reject({ uncertain: true, message: '结果待确认：网络连接可能因切卡短暂中断，请勿重复提交，点击「' + recheckHint + '」核对实际卡槽。' });
			});
		}
		step();
	});
}

function isWifiUplinkActive(rep) {
	if (!rep || rep.ok !== 1) return { active: false, wifiOnly: false, wifiOnlyDisconnected: false, defDev: '' };
	var wifiOnly = (rep.route_mode === 'wifi_only');
	var defDev = (rep.default_route && rep.default_route.dev) ? String(rep.default_route.dev) : '';
	var connected = (rep.repeater_mode === 'connected');
	var wifiOnlyActive = wifiOnly && (connected || (rep.sta && rep.sta.connected) || defDev.indexOf('phy') === 0 || defDev.indexOf('wlan') === 0);
	var wifiActiveDual = !wifiOnly && connected && (defDev.indexOf('phy') === 0 || defDev.indexOf('wlan') === 0);
	return {
		active: wifiOnlyActive || wifiActiveDual,
		wifiOnly: wifiOnly,
		wifiOnlyDisconnected: wifiOnly && !wifiOnlyActive,
		defDev: defDev
	};
}

// Minimal privacy-safe telemetry projection: NEVER leaks sms/calls/ussd/logs/msisdn/iccid/imsi/passwords!
function sanitizeRepeaterTelemetry(rep) {
	if (!rep || rep.ok !== 1) return null;
	return {
		ok: 1,
		route_mode: (typeof rep.route_mode === 'string') ? rep.route_mode : '',
		repeater_mode: (typeof rep.repeater_mode === 'string') ? rep.repeater_mode : '',
		default_route: { dev: (rep.default_route && typeof rep.default_route.dev === 'string') ? rep.default_route.dev : '' },
		wan: { up: !!(rep.wan && rep.wan.up) },
		sta: {
			ssid: (rep.sta && typeof rep.sta.ssid === 'string') ? rep.sta.ssid : '',
			connected: !!(rep.sta && rep.sta.connected)
		}
	};
}

function sanitizeVowifiTelemetry(vw) {
	if (!vw || !vw.ok) return null;
	var slots = (vw.runtime && vw.runtime.slots) || {};
	var s0 = slots.slot0 || {};
	var s1 = slots.slot1 || {};
	return {
		ok: 1,
		running: !!vw.running,
		stale: !!vw.stale,
		runtime: {
			slots: {
				slot0: { registered: !!(s0.registered || s0.status === 'registered') },
				slot1: { registered: !!(s1.registered || s1.status === 'registered') }
			}
		}
	};
}

function emitTelemetry(rep, vw) {
	try {
		if (typeof window !== 'undefined' && typeof window.dispatchEvent === 'function' && typeof CustomEvent === 'function') {
			var detail = {};
			if (rep !== undefined && rep !== null) {
				var sr = sanitizeRepeaterTelemetry(rep);
				if (sr) detail.repeater = sr;
			}
			if (vw !== undefined && vw !== null) {
				var sv = sanitizeVowifiTelemetry(vw);
				if (sv) detail.vowifi = sv;
			}
			if (Object.keys(detail).length) {
				window.dispatchEvent(new CustomEvent('f50:telemetry', { detail: detail }));
			}
		}
	} catch (e) {}
}

var IDENT_STORAGE_KEY = 'f50.ident.visible';
var IDENT_MAP_STORAGE_KEY = 'f50.ident.cards';
var _identMapFallback = {};

function copyFlatMap(src) {
	var out = {};
	if (!src || typeof src !== 'object') return out;
	Object.keys(src).forEach(function(k) {
		if (src[k]) out[String(k)] = true;
	});
	return out;
}

function readIdentMap() {
	var raw = null;
	try {
		if (typeof window !== 'undefined' && window.sessionStorage) {
			raw = window.sessionStorage.getItem(IDENT_MAP_STORAGE_KEY);
		}
	} catch (e) {}
	if (raw) {
		try {
			var parsed = JSON.parse(raw);
			if (parsed && typeof parsed === 'object') {
				_identMapFallback = copyFlatMap(parsed);
				return copyFlatMap(_identMapFallback);
			}
		} catch (e) {}
	}
	return copyFlatMap(_identMapFallback);
}

function writeIdentMap(map) {
	var clean = copyFlatMap(map);
	_identMapFallback = clean;
	try {
		if (typeof window !== 'undefined' && window.sessionStorage) {
			window.sessionStorage.setItem(IDENT_MAP_STORAGE_KEY, JSON.stringify(clean));
		}
	} catch (e) {}
	return clean;
}

function hasAnyIdentVisible() {
	var map = readIdentMap();
	if (Object.keys(map).some(function(k) { return !!map[k]; })) return true;
	try {
		return typeof window !== 'undefined' && window.sessionStorage && window.sessionStorage.getItem(IDENT_STORAGE_KEY) === '1';
	} catch (e) {
		return false;
	}
}

function isIdentVisible(scope) {
	if (scope != null && scope !== '') {
		var map = readIdentMap();
		return !!map[String(scope)];
	}
	return hasAnyIdentVisible();
}

function setIdentVisible(visible, scope) {
	var v = !!visible;
	if (scope != null && scope !== '') {
		var sc = String(scope);
		var map = readIdentMap();
		if (v) map[sc] = true;
		else delete map[sc];
		writeIdentMap(map);
		try {
			if (typeof window !== 'undefined' && typeof window.dispatchEvent === 'function' && typeof CustomEvent === 'function') {
				window.dispatchEvent(new CustomEvent('f50:ident-visibility', { detail: { scope: sc, visible: v } }));
			}
		} catch (e) {}
		return v;
	}
	if (!v) writeIdentMap({});
	try {
		if (typeof window !== 'undefined' && window.sessionStorage) {
			window.sessionStorage.setItem(IDENT_STORAGE_KEY, v ? '1' : '0');
		}
	} catch (e) {}
	try {
		if (typeof window !== 'undefined' && typeof window.dispatchEvent === 'function' && typeof CustomEvent === 'function') {
			window.dispatchEvent(new CustomEvent('f50:ident-visibility', { detail: { visible: v } }));
		}
	} catch (e) {}
	return v;
}

function eyeIconSvg(shown) {
	if (shown) {
		return '<svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M1.5 8s2.4-4.2 6.5-4.2S14.5 8 14.5 8s-2.4 4.2-6.5 4.2S1.5 8 1.5 8z"/><circle cx="8" cy="8" r="2"/></svg>';
	}
	return '<svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.55" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2.2 2.2l11.6 11.6"/><path d="M6.6 6.7a2 2 0 0 0 2.7 2.7"/><path d="M9.9 4.2A6.5 6.5 0 0 0 8 3.8C3.9 3.8 1.5 8 1.5 8a11.7 11.7 0 0 0 2.6 3"/><path d="M14.5 8a11.7 11.7 0 0 1-2.5 2.9 6.6 6.6 0 0 1-4 1.3c-.6 0-1.2-.1-1.7-.2"/></svg>';
}

function maskIdent(val, head, tail, visible) {
	var s = String(val == null ? '' : val).trim();
	if (!s || s === '—' || s === '--') return '—';
	var show = (visible !== undefined) ? !!visible : isIdentVisible();
	if (show) return s;
	if (s.indexOf('*') >= 0) return s;
	var h = (head != null) ? head : 4;
	var t = (tail != null) ? tail : 3;
	if (s.length <= h + t) return s.substring(0, Math.min(2, s.length)) + '****';
	return s.substring(0, h) + '****' + s.substring(s.length - t);
}

function copyText(text) {
	var s = String(text == null ? '' : text);
	if (!s) return Promise.resolve(false);
	try {
		if (typeof navigator !== 'undefined' && navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
			return navigator.clipboard.writeText(s).then(function() { return true; }, function() { return fallbackCopy(s); });
		}
	} catch (e) {}
	return Promise.resolve(fallbackCopy(s));
}

function fallbackCopy(s) {
	try {
		if (typeof document === 'undefined' || !document.body || typeof document.createElement !== 'function') return false;
		var ta = document.createElement('textarea');
		ta.value = s;
		ta.setAttribute('readonly', '');
		ta.style.position = 'fixed';
		ta.style.left = '-9999px';
		ta.style.top = '0';
		document.body.appendChild(ta);
		ta.focus();
		ta.select();
		var ok = false;
		if (typeof document.execCommand === 'function') ok = !!document.execCommand('copy');
		document.body.removeChild(ta);
		return ok;
	} catch (e) {
		return false;
	}
}

var SIM_PLMN_CN = {
	'46000': '中国移动', '46002': '中国移动', '46004': '中国移动', '46007': '中国移动', '46008': '中国移动',
	'46001': '中国联通', '46006': '中国联通', '46009': '中国联通',
	'46003': '中国电信', '46005': '中国电信', '46011': '中国电信', '46012': '中国电信',
	'46015': '中国广电', '46020': '中国铁通'
};

var SIM_CARRIER_ALIASES = [
	[['中国移动', '中国移动通信', 'CHINAMOBILE', 'CHNMOBILE', 'CMCC'], '中国移动'],
	[['中国联通', 'CHINAUNICOM', 'CHNUNICOM', 'UNICOM', 'CUCC'], '中国联通'],
	[['中国电信', 'CHINATELECOM', 'CHNCT', 'CHNCTLTE', 'CTCC'], '中国电信'],
	[['中国广电', 'CHINABROADNET', 'CHNBG', 'CBN', 'CHINABROADCASTINGNETWORK'], '中国广电']
];

function mapSimOperatorName(rawOp) {
	var raw = String(rawOp == null ? '' : rawOp).trim();
	if (!raw || raw === 'registered' || raw === 'VoWiFi' || raw === '--') return '';
	var mapped = SIM_PLMN_CN[raw] || raw;
	var key = mapped.toUpperCase().replace(/[\s_\-]/g, '');
	for (var i = 0; i < SIM_CARRIER_ALIASES.length; i++) {
		if (SIM_CARRIER_ALIASES[i][0].indexOf(key) >= 0) return SIM_CARRIER_ALIASES[i][1];
	}
	return mapped;
}

function formatCachedSimOperator(det, opts) {
	opts = opts || {};
	var spn = String((opts.spn != null ? opts.spn : '') || (det && det.spn) || '').trim();
	var rawOp = String((det && det.operator) || '').trim();
	var imsi = String(opts.imsi || '').trim();
	var msisdn = String(opts.msisdn || '').trim();
	var isForeign = !!((imsi && !/^460/.test(imsi)) || (msisdn && !/^(?:\+?86|1[3-9])/.test(msisdn)));
	if (spn) {
		return spn + (isForeign ? ' · 漫游' : '');
	}
	var label = mapSimOperatorName(rawOp);
	if (label) {
		return label + ((/^460[0-9]{2,3}$/.test(rawOp) && isForeign) ? ' · 漫游' : '');
	}
	return '';
}

function evaluateQuickSimCard(phys, cid, opts) {
	opts = opts || {};
	cid = Number(cid);
	var activeCard = opts.activeCard != null ? parseCardId(opts.activeCard) : parseCardId(phys && phys.active_card);
	var logical = Array.isArray(opts.logical)
		? opts.logical.map(parseCardId)
		: (Array.isArray(phys && phys.logical_cards) ? phys.logical_cards.map(parseCardId) : [null, null]);
	var selected = (activeCard === cid);
	if (selected) {
		return {
			enabled: false,
			selected: true,
			disabledReason: '当前默认数据卡预设',
			badgeText: '当前预设',
			subText: '已选为默认数据卡 · 仅改预设不切出口'
		};
	}
	var slotIdx = slotForCard(phys, cid);
	if (!phys || !phys.supported || slotIdx < 0) {
		return {
			enabled: false,
			selected: false,
			disabledReason: '硬件卡槽映射未就绪',
			badgeText: '不可用',
			subText: '等待读取硬件快照'
		};
	}
	var mounted = (logical[slotIdx] === cid);
	var slotProt = vowifiSlotProtected(opts.vowifi, slotIdx);
	if (slotProt === null) {
		return {
			enabled: false,
			selected: false,
			disabledReason: 'VoWiFi 状态未知或陈旧，禁止切换',
			badgeText: '待核验',
			subText: 'VoWiFi 状态待确认 · 已锁定保护'
		};
	}
	if (slotProt.protected) {
		return mounted
			? {
				enabled: false,
				selected: false,
				disabledReason: 'VoWiFi 专用卡不可设为默认流量卡',
				badgeText: slotProt.registered ? 'VoWiFi 在线' : 'VoWiFi 启用',
				subText: 'VoWiFi 专用卡 · 不可设为流量卡'
			}
			: {
				enabled: false,
				selected: false,
				disabledReason: '与 VoWiFi 通道互斥，不可切换',
				badgeText: 'VoWiFi 互斥',
				subText: '同通道正承载 VoWiFi · 禁止抢占'
			};
	}
	var simCache = opts.simCache || null;
	var cachedDet = (simCache && simCache.details && simCache.details[String(cid)]) || null;
	var cacheValid = !!opts.cacheValid;
	var staleVwCache = !!(cachedDet && (cachedDet.status === 'vowifi_reserved' || cachedDet.status === 'vowifi_mux_locked' || cachedDet.operator === 'VoWiFi'));
	var modemSims = Array.isArray(opts.modemSims) ? opts.modemSims : [];
	var modemSim = modemSims[slotIdx] || null;
	var slotIdent = (mounted && opts.slotIdents && opts.slotIdents[slotIdx]) || null;
	var vwInfo = mounted ? getVowifiSlotInfo(opts.vowifi, slotIdx) : null;
	var busy = !!(opts.busy || opts.uncertain);

	if (mounted) {
		if (modemSim && modemSim.state === 'absent') {
			return {
				enabled: false,
				selected: false,
				disabledReason: '当前通道未检测到有效 SIM 卡',
				badgeText: '无卡',
				subText: '卡槽未插卡 · 无法设为主卡'
			};
		}
		if (cacheValid && cachedDet && !staleVwCache && cachedDet.valid === false) {
			return {
				enabled: false,
				selected: false,
				disabledReason: '该卡未识别为有效 SIM 卡',
				badgeText: '无效卡',
				subText: '上次扫描：无有效卡'
			};
		}
		var safeDet = (cacheValid && cachedDet && !staleVwCache && cachedDet.valid === true) ? cachedDet : null;
		var vwSpn = (vwInfo && vwInfo.running && !vwInfo.stale) ? vwInfo.spn : '';
		var safeCachedOp = formatCachedSimOperator(safeDet, {
			spn: (slotIdent && slotIdent.spn) || vwSpn || '',
			imsi: slotIdent && slotIdent.imsi,
			msisdn: (slotIdent && slotIdent.msisdn) || (vwInfo && vwInfo.msisdn) || ''
		});
		return {
			enabled: !busy,
			selected: false,
			disabledReason: opts.uncertain ? '存在结果待确认操作，请先核对状态' : (opts.busy ? '切卡进行中…' : ''),
			badgeText: '可设为默认',
			subText: safeCachedOp || '已挂载 · 点击仅修改默认数据卡'
		};
	}

	if (!cacheValid || !cachedDet || staleVwCache) {
		return {
			enabled: false,
			selected: false,
			disabledReason: '尚未检测该备用卡槽，请先点击「检测有效卡」',
			badgeText: '未检测',
			subText: '请先检测有效卡'
		};
	}
	if (cachedDet.valid !== true) {
		return {
			enabled: false,
			selected: false,
			disabledReason: '无效卡槽，点击切换无效',
			badgeText: '无效卡',
			subText: '上次扫描：无有效卡'
		};
	}
	return {
		enabled: !busy,
		selected: false,
		disabledReason: opts.uncertain ? '存在结果待确认操作，请先核对状态' : (opts.busy ? '切卡进行中…' : ''),
		badgeText: '可设为默认',
		subText: formatCachedSimOperator(cachedDet, {}) || '已检出有效卡 · 点击设为默认预设'
	};
}

return baseclass.extend({
	SIM_ERRORS: SIM_ERRORS,
	IDENT_STORAGE_KEY: IDENT_STORAGE_KEY,
	IDENT_MAP_STORAGE_KEY: IDENT_MAP_STORAGE_KEY,
	simErrorMsg: simErrorMsg,
	isUncertainBackendError: isUncertainBackendError,
	isValidPhysicalReadback: isValidPhysicalReadback,
	isValidSnapshotData: isValidSnapshotData,
	parseCardId: parseCardId,
	isBoard6: isBoard6,
	slotForCard: slotForCard,
	cardDisplayName: cardDisplayName,
	cardShortName: cardShortName,
	isExternalCard: isExternalCard,
	getVowifiSlotInfo: getVowifiSlotInfo,
	vowifiSlotProtected: vowifiSlotProtected,
	verifyOutcomeSnapshot: verifyOutcomeSnapshot,
	pollDataSimJob: pollDataSimJob,
	isWifiUplinkActive: isWifiUplinkActive,
	sanitizeRepeaterTelemetry: sanitizeRepeaterTelemetry,
	sanitizeVowifiTelemetry: sanitizeVowifiTelemetry,
	emitTelemetry: emitTelemetry,
	hasAnyIdentVisible: hasAnyIdentVisible,
	isIdentVisible: isIdentVisible,
	setIdentVisible: setIdentVisible,
	eyeIconSvg: eyeIconSvg,
	maskIdent: maskIdent,
	copyText: copyText,
	formatCachedSimOperator: formatCachedSimOperator,
	evaluateQuickSimCard: evaluateQuickSimCard
});
