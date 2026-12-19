// Run by session_SUITE against a local WSS listener with synthetic tickets.
import assert from "node:assert/strict";
import { once } from "node:events";
import { Worker } from "node:worker_threads";
import { setTimeout as delay } from "node:timers/promises";

const address = process.argv[2];
assert.match(address, /^wss:\/\/127\.0\.0\.1:\d+\/ws$/);
const sockets = [];
const deadline = setTimeout(() => {
    console.error("Session smoke test timed out");
    process.exit(1);
}, 25000);

async function connect() {
    const socket = new WebSocket(address, "card-game.v2");
    socket.addEventListener("error", () => { throw new Error("WSS connection failed"); });
    sockets.push(socket);
    socket.binaryType = "arraybuffer";
    await once(socket, "open");
    assert.equal(socket.protocol, "card-game.v2");
    return socket;
}

// Reuse RequestId 42 across clients. Compare every byte, including length and command.
const loginA = "110000004d042a000000000000000a05616c706861";
const loginB = "100000004d042a000000000000000a0462657461";
const loginC = "110000004d042a000000000000000a0567616d6d61";
const slowLogin = "100000004d042a000000000000000a04736c6f77";
const invalid = "0d0000004d042a000000000000000a013f";
const successA = "2e0000004d042a0000000000000010651a20";
const successB = "2e0000004d042a0000000000000010661a20";
const successC = "2e0000004d042a0000000000000010671a20";
const resumedA = "2e0000004f042a0000000000000010651a20";
const invalidToken = "0f000000ea032a0000000000000008cf081010";
const active = "0f000000ea032a0000000000000008cf081011";
const logout = "0a0000004e042a00000000000000";
const loggedOut = "0a0000004e042a00000000000000";
const replaced = "0c000000510400000000000000000801";
const expired = "0c000000500400000000000000000801";
const roleDown = "0c000000500400000000000000000802";

const query = "0a000000d1072a00000000000000";
const noSession = "0f000000ea032a0000000000000008d10f1007";

async function exchange(socket, hex) {
    const reply = once(socket, "message");
    socket.send(Buffer.from(hex, "hex"));
    const [event] = await reply;
    return Buffer.from(event.data);
}

async function request(socket, hex, expected) {
    assert.ok((await exchange(socket, hex)).equals(Buffer.from(expected, "hex")), "unexpected response");
}

// Only the final 32 bytes are random. Never print them in assertion messages.
function readToken(packet, expected) {
    const prefix = Buffer.from(expected, "hex");
    assert.equal(packet.length, prefix.length + 32);
    assert.ok(packet.subarray(0, prefix.length).equals(prefix), "unexpected login or resume response");
    return packet.subarray(prefix.length);
}

async function login(socket, hex, expected) {
    return readToken(await exchange(socket, hex), expected);
}

function resumePacket(token) {
    return Buffer.concat([Buffer.from("2c0000004f042a000000000000000a20", "hex"), token]);
}

async function resume(client, token) {
    for (let attempt = 0; attempt < 50; attempt++) {
        const reply = await exchange(client, resumePacket(token));
        if (!reply.equals(Buffer.from(active, "hex"))) return readToken(reply, resumedA);
        await delay(10);
    }
    assert.fail("previous connection still active");
}

async function checkIdleResume() {
    const idle = await connect();
    const token = await login(idle, loginA, successA);
    const initial = await roleInfo(idle, 101);
    assert.equal((await once(idle, "close"))[0].code, 1000);
    const client = await connect();
    const rotated = await resume(client, token);
    assert.ok(!rotated.equals(token));
    assert.deepEqual(await roleInfo(client, 101), initial);
    const closed = once(client, "close");
    client.close(1000);
    await closed;
    await request(await connect(), resumePacket(rotated), invalidToken);
    console.log("WSS idle timeout allows resume, explicit close revokes it");
}

