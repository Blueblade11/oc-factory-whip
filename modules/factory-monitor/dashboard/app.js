(function () {
  'use strict';

  var state = { data: null, theme: 'light' };
  try {
    var saved = localStorage.getItem('fm-theme');
    if (saved === 'dark' || saved === 'light') { state.theme = saved; }
  } catch (e) {}

  function applyTheme() {
    document.body.className = state.theme;
    var btn = document.getElementById('themeBtn');
    if (btn) { btn.textContent = (state.theme === 'dark') ? 'Light' : 'Dark'; }
  }

  function esc(s) {
    if (s === null || s === undefined) { return ''; }
    return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  }

  function setLoading(on) {
    var el = document.getElementById('loading');
    if (el) { el.style.display = on ? 'block' : 'none'; }
  }

  function setError(msg) {
    var el = document.getElementById('error');
    if (!el) { return; }
    if (msg) { el.hidden = false; el.textContent = msg; }
    else { el.hidden = true; el.textContent = ''; }
  }

  function renderPipeline(data) {
    var wrap = document.getElementById('pipeline');
    if (!wrap) { return; }
    wrap.innerHTML = '';
    var stages = (data && data.pipeline) ? data.pipeline : [];
    for (var i = 0; i < stages.length; i++) {
      var st = stages[i];
      var badge = document.createElement('span');
      badge.className = 'stage-badge stage-' + esc(st.status || 'ok');
      badge.style.borderColor = st.color || '#999';
      badge.style.backgroundColor = (st.color || '#999') + '22';
      badge.innerHTML = '<span class="dot" style="background:' + esc(st.color || '#999') + '"></span>' +
        esc(st.label || st.id) + ' <small>[' + esc(st.status || 'ok') + ']</small>';
      wrap.appendChild(badge);
      if (i < stages.length - 1) {
        var arrow = document.createElement('span');
        arrow.className = 'arrow';
        arrow.textContent = '->';
        wrap.appendChild(arrow);
      }
    }
    var legend = document.getElementById('legend');
    if (legend) {
      legend.innerHTML = '';
      var items = [
        { color: '#4f8cff', label: 'issue' },
        { color: '#f59e0b', label: 'gate' },
        { color: '#10b981', label: 'model' },
        { color: '#22c55e', label: 'verify' },
        { color: '#ef4444', label: 'merge' }
      ];
      for (var j = 0; j < items.length; j++) {
        var li = document.createElement('span');
        li.className = 'legend-item';
        li.innerHTML = '<span class="dot" style="background:' + items[j].color + '"></span>' + esc(items[j].label);
        legend.appendChild(li);
      }
      legend.innerHTML += ' <span class="legend-item"><span class="dot" style="background:#94a3b8"></span>ok/warn/error badges</span>';
    }
  }

  function renderDrift(data) {
    var wrap = document.getElementById('drift');
    if (!wrap) { return; }
    wrap.innerHTML = '';
    var items = (data && data.drift) ? data.drift : [];
    if (!items.length) {
      wrap.innerHTML = '<div class="drift-empty">No drift detected.</div>';
      return;
    }
    for (var i = 0; i < items.length; i++) {
      var d = items[i];
      var row = document.createElement('div');
      row.className = 'drift-row severity-' + esc(d.severity || 'info');
      row.innerHTML =
        '<strong>' + esc(d.id) + '</strong> <em>' + esc(d.area) + '</em><br>' +
        'doc: ' + esc(d.doc) + ' | config: ' + esc(d.config) + ' | live: ' + esc(d.live) + ' | disk: ' + esc(d.disk);
      wrap.appendChild(row);
    }
  }

  function renderDesktop(data) {
    var el = document.getElementById('desktop');
    if (el) { el.textContent = JSON.stringify(data.desktop || {}, null, 2); }
  }

  function renderLaptop(data) {
    var el = document.getElementById('laptop');
    if (el) { el.textContent = JSON.stringify(data.laptop || {}, null, 2); }
  }

  function renderTasks(data) {
    var el = document.getElementById('tasks');
    if (!el) { return; }
    var d = data.desktop || {};
    var html = 'Total: ' + esc(d.boardCount) + '<br>';
    var bs = d.boardByStatus || {};
    for (var k in bs) {
      if (bs.hasOwnProperty(k)) {
        html += esc(k) + ': ' + esc(bs[k]) + '<br>';
      }
    }
    html += 'Journal lines: ' + esc(d.journalLines) + '<br>';
    html += 'Engine: ' + esc(d.engineVersion) + ' (live ' + esc(d.liveEngineVersion) + ')<br>';
    html += 'Worktrees: ' + esc((d.worktrees || []).join(', '));
    el.innerHTML = html;
  }

  function renderAll(data) {
    state.data = data;
    renderPipeline(data);
    renderDrift(data);
    renderDesktop(data);
    renderLaptop(data);
    renderTasks(data);
    var sl = document.getElementById('statusLine');
    if (sl) { sl.textContent = 'Last load: ' + esc(data.generatedAt); }
  }

  function load() {
    setLoading(true);
    setError(null);
    fetch('api/architecture', { cache: 'no-store' })
      .then(function (r) {
        if (!r.ok) { throw new Error('HTTP ' + r.status); }
        return r.json();
      })
      .then(function (data) {
        renderAll(data);
      })
      .catch(function (err) {
        setError('Load failed: ' + (err && err.message ? err.message : err));
      })
      .then(function () {
        setLoading(false);
      });
  }

  document.addEventListener('DOMContentLoaded', function () {
    applyTheme();
    var rb = document.getElementById('refreshBtn');
    if (rb) { rb.addEventListener('click', load); }
    var tb = document.getElementById('themeBtn');
    if (tb) {
      tb.addEventListener('click', function () {
        state.theme = (state.theme === 'dark') ? 'light' : 'dark';
        try { localStorage.setItem('fm-theme', state.theme); } catch (e) {}
        applyTheme();
      });
    }
    load();
  });
})();
