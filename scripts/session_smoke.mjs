// Run by session_SUITE against a local WSS listener with synthetic tickets.
import assert from "node:assert/strict";
import { once } from "node:events";

const address = process.argv[2];
assert.match(address, /^wss:\/\/127\.0\.0\.1:\d+\/ws$/);
const sockets = [];
const deadline = setTimeout(() => {
    console.error("Session smoke test timed out");
    process.exit(1);
}, 15000);

async function connect() {
    const socket = new WebSocket(address, "card-game.v2");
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
const successA = "0c0000004d042a000000000000001065";
const successB = "0c0000004d042a000000000000001066";
const successC = "0c0000004d042a000000000000001067";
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
    assert.equal((await exchange(socket, hex)).toString("hex"), expected);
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

try {
    const [a, b] = await Promise.all([connect(), connect()]);
    await request(a, query, noSession);
    await Promise.all([request(a, loginA, successA), request(b, loginB, successB)]);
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
    await request(a, loginA, successA);
    assert.deepEqual(await roleInfo(a, 101), initial);

    // Either socket can be serviced first. Listen before sending B's request.
    const push = once(a, "message");
    const closed = once(a, "close");
    await request(b, loginA, successA);
    assert.equal(Buffer.from((await push)[0].data).toString("hex"), replaced);
    assert.equal((await closed)[0].code, 4001);
    assert.deepEqual(await roleInfo(b, 101), initial);
    await request(b, logout, loggedOut);
    await request(b, logout, "0f000000ea032a0000000000000008ce081007");
    // First login for role 103 from two connections. Both succeed, only one keeps the session.
    const c = await connect();
    const messages = new Map([[b, []], [c, []]]);
    for (const socket of [b, c]) {
        socket.addEventListener("message", event =>
            messages.get(socket).push(Buffer.from(event.data).toString("hex")));
    }
    const loser = Promise.race([once(b, "close"), once(c, "close")]);
    await Promise.all([request(b, loginC, successC), request(c, loginC, successC)]);
    const [event] = await loser;
    assert.equal(event.code, 4001);
    assert.deepEqual(messages.get(event.target), [successC, replaced]);
    const winner = event.target === b ? c : b;
    assert.deepEqual(messages.get(winner), [successC]);
    await roleInfo(winner, 103);
    await request(winner, logout, loggedOut);
    await request(winner, query, noSession);
    console.log("WSS first login, repeat login, role query, role isolation, takeover, old socket close and logout passed");

    const peer = await connect();
    await Promise.all([request(winner, loginA, successA), request(peer, loginB, successB)]);
    const crash = expectInvalidation(winner, roleDown, 1011);
    // Signal the Common Test process through stdout, outside the game protocol.
    console.log("READY_FOR_ROLE_DOWN");
    await crash;
    const beforeExpiry = await roleInfo(peer, 102);
    await expectInvalidation(peer, expired, 4002);
    const fresh = await connect();
    await request(fresh, loginB, successB);
    assert.deepEqual(await roleInfo(fresh, 102), beforeExpiry);
    await request(fresh, logout, loggedOut);
    console.log("WSS role failure, session expiry, 1104 pushes, close codes and fresh login passed");
} finally {
    for (const socket of sockets) socket.close();
    clearTimeout(deadline);
}
