// WO-08 P7 throwaway shim. NOT part of HyperFrames; HyperFrames' files are untouched.
// Loaded with NODE_OPTIONS="--import=file://<this file>" so every Node process HyperFrames starts gets it.
// (1) ASSIGNED PORTS: HyperFrames 0.8.123 hard-codes `port: 0` for its render/check file server
//     (dist/chunk-IML47HIH.js createFileServer call sites, dist/chunk-ELHC6CLH.js serveStaticProjectHtml).
//     Every listen() on port 0 / no port is rewritten to the next port in EDITBETTER_HF_PORTS (comma list),
//     bound to 127.0.0.1. When the list is used up the listen FAILS (fail closed, never a random port).
// (2) PIPE: puppeteer-core launch() is forced to { pipe: true } -> Chrome gets --remote-debugging-pipe
//     and opens no TCP DevTools listener (puppeteer-core 25.12.0 lib/puppeteer/node/ChromeLauncher.js 58-67).
import net from "node:net";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const say = (m) => process.stderr.write(`[eb-preload pid ${process.pid}] ${m}\n`);
const ports = (process.env.EDITBETTER_HF_PORTS || "").split(",").map((s) => s.trim()).filter(Boolean).map(Number);
let next = 0;

if (process.env.EDITBETTER_HF_PORTS !== undefined) {
  const original = net.Server.prototype.listen;
  net.Server.prototype.listen = function (...args) {
    const first = args[0];
    const isOptions = first !== null && typeof first === "object" && !("_handle" in first) && !("fd" in first);
    if (isOptions && first.path) return original.apply(this, args);            // unix socket: untouched
    if (typeof first === "string" && Number.isNaN(Number(first))) return original.apply(this, args); // pipe path
    const port = isOptions ? first.port : (typeof first === "function" ? undefined : first);
    if (port === undefined || port === null || Number(port) === 0) {
      if (next >= ports.length) {
        const err = new Error(`eb-preload: no assigned port left (asked for a random port; assigned ${ports.join(",") || "none"})`);
        say(err.message);
        throw err;
      }
      const p = ports[next++];
      say(`listen(port ${port ?? "unset"}) -> assigned 127.0.0.1:${p}`);
      if (isOptions) {
        args[0] = { ...first, port: p, host: "127.0.0.1" };
      } else {
        const rest = typeof first === "function" ? args : args.slice(1);
        const cbs = rest.filter((a) => typeof a === "function");
        const backlog = rest.find((a) => typeof a === "number");
        args = backlog === undefined ? [p, "127.0.0.1", ...cbs] : [p, "127.0.0.1", backlog, ...cbs];
      }
    } else {
      say(`listen(port ${port}) passed through (not a random-port request)`);
    }
    return original.apply(this, args);
  };
}

if (process.env.EDITBETTER_HF_PIPE === "1" && process.env.EDITBETTER_HF_INSTALL) {
  const entry = join(process.env.EDITBETTER_HF_INSTALL, "node_modules/puppeteer-core/lib/puppeteer/puppeteer-core.js");
  const mod = await import(pathToFileURL(entry).href);
  const p = mod.default;
  const launch = p.launch.bind(p);
  p.launch = (options = {}) => {
    const args = (options.args || []).filter((a) => !a.startsWith("--remote-debugging-port"));
    say(`puppeteer launch -> pipe:true (headless=${options.headless})`);
    return launch({ ...options, args, pipe: true });
  };
}
