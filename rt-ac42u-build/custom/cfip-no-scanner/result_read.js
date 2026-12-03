/* An unsafe/unknown DNS read deliberately preserves last.json. Still show the
 * latest last_attempt.json in LuCI, clearly marked as an unconfirmed attempt. */
function readResult() {
	return Promise.all(['/etc/cfip/last.json', '/etc/cfip/last_attempt.json'].map(function (path) {
		return fs.read(path).then(function (text) {
			try { var value = JSON.parse(text); return value && typeof value === 'object' ? { text: text, ts: Number(value.ts) || 0, value: value } : null; } catch (e) { return null; }
		}, function () { return null; });
	})).then(function (items) {
		var saved = items[0], attempt = items[1];
		if (attempt && (!saved || attempt.ts > saved.ts)) {
			attempt.value.latest_attempt = true;
			return JSON.stringify(attempt.value);
		}
		if (saved) return saved.text;
		throw new Error('暂无可读取的完整运行结果');
	});
}
