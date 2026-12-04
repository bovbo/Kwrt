		var setRefreshNotice = function (message) {
			message = message || '';
			if (syncBox.textContent !== message) syncBox.textContent = message;
			if (syncBox.hidden !== !message) syncBox.hidden = !message;
		};
		window.cfipLogPaused = false;
		var refreshBusy = false;
		var refreshNow = function () {
			if (refreshBusy) return Promise.resolve();
			refreshBusy = true;
			return resilientRefresh([
				function () { return readLog(); },
				function () { return readResult(); },
				function () { return fs.exec('/usr/bin/cfip', ['status']); },
				function () { return fs.exec('/usr/bin/cfip', ['live']); },
				function () { return fs.exec('/usr/bin/cfip', ['quality']); }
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
				if (items[3].ok && items[3].value && items[3].value.stdout) {
					try { paintLive(JSON.parse(items[3].value.stdout)); } catch (e) { failed.push('延迟观测'); }
				} else failed.push('延迟观测');
				if (liveAuto && !document.hidden && panel.isConnected && !ST.start && !liveData.running && Date.now() - liveRequestAt >= 30000) requestLatency();
				if (items[4].ok && items[4].value && items[4].value.stdout) {
					try { paintQuality(JSON.parse(items[4].value.stdout)); } catch (e) { failed.push('网络质量'); }
				} else failed.push('网络质量');
				if (qualityAuto.checked && !document.hidden && panel.isConnected && !ST.start && !liveData.running && !qualityData.running && Date.now() - qualityRequested >= 60000) requestQuality();
				drawAgo();
				setRefreshNotice(failed.length ? failed.join('、') + '暂未更新，下轮自动重试；当前内容已保留，无需 F5。' : '');
			}, function (message) { setRefreshNotice(message + '；下轮自动重试，无需 F5'); }).then(function () {
				refreshBusy = false;
			}, function (e) {
				refreshBusy = false; setRefreshNotice('刷新异常，将自动重试：' + e);
			});
		};
		poll.add(refreshNow, 5);
		var onVisible = function () { if (!document.hidden && panel.isConnected) refreshNow(); };
		document.addEventListener('visibilitychange', onVisible);
