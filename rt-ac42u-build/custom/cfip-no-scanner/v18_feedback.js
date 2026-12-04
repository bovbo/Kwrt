		var actionState = E('div', {'class':'cfip-action-state','role':'status','aria-live':'polite'}, '操作结果会显示在这里，无需返回页头。');
		var actionOutput = E('div', {'class':'cfip-action-output'});
		var actionFeedback = E('section', {'class':'cfip-action-feedback'}, [actionState,actionOutput]);
		var localNotice = function (body, type) {
			var row = E('div', {'class':'cfip-action-message ' + (type || 'info')}, body);
			actionOutput.replaceChildren(row);
			return row;
		};
		var paintActionState = function () {
			var text = ST.start ? '● 优选运行中 · 状态与下方日志每 5 秒更新；不代表 DNS 已写入。' : '○ 当前未运行优选 · 最近操作结果见下方。';
			if (actionState.textContent !== text) actionState.textContent = text;
		};
