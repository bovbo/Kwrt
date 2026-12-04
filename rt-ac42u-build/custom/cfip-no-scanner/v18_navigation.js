/* Move existing nodes, never clone/recreate forms or event handlers. */
function categoryLayout(panel,mapEl,parts) {
    var root=E('div',{'class':'cfip-page'}), nav=E('div',{'class':'cfip-category-nav','role':'tablist','aria-label':'CF 优选 IP 功能分类'});
    var specs=[['overview','概览'],['results','优选结果 / DNS'],['live','域名监测明细'],['settings','参数设置'],['tools','维护与导入'],['logs','运行日志'],['backend','后端状态']];
    var panes={},buttons={};
    specs.forEach(function(s){panes[s[0]]=E('section',{'class':'cfip-category-pane','id':'cfip-pane-'+s[0],'role':'tabpanel','tabindex':'0','aria-labelledby':'cfip-tab-'+s[0]});});
    var actions=Array.prototype.find.call(panel.children,function(n){return n.classList.contains('cfip-actions');}), mainActions=E('div',{'class':'cfip-actions'});
    Array.prototype.slice.call(actions.querySelectorAll('button')).slice(0,2).forEach(function(b){mainActions.appendChild(b);});
    panes.overview.append(mainActions,parts.feedback,parts.overview,parts.domain,parts.network);
    panes.results.appendChild(parts.result.closest('details'));
    panes.live.appendChild(parts.live);
    panes.settings.appendChild(mapEl);
    panes.tools.appendChild(actions);
    panes.logs.appendChild(parts.log.closest('details'));
    panes.backend.appendChild(parts.backend.closest('details'));
    /* Keep the state/capability capsules, but don't let them fill the overview. */
    var capsFold=E('details',{'class':'cfip-capabilities'},[E('summary',{},'运行能力与模式'),parts.caps]);
    parts.countdown.after(capsFold);decorateFold(capsFold);
    function select(key,focus) {
        var badge=parts.crumb.querySelector('.p.b');if(badge)badge.textContent=specs.filter(function(s){return s[0]===key;})[0][1];
        specs.forEach(function(s){var on=s[0]===key;panes[s[0]].hidden=!on;buttons[s[0]].setAttribute('aria-selected',String(on));buttons[s[0]].tabIndex=on?0:-1;});
        if(key==='overview')mainActions.after(parts.feedback);
        if(key==='tools')actions.after(parts.feedback);
        if(focus)buttons[key].focus();
    }
    specs.forEach(function(s,i){
        var b=E('button',{'type':'button','role':'tab','id':'cfip-tab-'+s[0],'aria-controls':'cfip-pane-'+s[0],'click':function(){select(s[0]);},'keydown':function(e){
            var n=e.key==='ArrowRight'?(i+1)%specs.length:e.key==='ArrowLeft'?(i+specs.length-1)%specs.length:e.key==='Home'?0:e.key==='End'?specs.length-1:-1;
            if(n>=0){e.preventDefault();select(specs[n][0],true);}
        }},s[1]);buttons[s[0]]=b;nav.appendChild(b);
    });
    /* Styles and shared status stay mounted outside the hidden panes. */
    panel.insertBefore(nav,panel.firstChild);
    specs.forEach(function(s){panel.appendChild(panes[s[0]]);});
    root.appendChild(panel);select('overview');
    root.addEventListener('invalid',function(e){if(panes.settings.contains(e.target))select('settings');},true);
    return root;
}
function netqDetails(rows) {
    var body=E('div',{'class':'cfip-netq-detail-list'});
    rows.forEach(function(r){
        body.appendChild(E('div',{'class':'cfip-netq-detail-row'},[
            E('strong',{},r.name||r.id),
            E('span',{},r.checked?new Date(Number(r.checked)*1000).toLocaleString():'尚未检测'),
            E('span',{},r.reason||'等待完整样本'),
            E('span',{},'HTTP '+(r.status||'—')+' / 预期 '+(r.expected||'—')+' · 成功 '+(r.ok||0)+'/'+(r.n||0)),
            E('code',{},r.url||'')
        ]));
    });
    return body;
}
function overviewCompact(box,cards) {
    if(!box.__main){
        box.__main=E('div',{'class':'cfip-cards'});
        box.__more=E('div',{'class':'cfip-cards'});
        var fold=E('details',{'class':'cfip-overview-more'},[E('summary',{},'更多运行指标'),box.__more]);
        decorateFold(fold);box.classList.remove('cfip-cards');box.append(box.__main,fold);
    }
    replaceStable(box.__main,cards.slice(0,8));replaceStable(box.__more,cards.slice(8));
}
