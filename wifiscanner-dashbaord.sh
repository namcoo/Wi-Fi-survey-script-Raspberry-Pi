#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
  echo 'Run this installer as your normal Pi user, not with sudo.'
  exit 1
fi

if ! command -v iw >/dev/null 2>&1; then
  sudo apt-get update
  sudo apt-get install -y iw
fi

IW_PATH=$(command -v iw)
IFACE=$(iw dev | awk '$1=="Interface" {print $2; exit}')
if [[ -z "$IFACE" ]]; then
  echo 'No wireless interface found. Check that Wi-Fi is enabled.'
  exit 1
fi

HOME_DIR=$HOME
APP_DIR=$HOME_DIR/wifi-survey
mkdir -p "$APP_DIR/sessions"
chmod 700 "$APP_DIR" "$APP_DIR/sessions"

cat > "$APP_DIR/app.py" <<'PYEOF'
#!/usr/bin/env python3
import csv
import io
import json
import os
import re
import subprocess
import threading
import time
import uuid
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

BASE = Path.home() / 'wifi-survey'
SESS = BASE / 'sessions'
SESS.mkdir(parents=True, exist_ok=True)
IFACE = os.environ.get('WIFI_IFACE', 'wlan0')
IW_PATH = os.environ.get('IW_PATH', '/usr/sbin/iw')
INTERVAL = 10

LOCK = threading.RLock()
STATE = {
    'active': None,
    'running': False,
    'room': 'Unassigned',
    'targets': [],
    'last_scan': None,
    'last_error': None,
    'scan_count': 0,
}


def now():
    return datetime.now().astimezone().isoformat(timespec='seconds')


def safe_id(x):
    return bool(re.fullmatch(r'[a-f0-9-]{20,40}', str(x or '')))


def folder(sid):
    if not safe_id(sid):
        raise ValueError('Invalid survey ID')
    p = SESS / sid
    if not p.is_dir():
        raise FileNotFoundError('Survey not found')
    return p


def load_meta(sid):
    return json.loads((folder(sid) / 'info.json').read_text())


def save_meta(sid, m):
    (folder(sid) / 'info.json').write_text(json.dumps(m, indent=2))


def read_rows(sid):
    p = folder(sid) / 'readings.jsonl'
    if p.exists():
        out = []
        for line in p.read_text().splitlines():
            try:
                out.append(json.loads(line))
            except Exception:
                pass
        return out
    # Legacy CSV survey support from earlier dashboard version.
    legacy = folder(sid) / 'readings.csv'
    if not legacy.exists():
        return []
    out = []
    try:
        with legacy.open(newline='') as f:
            for raw in csv.DictReader(f):
                row = dict(raw)
                row['timestamp'] = row.get('timestamp') or row.get('time') or now()
                row['room'] = row.get('room') or 'Unassigned'
                row['ssid'] = row.get('ssid') or '(hidden SSID)'
                row['bssid'] = (row.get('bssid') or row.get('mac') or 'unknown').lower()
                try:
                    row['signal_dbm'] = float(row.get('signal_dbm') or row.get('signal') or row.get('rssi'))
                except Exception:
                    continue
                for k in ('frequency_mhz', 'channel'):
                    try:
                        row[k] = int(float(row[k]))
                    except Exception:
                        row[k] = None
                row['security'] = row.get('security') or 'Unknown'
                out.append(row)
    except Exception:
        return []
    return out


def list_surveys():
    out = []
    for p in SESS.iterdir():
        if p.is_dir() and (p / 'info.json').exists():
            try:
                m = json.loads((p / 'info.json').read_text())
                rows = read_rows(p.name)
                scans = len({r.get('timestamp') for r in rows if r.get('timestamp')})
                out.append({
                    'id': p.name,
                    'name': m.get('name', p.name),
                    'created': m.get('created'),
                    'count': len(rows),
                    'scans': scans,
                    'active': p.name == STATE['active'],
                })
            except Exception:
                pass
    return sorted(out, key=lambda x: x.get('created') or '', reverse=True)


def create_survey(name=None):
    sid = str(uuid.uuid4())
    p = SESS / sid
    p.mkdir()
    m = {
        'name': (name or ('Wi-Fi survey ' + datetime.now().astimezone().strftime('%Y-%m-%d %H:%M'))).strip(),
        'created': now(),
    }
    save_meta(sid, m)
    (p / 'readings.jsonl').touch()
    with LOCK:
        STATE['active'] = sid
        STATE['running'] = True
        STATE['last_error'] = None
    return sid


def parse_scan(text):
    aps = []
    cur = None
    for line in text.splitlines():
        m = re.match(r'BSS\s+([0-9a-fA-F:]{17})', line)
        if m:
            if cur:
                aps.append(cur)
            cur = {
                'bssid': m.group(1).lower(),
                'ssid': '',
                'signal_dbm': None,
                'frequency_mhz': None,
                'channel': None,
                'security': 'Open',
            }
            continue
        if cur is None:
            continue
        m = re.search(r'freq:\s*(\d+)', line)
        if m:
            f = int(m.group(1))
            cur['frequency_mhz'] = f
            cur['channel'] = (
                (f - 2407) // 5 if 2412 <= f <= 2472
                else (2484 - 2407) // 5 if f == 2484
                else (f - 5000) // 5 if f >= 5000
                else None
            )
        m = re.search(r'signal:\s*(-?[\d.]+)\s*dBm', line)
        if m:
            cur['signal_dbm'] = float(m.group(1))
        m = re.match(r'\s*SSID:\s?(.*)', line)
        if m:
            cur['ssid'] = m.group(1).strip()
        if 'RSN:' in line or 'WPA:' in line:
            cur['security'] = 'Secured'
    if cur:
        aps.append(cur)
    return aps


def run_iw_scan():
    cmd = ['sudo', '-n', IW_PATH, 'dev', IFACE, 'scan', 'passive']
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=35)
    if p.returncode:
        raise RuntimeError((p.stderr or p.stdout or 'iw scan failed').strip())
    return parse_scan(p.stdout)


def quick_scan():
    """Run an immediate passive scan without creating or modifying any survey."""
    aps = run_iw_scan()
    stamp = now()
    rows = []
    for ap in aps:
        if ap['signal_dbm'] is None:
            continue
        rows.append({
            'timestamp': stamp,
            'ssid': ap['ssid'] or '(hidden SSID)',
            'bssid': ap['bssid'],
            'signal_dbm': ap['signal_dbm'],
            'frequency_mhz': ap['frequency_mhz'],
            'channel': ap['channel'],
            'security': ap['security'],
        })
    rows.sort(key=lambda r: r['signal_dbm'], reverse=True)
    return {'timestamp': stamp, 'count': len(rows), 'aps': rows}


