/* LuCI E() does not recursively flatten arrays: never nest node arrays. */
function siteCard(r) {
	var ic = SITE_ICON[r.id] || [String(r.name || '?').slice(0, 1), '#657080'];
	var valid = r.state === 'pass' && r.ms != null && isFinite(Number(r.ms)) && Number(r.ms) >= 0;
	var stale = r.checked && routerNow() - Number(r.checked) > 180;
	var text = {timeout:'超时', http:'HTTP 不符', failed:'连接失败', unknown:'未返回'}[r.state] || '未检测';
	var value = E('span', { 'class':'cfip-site-value' }, valid ? [E('b', {'class':stale?'cfip-dim':lvlOf(r.ms)}, String(r.ms)), E('i',{},' ms')] : E('b',{'class':r.state==='unknown'?'cfip-dim':'bad'},text));
	var nodes = [value];
	if (r.n > 0 && r.loss > 0) nodes.push(pill('失败 ' + r.loss + '%', r.loss >= 50 ? 'rose' : 'amber'));
	if (stale) nodes.push(E('span',{'class':'cfip-history','title':'超过 3 分钟的历史样本'},'历史'));
	var info=(r.url||'')+'\n'+(r.reason||'等待完整样本')+'\n'+(r.checked?new Date(Number(r.checked)*1000).toLocaleString():'尚未检测');
    return E('div',{'class':'cfip-site','data-site':r.id,'title':info,'tabindex':'0','aria-label':(r.name||r.id)+'：'+(valid?r.ms+' ms':text)+(stale?'，历史样本':'')+'。'+info},[
        E('span',{'class':'cfip-ico','style':'background:'+ic[1]},ic[0]),
        E('div',{'class':'cfip-site-t'},[E('span',{'class':'cfip-site-n'},String(r.name||r.id).replace(/ 204$/,'')),E('div',{'class':'cfip-site-v'},nodes)])
    ]);
}
function decorateFold(box) {
	if (!box || box.__cfipFold) return;
	var summary = Array.prototype.find.call(box.children,function(c){return c.tagName==='SUMMARY';});
	if (!summary) return;
	box.__cfipFold = true;
	var arrow = E('span',{'class':'cfip-fold-arrow','aria-hidden':'true'});
	var hint = E('span',{'class':'cfip-fold-hint'});
	summary.insertBefore(arrow,summary.firstChild); summary.appendChild(hint);
	var sync = function () {
		var icon=box.open?'▼':'▶', text=box.open?'点击收起':'点击展开', value=String(!!box.open);
		if(arrow.textContent!==icon) arrow.textContent=icon;
		if(hint.textContent!==text) hint.textContent=text;
		if(summary.getAttribute('aria-expanded')!==value) summary.setAttribute('aria-expanded',value);
	};
	box.addEventListener('toggle',sync); sync();
}

function replaceStable(node,nodes) {
    var signature=nodes.map(function(n){return n && n.outerHTML ? n.outerHTML : String(n);}).join('');
    if(node.__cfipSignature===signature) return;
    node.__cfipSignature=signature;node.replaceChildren.apply(node,nodes);
}
