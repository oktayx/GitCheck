param(
    [int]$Port = 8080
)

$baseUrl = "http://localhost:$Port"
$prefix = "$baseUrl/"

function Send-JsonResponse {
    param($Context, $Object, [int]$StatusCode = 200)
    $json = ConvertTo-Json -InputObject $Object -Depth 5 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $Context.Response.StatusCode = $StatusCode
    $Context.Response.ContentType = "application/json; charset=utf-8"
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.OutputStream.Close()
}

function Send-HtmlResponse {
    param($Context, [string]$Html)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Html)
    $Context.Response.StatusCode = 200
    $Context.Response.ContentType = "text/html; charset=utf-8"
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.OutputStream.Close()
}

function Send-Error {
    param($Context, [string]$Message, [int]$StatusCode = 400)
    Send-JsonResponse $Context @{ error = $Message } $StatusCode
}

function Get-QueryParameter {
    param($Context, [string]$Name)
    $query = $Context.Request.Url.Query
    if ($query -match "([?&]$Name=([^&]*))") {
        return [System.Uri]::UnescapeDataString($Matches[2])
    }
    return $null
}

function Invoke-GitCommand {
    param([string]$RepoPath, [string]$Arguments, [int]$TimeoutMs = 120000)
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "git"
        $psi.Arguments = "-C `"$RepoPath`" $Arguments"
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            $proc.Kill()
            $proc.WaitForExit()
            return @{ exitCode = -124; stdout = $outTask.Result; stderr = $errTask.Result; timedOut = $true }
        }
        return @{ exitCode = $proc.ExitCode; stdout = $outTask.Result; stderr = $errTask.Result; timedOut = $false }
    }
    catch {
        return @{ exitCode = -1; stdout = ""; stderr = $_.Exception.Message; timedOut = $false }
    }
}

function Get-RepoGitDir {
    param([string]$RepoPath)
    try {
        $gitPath = Join-Path $RepoPath ".git"
        if (-not (Test-Path -LiteralPath $gitPath)) { return $null }
        $gitItem = Get-Item -LiteralPath $gitPath -Force
        if ($gitItem.PSIsContainer) { return $gitItem.FullName }
        $firstLine = Get-Content -LiteralPath $gitPath -TotalCount 1
        if ($firstLine -notmatch "gitdir:\s*(.+)") { return $null }
        $gitDir = $Matches[1].Trim()
        if (-not [System.IO.Path]::IsPathRooted($gitDir)) { $gitDir = Join-Path $RepoPath $gitDir }
        return $gitDir
    }
    catch { return $null }
}

function Get-RepoCommonDir {
    param([string]$GitDir)
    $commonFile = Join-Path $GitDir "commondir"
    if (Test-Path -LiteralPath $commonFile) {
        $common = (Get-Content -LiteralPath $commonFile -TotalCount 1).Trim()
        if (-not [System.IO.Path]::IsPathRooted($common)) { $common = Join-Path $GitDir $common }
        return $common
    }
    return $GitDir
}

function Read-RemotesFromGitConfig {
    param([string]$ConfigPath)
    try {
        $remotes = @{}
        $current = $null
        foreach ($line in [System.IO.File]::ReadAllLines($ConfigPath)) {
            if ($line -match '^\s*\[remote\s+"([^"]+)"\]') { $current = $Matches[1]; continue }
            if ($line -match '^\s*\[') { $current = $null; continue }
            if ($current -and -not $remotes.ContainsKey($current) -and $line -match '^\s*url\s*=\s*(.+?)\s*$') {
                $remotes[$current] = $Matches[1]
            }
        }
        return $remotes
    }
    catch { return $null }
}

function Get-RepoRemotes {
    param([string]$RepoPath, [string]$GitDir)
    $configPath = Join-Path (Get-RepoCommonDir $GitDir) "config"
    if (Test-Path -LiteralPath $configPath) {
        $remotes = Read-RemotesFromGitConfig $configPath
        if ($null -ne $remotes) { return $remotes }
    }
    $remoteResult = Invoke-GitCommand $RepoPath "remote -v"
    if ($remoteResult.exitCode -eq 0 -and $remoteResult.stdout) {
        $remotes = @{}
        foreach ($line in $remoteResult.stdout -split "`n") {
            if ($line -match "^(\S+)\s+(\S+)\s+\(fetch\)") {
                $remotes[$Matches[1]] = $Matches[2]
            }
        }
        return $remotes
    }
    return @{}
}

function Get-RepoBranch {
    param([string]$RepoPath, [string]$GitDir)
    $headPath = Join-Path $GitDir "HEAD"
    if (-not (Test-Path -LiteralPath $headPath)) {
        $headPath = Join-Path (Get-RepoCommonDir $GitDir) "HEAD"
    }
    if (Test-Path -LiteralPath $headPath) {
        try {
            $head = [System.IO.File]::ReadAllText($headPath).Trim()
            if ($head -match "^ref:\s*refs/heads/(.+)$") { return $Matches[1].Trim() }
            if ($head -match "^[0-9a-f]{7,40}$") { return "(detached)" }
        }
        catch { }
    }
    $branchResult = Invoke-GitCommand $RepoPath "rev-parse --abbrev-ref HEAD"
    if ($branchResult.exitCode -eq 0) { return $branchResult.stdout.Trim() }
    return ""
}

function Get-RepoDirtyStatus {
    param([string]$RepoPath, [int]$TimeoutMs = 10000)
    $statusResult = Invoke-GitCommand $RepoPath "--no-optional-locks status --porcelain" $TimeoutMs
    if ($statusResult.timedOut) {
        Write-Host ("[dirty] {0}: git status timed out after {1}s" -f (Split-Path $RepoPath -Leaf), [int]($TimeoutMs / 1000)) -ForegroundColor Yellow
        return @{ isDirty = $false; statusKnown = $false }
    }
    if ($statusResult.exitCode -ne 0) {
        Write-Host ("[dirty] {0}: git status failed (exit {1}): {2}" -f (Split-Path $RepoPath -Leaf), $statusResult.exitCode, $statusResult.stderr.Trim()) -ForegroundColor Yellow
        return @{ isDirty = $false; statusKnown = $false }
    }
    if ($statusResult.stdout -and $statusResult.stdout.Trim()) {
        return @{ isDirty = $true; statusKnown = $true }
    }
    return @{ isDirty = $false; statusKnown = $true }
}

