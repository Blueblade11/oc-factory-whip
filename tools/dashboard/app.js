/*
 * Architecture dashboard — vanilla JavaScript, no frameworks, no network
 * dependencies beyond the local launcher's own /api endpoints. All static
 * content comes from ARCH_DATA in architecture-data.js.
 */
(function () {
  'use strict';

  var D = (typeof ARCH_DATA !== 'undefined') ? ARCH_DATA : {};

  /* ---- tiny DOM helpers --------------------------------------------------- */
  function node(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) { e.className = cls; }
    if (text !== undefined && text !== null) { e.textContent = String(text); }
    return e;
  }

  function clear(el) {
    while (el.firstChild) { el.removeChild(el.firstChild); }
  }

  function showDetail(container, title, kv, facts) {
    clear(container);
    var h = node('h3', null, title);
    var close = node('button', 'close', '\u00d7');
    close.title = 'Close';
    close.onclick = function () { container.className = 'detail hidden'; };
    container.appendChild(close);
    container.appendChild(h);
    if (kv && kv.length) {
      var grid = node('div', 'kv');
      for (var i = 0; i < kv.length; i++) {
        grid.appendChild(node('div', 'k', kv[i][0]));
        grid.appendChild(node('div', 'v', kv[i][1]));
      }
      container.appendChild(grid);
    }
    if (facts && facts.length) {
      var ul = node('ul');
      for (var j = 0; j < facts.length; j++) {
        ul.appendChild(node('li', null, facts[j]));
      }
      container.appendChild(ul);
    }
    container.className = 'detail';
  }

  function getJSON(url, cb) {
    var done = false;
    function finish(obj) {
      if (!done) { done = true; cb(obj); }
    }
    try {
      var xhr = new XMLHttpRequest();
      xhr.open('GET', url, true);
      xhr.onreadystatechange = function () {
        if (xhr.readyState !== 4) { return; }
        if (xhr.status >= 200 && xhr.status < 300) {
          try { finish(JSON.parse(xhr.responseText)); }
          catch (e) { finish({ error: 'invalid JSON: ' + e.message }); }
        } else {
          finish({ error: 'HTTP ' + xhr.status });
        }
      };
      xhr.onerror = function () { finish({ error: 'network error (launcher not running?)' }); };
      xhr.send();
    } catch (e) {
      finish({ error: String(e.message || e) });
    }
  }

  function arr(v) { return Object.prototype.toString.call(v) === '[object Array]' ? v : []; }

  /* ---- tabs -------------------------------------------------------------- */
  var TABS = [
    { id: 'overview', label: 'Overview' },
    { id: 'agents', label: 'Agents & Orchestration' },
    { id: 'workflows', label: 'Workflows' },
    { id: 'lifecycle', label: 'Task Lifecycle' },
    { id: 'board', label: 'Task Board (LIVE)' },
    { id: 'model', label: 'Model Routing' },
    { id: 'boundaries', label: 'Repo Boundaries' },
    { id: 'gaps', label: 'Known Gaps' }
  ];

  function selectTab(id) {
    var i;
    var buttons = document.querySelectorAll('#tabs button');
    for (i = 0; i < buttons.length; i++) {
      buttons[i].className = (buttons[i].getAttribute('data-tab') === id) ? 'active' : '';
    }
    var views = document.querySelectorAll('section.view');
    for (i = 0; i < views.length; i++) {
      views[i].className = (views[i].id === 'view-' + id) ? 'view active' : 'view';
    }
  }

  var ICON_PATHS = {
    overview: 'M4 4h7v7H4zM13 4h7v7h-7zM4 13h7v7H4zM13 13h7v7h-7z',
    agents: 'M12 7a3 3 0 1 1 0 6 3 3 0 0 1 0-6zM5 20c0-3 3-5 7-5s7 2 7 5',
    workflows: 'M5 12a2 2 0 1 1 0 .01M12 12a2 2 0 1 1 0 .01M19 12a2 2 0 1 1 0 .01M7 12h3M14 12h3',
    lifecycle: 'M4 6h16v12H4zM8 10h8M14 10l2 2-2 2',
    board: 'M5 19V11M12 19V7M19 19V13M3 19h18',
    model: 'M13 2L6 13h5l-1 9 7-11h-5l1-9z',
    boundaries: 'M4 8l8-4 8 4-8 4-8-4zM4 13l8 4 8-4M4 18l8 4 8-4',
    gaps: 'M12 3L2 20h20L12 3zM12 10v5M12 17h.01'
  };
  function buildTabs() {
    var nav = document.getElementById('tabs');
    for (var i = 0; i < TABS.length; i++) {
      (function (tab) {
        var b = node('button', '', '');
        var ic = svgEl('svg', { width:'18', height:'18', viewBox:'0 0 24 24', fill:'none', stroke:'currentColor', 'stroke-width':'1.6' });
        ic.appendChild(svgEl('path', { d: ICON_PATHS[tab.id] || 'M4 4h16v16H4z' }));
        b.appendChild(ic);
        b.appendChild(document.createTextNode(tab.label));
        b.setAttribute('data-tab', tab.id);
        b.onclick = function () { selectTab(tab.id); };
        nav.appendChild(b);
      })(TABS[i]);
    }
  }

  /* ---- overview ---------------------------------------------------------- */
  function svgEl(tag, attrs) {
    var el = document.createElementNS('http://www.w3.org/2000/svg', tag);
    if (attrs) { for (var k in attrs) { if (Object.prototype.hasOwnProperty.call(attrs,k)) el.setAttribute(k, attrs[k]); } }
    return el;
  }
  function buildOverview() {
    var map = document.getElementById('component-map');
    if (map) {
      var svg = svgEl('svg', { viewBox:'0 0 900 340', width:'100%', height:'auto' });
      var defs = svgEl('defs'); var marker = svgEl('marker', { id:'arrow', viewBox:'0 0 10 10', refX:'9', refY:'5', markerWidth:'6', markerHeight:'6', orient:'auto' });
      marker.appendChild(svgEl('path', { d:'M0,0 L10,5 L0,10 z', fill:'var(--accent)' }));
      defs.appendChild(marker); svg.appendChild(defs);
      var positions = { 'opencode-config':[40,40], 'global-instructions':[40,160], 'agent-defs':[260,100], 'harness-engine':[480,100], 'worktree-plugin':[700,40], 'basalt-ada':[260,260], 'llama-swap':[480,260], 'github':[700,160] };
      var edges = [['global-instructions','agent-defs'],['opencode-config','agent-defs'],['agent-defs','harness-engine'],['harness-engine','worktree-plugin'],['agent-defs','basalt-ada'],['basalt-ada','llama-swap'],['harness-engine','github']];
      for (var e=0; e<edges.length; e++) {
        var a = positions[edges[e][0]], b = positions[edges[e][1]];
        if (!a||!b) continue;
        svg.appendChild(svgEl('line', { x1:a[0]+90, y1:a[1]+25, x2:b[0], y2:b[1]+25, stroke:'var(--muted)', 'stroke-width':'1.5', 'marker-end':'url(#arrow)' }));
      }
      var comps = arr(D.components);
      for (var i=0;i<comps.length;i++){
        (function(c){
          var p = positions[c.id]; if(!p) return;
          var g = svgEl('g', { class:'node' });
          var r = svgEl('rect', { x:p[0], y:p[1], width:180, height:50, rx:8, fill:'var(--panel)', stroke:'var(--border)', 'stroke-width':'1.5' });
          var t = svgEl('text', { x:p[0]+90, y:p[1]+30, 'text-anchor':'middle', 'font-size':'12' });
          t.textContent = c.name;
          g.appendChild(r); g.appendChild(t);
          g.addEventListener('click', function(){ r.setAttribute('stroke','var(--accent)'); r.setAttribute('stroke-width','3'); var detailEl = document.getElementById('component-detail'); showDetail(detailEl, c.name, [['Path', c.path], ['Role', c.role]], c.facts); });
          svg.appendChild(g);
        })(comps[i]);
      }
      map.appendChild(svg);
    }
    var grid = document.getElementById('component-grid');
    var detail = document.getElementById('component-detail');
    var comps2 = arr(D.components);
    for (var i = 0; i < comps2.length; i++) {
      (function (c) {
        var card = node('div', 'card');
        card.appendChild(node('h3', null, c.name));
        card.appendChild(node('div', 'path', c.path));
        card.appendChild(node('div', 'role', c.role));
        if (c.id === 'github') { card.appendChild(node('span', 'badge gap', 'GAP')); }
        card.onclick = function () {
          var others = document.querySelectorAll('#component-grid .card');
          for (var k = 0; k < others.length; k++) { others[k].className = 'card'; }
          card.className = 'card selected';
          showDetail(detail, c.name,
            [['Path', c.path], ['Role', c.role]], c.facts);
        };
        grid.appendChild(card);
      })(comps2[i]);
    }
  }
  
  /* ---- agents ------------------------------------------------------------ */
  var fallbackAgents = arr(D.agents);

  function buildAgents() {
    var grid = document.getElementById('agent-grid');
    var detail = document.getElementById('agent-detail');
    var cfg = document.getElementById('agents-config');
    cfg.textContent = 'Subagent depth: ' + (D.dispatch ? D.dispatch.depth : 1) +
      ' — subagents cannot spawn children at this depth. Isolation: implementer / general / build ' +
      'are isolated via a worktree + branch; orchestrator / plan / explore / verifier / documenter are not.';

    function draw(agents) {
      clear(grid);
      for (var i = 0; i < agents.length; i++) {
        (function (a) {
          var card = node('div', 'card');
          card.appendChild(node('h3', null, a.name));
          card.appendChild(node('div', 'meta', a.model));
          card.appendChild(node('div', 'role', a.role));
          if (a.primary) { card.appendChild(node('span', 'badge primary', 'primary')); }
          if (a.isolated) { card.appendChild(node('span', 'badge isolated', 'isolated worktree')); }
          else { card.appendChild(node('span', 'badge', 'live tree')); }
          card.onclick = function () {
            showDetail(detail, a.name,
              [['Mode', a.mode], ['Model', a.model],
               ['Isolation', a.isolated ? 'isolated worktree + branch' : 'not isolated'],
               ['Steps', a.steps], ['Role', a.role]], [a.note]);
          };
          grid.appendChild(card);
        })(agents[i]);
      }
    }

    draw(fallbackAgents);

    getJSON('api/agents', function (data) {
      var live = arr(data);
      var banner = document.getElementById('agents-source');
      if (data && data.error) {
        banner.className = 'banner info';
        banner.textContent = 'Live roster unavailable (' + data.error + ') — showing embedded fallback roster.';
        draw(fallbackAgents);
        return;
      }
      if (live.length === 0) {
        banner.className = 'banner info';
        banner.textContent = 'No agent definitions in modules/factory-agents/agents/ or agents/ — showing embedded fallback roster.';
        draw(fallbackAgents);
        return;
      }
      banner.className = 'banner info';
      banner.textContent = 'Merged ' + live.length + ' live agent record(s) with the embedded fallback roster.';
      var merged = [];
      var byId = {};
      for (var i = 0; i < fallbackAgents.length; i++) {
        var copy = {};
        for (var key in fallbackAgents[i]) {
          if (fallbackAgents[i].hasOwnProperty(key)) { copy[key] = fallbackAgents[i][key]; }
        }
        merged.push(copy);
        byId[copy.id] = copy;
      }
      for (var j = 0; j < live.length; j++) {
        var l = live[j];
        var id = String(l.name || l.file || '').replace(/\.md$/, '');
        if (byId[id]) {
          if (l.description) { byId[id].note = String(l.description); }
          if (l.model) { byId[id].model = String(l.model); }
          if (l.mode) { byId[id].mode = String(l.mode); }
        } else {
          merged.push({
            name: id || 'agent',
            mode: l.mode || 'unknown',
            model: l.model || 'unknown',
            isolated: false,
            primary: false,
            steps: '—',
            role: l.description || 'Live agent definition.',
            note: 'Discovered at repo root from ' + (l.file || id) + '.'
          });
        }
      }
      draw(merged);
    });

    var chain = document.getElementById('dispatch-chain');
    var chainItems = arr(D.dispatch && D.dispatch.chain);
    for (var c = 0; c < chainItems.length; c++) {
      (function (step) {
        if (c > 0) { chain.appendChild(node('span', 'arrow', '\u2192')); }
        var el = node('div', 'step');
        el.appendChild(node('div', 'num', step.label));
        el.appendChild(node('div', 'label', step.title));
        el.onclick = function () {
          showDetail(document.getElementById('agent-detail'), step.title, [], [step.detail]);
        };
        chain.appendChild(el);
      })(chainItems[c]);
    }

    var rulesBody = document.getElementById('dispatch-rules');
    var rules = arr(D.dispatch && D.dispatch.rules);
    for (var r = 0; r < rules.length; r++) {
      var tr = node('tr');
      tr.appendChild(node('td', null, rules[r]));
      rulesBody.appendChild(tr);
    }
  }

  /* ---- step chains (workflows) ------------------------------------------- */
  function buildSteps(containerId, detailId, steps) {
    var container = document.getElementById(containerId);
    var detail = document.getElementById(detailId);
    container.className = 'flow-steps';
    for (var i = 0; i < steps.length; i++) {
      (function (step, idx) {
        if (idx > 0) { container.appendChild(node('span', 'flow-connector', '\u2192')); }
        var el = node('div', 'flow-step');
        el.appendChild(node('span', 'num', step.label));
        el.appendChild(node('span', 'label', step.title));
        el.onclick = function () {
          var all = container.querySelectorAll('.flow-step');
          for (var k = 0; k < all.length; k++) { all[k].className = 'flow-step'; }
          el.className = 'flow-step selected';
          showDetail(detail, step.label + ' — ' + step.title, [], [step.detail]);
        };
        container.appendChild(el);
      })(steps[i], i);
    }
  }

  function buildWorkflows() {
    buildSteps('dev-steps', 'dev-detail', arr(D.developmentWorkflow));
    buildSteps('git-steps', 'git-detail', arr(D.gitWorkflow));
  }

  /* ---- lifecycle --------------------------------------------------------- */
  function buildLifecycle() {
    var diag = document.getElementById('lifecycle-diagram');
    var flow = document.getElementById('lifecycle-flow');
    var detail = document.getElementById('lifecycle-detail');
    var states = arr(D.lifecycle);
    if (diag) {
      var svg = svgEl('svg', { viewBox:'0 0 1200 260', width:'100%', height:'auto' });
      var main = [], side = [];
      for (var i = 0; i < states.length; i++) { if (states[i].side) side.push(states[i]); else main.push(states[i]); }
      var x = 20, y = 30, w = 150, h = 44, gap = 30;
      for (var m = 0; m < main.length; m++) {
        var g = svgEl('g', { 'class':'node' });
        var r = svgEl('rect', { x:x, y:y, width:w, height:h, rx:8, fill:'var(--panel)', stroke:'var(--border)', 'stroke-width':'1.5' });
        var t = svgEl('text', { x:x+w/2, y:y+h/2+4, 'text-anchor':'middle', 'font-size':'11' });
        t.textContent = main[m].name;
        g.appendChild(r); g.appendChild(t);
        (function (s, r) {
          g.addEventListener('click', function () {
            r.setAttribute('stroke','var(--accent)'); r.setAttribute('stroke-width','3');
            showDetail(detail, s.name, [['Entry', s.entry]], [s.rules]);
          });
        })(main[m], r);
        svg.appendChild(g);
        if (m < main.length-1) {
          var line = svgEl('line', { x1:x+w, y1:y+h/2, x2:x+w+gap, y2:y+h/2, stroke:'var(--muted)', 'stroke-width':'1.5' });
          svg.appendChild(line);
          var transArr = ['deps satisfied','claim (conflict-checked)','start','impl-done','stages 1-6','complete'];
          var tl = svgEl('text', { x:x+w+gap/2, y:y+h/2-6, 'text-anchor':'middle', 'font-size':'9', fill:'var(--muted)' });
          tl.textContent = transArr[m] || '';
          svg.appendChild(tl);
        }
        x += w + gap;
      }
      for (var s2 = 0; s2 < side.length; s2++) {
        var sx = 20 + s2*200, sy = 180;
        var g2 = svgEl('g', { 'class':'node' });
        var r2 = svgEl('rect', { x:sx, y:sy, width:w, height:h, rx:8, fill:'var(--panel-2)', stroke:'var(--bad)', 'stroke-width':'1.5', 'stroke-dasharray':'6 4' });
        var t2 = svgEl('text', { x:sx+w/2, y:sy+h/2+4, 'text-anchor':'middle', 'font-size':'11' });
        t2.textContent = side[s2].name;
        g2.appendChild(r2); g2.appendChild(t2);
        (function (s, r) { g2.addEventListener('click', function(){ r.setAttribute('stroke','var(--accent)'); r.setAttribute('stroke-width','3'); showDetail(detail, s.name, [['Entry', s.entry]], [s.rules]); }); })(side[s2], r2);
        svg.appendChild(g2);
      }
      if (main.length >= 4) {
        var ip = 3, av = 4;
        var ipx = 20 + ip*(150+30) + 75, ipy = 30+44;
        var bx = 20 + 0*200 + 75, by = 180;
        svg.appendChild(svgEl('line', { x1:ipx, y1:ipy, x2:bx, y2:by, stroke:'var(--bad)', 'stroke-width':'1.2', 'stroke-dasharray':'5 4' }));
        var fx = 20 + 1*200 + 75, fy = 180;
        var avx = 20 + av*(150+30) + 75, avy = 30+44;
        svg.appendChild(svgEl('line', { x1:avx, y1:avy, x2:fx, y2:fy, stroke:'var(--bad)', 'stroke-width':'1.2', 'stroke-dasharray':'5 4' }));
        svg.appendChild(svgEl('line', { x1:fx, y1:180+44, x2:20+75, y2:30+22, stroke:'var(--info)', 'stroke-width':'1.2', 'stroke-dasharray':'5 4' }));
      }
      diag.appendChild(svg);
    }
    var trans = ['deps satisfied', 'claim (conflict-checked)', 'start',
                 'impl-done', 'stages 1\u20136', 'complete'];
    var main = [];
    var side = [];
    for (var i = 0; i < states.length; i++) {
      if (states[i].side) { side.push(states[i]); } else { main.push(states[i]); }
    }

    function addState(s) {
      var el = node('div', 'lc-state' + (s.side ? ' side' : ''), s.name);
      el.onclick = function () {
        var all = flow.querySelectorAll('.lc-state');
        for (var k = 0; k < all.length; k++) { all[k].className = 'lc-state' + (all[k].getAttribute('data-side') === '1' ? ' side' : ''); }
        el.className = 'lc-state selected' + (s.side ? ' side' : '');
        showDetail(detail, s.name, [['Entry', s.entry]], [s.rules]);
      };
      if (s.side) { el.setAttribute('data-side', '1'); }
      flow.appendChild(el);
    }

    for (var m = 0; m < main.length; m++) {
      addState(main[m]);
      if (m < main.length - 1) {
        flow.appendChild(node('span', 'lc-trans', '\u2192 ' + (trans[m] || '')));
      }
    }
    flow.appendChild(node('span', 'lc-trans', '\u2014 side states \u2014'));
    for (var s = 0; s < side.length; s++) { addState(side[s]); }
    flow.appendChild(node('span', 'lc-trans',
      'Failed \u2192 reopen (attempts < maxAttempts) \u2192 Ready; at limit \u2192 Blocked + escalation'));

    var stageBody = document.getElementById('stage-table');
    var stages = arr(D.verificationStages);
    for (var v = 0; v < stages.length; v++) {
      var tr = node('tr');
      tr.appendChild(node('td', 'code', String(stages[v].n)));
      tr.appendChild(node('td', null, stages[v].name));
      stageBody.appendChild(tr);
    }
  }

  /* ---- model routing / boundaries / gaps --------------------------------- */
  function buildModel() {
    var grid = document.getElementById('model-grid');
    var points = arr(D.modelRouting && D.modelRouting.points);
    for (var i = 0; i < points.length; i++) {
      (function (p) {
        var card = node('div', 'card');
        card.appendChild(node('h3', null, p.title));
        card.appendChild(node('div', 'role', p.detail));
        grid.appendChild(card);
      })(points[i]);
    }
  }

  function buildBoundaries() {
    var body = document.getElementById('boundary-body');
    var rows = arr(D.repoBoundaries);
    for (var i = 0; i < rows.length; i++) {
      var tr = node('tr');
      tr.appendChild(node('td', 'code', rows[i].cat));
      tr.appendChild(node('td', null, rows[i].name));
      tr.appendChild(node('td', null, rows[i].content));
      tr.appendChild(node('td', null, rows[i].handling));
      body.appendChild(tr);
    }
    getJSON('api/repo', function (data) {
      if (data && data.error) { return; }
      var sha = document.getElementById('head-sha');
      if (data.head) { sha.textContent = 'head: ' + data.head; }
      var panel = document.getElementById('repo-panel');
      var lines = ['Repo root: ' + data.root];
      function names(list) {
        var out = [];
        for (var i = 0; i < list.length; i++) {
          out.push(list[i].name + (list[i].isDirectory ? '/' : ''));
        }
        return out.join(', ') || '(none)';
      }
      lines.push('Top level: ' + names(arr(data.entries)));
      lines.push('agents/ (legacy top-level): ' + names(arr(data.agents)));
      lines.push('tools/: ' + names(arr(data.tools)));
      showDetail(panel, 'Live repo snapshot', [['HEAD', data.head || 'unavailable']], lines);
    });
  }

  function buildGaps() {
    var grid = document.getElementById('gap-grid');
    var detail = document.getElementById('gap-detail');
    var gaps = arr(D.knownGaps);
    for (var i = 0; i < gaps.length; i++) {
      (function (g) {
        var card = node('div', 'card');
        card.appendChild(node('h3', null, g.title));
        card.appendChild(node('div', 'role', g.detail));
        card.appendChild(node('span', 'badge gap', g.source));
        card.onclick = function () {
          showDetail(detail, g.title, [['Source', g.source]], [g.detail]);
        };
        grid.appendChild(card);
      })(gaps[i]);
    }
  }

  /* ---- live task board --------------------------------------------------- */
  var boardData = null;
  var expanded = {};

  function setOptions(select, values, current) {
    clear(select);
    var all = node('option', null, select.getAttribute('data-all'));
    all.setAttribute('value', '');
    select.appendChild(all);
    for (var i = 0; i < values.length; i++) {
      var o = node('option', null, values[i]);
      o.setAttribute('value', values[i]);
      select.appendChild(o);
    }
    select.value = current || '';
  }

  function renderBoard() {
    var banner = document.getElementById('board-banner');
    var countsEl = document.getElementById('board-counts');
    var body = document.getElementById('board-body');
    var updated = document.getElementById('board-updated');
    clear(banner);
    clear(countsEl);
    clear(body);
    var chart = document.getElementById('board-chart');
    if (chart) { clear(chart); }

    if (!boardData) {
      banner.appendChild(node('div', 'banner info', 'Loading board…'));
      return;
    }
    if (boardData.error) {
      banner.appendChild(node('div', 'banner error', 'board unavailable: ' + boardData.error));
    }

    var tasks = arr(boardData.tasks);
    var counts = boardData.counts || {};
    var keys = [];
    for (var k in counts) {
      if (counts.hasOwnProperty(k)) { keys.push(k); }
    }
    keys.sort();
    if (chart) {
      if (boardData.error || keys.length === 0) {
        chart.appendChild(node('div', 'muted', 'board unavailable — no chart data'));
      } else {
        var max = 1;
        for (var mx = 0; mx < keys.length; mx++) { if (counts[keys[mx]] > max) max = counts[keys[mx]]; }
        var svg = svgEl('svg', { viewBox:'0 0 840 220', width:'100%', height:'180' });
        var colorMap = { 'Completed':'var(--good)', 'Blocked':'var(--bad)', 'Ready':'var(--info)', 'InProgress':'var(--warn)', 'AwaitingVerification':'var(--purple)', 'Failed':'var(--bad)' };
        for (var ci2 = 0; ci2 < keys.length; ci2++) {
          var st = keys[ci2];
          var cnt = counts[st];
          var barH = 24 + 160 * cnt / max;
          var x = 30 + ci2 * 110;
          var barW = 60;
          var baseY = 185;
          var fill = colorMap[st] || 'var(--muted)';
          svg.appendChild(svgEl('rect', { x:x, y:baseY-barH, width:barW, height:barH, fill:fill, rx:4 }));
          var vt = svgEl('text', { x:x+barW/2, y:baseY-barH-6, 'text-anchor':'middle', 'font-size':'12', fill:'var(--text)' });
          vt.textContent = cnt;
          svg.appendChild(vt);
          var lab = st.length > 12 ? st.slice(0,12) + '…' : st;
          var lt = svgEl('text', { x:x+barW/2, y:baseY+14, 'text-anchor':'middle', 'font-size':'10', fill:'var(--muted)' });
          lt.textContent = lab;
          svg.appendChild(lt);
        }
        chart.appendChild(svg);
      }
    }
    for (var ci = 0; ci < keys.length; ci++) {
      var box = node('div', 'count');
      box.appendChild(node('div', 'n', counts[keys[ci]]));
      box.appendChild(node('div', 's', keys[ci]));
      countsEl.appendChild(box);
    }
    updated.textContent = boardData.updatedAt ? ('updated: ' + boardData.updatedAt) : '';

    var statusSel = document.getElementById('board-status');
    var prioSel = document.getElementById('board-priority');
    var agentSel = document.getElementById('board-agent');
    var statuses = keys.slice();
    var prios = [];
    var agents = [];
    for (var t = 0; t < tasks.length; t++) {
      if (prios.indexOf(String(tasks[t].priority)) < 0) { prios.push(String(tasks[t].priority)); }
      if (agents.indexOf(String(tasks[t].agent || '')) < 0) { agents.push(String(tasks[t].agent || '')); }
    }
    prios.sort(function (a, b) { return parseInt(a, 10) - parseInt(b, 10); });
    agents.sort();
    setOptions(statusSel, statuses, statusSel.value);
    setOptions(prioSel, prios, prioSel.value);
    setOptions(agentSel, agents, agentSel.value);

    var q = document.getElementById('board-search').value.toLowerCase();
    var fs = statusSel.value;
    var fp = prioSel.value;
    var fa = agentSel.value;
    var shown = 0;
    for (var i = 0; i < tasks.length; i++) {
      var task = tasks[i];
      var title = String(task.title || '');
      var id = String(task.id || '');
      if (q && title.toLowerCase().indexOf(q) < 0 && id.toLowerCase().indexOf(q) < 0) { continue; }
      if (fs && String(task.status) !== fs) { continue; }
      if (fp && String(task.priority) !== fp) { continue; }
      if (fa && String(task.agent || '') !== fa) { continue; }
      shown++;

      var row = node('tr', 'task-row');
      row.appendChild(node('td', 'code', id));
      row.appendChild(node('td', null, title));
      var st = String(task.status || '');
      var pill = node('span', 'status-pill status-' + st.toLowerCase().replace(/[^a-z0-9]+/g, '-'), st);
      var std = node('td');
      std.appendChild(pill);
      row.appendChild(std);
      row.appendChild(node('td', null, task.priority));
      row.appendChild(node('td', 'code', task.agent || '—'));
      row.appendChild(node('td', null, task.attempts));
      body.appendChild(row);

      var detailRow = node('tr', 'detail-row');
      detailRow.style.display = 'none';
      var cell = node('td');
      cell.colSpan = 6;
      var deps = arr(task.deps);
      cell.appendChild(node('div', null, 'Dependencies: ' + (deps.length ? '' : 'none')));
      if (deps.length) {
        var wrap = node('div');
        for (var d = 0; d < deps.length; d++) { wrap.appendChild(node('span', 'tag', deps[d])); }
        cell.appendChild(wrap);
      }
      if (task.accept) { cell.appendChild(node('div', null, 'Acceptance: ' + task.accept)); }
      else { cell.appendChild(node('div', 'muted', 'Acceptance text not included in the compact board payload.')); }
      var ver = arr(task.verification);
      if (ver.length) {
        for (var v = 0; v < ver.length; v++) {
          var rec = ver[v];
          var pass = String(rec.result || '').toLowerCase().indexOf('pass') >= 0;
          cell.appendChild(node('div', pass ? 'stage-pass' : 'stage-fail',
            'Stage ' + rec.stage + ': ' + rec.result + (rec.note ? ' — ' + rec.note : '')));
        }
      } else {
        cell.appendChild(node('div', 'muted', 'Verification stage results not included in the compact board payload.'));
      }
      detailRow.appendChild(cell);
      body.appendChild(detailRow);

      (function (dr, key) {
        row.onclick = function () {
          dr.style.display = (dr.style.display === 'none') ? '' : 'none';
          expanded[key] = (dr.style.display !== 'none');
        };
        if (expanded[key]) { dr.style.display = ''; }
      })(detailRow, id);
    }
    if (!shown) { body.appendChild(node('tr', null)).appendChild(node('td', 'empty', 'No tasks match the current filters.')); }
  }

  function refreshBoard() {
    getJSON('api/tasks', function (data) {
      boardData = data;
      renderBoard();
    });
  }

  function buildBoard() {
    document.getElementById('board-search').oninput = renderBoard;
    document.getElementById('board-status').onchange = renderBoard;
    document.getElementById('board-priority').onchange = renderBoard;
    document.getElementById('board-agent').onchange = renderBoard;
    document.getElementById('board-refresh').onclick = refreshBoard;
    document.getElementById('board-status').setAttribute('data-all', 'All statuses');
    document.getElementById('board-priority').setAttribute('data-all', 'All priorities');
    document.getElementById('board-agent').setAttribute('data-all', 'All agents');
    refreshBoard();
  }

  /* ---- boot -------------------------------------------------------------- */
  function applyThemeLabel() {
    var t = document.documentElement.getAttribute('data-theme') || 'light';
    var b = document.getElementById('theme-toggle');
    if (b) b.textContent = (t === 'dark' ? 'Dark' : 'Light');
  }
  function init() {
    document.title = D.title || document.title;
    var tb = document.getElementById('theme-toggle');
    if (tb) {
      applyThemeLabel();
      tb.addEventListener('click', function () {
        var cur = document.documentElement.getAttribute('data-theme') || 'light';
        var next = (cur === 'dark' ? 'light' : 'dark');
        document.documentElement.setAttribute('data-theme', next);
        try { localStorage.setItem('dashboard-theme', next); } catch (e) {}
        applyThemeLabel();
      });
    }
    buildTabs();
    selectTab('overview');
    buildOverview();
    buildAgents();
    buildWorkflows();
    buildLifecycle();
    buildBoard();
    buildModel();
    buildBoundaries();
    buildGaps();
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    init();
  }
})();