// Terminating the worker drops its socket without sending a WebSocket close frame.
async function checkRecovery() {
    const [original, client] = await Promise.all([connect(), connect()]);
    const oldToken = await login(original, loginA, successA);
    const initial = await roleInfo(original, 101);
    const takeover = expectInvalidation(original, replaced, 4001);
    const worker = new Worker(`
        const { workerData, parentPort } = require("node:worker_threads");
        const ws = new WebSocket(workerData.address, "card-game.v2");
        ws.onerror = () => { throw new Error("WSS worker connection failed"); };
        ws.binaryType = "arraybuffer";
        ws.onopen = () => ws.send(Buffer.from(workerData.loginA, "hex"));
        ws.onmessage = event => parentPort.postMessage(event.data);
    `, { eval: true, workerData: { address, loginA } });
    let token;
    try {
        const [data] = await once(worker, "message");
        token = readToken(Buffer.from(data), successA);
        await takeover;
        await request(client, resumePacket(oldToken), invalidToken);
        await request(client, resumePacket(token), active);
    } finally {
        await worker.terminate();
    }
    const rotated = await resume(client, token);
    assert.ok(!rotated.equals(token));
    assert.deepEqual(await roleInfo(client, 101), initial);
    const peer = await connect();
    await request(peer, resumePacket(token), invalidToken);
    await request(peer, resumePacket(rotated), active);
    await request(client, logout, loggedOut);
    await request(peer, resumePacket(rotated), invalidToken);
    const finalToken = await login(client, loginA, successA);
    assert.deepEqual(await roleInfo(client, 101), initial);
    await expectInvalidation(client, expired, 4002);
    await request(peer, resumePacket(finalToken), invalidToken);
    console.log("WSS takeover, transport loss, resume, rotation, logout, repeat login and expiry passed");
}

async function expectInvalidation(socket, expected, closeCode) {
    const closed = once(socket, "close");
    const [push] = await once(socket, "message");
    assert.equal(Buffer.from(push.data).toString("hex"), expected);
    assert.equal((await closed)[0].code, closeCode);
}

// Test IDs 101..103 fit in one byte. exp = 0 is omitted by proto3.
async function roleInfo(socket, id, hex = query) {
    const packet = await exchange(socket, hex);
    assert.equal(packet.readUInt32LE(), packet.length - 4);
    assert.equal(packet.readUInt16LE(4), 2001);
    assert.equal(packet.readBigUInt64LE(6), 42n);
    const prefix = Buffer.from([8, id, 18, 9, ...Buffer.from(`Player${id}`), 24, 1, 40]);
    assert.deepEqual(packet.subarray(14, 14 + prefix.length), prefix);
    const timestamp = packet.subarray(14 + prefix.length);
    assert.ok(timestamp.length > 0 && timestamp.length <= 10);
    let seconds = 0;
    for (const [i, byte] of timestamp.entries()) {
        assert.equal(byte >= 128, i < timestamp.length - 1);
        seconds += (byte & 127) * 128 ** i;
    }
    assert.ok(seconds >= startedAt && seconds <= Math.floor(Date.now() / 1000));
    return packet;
}

const startedAt = Math.floor(Date.now() / 1000);

async function checkContenders(b) {
    // All contenders receive 1101. Exactly 19 then receive one 1105 and close.
    const contenders = [b, ...await Promise.all(Array.from({ length: 19 }, connect))];
    const messages = new Map();
    const closedClients = new Set();
    const losers = Promise.withResolvers();
    for (const socket of contenders) {
        messages.set(socket, []);
        socket.addEventListener("message", event => {
            const packet = Buffer.from(event.data);
            messages.get(socket).push(packet.subarray(0, 18).toString("hex"));
        });
        socket.addEventListener("close", event => {
            if (closedClients.size === contenders.length - 1) return;
            assert.equal(event.code, 4001);
            assert.deepEqual(messages.get(socket), [successC, replaced]);
            closedClients.add(socket);
            if (closedClients.size === contenders.length - 1) losers.resolve();
        }, { once: true });
    }
    await Promise.all(contenders.map(socket => login(socket, loginC, successC)));
    await losers.promise;
    const [winner] = contenders.filter(socket => !closedClients.has(socket));
    assert.deepEqual(messages.get(winner), [successC]);
    await roleInfo(winner, 103);
    await request(winner, logout, loggedOut);
    await request(winner, query, noSession);
    return winner;
}

