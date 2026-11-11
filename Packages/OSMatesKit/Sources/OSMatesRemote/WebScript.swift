// The page's script. `OSM` holds what has no DOM, which the tests run in JavaScriptCore; the rest draws the pages with
// textContent only and talks to `/v1/web/*` (ADR-0174).
enum WebScript {
    static let source = #"""
        "use strict";
        const OSM = (() => {
          const ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

          function encode64(input) {
            const bytes = new Uint8Array(input instanceof ArrayBuffer ? input : input.buffer ? input.buffer.slice(input.byteOffset, input.byteOffset + input.byteLength) : input);
            let out = "";
            for (let i = 0; i < bytes.length; i += 3) {
              const n = (bytes[i] << 16) | ((bytes[i + 1] || 0) << 8) | (bytes[i + 2] || 0);
              out += ALPHABET[(n >> 18) & 63] + ALPHABET[(n >> 12) & 63];
              if (i + 1 < bytes.length) out += ALPHABET[(n >> 6) & 63];
              if (i + 2 < bytes.length) out += ALPHABET[n & 63];
            }
            return out;
          }

          function decode64(text) {
            const clean = String(text).replace(/=+$/, "");
            if (!/^[A-Za-z0-9_-]*$/.test(clean) || clean.length % 4 === 1) throw new Error("not base64url");
            const out = new Uint8Array(Math.floor(clean.length * 3 / 4));
            let bits = 0, value = 0, index = 0;
            for (const character of clean) {
              value = (value << 6) | ALPHABET.indexOf(character);
              bits += 6;
              if (bits >= 8) { bits -= 8; out[index++] = (value >> bits) & 255; }
            }
            return out;
          }

          function utf8(text) {
            const out = [];
            for (const character of String(text)) {
              const c = character.codePointAt(0);
              if (c < 0x80) out.push(c);
              else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
              else if (c < 0x10000) out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
              else out.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 63), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
            }
            return new Uint8Array(out);
          }

          function text(bytes) {
            let out = "", i = 0;
            while (i < bytes.length) {
              const b = bytes[i];
              let c, n;
              if (b < 0x80) { c = b; n = 1; }
              else if (b >= 0xf0) { c = ((b & 7) << 18) | ((bytes[i + 1] & 63) << 12) | ((bytes[i + 2] & 63) << 6) | (bytes[i + 3] & 63); n = 4; }
              else if (b >= 0xe0) { c = ((b & 15) << 12) | ((bytes[i + 1] & 63) << 6) | (bytes[i + 2] & 63); n = 3; }
              else { c = ((b & 31) << 6) | (bytes[i + 1] & 63); n = 2; }
              out += String.fromCodePoint(c);
              i += n;
            }
            return out;
          }

          // KeyboardEvent.code by place to the host's key names, as the machine window sends keys.
          const KEYS = (() => {
            const map = {
              Minus: "-", Equal: "=", BracketLeft: "[", BracketRight: "]", Backslash: "\\", Semicolon: ";",
              Quote: "'", Backquote: "`", Comma: ",", Period: ".", Slash: "/", Enter: "return", Tab: "tab",
              Space: "space", Backspace: "delete", Delete: "forward-delete", Escape: "escape", ArrowLeft: "left",
              ArrowRight: "right", ArrowUp: "up", ArrowDown: "down", Home: "home", End: "end", PageUp: "page-up",
              PageDown: "page-down", Insert: "insert", ShiftLeft: "shift", ControlLeft: "control", AltLeft: "option",
              MetaLeft: "command", ShiftRight: "right-shift", ControlRight: "right-control", AltRight: "right-option",
              MetaRight: "right-command", CapsLock: "caps-lock", NumLock: "num-lock", ScrollLock: "scroll-lock",
              PrintScreen: "print-screen", Pause: "pause", ContextMenu: "menu", NumpadDecimal: "keypad-decimal",
              NumpadDivide: "keypad-divide", NumpadMultiply: "keypad-multiply", NumpadSubtract: "keypad-minus",
              NumpadAdd: "keypad-plus", NumpadEnter: "keypad-enter", NumpadEqual: "keypad-equal",
              IntlBackslash: "intl-backslash", IntlRo: "intl-ro", IntlYen: "intl-yen", NumpadComma: "keypad-comma",
              Lang1: "lang1", Lang2: "lang2", KanaMode: "kana-mode", Convert: "convert", NonConvert: "non-convert",
            };
            for (const letter of "abcdefghijklmnopqrstuvwxyz") map["Key" + letter.toUpperCase()] = letter;
            for (let digit = 0; digit <= 9; digit++) {
              map["Digit" + digit] = String(digit);
              map["Numpad" + digit] = "keypad-" + digit;
            }
            for (let f = 1; f <= 24; f++) map["F" + f] = "f" + f;
            return map;
          })();

          // The machine's buttons in the host's order; KeyboardEvent.button puts the middle one second.
          const BUTTONS = { 0: 0, 1: 2, 2: 1, 3: 3, 4: 4 };

          const KINDS = { keyDown: 1, keyUp: 2, buttonDown: 3, buttonUp: 4, move: 5, scroll: 6, text: 7 };

          // One view message: a type byte, a 4-byte big-endian length and its fields.
          function message(type, payload) {
            const out = new Uint8Array(5 + payload.length);
            const view = new DataView(out.buffer);
            view.setUint8(0, type);
            view.setUint32(1, payload.length);
            out.set(payload, 5);
            return out;
          }

          function writer() {
            const bytes = [];
            return {
              u8(v) { bytes.push(v & 255); },
              u16(v) { bytes.push((v >> 8) & 255, v & 255); },
              u32(v) { bytes.push((v >>> 24) & 255, (v >>> 16) & 255, (v >>> 8) & 255, v & 255); },
              u64(v) { const b = BigInt(v); for (let s = 56n; s >= 0n; s -= 8n) bytes.push(Number((b >> s) & 255n)); },
              f64(v) { const d = new DataView(new ArrayBuffer(8)); d.setFloat64(0, v); for (let i = 0; i < 8; i++) bytes.push(d.getUint8(i)); },
              raw(a) { for (const b of a) bytes.push(b); },
              done() { return new Uint8Array(bytes); },
            };
          }

          function point(w, p) { w.u32(p.epoch); w.u16(p.x); w.u16(p.y); }

          function encodeInput(item) {
            const w = writer();
            w.u64(item.sequence);
            w.u64(item.after);
            const input = item.input;
            w.u8(KINDS[input.kind]);
            switch (input.kind) {
              case "keyDown": case "keyUp": { const name = utf8(input.key); w.u8(name.length); w.raw(name); break; }
              case "buttonDown": case "buttonUp": w.u8(input.button); point(w, input.point); break;
              case "move": point(w, input.point); break;
              case "scroll": point(w, input.point); w.f64(input.dx); w.f64(input.dy); break;
              case "text": w.raw(utf8(input.text)); break;
              default: throw new Error("not an input");
            }
            return message(0x44, w.done());
          }

          function encodeAck(sequence, dropped) {
            const w = writer();
            w.u64(sequence);
            w.u8(dropped ? 1 : 0);
            return message(0x41, w.done());
          }

          const alive = () => message(0x42, new Uint8Array(0));
          const keyFrame = () => message(0x43, new Uint8Array(0));

          const REASONS = {
            1: "The machine's display is asleep.", 2: "The machine stopped capturing its screen.",
            3: "Allow Screen Recording for OSMates Agent in the machine.", 4: "Confirm Screen Recording in the machine.",
            5: "The machine is at its login window.", 6: "The machine's screen is locked.",
            7: "The machine is at its login screen.", 8: "Nobody has signed in to the machine.",
            9: "The machine's session isn't active.", 17: "The machine's display format isn't supported.",
            18: "The machine's display is too large.", 19: "The machine couldn't capture its screen.",
            20: "The machine has no display.", 21: "The machine's Wayland desktop can't be viewed yet.",
            64: "The machine isn't running.",
            65: "The machine's agent isn't up yet.", 66: "The machine's agent needs an update.",
          };
          const ENDS = {
            1: "The view closed.", 2: "The machine stopped.", 3: "Too much input waited.", 4: "Input waited too long.",
            5: "The view got a message it doesn't take.", 6: "This browser may no longer view this Mac's machines.",
          };

          // A message toward the viewer, whole; anything else throws, and the page ends the view.
          function decode(buffer) {
            const view = new DataView(buffer);
            if (buffer.byteLength < 5) throw new Error("short");
            const type = view.getUint8(0), length = view.getUint32(1);
            if (length !== buffer.byteLength - 5) throw new Error("length");
            let at = 5;
            const u8 = () => { const v = view.getUint8(at); at += 1; return v; };
            const u16 = () => { const v = view.getUint16(at); at += 2; return v; };
            const u32 = () => { const v = view.getUint32(at); at += 4; return v; };
            const u64 = () => { const v = view.getBigUint64(at); at += 8; return Number(v); };
            const bytes = (n) => { const v = new Uint8Array(buffer, at, n); at += n; return v; };
            const name = () => text(bytes(u16()));
            let out;
            switch (type) {
              case 0x01: out = { type: "stream", width: u16(), height: u16(), avcC: bytes(buffer.byteLength - 9) }; break;
              case 0x02: {
                const sequence = u64(), epoch = u32();
                const display = { width: u16(), height: u16() }, mode = { width: u16(), height: u16() };
                const key = u8() === 1;
                out = { type: "frame", sequence, epoch, display, mode, key, data: bytes(buffer.byteLength - at) };
                break;
              }
              case 0x03: out = { type: "mark", milliseconds: u64() }; break;
              case 0x04: out = { type: "inputDone", through: u64() }; break;
              case 0x05: out = { type: "agentPointer", point: length === 0 ? null : { epoch: u32(), x: u16(), y: u16() } }; break;
              case 0x06: {
                const state = u8();
                out = { type: "lease", lease: state === 0 ? null : { holder: name(), name: name(), paused: state === 2 } };
                break;
              }
              case 0x07: { const code = u8(); out = { type: "held", code, reason: REASONS[code] || "The machine's screen isn't available." }; break; }
              case 0x08: out = { type: "resumed" }; break;
              case 0x09: { const code = u8(); out = { type: "ended", code, reason: ENDS[code] || "The view ended." }; break; }
              default: throw new Error("type");
            }
            if (at !== buffer.byteLength) throw new Error("trailing");
            return out;
          }

          // avc1.PPCCLL from an AVCDecoderConfigurationRecord.
          function codec(avcC) {
            const hex = (v) => v.toString(16).padStart(2, "0");
            return "avc1." + hex(avcC[1]) + hex(avcC[2]) + hex(avcC[3]);
          }

          function fit(width, height, bounds) {
            if (width <= 0 || height <= 0) return bounds;
            const scale = Math.min(bounds.width / width, bounds.height / height);
            const w = width * scale, h = height * scale;
            return { x: bounds.x + (bounds.width - w) / 2, y: bounds.y + (bounds.height - h) / 2, width: w, height: h };
          }

          // The host's ViewGeometry, the same rule on every viewer.
          function placement(mode, display) {
            const whole = { x: 0, y: 0, width: display.width, height: display.height };
            if (mode.width * display.height === mode.height * display.width) return whole;
            return fit(mode.width, mode.height, whole);
          }

          const video = (mode, bounds) => fit(mode.width, mode.height, bounds);

          function displayPoint(x, y, shown, placed, display) {
            const fx = shown.width > 0 ? (x - shown.x) / shown.width : 0;
            const fy = shown.height > 0 ? (y - shown.y) / shown.height : 0;
            const clamp = (v, limit) => Math.min(Math.max(Math.floor(v), 0), limit - 1);
            return { x: clamp(placed.x + fx * placed.width, display.width), y: clamp(placed.y + fy * placed.height, display.height) };
          }

          function inside(x, y, shown) {
            return x >= shown.x && x < shown.x + shown.width && y >= shown.y && y < shown.y + shown.height;
          }

          // ViewGeometry.videoPoint, for the agent's pointer.
          function videoPoint(point, shown, placed) {
            const cx = Math.min(Math.max(point.x + 0.5, placed.x), placed.x + placed.width);
            const cy = Math.min(Math.max(point.y + 0.5, placed.y), placed.y + placed.height);
            const fx = placed.width > 0 ? (cx - placed.x) / placed.width : 0;
            const fy = placed.height > 0 ? (cy - placed.y) / placed.height : 0;
            return { x: shown.x + fx * shown.width, y: shown.y + fy * shown.height };
          }

          // The machine window's arrow, its tip at 0,0, in points before its 1.5 scale.
          const ARROW = [[0, 0], [0, 17], [4, 13], [7, 20], [9.5, 19], [6.5, 12], [12, 12]];

          // AgentPointerMotion's timings, so the view's pointer moves as the machine window's does.
          function motion(distance, reduceMotion) {
            if (distance === null || reduceMotion) return { kind: "fade", milliseconds: 100 };
            if (distance < 2) return { kind: "jump", milliseconds: 0 };
            return { kind: "glide", milliseconds: Math.min(400, 120 + distance / 2) };
          }

          // The agent's pointer in a view: shown while the lease says the agent drives, on frames of the pointer's
          // epoch, where RemoteMachineModel puts it. Only a new point moves it; a new size or frame places it at once.
          function agentPointer() {
            let point = null, lease = null, frame = null, shown = null, moved = false;
            return {
              read(message) {
                switch (message.type) {
                  case "agentPointer": point = message.point; moved = true; break;
                  case "lease": lease = message.lease; if (!lease || lease.paused) point = null; break;
                  case "frame": frame = { epoch: message.epoch, display: message.display, mode: message.mode }; break;
                  default: break;
                }
              },
              // Where to draw it in `bounds`, the box the video is fitted in, and how to get there; null hides it.
              place(bounds, reduceMotion) {
                if (!point || !lease || lease.paused || !frame || point.epoch !== frame.epoch) {
                  shown = null;
                  moved = false;
                  return null;
                }
                const at = videoPoint(point, video(frame.mode, bounds), placement(frame.mode, frame.display));
                const how = !shown ? motion(null, reduceMotion)
                  : moved ? motion(Math.hypot(at.x - shown.x, at.y - shown.y), reduceMotion)
                  : { kind: "follow", milliseconds: 0 };
                shown = at;
                moved = false;
                return { x: at.x, y: at.y, name: lease.name, motion: how };
              },
            };
          }

          // Who drives the machine, in the remote window's words.
          function leaseWords(lease) {
            if (!lease) return "";
            return lease.paused ? "You have control. “" + lease.name + "” is paused."
              : lease.holder + " is using this machine. Click, tap or type in the view to take control.";
          }

          // A US layout's keys for each character: 0 without Shift, 1 with it; the rest count as another layout's.
          const US = (() => {
            const map = new Map();
            for (const c of "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;'`,./ \n\t") map.set(c, 0);
            for (const c of "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()_+{}|:\"~<>?") map.set(c, 1);
            return map;
          })();

          function characters(value) {
            const text = String(value);
            if (typeof Intl === "object" && Intl.Segmenter) {
              return Array.from(new Intl.Segmenter("en", { granularity: "grapheme" }).segment(text), (part) => part.segment);
            }
            return Array.from(text);
          }

          // The host's estimate of the key changes text takes, which its allowance counts.
          function keyChanges(text) {
            let changes = 0, held = null;
            for (const character of characters(text)) {
              const shift = US.get(character);
              if (shift === undefined) { changes += 6; held = null; continue; }
              if (held !== shift) { changes += 2 * shift; held = shift; }
              changes += 2;
            }
            return changes;
          }

          // Text in the pieces the host cuts it into: at most 32 characters and 95 key changes each. Null for text with
          // a control character other than a newline or a tab.
          function pieces(text) {
            if (/[\u0000-\u0008\u000b-\u001f\u007f-\u009f]/.test(String(text))) return null;
            const out = [];
            let piece = [];
            for (const character of characters(text)) {
              const longer = piece.concat([character]);
              if (longer.length > 32 || keyChanges(longer.join("")) > 95) {
                if (piece.length) out.push(piece.join(""));
                piece = [character];
              } else {
                piece = longer;
              }
            }
            if (piece.length) out.push(piece.join(""));
            return out;
          }

          // The longest an input's delivery takes, in milliseconds, as ViewInputAllowance counts it.
          function allowance(input) {
            if (input.kind === "move") return 50;
            if (input.kind === "text") return 50 + 10 * keyChanges(input.text) + 2000;
            return 60;
          }

          // The host's ViewerInput: at most 3,000 ms and 8 KiB of allowance out and as much unsent, a move replacing an
          // unsent move, and nothing older than 10 seconds without its answer. Times are the page's milliseconds.
          function viewerInput() {
            const WINDOW = 3000, BYTES = 8 * 1024, AGE = 10000;
            let mark = null, next = 1, sent = [], unsent = [];
            const sum = (list, key) => list.reduce((total, item) => total + item[key], 0);
            const isMove = (item) => item && item.input.kind === "move";
            const size = (input) => encodeInput({ sequence: 1, after: 0, input }).length;
            function stalled(now) {
              const oldest = Math.min(...sent.map((item) => item.madeAt), ...unsent.map((item) => item.madeAt));
              return now - oldest > AGE;
            }
            return {
              ready() { return mark !== null; },
              outstanding() { return sent.length; },
              waiting() { return unsent.length; },
              // An older mark than the last is the worker's fault, and closes the view.
              read(milliseconds) {
                if (mark !== null && milliseconds < mark) return false;
                mark = milliseconds;
                return true;
              },
              make(input, now) {
                if (mark === null) return "notReady";
                const made = { input, after: mark, madeAt: now, bytes: size(input), allowance: allowance(input) };
                if (input.kind === "move" && isMove(unsent[unsent.length - 1])) {
                  unsent[unsent.length - 1] = made;
                  return stalled(now) ? "stalled" : "accepted";
                }
                if (sum(unsent, "allowance") + made.allowance > WINDOW || sum(unsent, "bytes") + made.bytes > BYTES) return "stalled";
                unsent.push(made);
                return stalled(now) ? "stalled" : "accepted";
              },
              sendable() {
                const items = [];
                while (unsent.length) {
                  const first = unsent[0];
                  if (sent.length && (sum(sent, "allowance") + first.allowance > WINDOW || sum(sent, "bytes") + first.bytes > BYTES)) break;
                  unsent.shift();
                  items.push({ sequence: next, after: first.after, input: first.input });
                  sent.push({ sequence: next, madeAt: first.madeAt, bytes: first.bytes, allowance: first.allowance });
                  next += 1;
                }
                return items;
              },
              // The worker's cumulative answer; one past what was sent closes the view.
              done(through) {
                if (through >= next) return false;
                sent = sent.filter((item) => item.sequence > through);
                return true;
              },
              stalled,
              drop() { sent = []; unsent = []; },
            };
          }

          // A view's frames in the order they came. Each is acknowledged once shown or dropped, oldest first, so an
          // acknowledgment always names the oldest frame not yet acknowledged; at most 2 are with the decoder.
          function frameAcks(send) {
            const frames = [];
            function settle() {
              while (frames.length && frames[0].state !== "decoding") {
                const frame = frames.shift();
                send(encodeAck(frame.sequence, frame.state === "dropped"));
              }
            }
            return {
              // True when the frame goes to the decoder; otherwise it is dropped in its turn.
              arrive(sequence, decodable) {
                const takes = decodable && frames.filter((frame) => frame.state === "decoding").length < 2;
                frames.push({ sequence, state: takes ? "decoding" : "dropped" });
                settle();
                return takes;
              },
              shown() {
                const frame = frames.find((item) => item.state === "decoding");
                if (frame) frame.state = "shown";
                settle();
              },
              // The decoder went, and what it held with it.
              flush() {
                for (const frame of frames) if (frame.state === "decoding") frame.state = "dropped";
                settle();
              },
            };
          }

          // The view's first frame, as text: opened, or the words of why not.
          function opening(text) {
            let value = null;
            try { value = JSON.parse(text); } catch (error) { value = null; }
            if (value && value.opened === true) return { opened: true };
            const error = value && typeof value.error === "string" ? value.error.slice(0, 2048) : "This Mac didn't open the view.";
            return { opened: false, error };
          }

          return { encode64, decode64, utf8, text, KEYS, BUTTONS, ENDS, encodeInput, encodeAck, alive, keyFrame, decode,
            codec, placement, video, displayPoint, inside, videoPoint, ARROW, motion, agentPointer, leaseWords, keyChanges,
            pieces, allowance, viewerInput, frameAcks, opening };
        })();
        globalThis.OSM = OSM;

        if (typeof document !== "undefined") {
          const main = document.getElementById("main");
          const signOut = document.getElementById("sign-out");
          let me = null;

          function el(tag, properties, ...children) {
            const node = document.createElement(tag);
            for (const [key, value] of Object.entries(properties || {})) {
              if (key === "text") node.textContent = value;
              else if (key === "class") node.className = value;
              else if (key.startsWith("on")) node.addEventListener(key.slice(2), value);
              else node.setAttribute(key, value);
            }
            for (const child of children) if (child) node.append(child);
            return node;
          }

          function show(...nodes) {
            main.className = "";
            main.replaceChildren(...nodes.filter(Boolean));
          }

          async function api(path, body) {
            const options = { credentials: "same-origin", headers: {} };
            if (body !== undefined) {
              options.method = "POST";
              options.headers["Content-Type"] = "application/json";
              options.body = JSON.stringify(body);
            }
            const response = await fetch(path, options);
            const answer = await response.json().catch(() => ({}));
            if (!response.ok) {
              const error = new Error(answer.error || "This Mac didn't answer.");
              error.status = response.status;
              throw error;
            }
            return answer;
          }

          function failed(error) {
            return el("p", { class: "error", text: error && error.message ? error.message : String(error) });
          }

          async function enroll() {
            const code = location.hash.slice(1);
            history.replaceState(null, "", "/passkeys/new");
            const name = el("input", { type: "text", maxlength: "64", value: "My " + (/iPhone|iPad/.test(navigator.userAgent) ? "iPhone" : "browser"), "aria-label": "Passkey name" });
            const status = el("div");
            const add = el("button", { class: "primary", type: "button", text: "Add Passkey", onclick: async () => {
              add.disabled = true;
              try {
                const options = await api("/v1/web/passkeys/options", { code });
                const publicKey = options.publicKey;
                publicKey.challenge = OSM.decode64(publicKey.challenge);
                publicKey.user.id = OSM.decode64(publicKey.user.id);
                const credential = await navigator.credentials.create({ publicKey });
                const response = credential.response;
                if (response.getPublicKeyAlgorithm() !== -7) throw new Error("This passkey's kind isn't one your Mac takes.");
                await api("/v1/web/passkeys", {
                  ticket: options.ticket, code, name: name.value.trim(), credential: OSM.encode64(credential.rawId),
                  clientData: OSM.encode64(response.clientDataJSON), authenticatorData: OSM.encode64(response.getAuthenticatorData()),
                  publicKey: OSM.encode64(response.getPublicKey()),
                });
                location.replace("/");
              } catch (error) {
                add.disabled = false;
                status.replaceChildren(failed(error));
              }
            } });
            if (!OSM.decode64(code).length) { show(el("p", { text: "Open the link from Settings > Remote on your Mac again." })); return; }
            show(el("h2", { text: "Add a passkey for this Mac" }), el("p", { text: "Name it, then confirm with Face ID, Touch ID or your code." }),
              name, el("div", { class: "actions" }, add), status);
          }

          async function signIn() {
            const status = el("div");
            const button = el("button", { class: "primary", type: "button", text: "Sign In with Passkey", onclick: async () => {
              button.disabled = true;
              try {
                const options = await api("/v1/web/session/options", {});
                const publicKey = options.publicKey;
                publicKey.challenge = OSM.decode64(publicKey.challenge);
                const assertion = await navigator.credentials.get({ publicKey });
                const response = assertion.response;
                await api("/v1/web/session", {
                  ticket: options.ticket, credential: OSM.encode64(assertion.rawId),
                  clientData: OSM.encode64(response.clientDataJSON), authenticatorData: OSM.encode64(response.authenticatorData),
                  signature: OSM.encode64(response.signature),
                });
                route();
              } catch (error) {
                button.disabled = false;
                status.replaceChildren(failed(error));
              }
            } });
            show(el("h2", { text: "Sign in to " + me.mac }), el("div", { class: "actions" }, button), status);
          }

          const STATES = { running: "Running", stopped: "Stopped", starting: "Starting", stopping: "Stopping", paused: "Paused", suspended: "Suspended" };

          async function home() {
            let machines = [], questions = [];
            try {
              [machines, questions] = await Promise.all([api("/v1/web/machines"), api("/v1/web/questions")]);
            } catch (error) {
              if (error.status === 401) return signIn();
              return show(failed(error));
            }
            const asks = el("ul");
            for (const question of questions) {
              asks.append(el("li", {}, el("div", {}, el("div", { text: question.client + " asks to " + question.summary }),
                el("div", { class: "detail", text: question.machine || "" })), el("a", { href: "/approve/" + question.id, text: "Answer" })));
            }
            const list = el("ul");
            for (const machine of machines) {
              const detail = (STATES[machine.state] || machine.state) + (machine.driver ? ", " + machine.driver + (machine.paused ? " (paused)" : " drives") : "");
              const viewable = machine.state === "running" || machine.state === "paused";
              const view = me.view && viewable ? el("a", { href: "/view/" + machine.id, text: "View" }) : null;
              list.append(el("li", {}, el("div", {}, el("div", { text: machine.name }), el("div", { class: "detail", text: detail })), view));
            }
            show(questions.length ? el("h2", { text: "Questions" }) : null, questions.length ? asks : null,
              el("h2", { text: "Machines" }), machines.length ? list : el("p", { text: "No machines yet." }), notifications());
          }

          function notifications() {
            if (!me.push || !("serviceWorker" in navigator) || !("PushManager" in window)) {
              return /iPhone|iPad/.test(navigator.userAgent) && !navigator.standalone
                ? el("p", { class: "detail", text: "To get notifications, add this page to your Home Screen and open it from there." }) : null;
            }
            const status = el("div");
            const button = el("button", { type: "button", text: "Turn On Notifications", onclick: async () => {
              button.disabled = true;
              try {
                if (await Notification.requestPermission() !== "granted") throw new Error("Notifications are off for this page in Settings.");
                const registration = await navigator.serviceWorker.ready;
                const { key } = await api("/v1/web/push");
                const subscription = await registration.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: OSM.decode64(key) });
                const json = subscription.toJSON();
                await api("/v1/web/push", { endpoint: json.endpoint, keys: json.keys });
                status.replaceChildren(el("p", { text: "Notifications are on for questions on " + me.mac + "." }));
              } catch (error) {
                button.disabled = false;
                status.replaceChildren(failed(error));
              }
            } });
            return el("div", { class: "actions" }, button, status);
          }

          const DURATIONS = { session: "For This Session", "24h": "For 24 Hours", always: "Always" };

          async function approve(id) {
            let questions;
            try { questions = await api("/v1/web/questions"); } catch (error) {
              if (error.status === 401) return signIn();
              return show(failed(error));
            }
            const question = questions.find((item) => item.id === id);
            if (!question) return show(el("p", { text: "This question was answered or has expired." }), el("a", { href: "/", text: "Back" }));
            const status = el("div");
            const answer = (allow, duration) => async () => {
              try {
                await api("/v1/web/questions/" + id, duration ? { allow, duration } : { allow });
                show(el("p", { text: allow ? "Allowed." : "Not allowed." }), el("a", { href: "/", text: "Back" }));
              } catch (error) { status.replaceChildren(failed(error)); }
            };
            const buttons = question.durations.length
              ? question.durations.map((duration) => el("button", { type: "button", class: "primary", text: DURATIONS[duration] || duration, onclick: answer(true, duration) }))
              : [el("button", { type: "button", class: "primary", text: "Allow", onclick: answer(true) })];
            show(el("h2", { text: question.client + " asks to " + question.summary }),
              question.machine ? el("p", { text: "On " + question.machine + ", " + me.mac + "." }) : el("p", { text: "On " + me.mac + "." }),
              el("div", { class: "actions" }, ...buttons, el("button", { type: "button", text: "Don't Allow", onclick: answer(false) })), status);
          }

          // One view of a machine: the opening frame, then frames decoded as they come and input within the host's
          // window. The box's text goes a piece at a time, each once the input before it is done; Return in the empty
          // box presses Return in the machine.
          function viewer(machine) {
            if (!me.view || !("VideoDecoder" in window)) return show(el("p", { text: "This browser can't show the machine." }), el("a", { href: "/", text: "Back" }));
            main.className = "viewer";
            const canvas = el("canvas");
            const note = el("div", { class: "note", text: "Opening the view..." });
            const arrow = el("canvas", { class: "arrow" });
            const tag = el("span", { class: "tag" });
            const agent = el("div", { class: "agent", "aria-hidden": "true", hidden: "" }, arrow, tag);
            const stage = el("div", { class: "stage", tabindex: "0" }, canvas, agent, note);
            const typed = el("input", { type: "text", maxlength: "256", placeholder: "Type here, then press Return to send", "aria-label": "Text to send" });
            const driver = el("p", { class: "lease", hidden: "" });
            const toolbar = el("div", { class: "toolbar" }, el("a", { href: "/", text: "Done" }), typed, driver);
            main.replaceChildren(toolbar, stage);
            const context = canvas.getContext("2d");
            const pointer = OSM.agentPointer();
            const reduceMotion = matchMedia("(prefers-reduced-motion: reduce)");
            let drawn = null, resting = null;
            // The arrow in the accent color with a white outline, 4 points clear of its canvas's edges.
            function paintArrow() {
              const scale = devicePixelRatio || 1;
              arrow.width = Math.ceil(26 * scale);
              arrow.height = Math.ceil(38 * scale);
              const pen = arrow.getContext("2d");
              pen.setTransform(scale, 0, 0, scale, 0, 0);
              pen.beginPath();
              for (const [x, y] of OSM.ARROW) pen.lineTo(4 + x * 1.5, 4 + y * 1.5);
              pen.closePath();
              pen.shadowColor = "rgba(0, 0, 0, 0.35)";
              pen.shadowBlur = 3;
              pen.shadowOffsetY = 1;
              pen.fillStyle = getComputedStyle(arrow).color;
              pen.fill();
              pen.shadowColor = "transparent";
              pen.lineWidth = 1.5;
              pen.lineJoin = "round";
              pen.strokeStyle = "#fff";
              pen.stroke();
            }
            // Placed through the CSSOM, which the page's policy allows where it refuses a style attribute.
            function drawPointer() {
              const place = pointer.place({ x: 0, y: 0, width: canvas.clientWidth, height: canvas.clientHeight }, reduceMotion.matches);
              if (!place) return hidePointer();
              if (drawn && drawn.x === place.x && drawn.y === place.y && drawn.name === place.name) return;
              const { kind, milliseconds } = place.motion;
              tag.textContent = place.name;
              agent.style.transition = kind === "glide" ? "transform " + milliseconds + "ms ease-out" : "none";
              agent.style.transform = "translate(" + place.x + "px, " + place.y + "px)";
              if (kind === "fade") agent.style.opacity = "0";
              agent.hidden = false;
              drawn = place;
              if (kind === "fade") {
                // Reading the layout commits the opacity of 0 first, so the change back to 1 fades.
                void agent.offsetWidth;
                agent.style.transition = "opacity " + milliseconds + "ms linear";
                agent.style.opacity = "";
              }
              if (kind === "follow") return;
              // Dimmed after a second at rest, so the machine's own pointer shows through.
              agent.classList.remove("rest");
              clearTimeout(resting);
              resting = setTimeout(() => {
                agent.style.transition = "opacity 300ms linear";
                agent.classList.add("rest");
              }, milliseconds + 1000);
            }
            function hidePointer() {
              agent.hidden = true;
              drawn = null;
              clearTimeout(resting);
            }
            function readLease(message) {
              pointer.read(message);
              driver.textContent = OSM.leaseWords(message.lease);
              driver.hidden = !message.lease;
              drawPointer();
            }
            paintArrow();
            addEventListener("resize", () => { paintArrow(); drawPointer(); });
            const socket = new WebSocket("wss://" + location.host + "/v1/web/view?machine=" + encodeURIComponent(machine));
            socket.binaryType = "arraybuffer";
            const started = performance.now();
            const now = () => performance.now() - started;
            const input = OSM.viewerInput();
            const typing = [];
            let opened = false, ended = false, decoder = null, stream = null, needsKey = true, askedKey = false;
            let last = null, ticks = 0;
            const send = (bytes) => { if (socket.readyState === 1) socket.send(bytes); };
            const acks = OSM.frameAcks(send);
            function end(reason) {
              if (ended) return;
              ended = true;
              note.textContent = reason;
              hidePointer();
              driver.hidden = true;
              input.drop();
              typing.length = 0;
              if (decoder && decoder.state !== "closed") decoder.close();
              socket.close();
            }
            function flush() { for (const item of input.sendable()) send(OSM.encodeInput(item)); }
            function make(item) {
              if (ended || !opened) return;
              const outcome = input.make(item, now());
              if (outcome === "stalled") return end(OSM.ENDS[4]);
              if (outcome === "accepted") flush();
            }
            function pump() {
              while (!ended && typing.length && input.ready() && input.waiting() === 0 && input.outstanding() === 0) {
                make(typing.shift());
              }
            }
            // A new decoder for the stream, which waits for a key frame; the frames the old one held are dropped.
            function configure() {
              acks.flush();
              if (decoder && decoder.state !== "closed") decoder.close();
              needsKey = true;
              askedKey = false;
              decoder = new VideoDecoder({
                output: (frame) => {
                  canvas.width = canvas.clientWidth * devicePixelRatio;
                  canvas.height = canvas.clientHeight * devicePixelRatio;
                  const shown = OSM.video(last.mode, { x: 0, y: 0, width: canvas.width, height: canvas.height });
                  context.fillStyle = "#000";
                  context.fillRect(0, 0, canvas.width, canvas.height);
                  context.drawImage(frame, shown.x, shown.y, shown.width, shown.height);
                  frame.close();
                  acks.shown();
                },
                error: () => {
                  if (ended) return;
                  configure();
                  send(OSM.keyFrame());
                },
              });
              decoder.configure({ codec: OSM.codec(stream.avcC), description: stream.avcC, optimizeForLatency: true });
            }
            socket.onmessage = (event) => {
              if (ended) return;
              if (typeof event.data === "string") {
                const answer = OSM.opening(event.data);
                if (opened || !answer.opened) return end(opened ? OSM.ENDS[5] : answer.error);
                opened = true;
                note.textContent = "";
                return;
              }
              let message;
              try { message = OSM.decode(event.data); } catch (error) { return end(OSM.ENDS[5]); }
              if (!opened) return end(OSM.ENDS[5]);
              switch (message.type) {
                case "stream":
                  stream = message;
                  configure();
                  break;
                case "frame": {
                  last = message;
                  pointer.read(message);
                  drawPointer();
                  const configured = decoder !== null && decoder.state === "configured";
                  if (!acks.arrive(message.sequence, configured && (message.key || !needsKey))) {
                    if (configured && needsKey && !askedKey) { askedKey = true; send(OSM.keyFrame()); }
                    break;
                  }
                  try {
                    decoder.decode(new EncodedVideoChunk({ type: message.key ? "key" : "delta", timestamp: message.sequence * 33333, data: message.data }));
                    needsKey = false;
                  } catch (error) {
                    configure();
                    send(OSM.keyFrame());
                  }
                  break;
                }
                case "mark":
                  if (!input.read(message.milliseconds)) return end(OSM.ENDS[5]);
                  flush();
                  pump();
                  break;
                case "inputDone":
                  if (!input.done(message.through)) return end(OSM.ENDS[5]);
                  flush();
                  pump();
                  break;
                case "held": note.textContent = message.reason; break;
                case "resumed": note.textContent = ""; break;
                case "agentPointer": pointer.read(message); drawPointer(); break;
                case "lease": readLease(message); break;
                case "ended": end(message.reason); break;
                default: break;
              }
            };
            const timer = setInterval(() => {
              if (ended) return;
              if (input.stalled(now())) return end(OSM.ENDS[4]);
              ticks += 1;
              if (ticks % 5 === 0) send(OSM.alive());
            }, 1000);
            socket.onclose = () => {
              clearInterval(timer);
              if (ended) return;
              ended = true;
              hidePointer();
              driver.hidden = true;
              if (opened) { note.textContent = OSM.ENDS[1]; return; }
              // No opening came: the upgrade was refused, and a session that ended asks to sign in again.
              api("/v1/web/me").then((answer) => {
                me = answer;
                if (!answer.signedIn) return signIn();
                note.textContent = "This Mac didn't open the view.";
              }, (error) => { note.textContent = error.message; });
            };
            function at(event, clamp) {
              if (!last) return null;
              const box = canvas.getBoundingClientRect();
              const shown = OSM.video(last.mode, { x: 0, y: 0, width: box.width, height: box.height });
              const x = event.clientX - box.left, y = event.clientY - box.top;
              if (!clamp && !OSM.inside(x, y, shown)) return null;
              const placed = OSM.placement(last.mode, last.display);
              const p = OSM.displayPoint(x, y, shown, placed, last.display);
              return { epoch: last.epoch, x: p.x, y: p.y };
            }
            stage.addEventListener("pointerdown", (event) => {
              const point = at(event, false);
              if (!point) return;
              stage.focus();
              stage.setPointerCapture(event.pointerId);
              make({ kind: "buttonDown", button: OSM.BUTTONS[event.button] || 0, point });
              event.preventDefault();
            });
            stage.addEventListener("pointerup", (event) => {
              const point = at(event, true);
              if (point) make({ kind: "buttonUp", button: OSM.BUTTONS[event.button] || 0, point });
            });
            stage.addEventListener("pointermove", (event) => {
              const point = at(event, true);
              if (point) make({ kind: "move", point });
            });
            stage.addEventListener("wheel", (event) => {
              const point = at(event, false);
              if (!point) return;
              const scale = event.deltaMode === 1 ? 1 : 1 / 40;
              make({ kind: "scroll", point, dx: Math.max(-50, Math.min(50, -event.deltaX * scale)), dy: Math.max(-50, Math.min(50, -event.deltaY * scale)) });
              event.preventDefault();
            }, { passive: false });
            stage.addEventListener("contextmenu", (event) => event.preventDefault());
            for (const [type, kind] of [["keydown", "keyDown"], ["keyup", "keyUp"]]) {
              stage.addEventListener(type, (event) => {
                const key = OSM.KEYS[event.code];
                if (!key || (event.repeat && kind === "keyDown")) return;
                make({ kind, key });
                event.preventDefault();
              });
            }
            typed.addEventListener("keydown", (event) => {
              if (event.key !== "Enter" || event.isComposing) return;
              event.preventDefault();
              if (!typed.value) {
                typing.push({ kind: "keyDown", key: "return" }, { kind: "keyUp", key: "return" });
              } else {
                const cut = OSM.pieces(typed.value);
                if (!cut) { note.textContent = "That text has a character the machine can't type."; return; }
                typing.push(...cut.map((piece) => ({ kind: "text", text: piece })));
                typed.value = "";
              }
              pump();
            });
          }

          async function route() {
            try { me = await api("/v1/web/me"); } catch (error) { return show(failed(error)); }
            signOut.hidden = !me.signedIn;
            document.getElementById("title").textContent = me.mac;
            const path = location.pathname;
            if (path === "/passkeys/new") return enroll();
            if (!me.signedIn) return signIn();
            if (path.startsWith("/approve/")) return approve(path.slice(9));
            if (path.startsWith("/view/")) return viewer(path.slice(6));
            return home();
          }

          signOut.addEventListener("click", async () => { await api("/v1/web/session/end", {}).catch(() => {}); route(); });
          if ("serviceWorker" in navigator) navigator.serviceWorker.register("/sw.js").catch(() => {});
          document.addEventListener("visibilitychange", () => { if (!document.hidden && location.pathname === "/") route(); });
          route();
        }

        """#
}
