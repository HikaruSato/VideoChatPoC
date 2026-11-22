const byId = (id) => document.getElementById(id);
const room = byId('room');
const status = byId('status');
const local = byId('local');
const remote = byId('remote');
const mic = byId('mic');
const camera = byId('camera');
const end = byId('end');
const stun = new URLSearchParams(location.search).get('stun') ?? 'stun:stun.cloudflare.com:3478';
let call;

function updateControls() {
  byId('start').disabled = Boolean(call);
  room.disabled = Boolean(call);
  byId('generate').disabled = Boolean(call);
  end.disabled = !call;
  for (const [button, kind, name] of [[mic, 'audio', 'マイク'], [camera, 'video', 'カメラ']]) {
    const track = call?.stream?.getTracks().find((item) => item.kind === kind);
    button.disabled = !track;
    button.setAttribute('aria-pressed', String(track?.enabled === false));
    button.textContent = `${name}を${track?.enabled === false ? 'オン' : 'オフ'}`;
  }
}

function finish(current, reason) {
  if (call !== current) return;
  call = undefined;
  clearTimeout(current.timer);
  if (current.socket?.readyState === WebSocket.OPEN) {
    current.socket.send(JSON.stringify({ type: 'leave' }));
  }
  current.socket?.close();
  current.pc?.close();
  current.stream?.getTracks().forEach((track) => track.stop());
  local.srcObject = null;
  remote.srcObject = null;
  status.textContent = reason;
  updateControls();
}

function deadline(current, ms, reason) {
  clearTimeout(current.timer);
  current.timer = setTimeout(() => finish(current, reason), ms);
}

byId('generate').onclick = () => {
  room.value = Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) =>
    byte.toString(16).padStart(2, '0')).join('');
};
end.onclick = () => { if (call) finish(call, '通話を終了しました'); };
mic.onclick = () => toggle('audio');
camera.onclick = () => toggle('video');
function toggle(kind) {
  const track = call?.stream?.getTracks().find((item) => item.kind === kind);
  if (track) track.enabled = !track.enabled;
  updateControls();
}
window.addEventListener('pagehide', () => { if (call) finish(call, '通話を終了しました'); });

byId('join').onsubmit = async (event) => {
  event.preventDefault();
  if (call) return;
  if (!navigator.mediaDevices?.getUserMedia) {
    status.textContent = 'カメラとマイクにはHTTPSまたはlocalhostが必要です';
    return;
  }
  const roomId = room.value.toLowerCase();
  const current = { pending: [], outgoing: [], sentSDP: false };
  call = current;
  updateControls();
  status.textContent = 'カメラとマイクを準備中';
  try {
    const stream = await navigator.mediaDevices.getUserMedia({ audio: true, video: true });
    if (call !== current) {
      stream.getTracks().forEach((track) => track.stop());
      return;
    }
    current.stream = stream;
    local.srcObject = stream;
    updateControls();
    const pc = new RTCPeerConnection({ bundlePolicy: 'max-bundle', iceServers: [{ urls: stun }] });
    current.pc = pc;
    for (const track of stream.getTracks()) pc.addTrack(track, stream);
    const socket = new WebSocket(new URL('/ws', location.href.replace(/^http/, 'ws')));
    current.socket = socket;
    const send = (message) => {
      if (call !== current || socket.readyState !== WebSocket.OPEN) return;
      socket.send(JSON.stringify(message));
    };
    const sendDescription = async (type) => {
      await pc.setLocalDescription();
      if (call !== current) return;
      send({ type, sdp: pc.localDescription.sdp });
      current.sentSDP = true;
      for (const item of current.outgoing.splice(0)) send(item);
    };
    pc.onicecandidate = ({ candidate }) => {
      if (!candidate) return;
      const item = { type: 'candidate', ...candidate.toJSON() };
      if (current.sentSDP) send(item);
      else current.outgoing.push(item);
    };
    pc.ontrack = ({ track }) => {
      if (call !== current) return;
      remote.srcObject ??= new MediaStream();
      remote.srcObject.addTrack(track);
    };
    pc.onconnectionstatechange = () => {
      if (call !== current) return;
      if (pc.connectionState === 'connected') {
        clearTimeout(current.timer);
        status.textContent = '接続済み';
      } else if (pc.connectionState === 'failed') {
        finish(current, 'ICE接続に失敗しました');
      } else if (pc.connectionState === 'disconnected') {
        status.textContent = '接続が途切れました';
        deadline(current, 10_000, '接続が回復しませんでした');
      }
    };
    status.textContent = 'シグナリングに接続中';
    deadline(current, 10_000, 'シグナリング接続がタイムアウトしました');
    socket.onopen = () => send({ type: 'join', roomId, mode: 'A' });
    socket.onclose = () => finish(current, 'シグナリングが切断されました');
    socket.onerror = () => finish(current, 'シグナリングに接続できません');
    let processing = Promise.resolve();
    socket.onmessage = ({ data }) => {
      processing = processing.then(async () => {
        if (call !== current) return;
        const message = JSON.parse(data);
        switch (message.type) {
          case 'joined':
            status.textContent = '相手の参加を待っています';
            deadline(current, 125_000, '相手の参加がタイムアウトしました');
            break;
          case 'ready':
            status.textContent = 'メディア経路を確認中';
            deadline(current, 30_000, 'メディア接続がタイムアウトしました');
            if (message.role === 'caller') await sendDescription('offer');
            break;
          case 'offer':
          case 'answer':
            await pc.setRemoteDescription({ type: message.type, sdp: message.sdp });
            for (const item of current.pending.splice(0)) await pc.addIceCandidate(item);
            if (message.type === 'offer') await sendDescription('answer');
            break;
          case 'candidate':
            if (pc.remoteDescription) await pc.addIceCandidate(message);
            else current.pending.push(message);
            break;
          case 'peer-left':
            finish(current, '相手が通話を終了しました');
            break;
          case 'error':
            finish(current, `接続エラー (${message.code})`);
            break;
        }
      }).catch((error) => finish(current, `ネゴシエーション失敗 (${error.name})`));
    };
  } catch (error) {
    finish(current, `通話を開始できません (${error.name})`);
  }
};