// Reopen rows written by the preceding Erlang VM. Only role 103 starts fresh.
async function checkMysql() {
    const client = await connect();
    const expected = Buffer.from([8, 101, 18, 8, ...Buffer.from("existing"), 24, 7, 32, 42, 40, 123]);
    for (let i = 0; i < 2; i++) {
        await login(client, loginA, successA);
        const response = await exchange(client, query);
        assert.equal(response.readUInt32LE(), 10 + expected.length);
        assert.equal(response.readUInt16LE(4), 2001);
        assert.equal(response.readBigUInt64LE(6), 42n);
        assert.deepEqual(response.subarray(14), expected);
        await request(client, logout, loggedOut);
    }
    await checkContenders(client);
    console.log("WSS MySQL restart, repeat login and 20 concurrent first logins passed");
}

async function checkClients() {
    await checkRecovery();
    const [a, b] = await Promise.all([connect(), connect()]);
    await request(a, query, noSession);
    await Promise.all([login(a, loginA, successA), login(b, loginB, successB)]);
    const [initial] = await Promise.all([roleInfo(a, 101), roleInfo(b, 102)]);
    // Unknown field 1 contains 102. The server must still read role 101.
    assert.deepEqual(await roleInfo(a, 101, "0c000000d1072a000000000000000866"), initial);
    await request(a, loginB, "0f000000ea032a0000000000000008cd081007");
    await request(b, logout, loggedOut);
    await request(b, query, noSession);
    await request(b, invalid, "0f000000ea032a0000000000000008cd081008");
    // A slow verification must leave A logged in and B able to retry.
    await request(b, slowLogin, "0f000000ea032a0000000000000008cd08100a");
    await request(a, logout, loggedOut);
    await login(a, loginA, successA);
    assert.deepEqual(await roleInfo(a, 101), initial);

    // Either socket can be serviced first. Listen before sending B's request.
    const push = once(a, "message");
    const closed = once(a, "close");
    await login(b, loginA, successA);
    assert.equal(Buffer.from((await push)[0].data).toString("hex"), replaced);
    assert.equal((await closed)[0].code, 4001);
    assert.deepEqual(await roleInfo(b, 101), initial);
    await request(b, logout, loggedOut);
    await request(b, logout, "0f000000ea032a0000000000000008ce081007");
    const winner = await checkContenders(b);
    console.log("WSS first login, repeat login, role query, role isolation, takeover, old socket close and logout passed");

    const peer = await connect();
    await Promise.all([login(winner, loginA, successA), login(peer, loginB, successB)]);
    const crash = expectInvalidation(winner, roleDown, 1011);
    // Signal the Common Test process through stdout, outside the game protocol.
    console.log("READY_FOR_ROLE_DOWN");
    await crash;
    const beforeExpiry = await roleInfo(peer, 102);
    await expectInvalidation(peer, expired, 4002);
    const fresh = await connect();
    await login(fresh, loginB, successB);
    assert.deepEqual(await roleInfo(fresh, 102), beforeExpiry);
    await request(fresh, logout, loggedOut);
    console.log("WSS role failure, session expiry, 1104 pushes, close codes and fresh login passed");
}

try {
    if (process.argv[3] === "idle") await checkIdleResume();
    else if (process.argv[3] === "mysql") await checkMysql();
    else await checkClients();
} finally {
    for (const socket of sockets) socket.close();
    clearTimeout(deadline);
}
