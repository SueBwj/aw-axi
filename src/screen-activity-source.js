import { lstat } from "node:fs/promises";
import { createConnection } from "node:net";
import path from "node:path";
import { AxiError } from "axi-sdk-js";

const MAX_BYTES = 8 * 1024 * 1024;
const STORE_FORMAT = "activitywatch-axi.screen-activity-store.v1";

export async function readScreenActivitySource(directory, host, signal) {
  const uid = process.geteuid?.();
  const endpoint = path.join(directory, "s");
  if (uid === undefined || !path.isAbsolute(directory) || Buffer.byteLength(endpoint) >= 104) {
    throw new AxiError("Use an absolute path to a private screen activity store", "VALIDATION_ERROR");
  }
  try {
    const root = await lstat(directory);
    if (!root.isDirectory() || root.uid !== uid || (root.mode & 0o7777) !== 0o700) throw invalidSource();
    const socket = await lstat(endpoint);
    if (!socket.isSocket() || socket.uid !== uid) throw invalidSource();
  } catch (error) {
    if (error.code === "ENOENT") return null;
    if (error instanceof AxiError) throw error;
    throw invalidSource();
  }
  let value;
  try {
    value = JSON.parse(await readSocket(endpoint, signal));
  } catch (error) {
    if (error instanceof AxiError) throw error;
    throw invalidSource();
  }
  if (value?.status === "unavailable") {
    throw new AxiError("The screen activity producer could not save its observations", "INCOMPLETE");
  }
  if (value?.format !== STORE_FORMAT || value.host !== host) throw invalidSource();
  if (value.status === "empty" && Object.keys(value).length === 3) return value;
  if (Object.hasOwn(value, "status") || Object.keys(value).length !== 5 || !Array.isArray(value.intervals) ||
      !Number.isSafeInteger(value.fromMs) || !Number.isSafeInteger(value.throughMs) || value.fromMs > value.throughMs) {
    throw invalidSource();
  }
  return value;
}

function invalidSource() {
  return new AxiError("Invalid or non-private screen activity source", "INVALID_DATA");
}

function readSocket(endpoint, signal) {
  return new Promise((resolve, reject) => {
    const socket = createConnection({ path: endpoint, signal });
    const chunks = [];
    let bytes = 0;
    socket.on("data", chunk => {
      bytes += chunk.length;
      if (bytes > MAX_BYTES) {
        socket.destroy(new AxiError("Screen activity source exceeds its read limit", "INCOMPLETE"));
      } else {
        chunks.push(chunk);
      }
    });
    socket.once("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    socket.once("error", error => reject(error instanceof AxiError ? error :
      new AxiError("The local screen activity producer is unavailable", "DISCONNECTED")));
    socket.once("close", () => reject(new AxiError("The screen activity response was interrupted", "DISCONNECTED")));
  });
}
