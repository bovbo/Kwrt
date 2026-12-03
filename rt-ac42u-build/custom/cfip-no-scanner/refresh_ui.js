		window.cfipLogPaused = false;
		var refreshBusy = false;
		var refreshNow = function () {
			if (refreshBusy) return Promise.resolve();
			refreshBusy = true;
			syncBox.textContent = '正在获取日志、状态与结果…';
			return resilientRefresh([
				function () { return readLog(); },
				function () { return readResult(); },
				function () { return fs.exec('/usr/bin/cfip', ['status']); }
			], function (items) {
				var failed = [];
				if (items[0].ok) {
					rawLog = items[0].value || '';
					if (!window.cfipLogPaused) {
						var sel = window.getSelection && window.getSelection();
						var selecting = sel && sel.toString() && (logBox.contains(sel.anchorNode) || logBox.contains(sel.focusNode));
						if (!selecting) drawLog();
					}
				} else failed.push('日志');
				if (items[2].ok && items[2].value && items[2].value.stdout) {
					paintStatus(items[2].value.stdout);
					cdBox.textContent = countdownText();
				} else failed.push('状态');
				if (items[1].ok) {
					var next = items[1].value || '';
					if (next && next !== lastTxt) {
						try { JSON.parse(next); lastTxt = next; drawRes(); } catch (e) { failed.push('结果暂不可读'); }
					}
				} else failed.push('结果');
				drawAgo();
				syncBox.textContent = '每 5 秒自动刷新 · 最近同步 ' + new Date().toLocaleTimeString() +
					(failed.length ? ' · ' + failed.join('、') + '本轮未更新，下轮自动重试（无需 F5）' : ' · 已同步') +
					(window.cfipLogPaused ? ' · 日志显示已暂停，状态与结果继续更新' : '');
			}, function (message) { syncBox.textContent = message + '；下轮自动重试，无需 F5'; }).then(function () {
				refreshBusy = false;
			}, function (e) {
				refreshBusy = false; syncBox.textContent = '刷新异常，将自动重试：' + e;
			});
		};
		poll.add(refreshNow, 5);
		var onVisible = function () { if (!document.hidden && panel.isConnected) refreshNow(); };
		document.addEventListener('visibilitychange', onVisible);