def scan_once():
    try:
        aps = run_iw_scan()
        with LOCK:
            sid = STATE['active']
            room = STATE['room']
            targets = [x.casefold() for x in STATE['targets']]
        if targets:
            aps = [a for a in aps if a['ssid'].casefold() in targets]
        stamp = now()
        rows = []
        for ap in aps:
            if ap['signal_dbm'] is None:
                continue
            rows.append({
                'timestamp': stamp,
                'room': room,
                'ssid': ap['ssid'] or '(hidden SSID)',
                'bssid': ap['bssid'],
                'signal_dbm': ap['signal_dbm'],
                'frequency_mhz': ap['frequency_mhz'],
                'channel': ap['channel'],
                'security': ap['security'],
            })
        if sid and rows:
            with (folder(sid) / 'readings.jsonl').open('a') as f:
                for row in rows:
                    f.write(json.dumps(row) + '\n')
        with LOCK:
            STATE['last_scan'] = stamp
            STATE['last_error'] = None
            STATE['scan_count'] += 1
        return {'timestamp': stamp, 'count': len(rows), 'aps': rows}
    except Exception as e:
        with LOCK:
            STATE['last_error'] = str(e)
        raise


def scanner():
    while True:
        with LOCK:
            running = STATE['running']
        if running:
            try:
                scan_once()
            except Exception:
                pass
        time.sleep(INTERVAL)


def compare_row_sets(aa, bb):
    keys = {(r['ssid'], r['bssid']) for r in aa + bb}
    out = []
    for ssid, bssid in sorted(keys):
        va = [r['signal_dbm'] for r in aa if r['ssid'] == ssid and r['bssid'] == bssid]
        vb = [r['signal_dbm'] for r in bb if r['ssid'] == ssid and r['bssid'] == bssid]
        a = sum(va) / len(va) if va else None
        b = sum(vb) / len(vb) if vb else None
        diff = (b - a) if (a is not None and b is not None) else None
        status = 'both' if diff is not None else ('only_a' if b is None else 'only_b')
        out.append({
            'ssid': ssid,
            'bssid': bssid,
            'a': a,
            'b': b,
            'diff': diff,
            'na': len(va),
            'nb': len(vb),
            'status': status,
        })
    return out


