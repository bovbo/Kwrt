"""Anchor-checked RAM observation feed and bounded single-engine monitor."""
from pathlib import Path
import json
HERE = Path(__file__).resolve().parent


def once(s, old, new):
    if s.count(old) != 1:
        raise ValueError('Live patch anchor: ' + old[:100])
    return s.replace(old, new, 1)


def patch_live(s):
    s = once(s, 'chmod, open }', 'chmod, open, rename }')
    s = once(s, 'function runmcis(C, args, out, errf, tmo) {',
             (HERE / 'live_state.uc').read_text() + '\nfunction runmcis(C, args, out, errf, tmo) {')
    s = once(s, '\tlet rc = system(cmd, tmo * 1000);\n\treturn rc;',
             "\tlive_stage('mcis 探测进行中（阶段结果完成后更新）');\n\tlet rc = system(cmd, tmo * 1000);\n\tlive_rows(readcsv(out), 'mcis 返回样本', rc, C._host || C.probe_host || C.host);\n\treturn rc;")
    # engine_dispatch owns lifecycle for scans, external tests and monitors.
    s = once(s, "let cmd = ARGV[0]", (HERE / 'quality_command.uc').read_text() + (HERE / 'latency_command.uc').read_text() + '''
function cmd_live() {
    let j = live_read();
    let owner = trim(readfile(ENGINE_LOCK + '/pid') || '');
    if (j.running && !pidalive(owner)) {
        j.running = false; j.interrupted = true; j.stage = '任务已中断 / 未在运行';
    }
    print(sprintf('%J', j) + '\\n'); return 0;
}
let cmd = ARGV[0]''')
    s = once(s, "if (cmd == 'run') rc = run();", "if (cmd == 'run') rc = engine_dispatch('run');")
    s = once(s, "else if (cmd == 'exttest') rc = cmd_exttest();", "else if (cmd == 'exttest') rc = engine_dispatch('exttest');\nelse if (cmd == 'live') rc = cmd_live();\nelse if (cmd == 'latencybg') rc = cmd_latencybg();\nelse if (cmd == 'latencyrun') rc = engine_dispatch('latencyrun');\nelse if (cmd == 'quality') rc = cmd_quality();\nelse if (cmd == 'qualitybg') rc = cmd_qualitybg();\nelse if (cmd == 'qualityrun') rc = engine_dispatch('qualityrun');")
    return s


def patch_live_ui(s):
    catalog = json.loads((HERE / 'region_catalog.json').read_text())
    helpers = (HERE / 'region_picker.js').read_text().replace('__REGION_CATALOG__', json.dumps(catalog, ensure_ascii=False))
    s = once(s, 'return view.extend({', helpers + '\nreturn view.extend({')
    a = s.index('\t\to.renderWidget = function () {', s.index("'colo_list',"))
    b = s.index("\t\to = s.taboption('adv', form.Value, 'colo_cap'", a)
    s = s[:a] + '''\t\to.renderWidget = function () {
            return regionPicker(form.Value.prototype.renderWidget.apply(this, arguments));
        };
''' + s[b:]
    s = s.replace('可点击下面的常用机房快速增删。', '下方可按中文国家/地区或机房勾选；全选/清空仅作用于内置机房，未知自定义代码会保留。')
    s = once(s, '\t\tvar syncBox =', (HERE / 'quality_view.js').read_text() + (HERE / 'live_view.js').read_text() + '\n\t\tvar syncBox =')
    s = once(s, '\t\t\tcdBox,', '\t\t\tcdBox,\n\t\t\tqualityBox,\n\t\t\tliveBox,')
    return s
