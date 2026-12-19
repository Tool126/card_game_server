// Run with Node.js 22+ against a running local server.
import assert from "node:assert/strict";
import { once } from "node:events";

const address = process.argv[2] ?? "ws://127.0.0.1:8080/ws";

// Proto_1001.Response field 1 is a positive Unix timestamp encoded as a protobuf varint.
function checkHeartbeat(packet, request, sentAt, receivedAt) {
    assert.equal(packet.readUInt32LE(), packet.length - 4);
    assert.equal(packet.readUInt16LE(4), 1001);
    assert.equal(packet.readBigUInt64LE(6), request.readBigUInt64LE(6));
    assert.equal(packet[14], 0x08);
    let seconds = 0;
    for (let i = 15; i < packet.length; i++) {
        const byte = packet[i];
        seconds += (byte & 0x7f) * 128 ** (i - 15);
        if (byte < 128) {
            assert.equal(i + 1, packet.length);
            assert.ok(seconds >= sentAt && seconds <= receivedAt, "unexpected server time");
            return;
        }
    }
    assert.fail("missing or truncated server time");
}

const deadline = setTimeout(() => {
    console.error("Protocol smoke test timed out");
    process.exit(1);
}, 10000);
let socket;

try {
    socket = new WebSocket(address, "card-game.v2");
    socket.binaryType = "arraybuffer";
    await once(socket, "open");
    assert.equal(socket.protocol, "card-game.v2");

    // Fixed bytes exercise the client contract independently of server helpers.
    const cases = [
        ["heartbeat", "0a000000e9032a00000000000000", checkHeartbeat],
        ["short header", "0a000000e903", "0c000000ea0300000000000000001001"],
        ["invalid length", "0b000000e9032a00000000000000", "0c000000ea0300000000000000001001"],
        ["unknown module", "0a000000ffff2a00000000000000", "10000000ea032a0000000000000008ffff031006"],
        ["unknown command", "0a000000eb032a00000000000000", "0f000000ea032a0000000000000008eb071004"],
        ["retired heartbeat", "0a0000001a272a00000000000000", "0f000000ea032a00000000000000089a4e1006"],
        ["retired error", "0a00000073272a00000000000000", "0f000000ea032a0000000000000008f34e1006"],
        ["wrong direction", "0a000000ea032a00000000000000", "0f000000ea032a0000000000000008ea071005"],
        ["server-only invalidation", "0c00000050042a000000000000000801", "0f000000ea032a0000000000000008d0081005"],
        ["malformed protobuf", "0b000000e9032a0000000000000008", "0f000000ea032a0000000000000008e9071002"],
        ["zero request ID", "0a000000e9030000000000000000", "0f000000ea03000000000000000008e9071003"],
        ["role before login", "0a000000d1072a00000000000000", "0f000000ea032a0000000000000008d10f1007"],
        ["invalid role request", "0b000000d1072a0000000000000008", "0f000000ea032a0000000000000008d10f1002"],
        ["unknown role command", "0a000000d0072a00000000000000", "0f000000ea032a0000000000000008d00f1004"],
        ["unknown field", "0c000000e9032a000000000000000807", checkHeartbeat],
        ["heartbeat after errors", "0a000000e9032b00000000000000", checkHeartbeat]
    ];

    for (const [name, hex, expected] of cases) {
        const request = Buffer.from(hex, "hex");
        const reply = once(socket, "message");
        const sentAt = Math.floor(Date.now() / 1000);
        socket.send(request);
        const [event] = await reply;
        const actual = Buffer.from(event.data);
        if (typeof expected === "function") {
            expected(actual, request, sentAt, Math.floor(Date.now() / 1000));
        } else {
            assert.equal(actual.toString("hex"), expected, name);
        }
        console.log(name, actual.toString("hex"));
    }

    const finished = once(socket, "close");
    socket.close();
    await finished;
} finally {
    clearTimeout(deadline);
    socket?.close();
}