PAGE = r'''<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Wi-Fi Survey Dashboard</title>
<style>
:root{color-scheme:dark;--bg:#0b1220;--panel:#131e30;--panel2:#0e1828;--line:#26364d;--muted:#9aaac0;--text:#e8eef7;--blue:#68a8ff;--green:#4bd39a;--amber:#ffb86b;--red:#ff7474}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--text);font:15px system-ui,-apple-system,sans-serif}
header{padding:18px max(16px,calc((100% - 1240px)/2));border-bottom:1px solid var(--line);background:var(--panel2)}
header h1{font-size:22px;margin:0 0 4px}
header p{margin:0;color:var(--muted);font-size:13px}
.navwrap{background:var(--panel2);border-bottom:1px solid var(--line);position:sticky;top:0;z-index:10}
nav{max-width:1240px;margin:auto;padding:8px 16px;display:flex;gap:8px;overflow-x:auto}
nav button{white-space:nowrap;border-radius:999px;padding:8px 14px;font-size:13px;border:1px solid var(--line);background:#0c1727;color:var(--muted);cursor:pointer}
nav button.active{background:#245b9a;border-color:#3a78c2;color:#fff;font-weight:600}
.wrap{max-width:1240px;margin:auto;padding:16px}
.tab{display:none}.tab.active{display:block}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(270px,1fr));gap:14px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:14px;padding:16px;margin-bottom:14px}
.card h2{font-size:17px;margin:0 0 10px}
.card h3{font-size:14px;margin:0 0 8px;color:var(--muted)}
label{display:block;color:var(--muted);font-size:12px;margin:8px 0 4px}
input,select,button{font:inherit;border-radius:8px;border:1px solid var(--line);padding:9px 10px;background:#0c1727;color:var(--text);max-width:100%}
input,select{width:100%}
button{cursor:pointer;background:#1b3453;border-color:#31547b}
button.primary{background:#245b9a;border-color:#3a78c2}
button.danger{background:#512b34;border-color:#7d3e4d}
button:disabled{opacity:.5;cursor:not-allowed}
.actions{display:flex;gap:8px;flex-wrap:wrap;margin-top:10px;align-items:center}
.small{font-size:12px;color:var(--muted);margin:6px 0 0}
.status-pill{display:inline-block;padding:4px 10px;border-radius:999px;font-size:12px;font-weight:600;background:#193b34;color:var(--green);margin-left:8px}
.status-pill.off{background:#44252d;color:var(--red)}
.badge{display:inline-block;padding:2px 7px;border-radius:6px;font-size:11px;font-weight:600}
.b-strong{background:#183a2d;color:var(--green)}
.b-mid{background:#42311b;color:var(--amber)}
.b-weak{background:#44252d;color:var(--red)}
.b-only{background:#20324f;color:var(--blue)}
table{width:100%;border-collapse:collapse;font-size:13px}
td,th{text-align:left;padding:8px 7px;border-bottom:1px solid var(--line);vertical-align:top}
th{color:var(--muted);font-weight:600}
.scroll{overflow-x:auto}
canvas{width:100%;height:260px;display:block}
.canvas-tall{height:320px}
.canvas-sm{height:185px}
.split{display:grid;grid-template-columns:1fr 1fr;gap:14px}
@media(max-width:720px){.split{grid-template-columns:1fr}}
.bar{height:8px;background:#26364d;border-radius:99px;overflow:hidden;min-width:72px;margin-top:4px}
.bar i{display:block;height:100%}
.ap-checks{display:grid;grid-template-columns:repeat(auto-fill,minmax(230px,1fr));gap:6px;max-height:190px;overflow-y:auto;padding:8px;background:#0c1727;border:1px solid var(--line);border-radius:8px}
.ap-check{display:flex;align-items:center;gap:8px;font-size:12px;margin:0;color:var(--text);cursor:pointer}
.ap-check input{width:auto;margin:0}
.live-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(320px,1fr));gap:14px}
.legend{display:flex;gap:14px;flex-wrap:wrap;font-size:12px;color:var(--muted);margin-top:6px}
.dot{display:inline-block;width:10px;height:10px;border-radius:3px;margin-right:5px}
.row-inline{display:flex;gap:8px;align-items:center;flex-wrap:wrap}
.row-inline select{width:auto;flex:1;min-width:180px}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
</style>
</head>
<body>
<header>
  <h1>Wi-Fi Survey Dashboard <span id="pill" class="status-pill off">Paused</span> <button id="globalrunbtn" class="danger" style="font-size:12px;padding:4px 10px;margin-left:8px;vertical-align:middle" onclick="toggleRun()">Stop All Scans</button></h1>
  <p>Local only · passive scan (no network joining, no passwords) · background scanning every 10s</p>
</header>
<div class="navwrap">
  <nav id="tabs">
    <button class="active" data-tab="quick">1. Quick Scan</button>
    <button data-tab="live">2. Live Monitoring</button>
    <button data-tab="rooms">3. Room Survey</button>
    <button data-tab="scans">4. Individual Scans</button>
    <button data-tab="compare">5. Survey Comparison</button>
    <button data-tab="history">6. Survey History</button>
  </nav>
</div>

<main class="wrap">
  <!-- 1. QUICK SCAN -->
  <section id="tab-quick" class="tab active">
    <div class="card">
      <h2>Quick Scan</h2>
      <p class="small">Scan all visible Wi-Fi networks immediately without creating or modifying a saved survey.</p>
      <div class="split" style="margin-top:8px">
        <div>
          <label>Filter by SSID (comma-separated, blank = all visible)</label>
          <input id="quickfilter" placeholder="e.g. HomeWiFi, UpstairsMesh" oninput="renderQuick()">
        </div>
        <div class="actions" style="align-items:flex-end">
          <button class="primary" id="quickbtn" onclick="runQuickScan()">Scan Now</button>
          <span class="small" id="quickstatus">Ready.</span>
        </div>
      </div>
    </div>
    <div class="card">
      <h2>Quick Scan Signal Graph</h2>
      <canvas id="quickchart" width="1100" height="300" class="canvas-tall"></canvas>
      <div class="legend">
        <span><i class="dot" style="background:var(--green)"></i>Strong (&ge; -60 dBm)</span>
        <span><i class="dot" style="background:var(--amber)"></i>Medium (-61 to -75 dBm)</span>
        <span><i class="dot" style="background:var(--red)"></i>Weak (&lt; -75 dBm) / Dead Spot (&le; -80 dBm)</span>
      </div>
    </div>
    <div class="card">
      <h2>Detected Access Points</h2>
      <div class="scroll" id="quicktable"><p class="small">Click "Scan Now" to discover nearby networks.</p></div>
    </div>
  </section>

  <!-- 2. LIVE MONITORING -->
  <section id="tab-live" class="tab">
    <div class="card">
      <h2>Live Monitoring</h2>
      <p class="small" id="livestatus">Select one or more access points (BSSIDs) to display individual live signal-strength graphs updated from the background 10s scanner.</p>
      <div class="actions" style="margin-bottom:8px">
        <button onclick="selectAllLive(true)">Select Top 4</button>
        <button onclick="selectAllLive(false)">Clear Selection</button>
        <button class="primary" onclick="scanNow()">Trigger Scan Now</button>
      </div>
      <div id="livechecks" class="ap-checks"></div>
    </div>
    <div id="livecharts" class="live-grid"></div>
  </section>

  <!-- 3. ROOM SURVEY -->
  <section id="tab-rooms" class="tab">
    <div class="grid">
      <section class="card">
        <h2>Survey Control</h2>
        <label>Survey name (optional)</label>
        <input id="newname" placeholder="Auto-generated if left blank">
        <div class="actions">
          <button class="primary" onclick="startSurvey()">Start new survey</button>
          <button onclick="toggleRun()" id="runbtn">Resume scanning</button>
          <button onclick="scanNow()">Scan now</button>
        </div>
        <p class="small" id="scanstatus">Waiting for status…</p>
      </section>
      <section class="card">
        <h2>Room / Position Label</h2>
        <label>Current room</label>
        <input id="room" placeholder="e.g. Living Room">
        <div class="actions">
          <button class="primary" onclick="setRoom()">Save room label</button>
        </div>
        <p class="small">Background scanning keeps using the last saved room label even when your phone disconnects.</p>
      </section>
      <section class="card">
        <h2>Networks to Track (Filter)</h2>
        <label>SSIDs, comma-separated (blank = all visible)</label>
        <input id="targets" placeholder="HomeWiFi, NeighborNet">
        <div class="actions">
          <button onclick="setTargets()">Save network filter</button>
        </div>
        <p class="small">Passive only — never connects to these networks or asks for passwords.</p>
      </section>
    </div>

    <div class="card">
      <h2>Room Coverage Comparison</h2>
      <label>Network (SSID)</label>
      <select id="roomssid" onchange="drawRooms()"></select>
      <canvas id="roomchart" width="1100" height="280" style="margin-top:10px"></canvas>
      <div id="roomtable" class="scroll" style="margin-top:10px"></div>
    </div>
  </section>

  <!-- 4. INDIVIDUAL SCAN RESULTS -->
  <section id="tab-scans" class="tab">
    <div class="card">
      <h2>Individual Scan Results</h2>
      <p class="small">Select any completed scan from the current survey to view a standalone graphical snapshot of all detected APs.</p>
      <div class="row-inline" style="margin-top:10px">
        <button onclick="stepScan(-1)">&larr; Previous</button>
        <select id="scanselect" onchange="drawIndividualScan()"></select>
        <button onclick="stepScan(1)">Next &rarr;</button>
      </div>
    </div>
    <div class="card">
      <h2 id="indtitle">Scan Graph</h2>
      <canvas id="indchart" width="1100" height="320" class="canvas-tall"></canvas>
      <div class="legend">
        <span><i class="dot" style="background:var(--green)"></i>Strong (&ge; -60 dBm)</span>
        <span><i class="dot" style="background:var(--amber)"></i>Medium (-61 to -75 dBm)</span>
        <span><i class="dot" style="background:var(--red)"></i>Weak (&lt; -75 dBm) / Dead Spot (&le; -80 dBm)</span>
      </div>
    </div>
    <div class="card">
      <h2>Access Points in Selected Scan</h2>
      <div class="scroll" id="indtable"></div>
    </div>
  </section>

  <!-- 5. SURVEY COMPARISON -->
  <section id="tab-compare" class="tab">
    <div class="card">
      <h2>Compare Surveys or Individual Scans</h2>
      <div class="actions" style="margin-bottom:8px">
        <button class="primary" id="cmpmode-survey" onclick="setCmpMode('survey')">Compare Two Surveys</button>
        <button id="cmpmode-scan" onclick="setCmpMode('scan')">Compare Two Scans (Current Survey)</button>
      </div>
      <div id="cmp-survey-controls" class="split">
        <div>
          <label>Survey A (Baseline)</label>
          <select id="compareA"></select>
        </div>
        <div>
          <label>Survey B (Comparison)</label>
          <select id="compareB"></select>
        </div>
      </div>
      <div id="cmp-scan-controls" class="split" style="display:none">
        <div>
          <label>Scan A</label>
          <select id="scanCmpA"></select>
        </div>
        <div>
          <label>Scan B</label>
          <select id="scanCmpB"></select>
        </div>
      </div>
      <div class="actions">
        <button class="primary" onclick="runComparison()">Compare Results</button>
      </div>
    </div>
    <div class="card">
      <h2>Comparison Graph (BSSID Matched)</h2>
      <canvas id="cmpchart" width="1100" height="340" class="canvas-tall"></canvas>
      <div class="legend">
        <span><i class="dot" style="background:var(--blue)"></i>A (Baseline)</span>
        <span><i class="dot" style="background:var(--green)"></i>B (Comparison)</span>
      </div>
    </div>
    <div class="card">
      <h2>Detailed Comparison Table</h2>
      <div id="compareout" class="scroll"><p class="small">Choose two surveys or scans and click "Compare Results".</p></div>
    </div>
  </section>

  <!-- 6. SURVEY HISTORY -->
  <section id="tab-history" class="tab">
    <div class="card">
      <h2>Survey History</h2>
      <label>Select a survey to view, rename, or export</label>
      <select id="surveylist" onchange="loadSelected()"></select>
      <div class="split" style="margin-top:8px">
        <div>
          <label>Rename selected survey</label>
          <input id="rename" placeholder="New survey name">
        </div>
        <div class="actions" style="align-items:flex-end">
          <button onclick="renameSurvey()">Rename</button>
          <button class="primary" onclick="exportCsv()">Export CSV</button>
        </div>
      </div>
    </div>
    <div class="card">
      <h2>Saved Surveys Overview</h2>
      <div id="historytable" class="scroll"></div>
    </div>
  </section>
</main>

<script>
const $ = id => document.getElementById(id);
let state = {}, surveys = [], rows = [], quickRows = [];
let selectedBssids = new Set();
let cmpMode = 'survey';
let currentTab = 'quick';

document.querySelectorAll('#tabs button').forEach(btn => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('#tabs button').forEach(b => b.classList.remove('active'));
    document.querySelectorAll('.tab').forEach(t => t.classList.remove('active'));
    btn.classList.add('active');
    currentTab = btn.dataset.tab;
    $('tab-' + currentTab).classList.add('active');
    if (currentTab === 'quick') renderQuick();
    if (currentTab === 'live') renderLive();
    if (currentTab === 'rooms') drawRooms();
    if (currentTab === 'scans') drawIndividualScan();
  });
});

async function api(path, body) {
  const r = await fetch(path, {
    method: body ? 'POST' : 'GET',
    headers: { 'Content-Type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  const j = await r.json();
  if (!r.ok) throw new Error(j.error || 'Request failed');
  return j;
}

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, c => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
  }[c]));
}

function sigColor(dbm) {
  if (dbm >= -60) return '#4bd39a';
  if (dbm >= -75) return '#ffb86b';
  return '#ff7474';
}

function sigBadge(dbm) {
  if (dbm >= -60) return `<span class="badge b-strong">Strong</span>`;
  if (dbm >= -75) return `<span class="badge b-mid">Medium</span>`;
  if (dbm > -80) return `<span class="badge b-weak">Weak</span>`;
  return `<span class="badge b-weak">DEAD SPOT</span>`;
}

function barPct(dbm) {
  return Math.max(2, Math.min(100, ((dbm + 100) / 70) * 100));
}

function drawSignalBars(canvasId, items, emptyText = 'No data to display.') {
  const c = $(canvasId);
  if (!c) return;
  const ctx = c.getContext('2d');
  const rowH = 30;
  const topPad = 18, botPad = 24, leftPad = 240, rightPad = 78;
  const neededH = Math.max(180, topPad + botPad + items.length * rowH);
  c.height = neededH;
  const w = c.width, h = c.height;
  ctx.clearRect(0, 0, w, h);

  if (!items.length) {
    ctx.fillStyle = '#9aaac0';
    ctx.font = '14px system-ui';
    ctx.fillText(emptyText, 24, 48);
    return;
  }

  ctx.font = '11px system-ui';
  ctx.strokeStyle = '#26364d';
  ctx.lineWidth = 1;
  for (let v = -100; v <= -30; v += 10) {
    const x = leftPad + ((v + 100) / 70) * (w - leftPad - rightPad);
    ctx.beginPath();
    ctx.moveTo(x, topPad - 4);
    ctx.lineTo(x, h - botPad);
    ctx.stroke();
    ctx.fillStyle = '#7e90a8';
    ctx.fillText(v + ' dBm', x - 18, h - 6);
  }

  items.forEach((it, idx) => {
    const y = topPad + idx * rowH;
    const label = `${it.ssid} (${it.bssid.slice(-5)})`.slice(0, 30);
    ctx.fillStyle = '#e8eef7';
    ctx.font = '12px system-ui';
    ctx.fillText(label, 8, y + 17);

    const pct = Math.max(0.02, Math.min(1, (it.signal_dbm + 100) / 70));
    const bw = pct * (w - leftPad - rightPad);
    ctx.fillStyle = sigColor(it.signal_dbm);
    ctx.fillRect(leftPad, y + 4, bw, 18);

    ctx.fillStyle = '#e8eef7';
    ctx.font = 'bold 12px system-ui';
    ctx.fillText(it.signal_dbm.toFixed(1) + ' dBm', leftPad + bw + 8, y + 17);
  });
}

/* ---------- 1. QUICK SCAN ---------- */
async function runQuickScan() {
  $('quickbtn').disabled = true;
  $('quickstatus').textContent = 'Scanning nearby Wi-Fi networks…';
  try {
    const d = await api('/api/quickscan', {});
    quickRows = d.aps || [];
    $('quickstatus').textContent = `Scanned ${quickRows.length} AP(s) at ${new Date(d.timestamp).toLocaleTimeString()} (not saved).`;
    renderQuick();
  } catch (e) {
    $('quickstatus').textContent = 'Scan error: ' + e.message;
  } finally {
    $('quickbtn').disabled = false;
  }
}

function renderQuick() {
  const f = $('quickfilter').value.split(',').map(s => s.trim().toLowerCase()).filter(Boolean);
  const filtered = f.length
    ? quickRows.filter(r => f.includes((r.ssid || '').toLowerCase()))
    : quickRows;
  drawSignalBars('quickchart', filtered, 'Click "Scan Now" to discover nearby networks.');
  $('quicktable').innerHTML = filtered.length ? `
    <table>
      <tr><th>SSID</th><th>BSSID</th><th>Signal</th><th>Quality</th><th>Ch / Freq</th><th>Security</th></tr>
      ${filtered.map(r => `
        <tr>
          <td><b>${esc(r.ssid)}</b></td>
          <td class="mono">${esc(r.bssid)}</td>
          <td><b>${r.signal_dbm.toFixed(1)} dBm</b><div class="bar"><i style="width:${barPct(r.signal_dbm)}%;background:${sigColor(r.signal_dbm)}"></i></div></td>
          <td>${sigBadge(r.signal_dbm)}</td>
          <td>Ch ${r.channel ?? '?'} <span class="small">(${r.frequency_mhz ?? '?'} MHz)</span></td>
          <td>${esc(r.security)}</td>
        </tr>`).join('')}
    </table>` : `<p class="small">No access points match the current filter.</p>`;
}

/* ---------- 2. LIVE MONITORING ---------- */
function getUniqueAps() {
  const m = new Map();
  for (const r of rows) {
    m.set(r.bssid, { bssid: r.bssid, ssid: r.ssid, signal_dbm: r.signal_dbm, channel: r.channel, room: r.room });
  }
  return [...m.values()].sort((a, b) => b.signal_dbm - a.signal_dbm);
}

function selectAllLive(topFour) {
  selectedBssids.clear();
  if (topFour) getUniqueAps().slice(0, 4).forEach(a => selectedBssids.add(a.bssid));
  renderLiveChecks();
  renderLive();
}

function renderLiveChecks() {
  const aps = getUniqueAps();
  if (!selectedBssids.size && aps.length) {
    aps.slice(0, 2).forEach(a => selectedBssids.add(a.bssid));
  }
  $('livechecks').innerHTML = aps.length ? aps.map(a => `
    <label class="ap-check">
      <input type="checkbox" ${selectedBssids.has(a.bssid) ? 'checked' : ''} onchange="toggleLiveAp('${esc(a.bssid)}', this.checked)">
      <span><b>${esc(a.ssid)}</b> <span class="mono">${esc(a.bssid.slice(-8))}</span> (${a.signal_dbm.toFixed(0)} dBm)</span>
    </label>`).join('') : `<span class="small">No survey readings yet. Start a survey in Room Survey.</span>`;
}

function toggleLiveAp(bssid, checked) {
  if (checked) selectedBssids.add(bssid); else selectedBssids.delete(bssid);
  renderLive();
}

function drawMiniLine(canvasId, points) {
  const c = $(canvasId);
  if (!c) return;
  const dpr = window.devicePixelRatio || 1;
  const rect = c.getBoundingClientRect();
  const w = Math.max(300, Math.round(rect.width || c.clientWidth || 520));
  const h = Math.max(160, Math.round(rect.height || c.clientHeight || 185));
  c.width = Math.round(w * dpr);
  c.height = Math.round(h * dpr);
  const ctx = c.getContext('2d');
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, w, h);

  const ymin = -100, ymax = -25;
  const deadY = h - 24 - ((-80 - ymin) / (ymax - ymin)) * (h - 40);
  ctx.fillStyle = 'rgba(255, 116, 116, 0.14)';
  ctx.fillRect(42, deadY, w - 54, (h - 24) - deadY);
  ctx.save();
  ctx.strokeStyle = '#ff7474';
  ctx.setLineDash([5, 4]);
  ctx.beginPath();
  ctx.moveTo(42, deadY);
  ctx.lineTo(w - 12, deadY);
  ctx.stroke();
  ctx.restore();
  ctx.fillStyle = '#ff7474';
  ctx.font = 'bold 10px system-ui';
  ctx.fillText('DEAD SPOT (-80 dBm)', 46, deadY - 4);

  ctx.strokeStyle = '#26364d';
  ctx.fillStyle = '#9aaac0';
  ctx.font = '11px system-ui';
  for (let v = -100; v <= -25; v += 25) {
    const y = h - 24 - ((v - ymin) / (ymax - ymin)) * (h - 40);
    ctx.beginPath();
    ctx.moveTo(42, y);
    ctx.lineTo(w - 12, y);
    ctx.stroke();
    ctx.fillText(v + '', 6, y + 4);
  }
  if (!points.length) return;
  const minT = points[0].t;
  const maxT = points.length > 1 ? Math.max(...points.map(p => p.t)) : minT + 1;
  ctx.strokeStyle = '#68a8ff';
  ctx.lineWidth = 2.2;
  ctx.beginPath();
  points.forEach((p, i) => {
    const x = 42 + ((p.t - minT) / (maxT - minT || 1)) * (w - 56);
    const y = h - 24 - ((p.v - ymin) / (ymax - ymin)) * (h - 40);
    if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
  });
  ctx.stroke();
  points.forEach(p => {
    const x = 42 + ((p.t - minT) / (maxT - minT || 1)) * (w - 56);
    const y = h - 24 - ((p.v - ymin) / (ymax - ymin)) * (h - 40);
    ctx.fillStyle = sigColor(p.v);
    ctx.beginPath();
    ctx.arc(x, y, 3.5, 0, Math.PI * 2);
    ctx.fill();
  });
  ctx.fillStyle = '#9aaac0';
  ctx.fillText(new Date(minT).toLocaleTimeString(), 42, h - 6);
  ctx.fillText(new Date(maxT).toLocaleTimeString(), w - 90, h - 6);
}

function renderLive() {
  const chosen = [...selectedBssids];
  const container = $('livecharts');
  if (!chosen.length) {
    container.innerHTML = `<div class="card"><p class="small">Select one or more access points above to monitor them live.</p></div>`;
    return;
  }
  const metaMap = new Map(getUniqueAps().map(a => [a.bssid, a]));
  container.innerHTML = chosen.map((b, i) => {
    const info = metaMap.get(b) || { ssid: b, bssid: b, signal_dbm: -100, channel: '?' };
    const pts = rows.filter(r => r.bssid === b).slice(-60);
    const last = pts.length ? pts[pts.length - 1] : null;
    const minV = pts.length ? Math.min(...pts.map(r => r.signal_dbm)) : 0;
    const maxV = pts.length ? Math.max(...pts.map(r => r.signal_dbm)) : 0;
    return `
      <div class="card">
        <div style="display:flex;justify-content:space-between;align-items:center">
          <div>
            <b>${esc(info.ssid)}</b>
            <div class="mono small">${esc(b)} · Ch ${info.channel ?? '?'}</div>
          </div>
          <div style="text-align:right">
            <b>${last ? last.signal_dbm.toFixed(1) + ' dBm' : '—'}</b>
            <div>${last ? sigBadge(last.signal_dbm) : ''}</div>
          </div>
        </div>
        <canvas id="livec-${i}" width="520" height="185" class="canvas-sm" style="margin-top:8px"></canvas>
        <div class="small">Samples: ${pts.length} · Min: ${minV ? minV.toFixed(1) : '—'} dBm · Max: ${maxV ? maxV.toFixed(1) : '—'} dBm · Room: ${esc(last?.room ?? '—')}</div>
      </div>`;
  }).join('');

  chosen.forEach((b, i) => {
    const pts = rows.filter(r => r.bssid === b).slice(-60).map(r => ({ t: Date.parse(r.timestamp), v: r.signal_dbm }));
    drawMiniLine('livec-' + i, pts);
  });
}

/* ---------- 3. ROOM SURVEY ---------- */
function drawRooms() {
  const ssid = $('roomssid').value;
  const groups = {};
  rows.filter(r => r.ssid === ssid).forEach(r => (groups[r.room] ??= []).push(r.signal_dbm));
  const arr = Object.entries(groups).map(([room, vals]) => ({
    ssid: room,
    bssid: vals.length + ' samples',
    room,
    signal_dbm: vals.reduce((a, b) => a + b, 0) / vals.length,
    count: vals.length,
  })).sort((a, b) => b.signal_dbm - a.signal_dbm);

  drawSignalBars('roomchart', arr, 'No room data yet for this network.');
  $('roomtable').innerHTML = arr.length ? `
    <table>
      <tr><th>Room</th><th>Average Signal</th><th>Quality</th><th>Samples</th></tr>
      ${arr.map(a => `
        <tr>
          <td><b>${esc(a.room)}</b></td>
          <td>${a.signal_dbm.toFixed(1)} dBm</td>
          <td>${sigBadge(a.signal_dbm)}</td>
          <td>${a.count}</td>
        </tr>`).join('')}
    </table>` : `<p class="small">No room data yet.</p>`;
}

/* ---------- 4. INDIVIDUAL SCANS ---------- */
function getTimestamps() {
  return [...new Set(rows.map(r => r.timestamp).filter(Boolean))].sort().reverse();
}

function fillScanDropdowns() {
  const ts = getTimestamps();
  const opts = ts.map(t => {
    const count = rows.filter(r => r.timestamp === t).length;
    return `<option value="${esc(t)}">${new Date(t).toLocaleString()} (${count} APs)</option>`;
  }).join('');
  ['scanselect', 'scanCmpA', 'scanCmpB'].forEach(id => {
    const el = $(id);
    if (!el) return;
    const prev = el.value;
    el.innerHTML = opts;
    if (ts.includes(prev)) el.value = prev;
  });
  if (ts.length >= 2 && !$('scanCmpB').dataset.init) {
    $('scanCmpA').value = ts[1];
    $('scanCmpB').value = ts[0];
    $('scanCmpB').dataset.init = '1';
  }
}

function stepScan(delta) {
  const el = $('scanselect');
  const idx = el.selectedIndex - delta;
  if (idx >= 0 && idx < el.options.length) {
    el.selectedIndex = idx;
    drawIndividualScan();
  }
}

function drawIndividualScan() {
  const ts = $('scanselect').value;
  const items = rows.filter(r => r.timestamp === ts).sort((a, b) => b.signal_dbm - a.signal_dbm);
  $('indtitle').textContent = ts ? `Scan Snapshot · ${new Date(ts).toLocaleString()} (${items.length} APs)` : 'Scan Graph';
  drawSignalBars('indchart', items, 'No completed scans in this survey yet.');
  $('indtable').innerHTML = items.length ? `
    <table>
      <tr><th>SSID</th><th>BSSID</th><th>Signal</th><th>Quality</th><th>Room</th><th>Ch</th><th>Security</th></tr>
      ${items.map(r => `
        <tr>
          <td><b>${esc(r.ssid)}</b></td>
          <td class="mono">${esc(r.bssid)}</td>
          <td><b>${r.signal_dbm.toFixed(1)} dBm</b></td>
          <td>${sigBadge(r.signal_dbm)}</td>
          <td>${esc(r.room)}</td>
          <td>${r.channel ?? '?'}</td>
          <td>${esc(r.security)}</td>
        </tr>`).join('')}
    </table>` : `<p class="small">No scan selected.</p>`;
}

/* ---------- 5. COMPARISON ---------- */
function setCmpMode(mode) {
  cmpMode = mode;
  $('cmpmode-survey').classList.toggle('primary', mode === 'survey');
  $('cmpmode-scan').classList.toggle('primary', mode === 'scan');
  $('cmp-survey-controls').style.display = mode === 'survey' ? '' : 'none';
  $('cmp-scan-controls').style.display = mode === 'scan' ? '' : 'none';
}

function drawComparisonChart(items) {
  const c = $('cmpchart');
  const ctx = c.getContext('2d');
  const rowH = 38;
  const topPad = 18, botPad = 24, leftPad = 240, rightPad = 78;
  c.height = Math.max(200, topPad + botPad + items.length * rowH);
  const w = c.width, h = c.height;
  ctx.clearRect(0, 0, w, h);
  if (!items.length) {
    ctx.fillStyle = '#9aaac0';
    ctx.font = '14px system-ui';
    ctx.fillText('No matching or visible access points to compare.', 24, 48);
    return;
  }
  ctx.strokeStyle = '#26364d';
  ctx.font = '11px system-ui';
  for (let v = -100; v <= -30; v += 10) {
    const x = leftPad + ((v + 100) / 70) * (w - leftPad - rightPad);
    ctx.beginPath(); ctx.moveTo(x, topPad - 4); ctx.lineTo(x, h - botPad); ctx.stroke();
    ctx.fillStyle = '#7e90a8';
    ctx.fillText(v + ' dBm', x - 18, h - 6);
  }
  items.forEach((r, idx) => {
    const y = topPad + idx * rowH;
    ctx.fillStyle = '#e8eef7';
    ctx.font = '12px system-ui';
    ctx.fillText(`${r.ssid} (${r.bssid.slice(-5)})`.slice(0, 30), 8, y + 20);
    if (r.a !== null) {
      const bw = Math.max(0.02, Math.min(1, (r.a + 100) / 70)) * (w - leftPad - rightPad);
      ctx.fillStyle = '#68a8ff';
      ctx.fillRect(leftPad, y + 4, bw, 11);
    }
    if (r.b !== null) {
      const bw = Math.max(0.02, Math.min(1, (r.b + 100) / 70)) * (w - leftPad - rightPad);
      ctx.fillStyle = '#4bd39a';
      ctx.fillRect(leftPad, y + 17, bw, 11);
    }
    ctx.fillStyle = '#e8eef7';
    ctx.font = '11px system-ui';
    const dtxt = r.diff === null ? (r.b === null ? 'Only A' : 'Only B') : ((r.diff > 0 ? '+' : '') + r.diff.toFixed(1) + ' dB');
    ctx.fillText(dtxt, w - rightPad + 8, y + 19);
  });
}

async function runComparison() {
  try {
    let data;
    if (cmpMode === 'survey') {
      data = await api('/api/compare', { a: $('compareA').value, b: $('compareB').value });
    } else {
      const sid = $('surveylist').value || state.active;
      data = await api('/api/compare_scans', { id: sid, ta: $('scanCmpA').value, tb: $('scanCmpB').value });
    }
    const items = data.rows || [];
    drawComparisonChart(items);
    $('compareout').innerHTML = items.length ? `
      <table>
        <tr><th>SSID / BSSID</th><th>A Avg</th><th>B Avg</th><th>Diff (B &minus; A)</th><th>Status</th><th>Samples A/B</th></tr>
        ${items.map(r => {
          let st = '<span class="badge b-only">Only ' + (r.status === 'only_a' ? 'A' : 'B') + '</span>';
          if (r.diff !== null) {
            st = r.diff > 0.5 ? '<span class="badge b-strong">Stronger in B</span>'
               : r.diff < -0.5 ? '<span class="badge b-weak">Weaker in B</span>'
               : '<span class="badge b-mid">Similar</span>';
          }
          return `<tr>
            <td><b>${esc(r.ssid)}</b><div class="mono small">${esc(r.bssid)}</div></td>
            <td>${r.a === null ? '—' : r.a.toFixed(1) + ' dBm'}</td>
            <td>${r.b === null ? '—' : r.b.toFixed(1) + ' dBm'}</td>
            <td><b>${r.diff === null ? '—' : (r.diff > 0 ? '+' : '') + r.diff.toFixed(1) + ' dB'}</b></td>
            <td>${st}</td>
            <td>${r.na} / ${r.nb}</td>
          </tr>`;
        }).join('')}
      </table>` : `<p class="small">No access points found in the selected comparison.</p>`;
  } catch (e) {
    alert(e.message);
  }
}

/* ---------- 6. HISTORY & STATE ---------- */
function fillSurveys() {
  const opts = surveys.map(s => `<option value="${s.id}">${esc(s.name)} (${s.scans} scans · ${s.count} readings)</option>`).join('');
  ['surveylist', 'compareA', 'compareB'].forEach(id => {
    const el = $(id);
    const old = el.value;
    el.innerHTML = opts;
    if ([...el.options].some(o => o.value === old)) el.value = old;
  });
  if (state.active && !$('surveylist').value) $('surveylist').value = state.active;
  $('historytable').innerHTML = surveys.length ? `
    <table>
      <tr><th>Name</th><th>Created</th><th>Scans</th><th>Readings</th><th>Status</th></tr>
      ${surveys.map(s => `
        <tr>
          <td><b>${esc(s.name)}</b></td>
          <td class="small">${s.created ? new Date(s.created).toLocaleString() : '—'}</td>
          <td>${s.scans}</td>
          <td>${s.count}</td>
          <td>${s.active ? '<span class="badge b-strong">Active</span>' : '<span class="small">Saved</span>'}</td>
        </tr>`).join('')}
    </table>` : `<p class="small">No saved surveys yet.</p>`;
}

function fillRoomSsids() {
  const ss = [...new Set(rows.map(r => r.ssid))].sort();
  const prev = $('roomssid').value;
  $('roomssid').innerHTML = ss.map(s => `<option>${esc(s)}</option>`).join('');
  if (ss.includes(prev)) $('roomssid').value = prev;
}

async function refresh() {
  try {
    const d = await api('/api/state');
    state = d.state;
    surveys = d.surveys;
    const selected = $('surveylist').value || state.active;
    rows = (selected && selected !== state.active)
      ? (await api('/api/readings?id=' + encodeURIComponent(selected))).rows
      : (d.rows || []);

    const pill = $('pill');
    pill.textContent = state.running ? 'Scanning (10s)' : 'Paused';
    pill.classList.toggle('off', !state.running);
    $('runbtn').textContent = state.running ? 'Pause scanning' : 'Resume scanning';
    const gb = $('globalrunbtn');
    if (gb) {
      gb.textContent = state.running ? 'Stop All Scans' : 'Resume Scanning';
      gb.className = state.running ? 'danger' : 'primary';
    }
    $('scanstatus').textContent = (state.running ? 'Scanning every 10s' : 'Paused') +
      ' · Last scan: ' + (state.last_scan ? new Date(state.last_scan).toLocaleTimeString() : 'not yet') +
      (state.last_error ? ' · Error: ' + state.last_error : '');
    if (document.activeElement !== $('room')) $('room').value = state.room || '';
    if (document.activeElement !== $('targets')) $('targets').value = (state.targets || []).join(', ');

    fillSurveys();
    fillRoomSsids();
    fillScanDropdowns();
    renderLiveChecks();
    if (currentTab === 'live') renderLive();
    if (currentTab === 'rooms') drawRooms();
    if (currentTab === 'scans') drawIndividualScan();
  } catch (e) {
    $('scanstatus').textContent = 'Dashboard connection error: ' + e.message;
  }
}

async function startSurvey() {
  try {
    await api('/api/start', { name: $('newname').value });
    $('newname').value = '';
    await refresh();
  } catch (e) { alert(e.message); }
}
async function toggleRun() {
  try {
    await api('/api/run', { running: !state.running });
    await refresh();
  } catch (e) { alert(e.message); }
}
async function scanNow() {
  try {
    await api('/api/scan', {});
    await refresh();
  } catch (e) { alert(e.message); }
}
async function setRoom() {
  try {
    await api('/api/room', { room: $('room').value });
    await refresh();
    alert('Room label saved.');
  } catch (e) { alert(e.message); }
}
async function setTargets() {
  try {
    await api('/api/targets', { targets: $('targets').value });
    await refresh();
    alert('Network filter saved.');
  } catch (e) { alert(e.message); }
}
async function loadSelected() {
  const id = $('surveylist').value;
  if (!id) return;
  try {
    const d = await api('/api/readings?id=' + encodeURIComponent(id));
    rows = d.rows;
    fillRoomSsids();
    fillScanDropdowns();
    renderLiveChecks();
    if (currentTab === 'live') renderLive();
    if (currentTab === 'rooms') drawRooms();
    if (currentTab === 'scans') drawIndividualScan();
  } catch (e) {}
}
async function renameSurvey() {
  try {
    await api('/api/rename', { id: $('surveylist').value, name: $('rename').value });
    $('rename').value = '';
    await refresh();
  } catch (e) { alert(e.message); }
}
function exportCsv() {
  const id = $('surveylist').value;
  if (id) location.href = '/api/export?id=' + encodeURIComponent(id);
}

refresh();
setInterval(refresh, 4000);
</script>
</body>
</html>
'''


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, obj, ctype='application/json; charset=utf-8'):
        b = obj.encode() if isinstance(obj, str) else json.dumps(obj).encode()
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(b)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(b)

    def body(self):
        n = int(self.headers.get('Content-Length', '0'))
        return json.loads(self.rfile.read(n) or b'{}')

    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        try:
            if u.path == '/':
                return self.send(200, PAGE, 'text/html; charset=utf-8')
            if u.path == '/api/state':
                with LOCK:
                    st = dict(STATE)
                    sid = STATE['active']
                return self.send(200, {
                    'state': st,
                    'surveys': list_surveys(),
                    'rows': read_rows(sid)[-5000:] if sid else [],
                })
            if u.path == '/api/readings':
                return self.send(200, {'rows': read_rows(q.get('id', [''])[0])[-10000:]})
            if u.path == '/api/export':
                sid = q.get('id', [''])[0]
                rows = read_rows(sid)
                out = io.StringIO()
                w = csv.DictWriter(out, fieldnames=[
                    'timestamp', 'room', 'ssid', 'bssid', 'signal_dbm', 'frequency_mhz', 'channel', 'security'
                ])
                w.writeheader()
                w.writerows(rows)
                b = out.getvalue().encode()
                self.send_response(200)
                self.send_header('Content-Type', 'text/csv')
                self.send_header('Content-Disposition', f'attachment; filename="wifi-survey-{sid[:8]}.csv"')
                self.send_header('Content-Length', str(len(b)))
                self.end_headers()
                self.wfile.write(b)
                return
            return self.send(404, {'error': 'Not found'})
        except Exception as e:
            return self.send(400, {'error': str(e)})

    def do_POST(self):
        try:
            d = self.body()
            path = self.path
            if path == '/api/quickscan':
                return self.send(200, quick_scan())
            if path == '/api/start':
                return self.send(200, {'id': create_survey(d.get('name'))})
            if path == '/api/run':
                with LOCK:
                    STATE['running'] = bool(d.get('running'))
                    return self.send(200, {'running': STATE['running']})
            if path == '/api/room':
                room = str(d.get('room', '')).strip()[:80] or 'Unassigned'
                with LOCK:
                    STATE['room'] = room
                return self.send(200, {'room': room})
            if path == '/api/targets':
                raw = d.get('targets', '')
                vals = [x.strip() for x in (raw if isinstance(raw, str) else ','.join(raw)).split(',') if x.strip()]
                with LOCK:
                    STATE['targets'] = vals[:40]
                    return self.send(200, {'targets': STATE['targets']})
            if path == '/api/scan':
                return self.send(200, scan_once())
            if path == '/api/rename':
                sid = d.get('id')
                m = load_meta(sid)
                m['name'] = str(d.get('name', '')).strip()[:100] or m['name']
                save_meta(sid, m)
                return self.send(200, {'ok': True})
            if path == '/api/compare':
                return self.send(200, {'rows': compare_row_sets(read_rows(d.get('a')), read_rows(d.get('b')))})
            if path == '/api/compare_scans':
                all_rows = read_rows(d.get('id'))
                ta, tb = d.get('ta'), d.get('tb')
                aa = [r for r in all_rows if r.get('timestamp') == ta]
                bb = [r for r in all_rows if r.get('timestamp') == tb]
                return self.send(200, {'rows': compare_row_sets(aa, bb)})
            return self.send(404, {'error': 'Not found'})
        except Exception as e:
            return self.send(400, {'error': str(e)})


