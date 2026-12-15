// Run with Node.js 22+ against a running local server.
import assert from "node:assert/strict";
import { once } from "node:events";

const address = process.argv[2] ?? "ws://127.0.0.1:8080/ws";

// Proto_10010.Response field 1 is a positive Unix timestamp encoded as a protobuf varint.
function checkHeartbeat(packet, request, sentAt, receivedAt) {
    assert.equal(packet.readUInt32LE(), packet.length - 4);
    assert.equal(packet.readUInt16LE(4), 10010);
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
    socket = new WebSocket(address, "card-game.v1");
    socket.binaryType = "arraybuffer";
    await once(socket, "open");
    assert.equal(socket.protocol, "card-game.v1");

    // Fixed bytes exercise the client contract independently of server helpers.
    const cases = [
        ["heartbeat", "0a0000001a272a00000000000000", checkHeartbeat],
        ["short header", "0a0000001a27", "0c000000732700000000000000001001"],
        ["invalid length", "0b0000001a272a00000000000000", "0c000000732700000000000000001001"],
        ["unknown module", "0a000000ffff2a00000000000000", "1000000073272a0000000000000008ffff031006"],
        ["unknown command", "0a00000011272a00000000000000", "0f00000073272a0000000000000008914e1004"],
        ["wrong direction", "0a00000073272a00000000000000", "0f00000073272a0000000000000008f34e1005"],
        ["malformed protobuf", "0b0000001a272a0000000000000008", "0f00000073272a00000000000000089a4e1002"],
        ["zero request ID", "0a0000001a270000000000000000", "0f00000073270000000000000000089a4e1003"],
        ["unknown field", "0c0000001a272a000000000000000807", checkHeartbeat],
        ["heartbeat after errors", "0a0000001a272b00000000000000", checkHeartbeat]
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
