'use strict';

/* MacKVM web client.
 *
 * Runs in Microsoft Edge (or Chrome) on the Windows laptop. It receives the Mac's screen
 * as low-latency H.264, decodes it with WebCodecs (hardware accelerated), draws it on a
 * canvas, and sends keyboard and mouse input back over the same WebSocket.
 * The wire format is documented in mac/Sources/MacKVM/ClientSession.swift.
 */
(() => {
  const PROTOCOL_VERSION = 1;
  const DEFAULT_PORT = 7878;
  const MSG = { VIDEO: 0x01, AUDIO: 0x02, MOVE: 0x10, BUTTON: 0x11, WHEEL: 0x12, KEY: 0x13, MEDIA: 0x14, ACK: 0x20 };
  const isWindows = /Win/i.test(navigator.userAgentData?.platform || navigator.platform || '');
  const servedByMac = location.protocol === 'http:' || location.protocol === 'https:';
  // Opened by the Windows launcher, which relays the Mac through http://localhost.
  const viaLocalRelay = servedByMac && /^(localhost|127\.0\.0\.1|\[::1\])$/.test(location.hostname);

  const $ = (id) => document.getElementById(id);
  const canvas = $('screen');
  const ctx = canvas.getContext('2d', { alpha: false, desynchronized: true });
  const menuEl = $('menu');

  // ---------------------------------------------------------------- preferences

  const prefs = (() => {
    const defaults = { host: '', code: '', layout: 'mac', scroll: 1, stats: false, audio: true, clipboard: true, autoFullscreen: true };
    try {
      return Object.assign(defaults, JSON.parse(localStorage.getItem('mackvm.prefs') || '{}'));
    } catch {
      return defaults;
    }
  })();
  const savePrefs = () => {
    try { localStorage.setItem('mackvm.prefs', JSON.stringify(prefs)); } catch { /* private mode */ }
  };

  // ---------------------------------------------------------------- state

  const state = {
    ws: null,
    wantConnected: false,
    everWelcomed: false,
    welcomed: false,
    fatal: false,
    streaming: false,
    info: null,
    hostName: 'Mac',
    reconnectTimer: 0,
    reconnectDelay: 1000,
    pingTimer: 0,
    rtt: null,
    lastClipboard: null,
    pendingClipboard: null,
    fullscreenOffered: false,
    swallowButton: -1,
  };
  const video = { decoder: null, config: null, waitingKey: true, lastReset: 0, resetPending: false, errors: 0, frames: 0, bytes: 0 };
  let audio = null;
  const downCodes = new Map();  // physical KeyboardEvent.code -> macOS keycode that was sent
  const pressedButtons = new Set();  // mouse buttons pressed on the picture
  const wheelRest = { x: 0, y: 0 };

  // ---------------------------------------------------------------- startup

  function init() {
    for (const select of [$('layout'), $('m-layout')]) {
      for (const [id, layout] of Object.entries(MODIFIER_LAYOUTS)) {
        select.add(new Option(layout.label, id));
      }
      select.value = prefs.layout in MODIFIER_LAYOUTS ? prefs.layout : 'mac';
    }
    $('host').value = viaLocalRelay ? location.host : (prefs.host || (servedByMac ? location.host : ''));
    $('host-row').hidden = viaLocalRelay;  // the Windows launcher already found the Mac
    $('code').value = prefs.code;
    $('code-row').hidden = !prefs.code;    // only asked for when the Mac wants it
    $('auto-fullscreen').checked = prefs.autoFullscreen;

    bindUI();
    bindInput();

    if (!window.isSecureContext || typeof window.VideoDecoder === 'undefined') {
      showSetup();
      return;
    }
    if ($('host').value) {
      connect();  // a direct cable needs no access code: go straight to the Mac
    } else {
      showConnect();
    }
  }

  function showSetup() {
    const origin = location.origin && location.origin !== 'null' ? location.origin : `http://Mac-mini.local:${DEFAULT_PORT}`;
    $('setup-reason').textContent = window.isSecureContext
      ? 'This browser cannot decode video with WebCodecs. Use Microsoft Edge or Google Chrome.'
      : 'Install MacKVM on this PC once. After that it finds your Mac on the cable by itself.';
    $('origin-text').textContent = origin;
    if (!servedByMac) {
      $('dl-setup').removeAttribute('href');
      $('dl-ps1').removeAttribute('href');
    }
    $('connect').hidden = true;
    $('setup').hidden = false;
    // Offer the native Windows app when this Mac build includes it.
    if (servedByMac) {
      fetch('MacKVM-x64.exe', { method: 'HEAD' }).then((r) => { if (r.ok) $('native-app').hidden = false; }).catch(() => {});
    }
  }

  // ---------------------------------------------------------------- UI helpers

  function showConnect(error) {
    $('connect').hidden = false;
    $('toolbar').hidden = true;
    $('stage-message').hidden = true;
    $('connect-error').hidden = !error;
    $('connect-error').textContent = error || '';
    setTimeout(() => (!$('code-row').hidden ? $('code') : $('host-row').hidden ? $('connect-form').querySelector('button') : $('host')).focus(), 0);
  }

  function showStageMessage(text, spinner = true) {
    $('connect').hidden = true;
    $('toolbar').hidden = false;
    $('stage-message').hidden = false;
    $('stage-message').querySelector('.spinner').hidden = !spinner;
    $('stage-text').textContent = text;
    updateToolbar();
  }

  function hideStageMessage() {
    $('stage-message').hidden = true;
  }

  let toastTimer = 0;
  function toast(text, ms = 4000) {
    const el = $('toast');
    el.textContent = text;
    el.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => (el.hidden = true), ms);
  }

  function showBanner(text) {
    $('banner').textContent = text;
    $('banner').hidden = false;
  }

  function updateToolbar() {
    const dot = $('tb-dot');
    dot.className = 'dot' + (state.streaming ? ' ok' : state.ws ? ' warn' : '');
    $('tb-title').textContent = state.streaming ? `Connected to ${state.hostName}`
      : state.welcomed ? `Connected to ${state.hostName}, not streaming` : state.ws ? 'Connecting…' : 'Disconnected';
    const i = state.info;
    $('tb-detail').textContent = state.streaming && i ? `${i.width}×${i.height} · ${i.fps} fps · ${i.source}` : '';
    $('tb-fullscreen').textContent = document.fullscreenElement ? 'Exit Fullscreen' : 'Fullscreen';
    $('m-fullscreen').textContent = document.fullscreenElement ? 'Exit Fullscreen' : 'Fullscreen';
  }

  function bindUI() {
    $('connect-form').addEventListener('submit', (e) => {
      e.preventDefault();
      if (!viaLocalRelay) prefs.host = $('host').value.trim();
      prefs.code = $('code').value.trim();
      prefs.layout = $('layout').value;
      prefs.autoFullscreen = $('auto-fullscreen').checked;
      savePrefs();
      ensureAudio();  // created inside the click, so autoplay rules allow it
      state.fullscreenOffered = false;
      connect();
      if (prefs.autoFullscreen) {
        state.fullscreenOffered = true;
        enterFullscreen();
      }
    });
    $('stage-cancel').addEventListener('click', disconnect);
    $('tb-disconnect').addEventListener('click', disconnect);
    $('m-disconnect').addEventListener('click', () => { menuEl.close(); disconnect(); });
    $('tb-fullscreen').addEventListener('click', toggleFullscreen);
    $('m-fullscreen').addEventListener('click', () => { menuEl.close(); toggleFullscreen(); });
    $('tb-menu').addEventListener('click', openMenu);

    $('m-layout').addEventListener('change', (e) => { prefs.layout = e.target.value; $('layout').value = prefs.layout; savePrefs(); });
    $('m-scroll').addEventListener('input', (e) => { prefs.scroll = Number(e.target.value); $('m-scroll-value').textContent = `${prefs.scroll}×`; savePrefs(); });
    $('m-audio').addEventListener('change', (e) => { prefs.audio = e.target.checked; savePrefs(); if (prefs.audio) ensureAudio(); });
    $('m-clipboard').addEventListener('change', (e) => { prefs.clipboard = e.target.checked; savePrefs(); });
    $('m-stats').addEventListener('change', (e) => { prefs.stats = e.target.checked; savePrefs(); $('stats').hidden = !prefs.stats; });
    for (const button of menuEl.querySelectorAll('[data-combo]')) {
      button.addEventListener('click', () => { menuEl.close(); sendCombo(button.dataset.combo); });
    }
    menuEl.addEventListener('close', () => canvas.focus());

    document.addEventListener('fullscreenchange', () => {
      const fs = !!document.fullscreenElement;
      document.body.classList.toggle('fullscreen', fs);
      if (!fs) {
        navigator.keyboard?.unlock?.();
        releaseKeys(true);
      }
      updateToolbar();
    });
    window.addEventListener('blur', () => releaseKeys(true));
    document.addEventListener('visibilitychange', () => { if (document.hidden) releaseKeys(true); });
    window.addEventListener('focus', syncClipboardToMac);
  }

  function openMenu() {
    if (menuEl.open) return;
    const i = state.info;
    $('menu-info').textContent = i ? `${state.hostName} · ${i.width}×${i.height} · ${i.source}` : state.hostName;
    $('m-layout').value = prefs.layout;
    $('m-scroll').value = prefs.scroll;
    $('m-scroll-value').textContent = `${prefs.scroll}×`;
    $('m-audio').checked = prefs.audio;
    $('m-clipboard').checked = prefs.clipboard;
    $('m-stats').checked = prefs.stats;
    updateToolbar();
    menuEl.showModal();
  }

  async function enterFullscreen() {
    try {
      if (!document.fullscreenElement) await document.documentElement.requestFullscreen({ navigationUI: 'hide' });
    } catch (e) {
      toast(`Fullscreen was blocked: ${e.message}`);
      return;
    }
    if (navigator.keyboard?.lock) {
      try {
        await navigator.keyboard.lock();
      } catch {
        toast('Keyboard capture was not allowed, so Win and Alt+Tab stay with Windows.', 6000);
      }
    }
    canvas.focus();
  }

  function toggleFullscreen() {
    if (document.fullscreenElement) document.exitFullscreen();
    else enterFullscreen();
  }

  // ---------------------------------------------------------------- connection

  function normalizeHost(value) {
    let h = value.trim().replace(/^(https?|wss?):\/\//i, '').replace(/\/.*$/, '');
    if (!h) return '';
    if (h.startsWith('[')) return h.includes(']:') ? h : `${h}:${DEFAULT_PORT}`;
    if ((h.match(/:/g) || []).length > 1) return `[${h}]:${DEFAULT_PORT}`;  // bare IPv6
    return h.includes(':') ? h : `${h}:${DEFAULT_PORT}`;
  }

  function clientName() {
    const brands = navigator.userAgentData?.brands?.map((b) => b.brand) || [];
    const browser = brands.find((b) => /Edge|Chrome|Opera|Brave/.test(b)) || 'Browser';
    const platform = navigator.userAgentData?.platform || navigator.platform || 'PC';
    return `${platform} · ${browser.replace('Microsoft ', '').replace('Google ', '')}`;
  }

  function connect() {
    clearTimeout(state.reconnectTimer);
    const host = normalizeHost(viaLocalRelay ? location.host : (prefs.host || $('host').value));
    if (!host) {
      showConnect('Enter the Mac address.');
      return;
    }
    if (state.ws) {
      const old = state.ws;
      state.ws = null;
      old.close();
    }
    state.wantConnected = true;
    state.fatal = false;
    showStageMessage(`Connecting to ${host}…`);

    let socket;
    try {
      socket = new WebSocket(`ws://${host}/ws`);
    } catch (e) {
      showConnect(`Invalid address “${host}”: ${e.message}`);
      return;
    }
    socket.binaryType = 'arraybuffer';
    state.ws = socket;
    socket.onopen = () => {
      if (socket !== state.ws) return;
      const dpr = window.devicePixelRatio || 1;
      sendJSON({
        t: 'hello', v: PROTOCOL_VERSION, code: prefs.code,
        width: Math.round(screen.width * dpr), height: Math.round(screen.height * dpr), scale: dpr,
        name: clientName(),
      });
    };
    socket.onmessage = (ev) => {
      if (socket !== state.ws) return;
      if (typeof ev.data === 'string') {
        let msg;
        try { msg = JSON.parse(ev.data); } catch { return; }
        onControl(msg);
      } else {
        onBinary(ev.data);
      }
    };
    socket.onclose = () => {
      if (socket === state.ws) onSocketClosed(host);
    };
  }

  function disconnect() {
    state.wantConnected = false;
    clearTimeout(state.reconnectTimer);
    const ws = state.ws;
    state.ws = null;
    if (ws) ws.close();
    teardownSession();
    if (document.fullscreenElement) document.exitFullscreen();
    showConnect();
  }

  function onSocketClosed(host) {
    state.ws = null;
    teardownSession();
    if (state.fatal || !state.wantConnected) {
      if (!state.fatal) showConnect();
      return;
    }
    if (!state.everWelcomed) {
      showConnect(`Could not reach the Mac at ${host}. Check that MacKVM is running on the Mac, the cable is connected, and the address is right.`);
      return;
    }
    const delay = state.reconnectDelay;
    state.reconnectDelay = Math.min(delay * 1.6, 8000);
    showStageMessage('Connection to the Mac lost. Reconnecting…');
    state.reconnectTimer = setTimeout(connect, delay);
  }

  function teardownSession() {
    state.streaming = false;
    state.welcomed = false;
    state.info = null;
    document.body.classList.remove('streaming');
    clearInterval(state.pingTimer);
    downCodes.clear();
    pressedButtons.clear();
    closeDecoder();
    video.config = null;
    $('banner').hidden = true;
    $('stats').hidden = true;
    updateToolbar();
  }

  function sendJSON(obj) {
    const ws = state.ws;
    if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(obj));
  }

  function sendBinary(buffer) {
    const ws = state.ws;
    if (ws && ws.readyState === WebSocket.OPEN) ws.send(buffer);
  }

  function onControl(msg) {
    switch (msg.t) {
      case 'welcome':
        state.hostName = msg.host || 'Mac';
        state.everWelcomed = true;
        state.welcomed = true;
        updateToolbar();
        state.reconnectDelay = 1000;
        document.title = `${state.hostName} · MacKVM`;
        showStageMessage(`Starting the stream from ${state.hostName}…`);
        clearInterval(state.pingTimer);
        state.pingTimer = setInterval(() => sendJSON({ t: 'ping', ts: performance.now() }), 1000);
        break;
      case 'streaming':
        state.info = msg;
        state.streaming = true;
        document.body.classList.add('streaming');
        $('banner').hidden = true;
        $('stats').hidden = !prefs.stats;
        updateToolbar();
        if (msg.injecting === false) toast('The Mac runs with --no-inject: input is only logged, not applied.', 6000);
        syncClipboardToMac();
        break;
      case 'video-config':
        configureDecoder(msg);
        break;
      case 'status':
        if (msg.level === 'error') {
          showBanner(msg.message);
          hideStageMessage();
        } else {
          toast(msg.message);
        }
        break;
      case 'error':
        state.fatal = true;
        if (msg.reason === 'code-required' || msg.reason === 'wrong-code') {
          $('code-row').hidden = false;
          if (msg.reason === 'wrong-code') { prefs.code = ''; savePrefs(); }
        }
        showConnect(msg.message);
        break;
      case 'pong':
        state.rtt = performance.now() - msg.ts;
        break;
      case 'clipboard':
        receiveClipboard(msg.text);
        break;
    }
  }

  // ---------------------------------------------------------------- video

  function base64ToBytes(b64) {
    const bin = atob(b64);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  }

  function configureDecoder(msg) {
    video.config = {
      codec: msg.codec,
      codedWidth: msg.width,
      codedHeight: msg.height,
      description: base64ToBytes(msg.description),
      optimizeForLatency: true,
    };
    if (canvas.width !== msg.width || canvas.height !== msg.height) {
      canvas.width = msg.width;
      canvas.height = msg.height;
    }
    try {
      createDecoder();
    } catch (e) {
      showBanner(`The video decoder could not start: ${e.message}`);
      return;
    }
    VideoDecoder.isConfigSupported(video.config).then((support) => {
      if (!support.supported) {
        showBanner(`This browser cannot decode ${msg.codec} at ${msg.width}×${msg.height}. On the Mac, choose Display → Native pixels or a smaller resolution.`);
      }
    }).catch(() => {});
  }

  function createDecoder() {
    closeDecoder();
    const decoder = new VideoDecoder({
      output: drawFrame,
      error: (e) => {
        console.warn('Decoder error', e);
        if (video.decoder === decoder) {
          video.decoder = null;
          scheduleDecoderReset();
        }
      },
    });
    decoder.configure(video.config);
    video.decoder = decoder;
    video.waitingKey = true;
  }

  function closeDecoder() {
    if (video.decoder && video.decoder.state !== 'closed') {
      try { video.decoder.close(); } catch { /* already closed */ }
    }
    video.decoder = null;
  }

  function scheduleDecoderReset() {
    if (video.resetPending) return;
    video.resetPending = true;
    video.errors++;
    const wait = Math.max(0, 500 - (performance.now() - video.lastReset));
    setTimeout(() => {
      video.resetPending = false;
      video.lastReset = performance.now();
      if (!video.config || !state.ws || video.decoder) return;
      try {
        createDecoder();
        requestKeyframe();
      } catch (e) {
        showBanner(`The video decoder failed: ${e.message}`);
      }
    }, wait);
  }

  function requestKeyframe() {
    sendJSON({ t: 'keyframe' });
  }

  function drawFrame(frame) {
    try {
      if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
        canvas.width = frame.displayWidth;
        canvas.height = frame.displayHeight;
      }
      ctx.drawImage(frame, 0, 0);
    } finally {
      frame.close();
    }
    video.frames++;
    if (!$('stage-message').hidden && state.streaming) hideStageMessage();
  }

  function onBinary(buffer) {
    const view = new DataView(buffer);
    const type = view.getUint8(0);
    if (type === MSG.VIDEO && buffer.byteLength > 14) {
      const flags = view.getUint8(1);
      const seq = view.getUint32(2, true);
      const timestamp = view.getFloat64(6, true);
      sendAck(seq);
      video.bytes += buffer.byteLength;
      const decoder = video.decoder;
      if (decoder && decoder.state === 'closed') {
        // Closed by the browser (GPU reset, codec reclaimed while hidden, ...): rebuild it.
        video.decoder = null;
        scheduleDecoderReset();
        return;
      }
      if (!decoder || decoder.state !== 'configured') return;
      const key = (flags & 1) === 1;
      if (!key && video.waitingKey) return;
      if (key) video.waitingKey = false;
      try {
        decoder.decode(new EncodedVideoChunk({ type: key ? 'key' : 'delta', timestamp, data: new Uint8Array(buffer, 14) }));
      } catch (e) {
        console.warn('decode() threw', e);
        video.decoder = null;
        scheduleDecoderReset();
      }
    } else if (type === MSG.AUDIO && buffer.byteLength > 10 && prefs.audio) {
      const channels = view.getUint8(1) || 2;
      const rate = view.getUint32(2, true) || 48000;
      ensureAudio()?.push(new Int16Array(buffer, 10, (buffer.byteLength - 10) >> 1), channels, rate);
    }
  }

  function sendAck(seq) {
    const b = new DataView(new ArrayBuffer(5));
    b.setUint8(0, MSG.ACK);
    b.setUint32(1, seq, true);
    sendBinary(b.buffer);
  }

  // ---------------------------------------------------------------- audio

  class AudioPlayer {
    constructor() {
      this.ctx = new AudioContext({ latencyHint: 'interactive', sampleRate: 48000 });
      this.gain = this.ctx.createGain();
      this.gain.connect(this.ctx.destination);
      this.next = 0;
    }

    push(pcm, channels, rate) {
      const ctx = this.ctx;
      if (ctx.state !== 'running') return;
      const frames = Math.floor(pcm.length / channels);
      if (!frames) return;
      const buffer = ctx.createBuffer(channels, frames, rate);
      for (let c = 0; c < channels; c++) {
        const out = buffer.getChannelData(c);
        for (let i = 0; i < frames; i++) out[i] = pcm[i * channels + c] / 32768;
      }
      const source = ctx.createBufferSource();
      source.buffer = buffer;
      source.connect(this.gain);
      // Small jitter buffer; resynchronise if we drift too far ahead or fall behind.
      const now = ctx.currentTime;
      if (this.next < now + 0.01 || this.next > now + 0.25) this.next = now + 0.05;
      source.start(this.next);
      this.next += buffer.duration;
    }

    resume() {
      if (this.ctx.state === 'suspended') this.ctx.resume().catch(() => {});
    }
  }

  function ensureAudio() {
    if (!prefs.audio) return null;
    if (!audio) {
      try { audio = new AudioPlayer(); } catch (e) { console.warn('Audio unavailable', e); return null; }
    }
    audio.resume();
    return audio;
  }

  // ---------------------------------------------------------------- clipboard

  async function syncClipboardToMac() {
    if (!prefs.clipboard || !state.streaming || !document.hasFocus() || !navigator.clipboard) return;
    if (state.pendingClipboard !== null) {
      const text = state.pendingClipboard;
      state.pendingClipboard = null;
      try {
        await navigator.clipboard.writeText(text);
        state.lastClipboard = text;
      } catch { /* not focused */ }
    }
    try {
      const text = await navigator.clipboard.readText();
      if (text && text !== state.lastClipboard) {
        state.lastClipboard = text;
        sendJSON({ t: 'clipboard', text });
      }
    } catch { /* permission not granted */ }
  }

  function receiveClipboard(text) {
    if (!prefs.clipboard || typeof text !== 'string' || !navigator.clipboard) return;
    state.lastClipboard = text;
    if (document.hasFocus()) {
      navigator.clipboard.writeText(text).catch(() => { state.pendingClipboard = text; });
    } else {
      state.pendingClipboard = text;
    }
  }

  // ---------------------------------------------------------------- input

  function inputEnabled() {
    return state.streaming && !menuEl.open;
  }

  /** Pointer position as 0..65535 across the video picture (object-fit: contain). */
  function mapPointer(e) {
    const rect = canvas.getBoundingClientRect();
    const vw = canvas.width || 1, vh = canvas.height || 1;
    const scale = Math.min(rect.width / vw, rect.height / vh);
    const w = vw * scale, h = vh * scale;
    const left = rect.left + (rect.width - w) / 2, top = rect.top + (rect.height - h) / 2;
    const x = Math.min(1, Math.max(0, (e.clientX - left) / w));
    const y = Math.min(1, Math.max(0, (e.clientY - top) / h));
    return [Math.round(x * 65535), Math.round(y * 65535)];
  }

  function sendMove(x, y) {
    const b = new DataView(new ArrayBuffer(5));
    b.setUint8(0, MSG.MOVE);
    b.setUint16(1, x, true);
    b.setUint16(3, y, true);
    sendBinary(b.buffer);
  }

  function sendButton(button, down, x, y) {
    const b = new DataView(new ArrayBuffer(7));
    b.setUint8(0, MSG.BUTTON);
    b.setUint8(1, button);
    b.setUint8(2, down ? 1 : 0);
    b.setUint16(3, x, true);
    b.setUint16(5, y, true);
    sendBinary(b.buffer);
  }

  function sendWheel(dx, dy) {
    const b = new DataView(new ArrayBuffer(5));
    b.setUint8(0, MSG.WHEEL);
    b.setInt16(1, dx, true);
    b.setInt16(3, dy, true);
    sendBinary(b.buffer);
  }

  function sendKey(down, isRepeat, keycode) {
    const b = new DataView(new ArrayBuffer(5));
    b.setUint8(0, MSG.KEY);
    b.setUint8(1, down ? 1 : 0);
    b.setUint8(2, isRepeat ? 1 : 0);
    b.setUint16(3, keycode, true);
    sendBinary(b.buffer);
  }

  function sendMedia(down, key) {
    sendBinary(new Uint8Array([MSG.MEDIA, down ? 1 : 0, key]).buffer);
  }

  function sendCombo(spec) {
    const keys = spec.split('+').map((k) => COMBO_KEYS[k]).filter((k) => k !== undefined);
    setTimeout(() => {
      for (const k of keys) sendKey(true, false, k);
      for (const k of keys.slice().reverse()) sendKey(false, false, k);
    }, 60);
  }

  function releaseKeys(notifyMac) {
    if (!state.ws) return;
    for (const keycode of downCodes.values()) sendKey(false, false, keycode);
    downCodes.clear();
    pressedButtons.clear();
    clearPendingCtrl();
    if (notifyMac) sendJSON({ t: 'release-all' });
  }

  function remapCode(code) {
    const layout = MODIFIER_LAYOUTS[prefs.layout] || MODIFIER_LAYOUTS.mac;
    return layout.swap[code] || code;
  }

  function isMenuHotkey(e) {
    return e.code === 'KeyM' && e.ctrlKey && e.altKey && e.shiftKey;
  }

  // On Windows, AltGr arrives as a fake Left Ctrl immediately followed by Right Alt.
  // Hold Left Ctrl for a few milliseconds so AltGr does not become Ctrl+Option or Ctrl+Command.
  let pendingCtrl = null;
  let altGrHeld = false;

  function clearPendingCtrl() {
    if (pendingCtrl) clearTimeout(pendingCtrl.timer);
    pendingCtrl = null;
  }

  function pressKey(code, isRepeat) {
    const keycode = MAC_KEYCODES[remapCode(code)];
    if (keycode === undefined) return;
    downCodes.set(code, keycode);
    sendKey(true, isRepeat, keycode);
  }

  function onKeyDown(e) {
    if (!state.streaming) return;
    if (isMenuHotkey(e)) {
      e.preventDefault();
      if (!e.repeat) {
        releaseKeys(true);
        openMenu();
      }
      return;
    }
    if (menuEl.open) return;
    e.preventDefault();
    e.stopPropagation();
    audio?.resume();

    const code = e.code;
    if (code in MEDIA_KEYS) {
      if (!e.repeat) sendMedia(true, MEDIA_KEYS[code]);
      return;
    }
    if (isWindows && code === 'ControlLeft' && !e.repeat) {
      clearPendingCtrl();
      pendingCtrl = { timeStamp: e.timeStamp, timer: setTimeout(() => { pendingCtrl = null; pressKey('ControlLeft', false); }, 10) };
      return;
    }
    if (isWindows && code === 'AltRight' && pendingCtrl && Math.abs(e.timeStamp - pendingCtrl.timeStamp) < 5) {
      clearPendingCtrl();
      altGrHeld = true;
      downCodes.set(code, MAC_KEYCODES.AltRight);  // AltGr = Option, the Mac's key for special characters
      sendKey(true, false, MAC_KEYCODES.AltRight);
      return;
    }
    if (pendingCtrl) {
      // Another key while Ctrl is held: it was a real Ctrl press.
      clearPendingCtrl();
      pressKey('ControlLeft', false);
    }
    if (code === 'ControlLeft' && altGrHeld && e.repeat) return;
    pressKey(code, e.repeat && downCodes.has(code));
  }

  function onKeyUp(e) {
    if (!state.streaming) return;
    if (menuEl.open && !downCodes.has(e.code)) return;
    e.preventDefault();
    const code = e.code;
    if (code in MEDIA_KEYS) {
      sendMedia(false, MEDIA_KEYS[code]);
      return;
    }
    if (code === 'ControlLeft' && pendingCtrl) {
      // A quick tap of Ctrl on its own.
      clearPendingCtrl();
      pressKey('ControlLeft', false);
    }
    if (code === 'AltRight') altGrHeld = false;
    if (code === 'ControlLeft' && !downCodes.has(code)) return;  // the fake Ctrl of AltGr
    let keycode = downCodes.get(code);
    if (keycode === undefined && code === 'PrintScreen') {
      // Windows only reports Print Screen on release.
      keycode = MAC_KEYCODES[remapCode(code)];
      sendKey(true, false, keycode);
    }
    if (keycode === undefined) return;
    downCodes.delete(code);
    sendKey(false, false, keycode);
  }

  function bindInput() {
    window.addEventListener('keydown', onKeyDown, true);
    window.addEventListener('keyup', onKeyUp, true);

    canvas.addEventListener('pointermove', (e) => {
      if (!inputEnabled()) return;
      const [x, y] = mapPointer(e);
      sendMove(x, y);
    });
    canvas.addEventListener('mousedown', (e) => {
      e.preventDefault();
      canvas.focus();
      audio?.resume();
      if (!inputEnabled()) return;
      // The first click after an automatic connection only enters fullscreen.
      if (prefs.autoFullscreen && !state.fullscreenOffered && !document.fullscreenElement) {
        state.fullscreenOffered = true;
        state.swallowButton = e.button;
        enterFullscreen();
        return;
      }
      const [x, y] = mapPointer(e);
      pressedButtons.add(e.button);
      sendButton(e.button, true, x, y);
    });
    // Listen on window so a drag that ends outside the picture still releases the button.
    window.addEventListener('mouseup', (e) => {
      if (e.button === 3 || e.button === 4) e.preventDefault();  // no browser back/forward
      if (e.button === state.swallowButton) {
        state.swallowButton = -1;
        return;
      }
      if (!pressedButtons.delete(e.button)) return;
      const [x, y] = mapPointer(e);
      sendButton(e.button, false, x, y);
    });
    canvas.addEventListener('auxclick', (e) => e.preventDefault());
    canvas.addEventListener('contextmenu', (e) => e.preventDefault());
    canvas.addEventListener('dragstart', (e) => e.preventDefault());
    canvas.addEventListener('wheel', (e) => {
      e.preventDefault();
      if (!inputEnabled()) return;
      const unit = e.deltaMode === 1 ? 40 : e.deltaMode === 2 ? 800 : 1;
      wheelRest.x += e.deltaX * unit * prefs.scroll;
      wheelRest.y += e.deltaY * unit * prefs.scroll;
      const dx = Math.trunc(wheelRest.x), dy = Math.trunc(wheelRest.y);
      if (!dx && !dy) return;
      wheelRest.x -= dx;
      wheelRest.y -= dy;
      sendWheel(Math.max(-32767, Math.min(32767, dx)), Math.max(-32767, Math.min(32767, dy)));
    }, { passive: false });
  }

  // ---------------------------------------------------------------- statistics

  setInterval(() => {
    const fps = video.frames, mbps = (video.bytes * 8) / 1e6;
    video.frames = 0;
    video.bytes = 0;
    if (!prefs.stats || !state.streaming) return;
    const i = state.info || {};
    $('stats').textContent =
      `${i.width}×${i.height}  ${fps} fps\n` +
      `${mbps.toFixed(1)} Mb/s\n` +
      `RTT ${state.rtt == null ? '–' : state.rtt.toFixed(1) + ' ms'}\n` +
      `decode queue ${video.decoder ? video.decoder.decodeQueueSize : '–'}`;
  }, 1000);

  // Exposed for debugging from the console.
  window.mackvm = { state, video, prefs, connect, disconnect };

  init();
})();