function Get-RepoReadmeFile {
    param([string]$RepoPath)
    try {
        foreach ($file in [System.IO.Directory]::EnumerateFiles($RepoPath)) {
            if ([System.IO.Path]::GetFileName($file) -ieq "readme.md") { return $file }
        }
        return $null
    }
    catch {
        return $null
    }
}

function Invoke-Timed {
    param([string]$Key, [hashtable]$Timers, [scriptblock]$Block)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $result = & $Block
    $sw.Stop()
    $Timers[$Key] += $sw.Elapsed.TotalMilliseconds
    return $result
}

$script:dirtyCache = @{}
$script:dirtyCacheTtlSec = 300

function Get-CachedDirtyStatus {
    param([string]$RepoPath)
    $hit = $script:dirtyCache[$RepoPath]
    if ($null -eq $hit) { return $null }
    if (((Get-Date) - $hit.at).TotalSeconds -gt $script:dirtyCacheTtlSec) {
        $script:dirtyCache.Remove($RepoPath)
        return $null
    }
    return @{ isDirty = $hit.isDirty; statusKnown = $true }
}

function Set-CachedDirtyStatus {
    param([string]$RepoPath, [bool]$IsDirty)
    $script:dirtyCache[$RepoPath] = @{ isDirty = $IsDirty; at = Get-Date }
}

