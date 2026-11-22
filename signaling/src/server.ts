import { randomUUID } from 'node:crypto';
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { WebSocket, WebSocketServer } from 'ws';

type Mode = 'A' | 'B' | 'C';
type Phase = 'waiting' | 'offer' | 'answer' | 'active';
type Room = { id: string; mode: Mode; peers: WebSocket[]; phase: Phase };
type Candidate = { candidate: string; sdpMid: string | null; sdpMLineIndex: number };

const publicFiles = new Map([
  ['/', ['index.html', 'text/html; charset=utf-8']],
  ['/client.js', ['client.js', 'text/javascript; charset=utf-8']],
  ['/style.css', ['style.css', 'text/css; charset=utf-8']],
]);
const maxPayload = 256 * 1024;

function send(socket: WebSocket, message: object) {
  if (socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify(message));
}

function error(socket: WebSocket, code: string) {
  send(socket, { type: 'error', code });
  socket.close(1008, code);
}

function candidateFrom(message: Record<string, unknown>): Candidate | undefined {
  const { candidate, sdpMid, sdpMLineIndex } = message;
  if (typeof candidate !== 'string' || !candidate.startsWith('candidate:') ||
      candidate.length > 8192 || /[\r\n]/.test(candidate)) return;
  if (sdpMid !== null && (typeof sdpMid !== 'string' || sdpMid.length > 128)) return;
  if (typeof sdpMLineIndex !== 'number' || !Number.isInteger(sdpMLineIndex) ||
      sdpMLineIndex < 0 || sdpMLineIndex > 65535) return;
  return { candidate, sdpMid, sdpMLineIndex };
}

export function createSignalingServer() {
  const rooms = new Map<string, Room>();
  const memberships = new Map<WebSocket, Room>();
  const alive = new Set<WebSocket>();
  const http = createServer(async (request, response) => {
    const path = request.url?.split('?')[0] ?? '';
    if (request.method === 'GET' && path === '/healthz') {
      response.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      response.end('{"status":"ok"}');
      return;
    }
    const file = publicFiles.get(path);
    if (request.method !== 'GET' || !file?.[0] || !file[1]) {
      response.writeHead(404).end();
      return;
    }
    try {
      const body = await readFile(new URL(`../public/${file[0]}`, import.meta.url));
      response.writeHead(200, {
        'Content-Type': file[1],
        'Cache-Control': 'no-store',
        'Referrer-Policy': 'no-referrer',
        'X-Content-Type-Options': 'nosniff',
      }).end(body);
    } catch {
      response.writeHead(500).end();
    }
  });
  const wss = new WebSocketServer({ noServer: true, maxPayload, perMessageDeflate: false });
  const heartbeat = setInterval(() => {
    for (const socket of wss.clients) {
      if (!alive.delete(socket)) socket.terminate();
      else if (socket.readyState === WebSocket.OPEN) socket.ping();
    }
  }, 15_000);
  heartbeat.unref();

  http.on('upgrade', (request, socket, head) => {
    if (request.url !== '/ws') {
      socket.end('HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n');
      return;
    }
    const origin = request.headers.origin;
    if (origin) {
      try {
        if (new URL(origin).host.toLowerCase() !== request.headers.host?.toLowerCase()) {
          socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
          return;
        }
      } catch {
        socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
        return;
      }
    }
    if (wss.clients.size >= 200) {
      socket.end('HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\n\r\n');
      return;
    }
    wss.handleUpgrade(request, socket, head, (ws) => wss.emit('connection', ws));
  });

  function leave(socket: WebSocket) {
    const room = memberships.get(socket);
    if (!room) return;
    rooms.delete(room.id);
    for (const peer of room.peers) {
      memberships.delete(peer);
      if (peer === socket) continue;
      send(peer, { type: 'peer-left' });
      peer.close(1000, 'peer-left');
    }
  }

  wss.on('connection', (socket) => {
    alive.add(socket);
    const joinDeadline = setTimeout(() => error(socket, 'join_timeout'), 10_000);
    let waitingDeadline: ReturnType<typeof setTimeout> | undefined;
    socket.on('pong', () => alive.add(socket));
    socket.on('error', () => socket.terminate());
    socket.on('close', () => {
      clearTimeout(joinDeadline);
      clearTimeout(waitingDeadline);
      alive.delete(socket);
      leave(socket);
    });
    socket.on('message', (data, binary) => {
      if (socket.readyState !== WebSocket.OPEN) return;
      if (binary) return error(socket, 'invalid_message');
      let message: Record<string, unknown>;
      try {
        const parsed: unknown = JSON.parse(data.toString());
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          return error(socket, 'invalid_message');
        }
        message = parsed as Record<string, unknown>;
      } catch {
        return error(socket, 'invalid_message');
      }
      if (message.type === 'join') {
        if (memberships.has(socket)) return error(socket, 'already_joined');
        const { roomId, mode } = message;
        if (typeof roomId !== 'string' || !/^[0-9a-f]{32}$/.test(roomId) ||
            (mode !== 'A' && mode !== 'B' && mode !== 'C')) {
          return error(socket, 'invalid_join');
        }
        clearTimeout(joinDeadline);
        const room = rooms.get(roomId) ?? { id: roomId, mode, peers: [], phase: 'waiting' };
        if (room.peers.length === 2) return error(socket, 'room_full');
        if (room.mode !== mode) return error(socket, 'mode_mismatch');
        rooms.set(roomId, room);
        memberships.set(socket, room);
        room.peers.push(socket);
        send(socket, { type: 'joined' });
        const [caller, callee] = room.peers;
        if (caller && callee) {
          room.phase = 'offer';
          const sessionId = randomUUID();
          send(caller, { type: 'ready', role: 'caller', sessionId });
          send(callee, { type: 'ready', role: 'callee', sessionId });
        } else {
          waitingDeadline = setTimeout(() => {
            if (memberships.get(socket) === room && room.phase === 'waiting') {
              error(socket, 'peer_wait_timeout');
            }
          }, 120_000);
        }
        return;
      }
      const room = memberships.get(socket);
      if (!room) return error(socket, 'not_joined');
      if (message.type === 'leave') {
        leave(socket);
        socket.close(1000, 'left');
        return;
      }
      const peer = room.peers.find((member) => member !== socket);
      if (!peer) return error(socket, 'peer_not_ready');
      switch (message.type) {
        case 'offer':
        case 'answer': {
          const isOffer = message.type === 'offer';
          if (room.phase !== message.type || (room.peers[0] === socket) !== isOffer ||
              typeof message.sdp !== 'string' || message.sdp.length === 0 ||
              message.sdp.length > 128 * 1024) return error(socket, 'invalid_sdp');
          room.phase = isOffer ? 'answer' : 'active';
          send(peer, { type: message.type, sdp: message.sdp });
          return;
        }
        case 'candidate': {
          const candidate = candidateFrom(message);
          if (!candidate) return error(socket, 'invalid_candidate');
          send(peer, { type: 'candidate', ...candidate });
          return;
        }
        default:
          return error(socket, 'invalid_message');
      }
    });
  });

  return {
    http,
    async close() {
      clearInterval(heartbeat);
      for (const socket of wss.clients) socket.terminate();
      await Promise.all([
        new Promise<void>((resolve) => wss.close(() => resolve())),
        new Promise<void>((resolve) => http.close(() => resolve())),
      ]);
    },
  };
}
