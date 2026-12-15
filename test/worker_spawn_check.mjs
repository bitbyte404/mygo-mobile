// host.spawn as the web app runs it (web/mygo/plugin_worker.js: spawn + RelayProc),
// against a running relay that has the stand-in programs of test/relay_exec_test.dart
// and the plugin "exectest" registered:  node test/worker_spawn_check.mjs <port> <token>
// Runs web/mygo/plugin_worker.js's spawn + RelayProc against a live relay.
import fs from "fs";
const src = fs.readFileSync(new URL("../web/mygo/plugin_worker.js", import.meta.url), "utf8");
const start = src.indexOf("// ---------- programs (host.spawn), on the relay ----------");
const end = src.indexOf("// ---------- host ----------");
const section = src.slice(start, end);
const [port, token] = process.argv.slice(2);
const g = {};
const body = `
const dec = new TextDecoder();
const nativeFetch = (u, o = {}) => fetch(u, { ...o, headers: { ...(o.headers || {}), Authorization: "Bearer ${token}" } });
const event = (t, d) => console.log("event", t);
let manifest = { id: "exectest", permissions: { process: ["echoargs","cat2","sleeper","fail3","notonrelay"] } };
let pluginDir = "plugins/exectest";
let granted = true;
let execSpec = { relay: "http://127.0.0.1:${port}/", programs: ["echoargs","cat2","sleeper","fail3","serve"] };
${section}
return { spawn, setGranted: (v) => (granted = v), setExec: (v) => (execSpec = v) };`;
const api = new Function(body)();
const drain = async (p) => { const out = []; for (let l; (l = await p.readLine()) !== null; ) out.push(l); return out; };
const results = {};
let p = api.spawn("echoargs", ["a b", "; rm -rf /", ""]);
results.echo = { lines: await drain(p), code: await p.wait(), err: p.errorOutput(), pid: p.pid > 0 };
p = api.spawn("cat2"); p.write("one\ntwo\n"); p.closeStdin();
results.cat = { lines: await drain(p), code: await p.wait() };
p = api.spawn("cat2"); const got = [];
for (const x of ["x", "y"]) { await new Promise((r) => setTimeout(r, 50)); p.write(x + "\n"); got.push(await p.readLine()); }
p.closeStdin(); let twice = ""; try { p.closeStdin(); } catch (e) { twice = e.message; }
results.later = { got, end: await p.readLine(), code: await p.wait(), twice };
p = api.spawn("fail3"); await drain(p); results.fail = { code: await p.wait(), err: p.errorOutput().trim() };
p = api.spawn("sleeper"); const first = await p.readLine(); p.kill(); const kcode = await p.wait(); let again = ""; try { p.kill(); } catch (e) { again = e.message; }
results.kill = { first, code: kcode, again };
const tryspawn = (c) => { try { api.spawn(c, []); return "started"; } catch (e) { return e.message; } };
results.undeclared = tryspawn("bash");
results.notOnRelay = tryspawn("notonrelay");
api.setGranted(false); results.ungranted = tryspawn("echoargs"); api.setGranted(true);
api.setExec(null); results.noRelay = tryspawn("echoargs");
console.log(JSON.stringify(results, null, 1));
