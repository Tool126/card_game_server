// Isolated Common Test listener only. No credentials cross the test control channel.
import assert from "node:assert/strict";
import { once } from "node:events";
import { Worker, isMainThread, parentPort } from "node:worker_threads";
import { createInterface } from "node:readline";

const [address, size] = process.argv.slice(2);
assert.match(address, /^wss:\/\/127\.0\.0\.1:\d+\/ws$/);
const count = Number(size);
assert.ok([100, 500, 1000].includes(count));

async function connect() {
    const socket = new WebSocket(address, "card-game.v2");
    socket.addEventListener("error", () => { throw new Error("WSS load connection failed"); });
    socket.binaryType = "arraybuffer";
    await once(socket, "open");
    assert.equal(socket.protocol, "card-game.v2");
    return socket;
}

// Stage TLS handshakes separately, then issue one request on every connection together.
async function connections() {
    const clients = [];
    while (clients.length < count) {
        clients.push(...await Promise.all(Array.from({ length: 25 }, connect)));
    }
    return clients;
}

function request(cmd, body = Buffer.alloc(0)) {
    const packet = Buffer.alloc(14 + body.length);
    packet.writeUInt32LE(10 + body.length);
    packet.writeUInt16LE(cmd, 4);
    packet.writeBigUInt64LE(42n, 6);
    body.copy(packet, 14);
    return packet;
}

async function wave(clients, cmd, makeBody, check) {
    const times = [];
    const results = await Promise.all(clients.map(async (socket, i) => {
        const id = i + 1;
        const packet = request(cmd, makeBody(id));
        const incoming = once(socket, "message");
        const start = performance.now();
        socket.send(packet);
        const [event] = await incoming;
        times.push(performance.now() - start);
        const reply = Buffer.from(event.data);
        assert.equal(reply.readUInt32LE(), reply.length - 4);
        assert.equal(reply.readUInt16LE(4), cmd);
        assert.equal(reply.readBigUInt64LE(6), 42n);
        return check(reply.subarray(14), id);
    }));
    times.sort((a, b) => a - b);
    const avg = times.reduce((a, b) => a + b, 0) / times.length;
    console.log(`cmd=${cmd} n=${count} mean_ms=${avg.toFixed(2)} p95_ms=${times[Math.ceil(count * 0.95) - 1].toFixed(2)}`);
    return results;
}

// Test IDs 1..1000 take at most two varint bytes.
function identity(body, id) {
    const prefix = id < 128 ? [id] : [(id & 127) | 128, id >> 7];
    assert.ok(body.subarray(1, 1 + prefix.length).equals(Buffer.from(prefix)), "wrong role");
    return body.subarray(1 + prefix.length);
}

function readToken(body, id) {
    assert.equal(body[0], 16);
    const rest = identity(body, id);
    assert.equal(rest.length, 34);
    assert.equal(rest[0], 26);
    assert.equal(rest[1], 32);
    return rest.subarray(2);
}

async function query(clients) {
    await wave(clients, 2001, () => undefined, (body, id) => {
        assert.equal(body[0], 8);
        const rest = identity(body, id);
        const name = Buffer.from(`Player${id}`);
        assert.equal(rest[0], 18);
        assert.equal(rest[1], name.length);
        assert.ok(rest.subarray(2, 2 + name.length).equals(name));
    });
}

async function run() {
    const start = performance.now();
    const lines = createInterface({ input: process.stdin })[Symbol.asyncIterator]();
    async function checkpoint(phase) {
        console.log(`CHECK ${phase}`);
        assert.equal((await lines.next()).value, "ok");
    }
    const worker = new Worker(new URL(import.meta.url), { argv: [address, size] });
    let tokens;
    try {
        [tokens] = await once(worker, "message");
        await checkpoint("active");
    } finally {
        await worker.terminate();
    }
    await checkpoint("detached");
    const clients = await connections();
    await wave(clients, 1103, id => Buffer.concat([Buffer.from([10, 32]), tokens[id - 1]]),
        (body, id) => assert.ok(!readToken(body, id).equals(tokens[id - 1]), "token not rotated"));
    await checkpoint("restored");
    await query(clients);
    await wave(clients, 1102, () => undefined, body => assert.equal(body.length, 0));
    await Promise.all(clients.map(async socket => {
        const closed = once(socket, "close");
        socket.close(1000);
        await closed;
    }));
    await checkpoint("empty");
    console.log(`n=${count} requests=${count * 5} errors=0 elapsed_ms=${(performance.now() - start).toFixed(0)}`);
    await lines.return();
}

if (isMainThread) {
    // Common Test closes the port on failure. Stop the clients even mid-wave.
    process.stdin.once("end", () => process.exit(1));
    const timeout = setTimeout(() => process.exit(1), 90000);
    await run();
    clearTimeout(timeout);
    process.stdin.unref();
} else {
    const clients = await connections();
    const tokens = await wave(clients, 1101, id => Buffer.from([10, 2, id >> 8, id & 255]), readToken);
    await query(clients);
    parentPort.postMessage(tokens);
}
