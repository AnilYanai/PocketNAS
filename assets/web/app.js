(() => {
  'use strict';

  const DRIFT_THRESHOLD_SECONDS = 0.4;
  const VIDEO_EXTENSIONS = new Set(['mp4', 'webm', 'mkv', 'mov', 'm4v', 'avi', 'ogv']);

  const params = new URLSearchParams(window.location.search);
  const storageKeyPrefix = `pocketnas:${window.location.host}`;

  const roomToken = params.get('token') ?? sessionStorage.getItem(`${storageKeyPrefix}:token`) ?? '';
  if (roomToken) {
    sessionStorage.setItem(`${storageKeyPrefix}:token`, roomToken);
  }

  const hostSecret = params.get('host') ?? sessionStorage.getItem(`${storageKeyPrefix}:host`) ?? '';
  if (hostSecret) {
    sessionStorage.setItem(`${storageKeyPrefix}:host`, hostSecret);
  }

  let authToken = sessionStorage.getItem(`${storageKeyPrefix}:auth`) ?? '';
  let isProtectedRoom = false;

  // Sync engine state
  let ws = null;
  let reconnectTimer = null;
  let reconnectDelayMs = 1000;
  let pingTimer = null;
  let driftTimer = null;
  let clockOffsetMs = 0;
  let isHost = false;
  let controllerMode = 'host_only';
  let latestState = null;
  let loadedFile = null;
  let isApplyingRemote = false;
  let remoteGuardTimer = null;

  // Explorer state
  let currentPath = '';
  let currentItems = [];

  // DOM Elements
  const connPill = document.getElementById('connPill');
  const peerPill = document.getElementById('peerPill');
  const modePill = document.getElementById('modePill');
  const logoutBtn = document.getElementById('logoutBtn');

  const tokenErrorScreen = document.getElementById('tokenErrorScreen');
  const loginScreen = document.getElementById('loginScreen');
  const loginForm = document.getElementById('loginForm');
  const passwordInput = document.getElementById('passwordInput');
  const loginError = document.getElementById('loginError');
  const appContent = document.getElementById('appContent');

  const videoPlayer = document.getElementById('videoPlayer');
  const playerPlaceholder = document.getElementById('playerPlaceholder');
  const autoplayBanner = document.getElementById('autoplayBanner');
  const joinPlaybackBtn = document.getElementById('joinPlaybackBtn');
  const nowPlayingLabel = document.getElementById('nowPlayingLabel');
  const driftLabel = document.getElementById('driftLabel');
  const resyncBtn = document.getElementById('resyncBtn');
  const controlNotice = document.getElementById('controlNotice');

  const breadcrumbsEl = document.getElementById('breadcrumbs');
  const fileListEl = document.getElementById('fileList');
  const searchInput = document.getElementById('searchInput');
  const refreshBtn = document.getElementById('refreshBtn');

  function buildApiUrl(endpoint, extraParams = {}) {
    const query = new URLSearchParams();
    if (roomToken) query.set('token', roomToken);
    if (authToken) query.set('auth', authToken);
    for (const [k, v] of Object.entries(extraParams)) {
      if (v !== undefined && v !== null) {
        query.set(k, String(v));
      }
    }
    const qs = query.toString();
    return qs ? `${endpoint}?${qs}` : endpoint;
  }

  function canControl() {
    return isHost || controllerMode === 'everyone';
  }

  function updatePermissionUi() {
    modePill.textContent = controllerMode === 'everyone' ? 'Everyone Controls' : 'Host Only';
    modePill.className = `pill ${controllerMode === 'everyone' ? 'pill-ok' : 'pill-muted'}`;

    if (isHost) {
      controlNotice.textContent = 'Host session: you can load, play, pause, and seek for everyone.';
    } else if (controllerMode === 'everyone') {
      controlNotice.textContent = 'Everyone Can Control: any viewer can play, pause, seek, or switch videos.';
    } else {
      controlNotice.textContent = 'Host Only: playback is controlled by the host.';
    }

    renderFileList();
  }

  function setConnectionStatus(label, variant) {
    connPill.textContent = label;
    connPill.className = `pill ${variant}`;
  }

  async function bootstrap() {
    try {
      const resp = await fetch(buildApiUrl('/api/auth/status'), { cache: 'no-store' });
      const status = await resp.json();
      isProtectedRoom = Boolean(status.protected);

      if (!status.tokenValid) {
        showGate('token');
        return;
      }

      if (status.protected && !status.authenticated) {
        authToken = '';
        sessionStorage.removeItem(`${storageKeyPrefix}:auth`);
        showGate('login');
        return;
      }

      logoutBtn.classList.toggle('hidden', !status.protected);
      showGate('app');
      await loadDirectory('');
      connectWebSocket();
    } catch (_) {
      setConnectionStatus('Server unreachable', 'pill-warn');
    }
  }

  function showGate(view) {
    tokenErrorScreen.classList.toggle('hidden', view !== 'token');
    loginScreen.classList.toggle('hidden', view !== 'login');
    appContent.classList.toggle('hidden', view !== 'app');
    if (view === 'login') {
      passwordInput.focus();
    }
  }

  loginForm.addEventListener('submit', async (e) => {
    e.preventDefault();
    loginError.classList.add('hidden');
    const password = passwordInput.value;

    try {
      const resp = await fetch(buildApiUrl('/api/auth/login'), {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ password }),
      });

      const payload = await resp.json();
      if (!resp.ok) {
        loginError.textContent = payload.error || 'Authentication failed';
        loginError.classList.remove('hidden');
        return;
      }

      if (payload.authToken) {
        authToken = payload.authToken;
        sessionStorage.setItem(`${storageKeyPrefix}:auth`, authToken);
      }
      passwordInput.value = '';
      logoutBtn.classList.remove('hidden');
      showGate('app');
      await loadDirectory('');
      connectWebSocket();
    } catch (_) {
      loginError.textContent = 'Network error while unlocking room.';
      loginError.classList.remove('hidden');
    }
  });

  logoutBtn.addEventListener('click', async () => {
    try {
      await fetch(buildApiUrl('/api/auth/logout'), { method: 'POST' });
    } catch (_) {
      // Ignore network errors on logout.
    }
    authToken = '';
    sessionStorage.removeItem(`${storageKeyPrefix}:auth`);
    closeWebSocket();
    showGate('login');
  });

  async function loadDirectory(path) {
    currentPath = path;
    renderBreadcrumbs();

    try {
      const resp = await fetch(buildApiUrl('/api/files', { path }), { cache: 'no-store' });
      if (resp.status === 401) {
        await bootstrap();
        return;
      }
      if (!resp.ok) {
        fileListEl.innerHTML = '<div class="empty-state">Unable to open folder.</div>';
        return;
      }

      currentItems = await resp.json();
      renderFileList();
    } catch (_) {
      fileListEl.innerHTML = '<div class="empty-state">Connection lost while loading files.</div>';
    }
  }

  function renderBreadcrumbs() {
    breadcrumbsEl.innerHTML = '';
    const segments = currentPath ? currentPath.split('/').filter(Boolean) : [];

    const rootBtn = document.createElement('button');
    rootBtn.type = 'button';
    rootBtn.className = 'crumb-btn';
    rootBtn.textContent = 'Root';
    rootBtn.addEventListener('click', () => loadDirectory(''));
    breadcrumbsEl.appendChild(rootBtn);

    let accum = '';
    for (const segment of segments) {
      const sep = document.createElement('span');
      sep.className = 'crumb-sep';
      sep.textContent = '/';
      breadcrumbsEl.appendChild(sep);

      accum = accum ? `${accum}/${segment}` : segment;
      const target = accum;
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'crumb-btn';
      btn.textContent = segment;
      btn.addEventListener('click', () => loadDirectory(target));
      breadcrumbsEl.appendChild(btn);
    }
  }

  function isVideoItem(item) {
    if (item.isDir) return false;
    if (item.mimeType && item.mimeType.startsWith('video/')) return true;
    const ext = item.name.split('.').pop()?.toLowerCase() ?? '';
    return VIDEO_EXTENSIONS.has(ext);
  }

  function formatSize(bytes) {
    if (!bytes) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    const exp = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
    const val = bytes / Math.pow(1024, exp);
    return `${val.toFixed(exp === 0 ? 0 : 1)} ${units[exp]}`;
  }

  function renderFileList() {
    const query = searchInput.value.trim().toLowerCase();
    const filtered = query
      ? currentItems.filter((item) => item.name.toLowerCase().includes(query))
      : currentItems;

    fileListEl.innerHTML = '';
    if (!filtered.length) {
      fileListEl.innerHTML = '<div class="empty-state">No files found in this folder.</div>';
      return;
    }

    for (const item of filtered) {
      const row = document.createElement('div');
      row.className = 'file-row';
      if (!item.isDir && loadedFile === item.relativePath) {
        row.classList.add('is-active');
      }

      const main = document.createElement('div');
      main.className = 'file-main';

      const icon = document.createElement('span');
      const video = isVideoItem(item);
      icon.className = `file-icon ${item.isDir ? 'dir' : video ? 'video' : ''}`;
      icon.textContent = item.isDir ? 'DIR' : video ? 'VID' : 'FILE';
      main.appendChild(icon);

      const meta = document.createElement('div');
      meta.className = 'file-meta';

      const nameEl = document.createElement('span');
      nameEl.className = 'file-name';
      nameEl.textContent = item.name;
      nameEl.title = item.name;
      meta.appendChild(nameEl);

      const sizeEl = document.createElement('span');
      sizeEl.className = 'file-size';
      sizeEl.textContent = item.isDir ? 'Folder' : formatSize(item.size);
      meta.appendChild(sizeEl);

      main.appendChild(meta);
      row.appendChild(main);

      const actions = document.createElement('div');
      actions.className = 'file-actions';

      if (item.isDir) {
        const openBtn = document.createElement('button');
        openBtn.type = 'button';
        openBtn.className = 'btn btn-secondary';
        openBtn.textContent = 'Open';
        openBtn.addEventListener('click', () => loadDirectory(item.relativePath));
        actions.appendChild(openBtn);
      } else {
        if (video) {
          const watchBtn = document.createElement('button');
          watchBtn.type = 'button';
          watchBtn.className = 'btn btn-primary';
          watchBtn.textContent = loadedFile === item.relativePath ? 'Playing' : 'Watch';
          watchBtn.disabled = !canControl();
          if (!canControl()) {
            watchBtn.title = 'Host Only mode active';
          }
          watchBtn.addEventListener('click', () => {
            sendSync({
              type: 'load',
              currentFile: item.relativePath,
              isPlaying: true,
              position: 0,
            });
          });
          actions.appendChild(watchBtn);
        }

        const dlLink = document.createElement('a');
        dlLink.className = 'btn btn-secondary';
        dlLink.href = buildApiUrl('/api/download', { path: item.relativePath });
        dlLink.setAttribute('download', item.name);
        dlLink.textContent = 'Download';
        actions.appendChild(dlLink);
      }

      row.appendChild(actions);
      fileListEl.appendChild(row);
    }
  }

  searchInput.addEventListener('input', renderFileList);
  refreshBtn.addEventListener('click', () => loadDirectory(currentPath));

  // ---------------- WebSocket Watch Party Sync Engine ----------------

  function connectWebSocket() {
    closeWebSocket();

    const wsProto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const wsUrl = `${wsProto}//${window.location.host}${buildApiUrl('/ws', {
      host: hostSecret || undefined,
    })}`;

    setConnectionStatus('Connecting…', 'pill-warn');
    ws = new WebSocket(wsUrl);

    ws.addEventListener('open', () => {
      reconnectDelayMs = 1000;
      setConnectionStatus('Synced', 'pill-ok');
      sendPing();
      pingTimer = window.setInterval(sendPing, 5000);
      driftTimer = window.setInterval(checkPlaybackDrift, 1000);
    });

    ws.addEventListener('message', (event) => {
      let msg;
      try {
        msg = JSON.parse(event.data);
      } catch (_) {
        return;
      }
      handleSyncMessage(msg);
    });

    ws.addEventListener('close', (event) => {
      clearTimers();
      setConnectionStatus('Reconnecting…', 'pill-warn');
      if (event.code === 4001) {
        // Token rotated or kicked by host; re-verify auth status immediately.
        bootstrap();
        return;
      }
      reconnectTimer = window.setTimeout(() => {
        reconnectDelayMs = Math.min(reconnectDelayMs * 2, 10000);
        connectWebSocket();
      }, reconnectDelayMs);
    });
  }

  function closeWebSocket() {
    clearTimers();
    if (reconnectTimer) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
    }
    if (ws) {
      const socket = ws;
      ws = null;
      socket.close();
    }
  }

  function clearTimers() {
    if (pingTimer) {
      clearInterval(pingTimer);
      pingTimer = null;
    }
    if (driftTimer) {
      clearInterval(driftTimer);
      driftTimer = null;
    }
  }

  function sendPing() {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify({ type: 'ping', clientTime: Date.now() }));
    }
  }

  function sendSync(payload) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify(payload));
    }
  }

  function expectedTargetPosition(state) {
    if (!state) return 0;
    if (!state.isPlaying) return state.position || 0;
    const serverNowEstimate = Date.now() + clockOffsetMs;
    const elapsedSeconds = Math.max(0, (serverNowEstimate - state.updatedAt) / 1000);
    return (state.position || 0) + elapsedSeconds;
  }

  function applyRemoteGuard(fn) {
    isApplyingRemote = true;
    if (remoteGuardTimer) clearTimeout(remoteGuardTimer);
    try {
      fn();
    } finally {
      remoteGuardTimer = window.setTimeout(() => {
        isApplyingRemote = false;
      }, 300);
    }
  }

  function handleSyncMessage(msg) {
    if (msg.type === 'pong' && typeof msg.serverNow === 'number' && typeof msg.clientTime === 'number') {
      const rtt = Math.max(0, Date.now() - msg.clientTime);
      clockOffsetMs = msg.serverNow + rtt / 2 - Date.now();
      return;
    }

    if (typeof msg.peerCount === 'number') {
      peerPill.textContent = `${msg.peerCount} watching`;
    }

    if (msg.type === 'peer_count') {
      return;
    }

    if (typeof msg.isHost === 'boolean') {
      isHost = msg.isHost;
    }
    if (msg.controllerMode) {
      controllerMode = msg.controllerMode;
    }
    updatePermissionUi();

    if (typeof msg.serverNow === 'number' && clockOffsetMs === 0) {
      // Seed initial offset before first ping/pong completes.
      clockOffsetMs = msg.serverNow - Date.now();
    }

    if (msg.type === 'error') {
      // Snap back to authoritative state if a restricted action was attempted.
      if (msg.currentFile !== undefined) {
        latestState = msg;
        applyRoomState(latestState, { forceSeek: true });
      }
      return;
    }

    if (msg.type === 'controller_mode') {
      if (msg.currentFile !== undefined) {
        latestState = msg;
      }
      return;
    }

    latestState = {
      currentFile: msg.currentFile ?? null,
      isPlaying: Boolean(msg.isPlaying),
      position: Number(msg.position || 0),
      updatedAt: Number(msg.updatedAt || Date.now()),
      controllerMode,
    };

    const forceSeek = msg.type === 'state' || msg.type === 'load' || msg.type === 'seek';
    applyRoomState(latestState, { forceSeek });
  }

  function applyRoomState(state, { forceSeek = false } = {}) {
    if (!state.currentFile) {
      loadedFile = null;
      playerPlaceholder.classList.remove('hidden');
      autoplayBanner.classList.add('hidden');
      nowPlayingLabel.textContent = 'No video selected';
      resyncBtn.disabled = true;
      driftLabel.textContent = 'Idle';
      applyRemoteGuard(() => {
        videoPlayer.pause();
        videoPlayer.removeAttribute('src');
        videoPlayer.load();
      });
      renderFileList();
      return;
    }

    playerPlaceholder.classList.add('hidden');
    resyncBtn.disabled = false;
    nowPlayingLabel.textContent = state.currentFile;

    const targetPos = expectedTargetPosition(state);
    const fileChanged = loadedFile !== state.currentFile;

    if (fileChanged) {
      loadedFile = state.currentFile;
      renderFileList();
      const streamUrl = buildApiUrl('/api/stream', { path: state.currentFile });

      applyRemoteGuard(() => {
        videoPlayer.src = streamUrl;
      });

      const onMetaLoaded = () => {
        videoPlayer.removeEventListener('loadedmetadata', onMetaLoaded);
        applyRemoteGuard(() => {
          if (targetPos > 0.1) {
            videoPlayer.currentTime = targetPos;
          }
          syncPlayPauseState(state.isPlaying);
        });
      };
      videoPlayer.addEventListener('loadedmetadata', onMetaLoaded);
      return;
    }

    if (videoPlayer.readyState >= 1) {
      const drift = Math.abs(videoPlayer.currentTime - targetPos);
      if (forceSeek || drift > DRIFT_THRESHOLD_SECONDS) {
        applyRemoteGuard(() => {
          videoPlayer.currentTime = targetPos;
        });
      }
      driftLabel.textContent = `Drift ${Math.round(drift * 1000)}ms`;
    }

    applyRemoteGuard(() => {
      syncPlayPauseState(state.isPlaying);
    });
  }

  function syncPlayPauseState(shouldPlay) {
    if (shouldPlay) {
      if (videoPlayer.paused) {
        const playPromise = videoPlayer.play();
        if (playPromise && typeof playPromise.catch === 'function') {
          playPromise.catch(() => {
            autoplayBanner.classList.remove('hidden');
          });
        }
      }
      autoplayBanner.classList.add('hidden');
    } else if (!videoPlayer.paused) {
      videoPlayer.pause();
      autoplayBanner.classList.add('hidden');
    }
  }

  function checkPlaybackDrift() {
    if (!latestState || !latestState.currentFile || !latestState.isPlaying) return;
    if (videoPlayer.readyState < 1 || videoPlayer.paused) return;

    const targetPos = expectedTargetPosition(latestState);
    const drift = Math.abs(videoPlayer.currentTime - targetPos);
    driftLabel.textContent = `Drift ${Math.round(drift * 1000)}ms`;

    if (drift > DRIFT_THRESHOLD_SECONDS) {
      applyRemoteGuard(() => {
        videoPlayer.currentTime = targetPos;
      });
    }
  }

  joinPlaybackBtn.addEventListener('click', () => {
    autoplayBanner.classList.add('hidden');
    if (latestState) {
      const targetPos = expectedTargetPosition(latestState);
      applyRemoteGuard(() => {
        if (videoPlayer.readyState >= 1) {
          videoPlayer.currentTime = targetPos;
        }
        videoPlayer.play().catch(() => {});
      });
    }
  });

  resyncBtn.addEventListener('click', () => {
    if (latestState) {
      applyRoomState(latestState, { forceSeek: true });
    }
  });

  // Local <video> event handlers -> broadcast if permitted, otherwise snap back.
  videoPlayer.addEventListener('play', () => {
    if (isApplyingRemote || !latestState?.currentFile) return;
    if (!canControl()) {
      applyRoomState(latestState, { forceSeek: true });
      return;
    }
    sendSync({ type: 'play', position: videoPlayer.currentTime });
  });

  videoPlayer.addEventListener('pause', () => {
    if (isApplyingRemote || !latestState?.currentFile) return;
    // Browsers fire pause right at video end; ignore if ended naturally.
    if (videoPlayer.ended) return;
    if (!canControl()) {
      applyRoomState(latestState, { forceSeek: true });
      return;
    }
    sendSync({ type: 'pause', position: videoPlayer.currentTime });
  });

  videoPlayer.addEventListener('seeked', () => {
    if (isApplyingRemote || !latestState?.currentFile) return;
    if (!canControl()) {
      applyRoomState(latestState, { forceSeek: true });
      return;
    }
    sendSync({ type: 'seek', position: videoPlayer.currentTime });
  });

  bootstrap();
})();
