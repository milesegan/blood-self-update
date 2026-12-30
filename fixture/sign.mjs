import { generateKeyPairSync, sign, createHash } from "node:crypto";
import { readFileSync } from "node:fs";
const { publicKey, privateKey } = generateKeyPairSync("ed25519");
const key = publicKey.export({ format: "jwk" }).x;
console.log(Buffer.from(key, "base64url").toString("base64"));
const bytes = readFileSync(0);
const sha256 = createHash("sha256").update(bytes).digest("hex");
const size = bytes.length;
const target = "darwin-aarch64";
const fields = ["rune-update-v1", "target", "demo", "desktop", "stable", 11, "0.7.0", target, size, "sha256:" + sha256, ""];
const signature = sign(null, Buffer.from(fields.join("\0")), privateKey).toString("base64");
const url = "https://fixture.invalid/Demo-0.7.0.tar.gz";
console.log(JSON.stringify({
    schema: 1, app: "demo", artifact: "desktop", channel: "stable", sequence: 11,
    release: { version: "0.7.0", targets: { [target]: { url, size, sha256, signature } } }
}));