threading.Thread(target=scanner, daemon=True).start()
server = ThreadingHTTPServer(('0.0.0.0', 8765), Handler)
server.serve_forever()
PYEOF

chmod 755 "$APP_DIR/app.py"

# Permit only the exact passive scan command on the detected Wi-Fi interface.
SUDOERS="/etc/sudoers.d/wifi-survey"
printf '%s ALL=(root) NOPASSWD: %s dev %s scan passive\n' "$USER" "$IW_PATH" "$IFACE" | sudo tee "$SUDOERS" >/dev/null
sudo chmod 440 "$SUDOERS"
sudo visudo -cf "$SUDOERS" >/dev/null

sudo tee /etc/systemd/system/wifi-survey.service >/dev/null <<UNIT
[Unit]
Description=Raspberry Pi Wi-Fi Survey Dashboard
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USER
WorkingDirectory=$APP_DIR
Environment=WIFI_IFACE=$IFACE
Environment=IW_PATH=$IW_PATH
ExecStart=/usr/bin/python3 $APP_DIR/app.py
Restart=always
RestartSec=3
NoNewPrivileges=false
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=$APP_DIR

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable --now wifi-survey.service
sudo systemctl restart wifi-survey.service
IP_ADDR=$(hostname -I | awk '{print $1}')
echo
echo 'Wi-Fi Survey installed.'
echo "Wi-Fi interface: $IFACE"
echo "Dashboard: http://$IP_ADDR:8765/"
echo 'The Pi scans in the background every 10 seconds while a survey is running.'
echo 'Passive scan mode does not join other networks or require their passwords.'
echo 'Service status: sudo systemctl status wifi-survey'