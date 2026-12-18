// Run by session_SUITE against a local WSS listener with synthetic tickets.
import assert from "node:assert/strict";
import { once } from "node:events";

const address = process.argv[2];
assert.match(address, /^wss:\/\/127\.0\.0\.1:\d+\/ws$/);
const sockets = [];
const deadline = setTimeout(() => {
    console.error("Session smoke test timed out");
    process.exit(1);
}, 10000);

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

async function request(socket, hex, expected) {
    const reply = once(socket, "message");
    socket.send(Buffer.from(hex, "hex"));
    const [event] = await reply;
    assert.equal(Buffer.from(event.data).toString("hex"), expected);
}

try {
    const [a, b] = await Promise.all([connect(), connect()]);
    await Promise.all([request(a, loginA, successA), request(b, loginB, successB)]);
    await request(a, loginB, "0f000000ea032a0000000000000008cd081007");
    await request(b, logout, loggedOut);
    await request(b, invalid, "0f000000ea032a0000000000000008cd081008");
    // A slow verification must leave A logged in and B able to retry.
    await request(b, slowLogin, "0f000000ea032a0000000000000008cd08100a");
    await request(a, logout, loggedOut);
    await request(a, loginA, successA);

    // Either socket can be serviced first. Listen before sending B's request.
    const push = once(a, "message");
    const closed = once(a, "close");
    await request(b, loginA, successA);
    assert.equal(Buffer.from((await push)[0].data).toString("hex"), replaced);
    assert.equal((await closed)[0].code, 4001);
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
    await request(winner, logout, loggedOut);
    console.log("WSS first login, repeat login, account isolation, takeover, old socket close and logout passed");
} finally {
    for (const socket of sockets) socket.close();
    clearTimeout(deadline);
}
