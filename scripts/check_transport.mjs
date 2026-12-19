// Invoked by test_transport.sh with a fresh local CA and an isolated listener.
import assert from "node:assert/strict";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import tls from "node:tls";
import { randomBytes } from "node:crypto";

const url = new URL(process.argv[2]);
const secure = url.protocol === "wss:";
const ca = readFileSync(process.env.TEST_CERT_DIR + "/ca.crt");
const target = { host: url.hostname, port: Number(url.port) };
const deadline = setTimeout(() => {
    console.error("Transport checks timed out");
    process.exit(1);
}, 15000);

async function handshake(options) {
    const socket = tls.connect({ ...target, ...options });
    try {
        await once(socket, "secureConnect");
        return socket.getProtocol();
    } finally {
        socket.destroy();
    }
}

if (secure) {
    for (const version of ["TLSv1.2", "TLSv1.3"]) {
        assert.equal(await handshake({ ca, minVersion: version, maxVersion: version }), version);
    }
    await assert.rejects(handshake({ ca: [] }), error =>
        ["UNABLE_TO_VERIFY_LEAF_SIGNATURE", "UNABLE_TO_GET_ISSUER_CERT_LOCALLY",
            "SELF_SIGNED_CERT_IN_CHAIN"].includes(error.code));
    await assert.rejects(handshake({ ca, servername: "wrong.invalid" }),
        { code: "ERR_TLS_CERT_ALTNAME_INVALID" });
    const plain = new WebSocket("ws://" + url.host + "/ws", "card-game.v2");
    const result = await Promise.race([once(plain, "open"), once(plain, "error")]);
    assert.equal(result[0].type, "error", "plaintext must fail on the TLS port");
    console.log("TLS versions, untrusted CA, wrong hostname and plaintext refusal passed");
}

const client = secure ? https : http;
async function request(path, headers = {}) {
    const req = client.get({ ...target, path, headers, ca, agent: false });
    req.on("upgrade", (_, socket) => {
        socket.destroy();
        assert.fail("unexpected protocol upgrade");
    });
    const [response] = await once(req, "response");
    let body = "";
    for await (const chunk of response) body += chunk;
    return [response.statusCode, body];
}

for (const name of ["live", "ready"]) {
    assert.deepEqual(await request("/health/" + name), [200, name + "\n"]);
}
for (const version of [null, "card-game.v1"]) {
    const headers = {
        Connection: "Upgrade", Upgrade: "websocket",
        "Sec-WebSocket-Key": randomBytes(16).toString("base64"),
        "Sec-WebSocket-Version": "13",
    };
    if (version) headers["Sec-WebSocket-Protocol"] = version;
    assert.equal((await request("/ws", headers))[0], 400);
}
// Keep both connections open while checking that replies stay with their senders.
async function checkClient(id, data, closeCode) {
    const socket = new WebSocket(url, ["card-game.v1", "card-game.v2"]);
    socket.binaryType = "arraybuffer";
    await once(socket, "open");
    assert.equal(socket.protocol, "card-game.v2");
    const packet = Buffer.from("0a000000e9030000000000000000", "hex");
    packet.writeBigUInt64LE(id, 6);
    const reply = once(socket, "message");
    socket.send(packet);
    const [event] = await reply;
    const body = Buffer.from(event.data);
    assert.equal(body.readUInt16LE(4), 1001);
    assert.equal(body.readBigUInt64LE(6), id);
    // The release has no synthetic ticket verifier, even when TLS is enabled.
    const login = Buffer.from("0d0000004d0400000000000000000a0101", "hex");
    login.writeBigUInt64LE(id, 6);
    const result = once(socket, "message");
    socket.send(login);
    const expected = Buffer.from("0f000000ea03000000000000000008cd081000", "hex");
    expected.writeBigUInt64LE(id, 6);
    expected[18] = secure ? 10 : 9; // AUTH_UNAVAILABLE or WSS_REQUIRED
    assert.deepEqual(Buffer.from((await result)[0].data), expected);
    const resume = Buffer.from(login);
    resume.writeUInt16LE(1103, 4);
    expected[15] = 0xcf;
    expected[18] = secure ? 16 : 9; // INVALID_RESUME_TOKEN or WSS_REQUIRED
    const resumeResult = once(socket, "message");
    socket.send(resume);
    assert.deepEqual(Buffer.from((await resumeResult)[0].data), expected);
    // The retired registration command must never create a role.
    const registration = Buffer.from(login);
    registration.writeUInt16LE(1106, 4);
    expected[15] = 0xd2;
    expected[18] = 4; // UNKNOWN_COMMAND
    const registrationResult = once(socket, "message");
    socket.send(registration);
    assert.deepEqual(Buffer.from((await registrationResult)[0].data), expected);
    const closed = once(socket, "close");
    socket.send(data);
    assert.equal((await closed)[0].code, closeCode);
}

await Promise.all([checkClient(42n, "text", 1003), checkClient(43n, Buffer.alloc(65537), 1009)]);
clearTimeout(deadline);
console.log("Health, transport, subprotocol and login refusal and retired command checks passed");
