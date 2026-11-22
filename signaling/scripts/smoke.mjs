import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { on, once } from 'node:events';
import { WebSocket } from 'ws';

const input = process.argv[2];
if (!input) throw new Error('Usage: node scripts/smoke.mjs <browser-url>');
const browser = new URL(input);
assert.ok(['http:', 'https:'].includes(browser.protocol));
const endpoint = new URL('/ws', browser);
endpoint.protocol = browser.protocol === 'https:' ? 'wss:' : 'ws:';

const signal = AbortSignal.timeout(20_000);
const roomId = randomBytes(16).toString('hex');
const join = { type: 'join', roomId, mode: 'A' };
const sockets = [];

async function connect() {
  const socket = new WebSocket(endpoint, { origin: browser.origin, handshakeTimeout: 10_000 });
  sockets.push(socket);
  const messages = on(socket, 'message', { signal, close: ['close'] });
  await once(socket, 'open', { signal });
  return {
    send(frame) { socket.send(JSON.stringify(frame)); },
    async next() {
      const { value, done } = await messages.next();
      assert.equal(done, false, 'WebSocket closed before the expected message');
      return JSON.parse(value[0].toString());
    },
  };
}

try {
  const [health, page] = await Promise.all([
    fetch(new URL('/healthz', browser), { signal }),
    fetch(new URL('/', browser), { signal }),
  ]);
  assert.equal(health.status, 200);
  assert.deepEqual(await health.json(), { status: 'ok' });
  assert.equal(page.status, 200);
  assert.match(await page.text(), /VideoChat PoC/);

  const a = await connect();
  a.send(join);
  assert.deepEqual(await a.next(), { type: 'joined' });
  const b = await connect();
  b.send(join);
  assert.deepEqual(await b.next(), { type: 'joined' });
  const ready = await a.next();
  assert.equal(ready.role, 'caller');
  assert.deepEqual(await b.next(), { type: 'ready', role: 'callee', sessionId: ready.sessionId });

  const third = await connect();
  third.send(join);
  assert.deepEqual(await third.next(), { type: 'error', code: 'room_full' });

  const offer = { type: 'offer', sdp: 'v=0\r\n' };
  const answer = { type: 'answer', sdp: 'v=0\r\n' };
  const candidate = {
    type: 'candidate',
    candidate: 'candidate:1 1 udp 1 192.0.2.1 5000 typ host',
    sdpMid: '0',
    sdpMLineIndex: 0,
  };
  a.send(offer);
  assert.deepEqual(await b.next(), offer);
  b.send(answer);
  assert.deepEqual(await a.next(), answer);
  a.send(candidate);
  assert.deepEqual(await b.next(), candidate);
  a.send({ type: 'leave' });
  assert.deepEqual(await b.next(), { type: 'peer-left' });
  console.log(`Verified ${browser.origin}: health, browser page, two peers over WebSocket, SDP/ICE forwarding, room limit, and hangup.`);
} finally {
  for (const socket of sockets) {
    // Closing an unfinished handshake can synchronously schedule an error.
    socket.on('error', () => {});
    socket.terminate();
  }
}