$script:htmlContent = @'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>Git Check Dashboard</title>
<style>
*{margin:0;padding:0;box-sizing:border-box}
body{font-family:Segoe UI,Tahoma,Geneva,Verdana,sans-serif;background:#0d1117;color:#c9d1d9;min-height:100vh}
.header{background:#161b22;border-bottom:1px solid #30363d;padding:16px 24px;display:flex;align-items:center;gap:16px;flex-wrap:wrap}
.header h1{font-size:20px;color:#58a6ff;white-space:nowrap}
.input-group{display:flex;gap:8px;flex:1;min-width:300px}
.input-group input{flex:1;padding:8px 12px;border:1px solid #30363d;border-radius:6px;background:#0d1117;color:#c9d1d9;font-size:14px;outline:none}
.input-group input:focus{border-color:#58a6ff}
.btn{padding:8px 16px;border:1px solid #30363d;border-radius:6px;cursor:pointer;font-size:13px;font-weight:500;transition:all .15s ease}
.btn-primary{background:#238636;border-color:#238636;color:#fff}
.btn-primary:hover{background:#2ea043}
.btn-primary:disabled{opacity:.5;cursor:not-allowed}
.btn-secondary{background:#21262d;border-color:#30363d;color:#c9d1d9}
.btn-secondary:hover{background:#30363d}
.btn-sm{padding:4px 10px;font-size:12px}
.filter-bar{padding:10px 24px;background:#161b22;border-bottom:1px solid #30363d;display:none;align-items:center;gap:8px;flex-wrap:wrap}
.filter-bar.visible{display:flex}
.filter-bar .filter-group{display:flex;align-items:center;gap:6px}
.filter-bar .filter-label{font-size:12px;color:#8b949e;text-transform:uppercase;letter-spacing:.3px;font-weight:600;white-space:nowrap}
.filter-btn{padding:4px 10px;border:1px solid #30363d;border-radius:12px;background:#0d1117;color:#8b949e;font-size:12px;cursor:pointer;transition:all .15s ease;white-space:nowrap}
.filter-btn:hover{border-color:#58a6ff;color:#c9d1d9}
.filter-btn.active{background:#1f6feb33;border-color:#58a6ff;color:#58a6ff}
.filter-count{margin-left:auto;font-size:12px;color:#8b949e}
.container{padding:24px;max-width:1400px;margin:0 auto}
.empty-state{text-align:center;padding:80px 20px;color:#8b949e}
.empty-state .icon{font-size:48px;margin-bottom:16px}
.empty-state p{font-size:16px;margin-bottom:8px}
table{width:100%;border-collapse:collapse;background:#161b22;border:1px solid #30363d;border-radius:8px;overflow:hidden}
thead{background:#1c2128}
th{text-align:left;padding:12px 16px;font-size:12px;font-weight:600;color:#8b949e;text-transform:uppercase;letter-spacing:.5px;border-bottom:1px solid #30363d}
th.sortable{cursor:pointer;user-select:none;white-space:nowrap}
th.sortable:hover{color:#c9d1d9}
.sort-indicator{color:#58a6ff;margin-left:4px;font-size:11px}
td{padding:10px 16px;border-bottom:1px solid #21262d;font-size:14px;vertical-align:middle;color:#c9d1d9}
tr:last-child td{border-bottom:none}
tr:hover{background:#1c2128}
.badge{display:inline-block;padding:2px 8px;border-radius:12px;font-size:12px;font-weight:500}
.badge-clean{background:#0d2818;color:#3fb950;border:1px solid #238636}
.badge-dirty{background:#3d1e08;color:#d29922;border:1px solid #9e6a03}
.badge-nongit{background:#21262d;color:#8b949e;border:1px solid #30363d}
.badge-unknown{background:#2b2410;color:#d29922;border:1px dashed #9e6a03}
.checking{color:#8b949e;font-size:12px;vertical-align:middle}
.actions{display:flex;gap:6px;flex-wrap:wrap}
.remote-link{color:#58a6ff;text-decoration:none;font-size:13px}
.remote-link:hover{text-decoration:underline}
.folder-link{color:#58a6ff;text-decoration:none;cursor:pointer}
.folder-link:hover{text-decoration:underline}
.folder-link .folder-icon{margin-right:4px}
.crumbs{padding:8px 24px;background:#161b22;border-bottom:1px solid #30363d;display:none;align-items:center;gap:2px;flex-wrap:wrap;font-size:13px}
.crumbs.visible{display:flex}
.crumbs .crumb{color:#58a6ff;cursor:pointer;padding:2px 6px;border-radius:4px;white-space:nowrap}
.crumbs .crumb:hover{background:#21262d;text-decoration:underline}
.crumbs .crumb.current{color:#c9d1d9;cursor:default;font-weight:600}
.crumbs .crumb.current:hover{background:transparent;text-decoration:none}
.crumbs .sep{color:#8b949e}
.spinner{display:inline-block;width:16px;height:16px;border:2px solid #30363d;border-top-color:#58a6ff;border-radius:50%;animation:spin .6s linear infinite;vertical-align:middle;margin-right:6px}
@keyframes spin{to{transform:rotate(360deg)}}
.status-bar{padding:8px 24px;background:#1c2128;border-bottom:1px solid #30363d;font-size:13px;color:#8b949e;display:none}
.modal-overlay{position:fixed;top:0;left:0;right:0;bottom:0;background:rgba(0,0,0,.7);display:flex;align-items:center;justify-content:center;z-index:1000;opacity:0;visibility:hidden;transition:all .2s ease}
.modal-overlay.active{opacity:1;visibility:visible}
.modal{background:#161b22;border:1px solid #30363d;border-radius:12px;width:90%;max-width:700px;max-height:80vh;display:flex;flex-direction:column;transform:scale(.95);transition:transform .2s ease}
.modal-overlay.active .modal{transform:scale(1)}
.modal-header{display:flex;align-items:center;justify-content:space-between;padding:16px 20px;border-bottom:1px solid #30363d}
.modal-header h2{font-size:16px;color:#c9d1d9}
.modal-body{padding:20px;overflow-y:auto;flex:1}
.modal-body pre{background:#0d1117;border:1px solid #30363d;border-radius:6px;padding:12px;font-family:Cascadia Code,Consolas,monospace;font-size:13px;line-height:1.5;white-space:pre-wrap;word-break:break-all;color:#c9d1d9}
.modal.wide{max-width:860px}
.markdown-body{display:none;line-height:1.6;font-size:14px;color:#c9d1d9;word-wrap:break-word}
.markdown-body h1{font-size:24px;color:#c9d1d9;margin:18px 0 10px;padding-bottom:6px;border-bottom:1px solid #30363d}
.markdown-body h2{font-size:20px;color:#c9d1d9;margin:18px 0 10px;padding-bottom:6px;border-bottom:1px solid #30363d}
.markdown-body h3{font-size:17px;color:#c9d1d9;margin:16px 0 8px}
.markdown-body h4{font-size:15px;color:#c9d1d9;margin:14px 0 8px}
.markdown-body h5{font-size:14px;color:#c9d1d9;margin:12px 0 6px}
.markdown-body h6{font-size:13px;color:#8b949e;margin:12px 0 6px}
.markdown-body p{margin:8px 0}
.markdown-body code{background:#0d1117;border:1px solid #30363d;border-radius:4px;padding:1px 5px;font-family:Cascadia Code,Consolas,monospace;font-size:12px;color:#c9d1d9}
.markdown-body pre{background:#0d1117;border:1px solid #30363d;border-radius:6px;padding:12px;margin:10px 0;font-family:Cascadia Code,Consolas,monospace;font-size:13px;line-height:1.5;white-space:pre-wrap;word-break:break-word;color:#c9d1d9}
.markdown-body pre code{background:transparent;border:none;padding:0;font-size:inherit;white-space:inherit;word-break:inherit}
.markdown-body blockquote{border-left:4px solid #3b434b;color:#8b949e;padding:2px 14px;margin:10px 0}
.markdown-body blockquote p{margin:6px 0}
.markdown-body table{width:100%;border-collapse:collapse;margin:12px 0;background:#161b22;border:1px solid #30363d;border-radius:6px;overflow:hidden}
.markdown-body th{background:#1c2128;border:1px solid #30363d;padding:6px 12px;text-align:left;font-size:12px;font-weight:600;color:#c9d1d9;text-transform:none;letter-spacing:normal}
.markdown-body td{border:1px solid #30363d;padding:6px 12px;font-size:13px;color:#c9d1d9}
.markdown-body a{color:#58a6ff;text-decoration:none}
.markdown-body a:hover{text-decoration:underline}
.markdown-body hr{border:none;border-top:1px solid #30363d;margin:16px 0}
.markdown-body ul{list-style:disc;padding-left:26px;margin:8px 0}
.markdown-body ol{list-style:decimal;padding-left:26px;margin:8px 0}
.markdown-body li{margin:4px 0}
.toast{position:fixed;bottom:24px;right:24px;padding:12px 20px;border-radius:8px;font-size:14px;z-index:2000;transform:translateY(100px);opacity:0;transition:all .3s ease}
.toast.show{transform:translateY(0);opacity:1}
.toast-success{background:#238636;color:#fff}
.toast-error{background:#da3633;color:#fff}
.toast-info{background:#1f6feb;color:#fff}
</style>
</head>
<body>
<div class="header">
  <h1>Git Check</h1>
  <div class="input-group">
    <input type="text" id="pathInput" placeholder="Enter top-level folder path (e.g. C:\Users\you\source\repos)" />
    <button class="btn btn-primary" id="scanBtn" onclick="scan()">Scan</button>
  </div>
</div>
<div class="crumbs" id="crumbs"></div>
<div class="status-bar" id="statusBar"></div>
<div class="filter-bar" id="filterBar">
  <div class="filter-group">
    <span class="filter-label">Repo</span>
    <button class="filter-btn active" data-filter="repo" data-value="all" onclick="setFilter('repo','all')">All</button>
    <button class="filter-btn" data-filter="repo" data-value="only" onclick="setFilter('repo','only')">Git Only</button>
  </div>
  <div class="filter-group">
    <span class="filter-label">Status</span>
    <button class="filter-btn active" data-filter="status" data-value="all" onclick="setFilter('status','all')">All</button>
    <button class="filter-btn" data-filter="status" data-value="clean" onclick="setFilter('status','clean')">Clean</button>
    <button class="filter-btn" data-filter="status" data-value="dirty" onclick="setFilter('status','dirty')">Dirty</button>
  </div>
  <div class="filter-group">
    <span class="filter-label">Remote</span>
    <button class="filter-btn active" data-filter="remote" data-value="all" onclick="setFilter('remote','all')">All</button>
    <button class="filter-btn" data-filter="remote" data-value="has" onclick="setFilter('remote','has')">Has Remote</button>
    <button class="filter-btn" data-filter="remote" data-value="none" onclick="setFilter('remote','none')">No Remote</button>
  </div>
  <span class="filter-count" id="filterCount"></span>
</div>
<div class="container">
  <div class="empty-state" id="emptyState">
    <div class="icon">&#128193;</div>
    <p>Enter a folder path above and click Scan</p>
    <p style="font-size:13px;color:#8b949e">Scans all subdirectories for git repositories</p>
  </div>
  <div id="resultsArea" style="display:none">
    <table>
      <thead>
        <tr>
          <th class="sortable" data-sort="name" onclick="setSort('name')">Name<span class="sort-indicator"></span></th>
          <th>Branch</th>
          <th class="sortable" data-sort="remote" onclick="setSort('remote')">Remote<span class="sort-indicator"></span></th>
          <th class="sortable" data-sort="status" onclick="setSort('status')">Status<span class="sort-indicator"></span></th>
          <th>Actions</th>
        </tr>
      </thead>
      <tbody id="resultsBody"></tbody>
    </table>
  </div>
</div>
<div class="modal-overlay" id="modalOverlay" onclick="closeModal(event)">
  <div class="modal" id="modalBox" onclick="event.stopPropagation()">
    <div class="modal-header">
      <h2 id="modalTitle">Git Status</h2>
      <button class="btn btn-secondary btn-sm" onclick="closeModal()">Close</button>
    </div>
    <div class="modal-body">
      <pre id="modalContent"></pre>
      <div id="modalMarkdown" class="markdown-body"></div>
    </div>
  </div>
</div>
<div class="toast" id="toast"></div>
<script>
let repos = [];
let filters = { repo: 'all', status: 'all', remote: 'all' };
let sortKey = 'name';
let sortDir = 'asc';
let currentPath = '';
let hasScanned = false;

function setFilter(group, value) {
  filters[group] = value;
  document.querySelectorAll('[data-filter="' + group + '"]').forEach(b => {
    b.classList.toggle('active', b.dataset.value === value);
  });
  renderTable();
}

function getFilteredRepos() {
  return repos.filter(r => {
    if (filters.repo === 'only' && !r.isGitRepo) return false;
    if (filters.status !== 'all') {
      if (!r.isGitRepo || !r.statusKnown) return false;
      if (filters.status === 'clean' && r.isDirty) return false;
      if (filters.status === 'dirty' && !r.isDirty) return false;
    }
    if (filters.remote !== 'all') {
      if (!r.isGitRepo) return false;
      const hasRemote = r.remotes && Object.keys(r.remotes).length > 0;
      if (filters.remote === 'has' && !hasRemote) return false;
      if (filters.remote === 'none' && hasRemote) return false;
    }
    return true;
  });
}

function setSort(key) {
  if (sortKey === key) {
    sortDir = sortDir === 'asc' ? 'desc' : 'asc';
  } else {
    sortKey = key;
    sortDir = 'asc';
  }
  renderTable();
}

function updateSortIndicators() {
  document.querySelectorAll('th.sortable').forEach(th => {
    const ind = th.querySelector('.sort-indicator');
    if (!ind) return;
    ind.textContent = th.dataset.sort === sortKey ? (sortDir === 'asc' ? '\u2191' : '\u2193') : '';
  });
}

function statusRank(r) {
  if (!r.isGitRepo) return 3;
  if (!r.statusKnown) return 2;
  return r.isDirty ? 0 : 1;
}

function remoteRank(r) {
  if (!r.isGitRepo) return 2;
  return (r.remotes && Object.keys(r.remotes).length > 0) ? 0 : 1;
}

function getSortedRepos(list) {
  return list.slice().sort((a, b) => {
    let cmp = 0;
    if (sortKey === 'status') cmp = statusRank(a) - statusRank(b);
    if (cmp === 0 && sortKey === 'remote') cmp = remoteRank(a) - remoteRank(b);
    if (cmp !== 0) return sortDir === 'asc' ? cmp : -cmp;
    return a.name.toLowerCase().localeCompare(b.name.toLowerCase());
  });
}

function showToast(msg, type) {
  const t = document.getElementById('toast');
  t.textContent = msg;
  t.className = 'toast toast-' + type + ' show';
  setTimeout(() => t.className = 'toast', 3000);
}

function showStatus(msg) {
  const s = document.getElementById('statusBar');
  s.style.display = 'block';
  s.innerHTML = '<span class="spinner"></span> ' + msg;
}

function hideStatus() {
  document.getElementById('statusBar').style.display = 'none';
}

async function api(endpoint, method, path) {
  const url = endpoint + '?path=' + encodeURIComponent(path);
  const opts = { method };
  let res;
  try {
    res = await fetch(url, opts);
  } catch (e) {
    throw new Error('Cannot reach the Git Check server - is it still running? Start it with ./server.sh');
  }
  const data = await res.json();
  if (!res.ok) throw new Error(data.error || 'Request failed');
  return data;
}

async function scan() {
  const path = document.getElementById('pathInput').value.trim();
  if (!path) { showToast('Please enter a folder path', 'error'); return; }
  const btn = document.getElementById('scanBtn');
  btn.disabled = true;
  btn.innerHTML = '<span class="spinner"></span> Scanning...';
  showStatus('Scanning ' + path + '...');
  try {
    repos = await api('/api/scan', 'GET', path);
    currentPath = path;
    hasScanned = true;
    renderTable();
    renderCrumbs();
    showToast('Found ' + repos.filter(r => r.isGitRepo).length + ' git repos', 'success');
    startDirtyChecks();
  } catch (e) {
    hideStatus();
    showToast(e.message, 'error');
  }
  btn.disabled = false;
  btn.textContent = 'Scan';
}

let dirtyCtrl = null;

async function startDirtyChecks() {
  if (dirtyCtrl) dirtyCtrl.abort();
  dirtyCtrl = new AbortController();
  const ctrl = dirtyCtrl;
  const pending = repos.filter(r => r.isGitRepo && !r.statusChecked && !r.statusKnown);
  const total = pending.length;
  if (total === 0) { hideStatus(); return; }
  showStatus('Checking git status 0/' + total + ' repos...');
  let done = 0;
  let next = 0;
  async function worker() {
    while (next < pending.length && !ctrl.signal.aborted) {
      const r = pending[next++];
      try {
        const res = await fetch('/api/dirty?path=' + encodeURIComponent(r.path), { signal: ctrl.signal });
        const data = await res.json();
        if (!ctrl.signal.aborted && res.ok && !data.error) {
          r.isDirty = !!data.isDirty;
          r.statusKnown = !!data.statusKnown;
        }
      } catch (e) {
        if (e.name === 'AbortError') return;
      }
      r.statusChecked = true;
      done++;
      if (!ctrl.signal.aborted) {
        document.getElementById('statusBar').innerHTML = '<span class="spinner"></span> Checking git status ' + done + '/' + total + ' repos...';
        renderTable();
      }
    }
  }
  const workers = [];
  for (let i = 0; i < Math.min(6, total); i++) workers.push(worker());
  await Promise.all(workers);
  if (!ctrl.signal.aborted) hideStatus();
}

async function recheckRepo(path) {
  const r = repos.find(x => x.path === path);
  if (!r) return;
  r.statusChecked = false;
  r.statusKnown = false;
  renderTable();
  try {
    const res = await fetch('/api/dirty?path=' + encodeURIComponent(path));
    const data = await res.json();
    if (res.ok && !data.error) {
      r.isDirty = !!data.isDirty;
      r.statusKnown = !!data.statusKnown;
    }
  } catch (e) { }
  r.statusChecked = true;
  renderTable();
}

function drillDown(path) {
  document.getElementById('pathInput').value = path;
  scan();
}

function pathSegments(p) {
  const parts = p.split(/[\\/]+/).filter(s => s.length > 0);
  const segs = [];
  if (p.startsWith('/') || p.startsWith('\\')) segs.push({ name: '/', path: '/' });
  let acc = '';
  parts.forEach(part => {
    acc = acc ? acc + '/' + part : (part.endsWith(':') ? part : '/' + part);
    segs.push({ name: part, path: acc });
  });
  return segs;
}

function renderCrumbs() {
  const bar = document.getElementById('crumbs');
  if (!currentPath) { bar.classList.remove('visible'); return; }
  const segs = pathSegments(currentPath);
  bar.innerHTML = segs.map((s, i) => {
    const last = i === segs.length - 1;
    const crumb = last
      ? '<span class="crumb current" title="' + escHtml(s.path) + '">' + escHtml(s.name) + '</span>'
      : '<span class="crumb" title="' + escHtml(s.path) + '" onclick="drillDown(\'' + escJs(s.path) + '\')">' + escHtml(s.name) + '</span>';
    return (i > 0 ? '<span class="sep">/</span>' : '') + crumb;
  }).join('');
  bar.classList.add('visible');
}

function renderTable() {
  const empty = document.getElementById('emptyState');
  const area = document.getElementById('resultsArea');
  const body = document.getElementById('resultsBody');
  const filterBar = document.getElementById('filterBar');
  const filterCount = document.getElementById('filterCount');
  updateSortIndicators();
  const sorted = getSortedRepos(getFilteredRepos());
  filterBar.classList.toggle('visible', repos.length > 0);
  filterCount.textContent = sorted.length + ' / ' + repos.length + ' shown';
  if (sorted.length === 0 && repos.length > 0) {
    empty.style.display = 'none';
    area.style.display = 'block';
    body.innerHTML = '<tr><td colspan="5" style="text-align:center;color:#8b949e;padding:40px">No repositories match the current filters</td></tr>';
    return;
  }
  if (repos.length === 0) {
    empty.style.display = 'block';
    area.style.display = 'none';
    empty.innerHTML = hasScanned
      ? '<div class="icon">&#128193;</div><p>No subfolders found in ' + escHtml(currentPath) + '</p><p style="font-size:13px;color:#8b949e">Use the breadcrumb trail above to go back up</p>'
      : '<div class="icon">&#128193;</div><p>Enter a folder path above and click Scan</p><p style="font-size:13px;color:#8b949e">Scans all subdirectories for git repositories</p>';
    return;
  }
  empty.style.display = 'none';
  area.style.display = 'block';
  body.innerHTML = sorted.map(r => {
    let statusBadge = '<span class="badge badge-nongit">Not a repo</span>';
    if (r.isGitRepo) {
      if (!r.statusChecked && !r.statusKnown) {
        statusBadge = '<span class="spinner"></span><span class="checking">Checking...</span>';
      } else if (!r.statusKnown) {
        statusBadge = '<span class="badge badge-unknown" style="cursor:pointer" title="git status failed or timed out - click to retry" onclick="recheckRepo(\'' + escJs(r.path) + '\')">Unknown</span>';
      } else if (r.isDirty) {
        statusBadge = '<span class="badge badge-dirty">Dirty</span>';
      } else {
        statusBadge = '<span class="badge badge-clean">Clean</span>';
      }
    }
    const remoteHtml = Object.entries(r.remotes || {}).map(([k, v]) => {
      const short = v.replace(/\.git$/, '').replace(/^https?:\/\/[^/]+\//, '').replace(/^[^:]+:/, '');
      return '<a class="remote-link" href="' + escHtml(v) + '" target="_blank" title="' + escHtml(v) + '">' + escHtml(k) + ': ' + escHtml(short) + '</a>';
    }).join('<br/>') || '<span style="color:#8b949e">none</span>';
    const actionsHtml = r.isGitRepo ? [
      '<button class="btn btn-secondary btn-sm" onclick="openFolder(\'' + escJs(r.path) + '\')">Open</button>',
      '<button class="btn btn-secondary btn-sm" onclick="doFetch(\'' + escJs(r.path) + '\', this)">Fetch</button>',
      '<button class="btn btn-secondary btn-sm" onclick="doPull(\'' + escJs(r.path) + '\', this)">Pull</button>',
      '<button class="btn btn-secondary btn-sm" onclick="showDetail(\'' + escJs(r.path) + '\', \'' + escJs(r.name) + '\')">Detail</button>',
      r.hasReadme ? '<button class="btn btn-secondary btn-sm" onclick="showReadme(\'' + escJs(r.path) + '\', \'' + escJs(r.name) + '\')">README</button>' : ''
    ].join('') : '';
    return '<tr><td><a class="folder-link" href="javascript:void(0)" title="Scan this folder" onclick="drillDown(\'' + escJs(r.path) + '\')"><span class="folder-icon">&#128193;</span><strong>' + escHtml(r.name) + '</strong></a></td><td>' + escHtml(r.branch || '-') + '</td><td>' + remoteHtml + '</td><td>' + statusBadge + '</td><td><div class="actions">' + actionsHtml + '</div></td></tr>';
  }).join('');
}

function escHtml(s) { const d = document.createElement('div'); d.textContent = s; return d.innerHTML; }
function escJs(s) { return s.replace(/\\/g, '\\\\').replace(/'/g, "\\'"); }

async function openFolder(path) {
  try { await api('/api/open', 'POST', path); } catch (e) { showToast(e.message, 'error'); }
}

async function doFetch(path, btn) {
  btn.disabled = true; const orig = btn.textContent; btn.innerHTML = '<span class="spinner"></span>';
  try {
    const r = await api('/api/fetch', 'POST', path);
    showToast(r.message || 'Fetch done', 'success');
  } catch (e) { showToast(e.message, 'error'); }
  btn.disabled = false; btn.textContent = orig;
}

async function doPull(path, btn) {
  btn.disabled = true; const orig = btn.textContent; btn.innerHTML = '<span class="spinner"></span>';
  try {
    const r = await api('/api/pull', 'POST', path);
    showToast(r.message || 'Pull done', 'success');
    scan();
  } catch (e) { showToast(e.message, 'error'); }
  btn.disabled = false; btn.textContent = orig;
}

async function showDetail(path, name) {
  document.getElementById('modalTitle').textContent = name + ' - Git Status';
  document.getElementById('modalContent').style.display = 'block';
  document.getElementById('modalMarkdown').style.display = 'none';
  document.getElementById('modalBox').classList.remove('wide');
  document.getElementById('modalContent').textContent = 'Loading...';
  document.getElementById('modalOverlay').classList.add('active');
  try {
    const r = await api('/api/status', 'GET', path);
    document.getElementById('modalContent').textContent = r.output || '(no output)';
  } catch (e) {
    document.getElementById('modalContent').textContent = 'Error: ' + e.message;
  }
}

async function showReadme(path, name) {
  document.getElementById('modalTitle').textContent = name + ' - README';
  const pre = document.getElementById('modalContent');
  const md = document.getElementById('modalMarkdown');
  pre.style.display = 'none';
  md.style.display = 'block';
  document.getElementById('modalBox').classList.add('wide');
  md.textContent = 'Loading...';
  document.getElementById('modalOverlay').classList.add('active');
  try {
    const r = await api('/api/readme', 'GET', path);
    md.innerHTML = renderMarkdown(r.content || '');
  } catch (e) {
    md.textContent = 'Error: ' + e.message;
  }
}

function escapeHtmlAll(s) {
  return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

function mdEmphasis(s) {
  s = s.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
  s = s.replace(/\*([^*\s](?:[^*]*[^*\s])?)\*/g, '<em>$1</em>');
  s = s.replace(/~~([^~]+)~~/g, '<del>$1</del>');
  return s;
}

function renderInline(s) {
  const keep = [];
  const stash = html => { keep.push(html); return '\u0002MD' + (keep.length - 1) + '\u0002'; };
  s = s.replace(/`([^`\n]+)`/g, (m, c) => stash('<code>' + c + '</code>'));
  s = s.replace(/!\[([^\]]*)\]\([^)\s]*\)/g, '$1');
  s = s.replace(/\[([^\]]*)\]\(([^)\s]+)\)/g, (m, txt, url) => {
    const inner = mdEmphasis(txt);
    if (/^(https?:|mailto:)/i.test(url)) {
      return stash('<a href="' + url + '" target="_blank" rel="noopener noreferrer">' + inner + '</a>');
    }
    return inner;
  });
  s = mdEmphasis(s);
  let prev = null;
  let guard = 0;
  while (s !== prev && guard++ < 12) {
    prev = s;
    s = s.replace(/\u0002MD(\d+)\u0002/g, (m, idx) => keep[+idx] || '');
  }
  return s;
}

function mdSplitCells(s) {
  let t = s.trim();
  if (t.startsWith('|')) t = t.slice(1);
  if (t.endsWith('|')) t = t.slice(0, -1);
  return t.split('|').map(c => c.trim());
}

function mdIsTableSeparator(s) {
  if (s.indexOf('-') === -1 || s.indexOf('|') === -1) return false;
  const cells = mdSplitCells(s);
  return cells.length > 0 && cells.every(c => c === '' || /^:?-+:?$/.test(c));
}

function mdRenderTable(header, rows) {
  let html = '<table><thead><tr>';
  header.forEach(c => { html += '<th>' + renderInline(c) + '</th>'; });
  html += '</tr></thead><tbody>';
  rows.forEach(row => {
    html += '<tr>';
    for (let k = 0; k < header.length; k++) {
      html += '<td>' + renderInline(row[k] === undefined ? '' : row[k]) + '</td>';
    }
    html += '</tr>';
  });
  return html + '</tbody></table>';
}

function renderBlocks(lines, depth) {
  const out = [];
  let para = [];
  const flush = () => {
    if (para.length) {
      out.push('<p>' + renderInline(para.join('\n')) + '</p>');
      para = [];
    }
  };
  let i = 0;
  const n = lines.length;
  while (i < n) {
    const line = lines[i];
    if (/^[ \t]*$/.test(line)) { flush(); i++; continue; }
    if (/^\u0001CB\d+\u0001$/.test(line)) { flush(); out.push(line); i++; continue; }
    if (/^ {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$/.test(line)) { flush(); out.push('<hr>'); i++; continue; }
    const h = line.match(/^ {0,3}(#{1,6}) +(.*?)(?:[ \t]+#+)?[ \t]*$/);
    if (h) {
      flush();
      const lvl = h[1].length;
      out.push('<h' + lvl + '>' + renderInline(h[2]) + '</h' + lvl + '>');
      i++;
      continue;
    }
    if (line.indexOf('|') !== -1 && i + 1 < n && mdIsTableSeparator(lines[i + 1])
      && mdSplitCells(line).length === mdSplitCells(lines[i + 1]).length) {
      flush();
      const header = mdSplitCells(line);
      i += 2;
      const rows = [];
      while (i < n && lines[i].indexOf('|') !== -1 && !/^[ \t]*$/.test(lines[i]) && !/^\u0001CB\d+\u0001$/.test(lines[i])) {
        rows.push(mdSplitCells(lines[i]));
        i++;
      }
      out.push(mdRenderTable(header, rows));
      continue;
    }
    if (/^ {0,3}&gt;/.test(line)) {
      flush();
      const inner = [];
      while (i < n && /^ {0,3}&gt;/.test(lines[i])) {
        inner.push(lines[i].replace(/^ {0,3}&gt; ?/, ''));
        i++;
      }
      const body = depth >= 6
        ? '<p>' + renderInline(inner.join('\n')) + '</p>'
        : renderBlocks(inner, depth + 1);
      out.push('<blockquote>' + body + '</blockquote>');
      continue;
    }
    const ul = line.match(/^ {0,3}[-*+] +(.*)$/);
    if (ul) {
      flush();
      const items = [];
      while (i < n) {
        const m = lines[i].match(/^ {0,3}[-*+] +(.*)$/);
        if (!m) break;
        items.push(m[1]);
        i++;
      }
      out.push('<ul>' + items.map(t => '<li>' + renderInline(t) + '</li>').join('') + '</ul>');
      continue;
    }
    const ol = line.match(/^ {0,3}\d+\. +(.*)$/);
    if (ol) {
      flush();
      const items = [];
      while (i < n) {
        const m = lines[i].match(/^ {0,3}\d+\. +(.*)$/);
        if (!m) break;
        items.push(m[1]);
        i++;
      }
      out.push('<ol>' + items.map(t => '<li>' + renderInline(t) + '</li>').join('') + '</ol>');
      continue;
    }
    para.push(line);
    i++;
  }
  flush();
  return out.join('\n');
}

function renderMarkdown(src) {
  try {
    const text = String(src == null ? '' : src).replace(/\r\n?/g, '\n');
    const codeBlocks = [];
    const work = [];
    let inFence = false;
    let fenceBuf = [];
    text.split('\n').forEach(ln => {
      if (/^ {0,3}```/.test(ln)) {
        if (inFence) {
          codeBlocks.push(fenceBuf.join('\n'));
          work.push('\u0001CB' + (codeBlocks.length - 1) + '\u0001');
          inFence = false;
        } else {
          inFence = true;
          fenceBuf = [];
        }
        return;
      }
      if (inFence) { fenceBuf.push(ln); return; }
      work.push(ln);
    });
    if (inFence) {
      codeBlocks.push(fenceBuf.join('\n'));
      work.push('\u0001CB' + (codeBlocks.length - 1) + '\u0001');
    }
    const html = renderBlocks(work.map(escapeHtmlAll), 0);
    return html.replace(/\u0001CB(\d+)\u0001/g, (m, idx) =>
      '<pre><code>' + escapeHtmlAll(codeBlocks[+idx] || '') + '</code></pre>');
  } catch (e) {
    return '<p>' + escapeHtmlAll(src) + '</p>';
  }
}

function closeModal(e) {
  if (e && e.target !== document.getElementById('modalOverlay')) return;
  document.getElementById('modalOverlay').classList.remove('active');
}

document.addEventListener('keydown', e => { if (e.key === 'Escape') closeModal(); });
document.getElementById('pathInput').addEventListener('keydown', e => { if (e.key === 'Enter') scan(); });
</script>
</body>
</html>
'@

function Get-ScanResults {
    param([string]$TopPath)

    if (-not (Test-Path -LiteralPath $TopPath)) {
        throw "Path does not exist: $TopPath"
    }

    $topItem = Get-Item -LiteralPath $TopPath
    if (-not $topItem.PSIsContainer) {
        throw "Path is not a folder: $TopPath"
    }

    $swTotal = [System.Diagnostics.Stopwatch]::StartNew()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $items = @(Get-ChildItem -LiteralPath $topItem.FullName -Directory -ErrorAction SilentlyContinue)
    $sw.Stop()
    $listMs = $sw.Elapsed.TotalMilliseconds
    if ($items.Count -eq 0) {
        return @()
    }

    $phaseMs = @{ remote = 0.0; branch = 0.0 }
    $repoTimings = New-Object System.Collections.Generic.List[object]
    $results = New-Object System.Collections.Generic.List[object]
    $gitCount = 0
    $i = 0
    $showProgress = $items.Count -gt 15

    foreach ($dir in $items) {
        $i++
        $repoSw = [System.Diagnostics.Stopwatch]::StartNew()
        $entry = @{
            name        = $dir.Name
            path        = $dir.FullName
            isGitRepo   = $false
            remotes     = @{}
            isDirty     = $false
            statusKnown = $true
            branch      = ""
            hasReadme   = $false
        }

        $gitDir = Get-RepoGitDir $dir.FullName
        if ($null -ne $gitDir) {
            $entry.isGitRepo = $true
            $entry.statusKnown = $false
            $gitCount++
            $entry.remotes = Invoke-Timed "remote" $phaseMs { Get-RepoRemotes $dir.FullName $gitDir }
            $entry.branch = Invoke-Timed "branch" $phaseMs { Get-RepoBranch $dir.FullName $gitDir }
            $readmeFile = Get-RepoReadmeFile $dir.FullName
            if ($null -ne $readmeFile) { $entry.hasReadme = $true }
            $cached = Get-CachedDirtyStatus $dir.FullName
            if ($null -ne $cached) {
                $entry.isDirty = $cached.isDirty
                $entry.statusKnown = $true
            }
        }

        $repoSw.Stop()
        [void]$results.Add($entry)
        if ($entry.isGitRepo) {
            $repoTimings.Add(@{ name = $dir.Name; ms = $repoSw.Elapsed.TotalMilliseconds })
        }
        if ($showProgress -and ($i % 10 -eq 0)) {
            Write-Host ("[scan] {0}/{1} folders, {2} repos, {3:N1}s elapsed" -f $i, $items.Count, $gitCount, $swTotal.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        }
    }

    $swTotal.Stop()
    Write-Host ("[scan] {0}: {1} folders, {2} git repos in {3:N1}s (list {4:N0}ms, remotes {5:N0}ms, branch {6:N0}ms)" -f $topItem.FullName, $items.Count, $gitCount, $swTotal.Elapsed.TotalSeconds, $listMs, $phaseMs["remote"], $phaseMs["branch"])
    $slowest = @($repoTimings | Sort-Object { $_.ms } -Descending | Select-Object -First 5 | Where-Object { $_.ms -gt 500 })
    if ($slowest.Count -gt 0) {
        $parts = $slowest | ForEach-Object { "{0} ({1:N1}s)" -f $_.name, ($_.ms / 1000) }
        Write-Host ("[scan] slowest repos: " + ($parts -join ", ")) -ForegroundColor Yellow
    }

    return $results
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)

try {
    $listener.Start()
    Write-Host "Git Check Dashboard running at $baseUrl"
    Write-Host "Press Ctrl+C to stop."
    if ($IsLinux -or $IsMacOS) {
        Start-Process "xdg-open" $baseUrl
    } else {
        Start-Process $baseUrl
    }

    while ($listener.IsListening) {
        $contextTask = $listener.GetContextAsync()
        while (-not $contextTask.AsyncWaitHandle.WaitOne(200)) { }
        $context = $contextTask.GetAwaiter().GetResult()

        try {
            $url = $context.Request.Url.AbsolutePath
            $method = $context.Request.HttpMethod

            switch ($url) {
                "/" {
                    Send-HtmlResponse $context $script:htmlContent
                }

                "/api/scan" {
                    $path = Get-QueryParameter $context "path"
                    if (-not $path) {
                        Send-Error $context "Missing 'path' query parameter"
                        continue
                    }
                    try {
                        $results = @(Get-ScanResults $path)
                        Send-JsonResponse $context $results
                    }
                    catch {
                        Send-Error $context $_.Exception.Message 500
                    }
                }

                "/api/dirty" {
                    $path = Get-QueryParameter $context "path"
                    if (-not $path) {
                        Send-Error $context "Missing 'path' query parameter"
                        continue
                    }
                    $cached = Get-CachedDirtyStatus $path
                    if ($null -ne $cached) {
                        Send-JsonResponse $context $cached
                        continue
                    }
                    $dirty = Get-RepoDirtyStatus $path
                    if ($dirty.statusKnown) {
                        Set-CachedDirtyStatus $path ([bool]$dirty.isDirty)
                    }
                    Send-JsonResponse $context $dirty
                }

                "/api/status" {
                    $path = Get-QueryParameter $context "path"
                    if (-not $path) {
                        Send-Error $context "Missing 'path' query parameter"
                        continue
                    }
                    $result = Invoke-GitCommand $path "--no-optional-locks status" 60000
                    $fullOutput = $result.stdout
                    if ($result.stderr) {
                        $fullOutput += "`n" + $result.stderr
                    }
                    if ($result.timedOut) {
                        $fullOutput += "`n(git status timed out after 60s - partial output)"
                    }
                    Send-JsonResponse $context @{ output = $fullOutput.Trim(); exitCode = $result.exitCode }
                }

                "/api/readme" {
                    $path = Get-QueryParameter $context "path"
                    if (-not $path) {
                        Send-Error $context "Missing 'path' query parameter"
                        continue
                    }
                    $readmeFile = Get-RepoReadmeFile $path
                    if (-not $readmeFile) {
                        Send-Error $context "No readme.md found in this repo" 404
                        continue
                    }
                    $readmeItem = Get-Item -LiteralPath $readmeFile
                    if ($readmeItem.Length -gt 1MB) {
                        Send-Error $context "README too large to display (>1 MB)"
                        continue
                    }
                    try {
                        $readmeText = [System.IO.File]::ReadAllText($readmeFile, [System.Text.Encoding]::UTF8)
                    }
                    catch {
                        Send-Error $context "Could not read readme: $($_.Exception.Message)" 500
                        continue
                    }
                    Send-JsonResponse $context @{ name = [System.IO.Path]::GetFileName($readmeFile); content = $readmeText }
                }

                "/api/fetch" {
                    $path = Get-QueryParameter $context "path"
                    if (-not $path) {
                        Send-Error $context "Missing 'path' query parameter"
                        continue
                    }
                    $result = Invoke-GitCommand $path "fetch --all"
                    $msg = if ($result.exitCode -eq 0) { "Fetch completed successfully" } else { "Fetch failed: " + $result.stderr.Trim() }
                    Send-JsonResponse $context @{ message = $msg; exitCode = $result.exitCode }
                }

                "/api/pull" {
                    $path = Get-QueryParameter $context "path"
                    if (-not $path) {
                        Send-Error $context "Missing 'path' query parameter"
                        continue
                    }
                    $result = Invoke-GitCommand $path "pull"
                    if ($result.exitCode -eq 0) {
                        $script:dirtyCache.Remove($path)
                    }
                    $msg = if ($result.exitCode -eq 0) { $result.stdout.Trim() } else { "Pull failed: " + $result.stderr.Trim() }
                    Send-JsonResponse $context @{ message = $msg; exitCode = $result.exitCode }
                }

                "/api/open" {
                    $path = Get-QueryParameter $context "path"
                    if (-not $path) {
                        Send-Error $context "Missing 'path' query parameter"
                        continue
                    }
                    if (-not (Test-Path -LiteralPath $path)) {
                        Send-Error $context "Path does not exist: $path"
                        continue
                    }
                    if ($IsLinux -or $IsMacOS) {
                        Start-Process "xdg-open" $path
                    } else {
                        Start-Process "explorer.exe" $path
                    }
                    Send-JsonResponse $context @{ message = "Opened in file manager" }
                }

                default {
                    Send-Error $context "Not found" 404
                }
            }
        }
        catch {
            try {
                Send-Error $context "Internal server error: $($_.Exception.Message)" 500
            }
            catch { }
        }
    }
}
finally {
    $listener.Stop()
    Write-Host "Server stopped."
}
