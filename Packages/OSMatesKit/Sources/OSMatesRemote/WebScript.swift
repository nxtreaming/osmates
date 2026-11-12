import Foundation
import OSMatesApplication
import OSMatesDomain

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

          const REASONS = \#(heldWords);
          // Why the machine's screen shows no picture, and what to do, in the remote window's words.
          function heldWords(code, machine) {
            const [problem, suggestion] = REASONS[code];
            const named = (words) => words.split("\u0001").join(machine);
            return { problem: named(problem), suggestion: named(suggestion) };
          }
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
              case 0x07: { const code = u8(); if (!REASONS[code]) throw new Error("reason"); out = { type: "held", code }; break; }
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


          // The host's numbers for the machine's buttons, and their names, which the router keeps.
          const BUTTON_NAMES = ["left", "right", "middle", "back", "forward"];

          const MODIFIERS = {
            shift: "shift", "right-shift": "shift", control: "control", "right-control": "control",
            option: "option", "right-option": "option", command: "command", "right-command": "command",
          };

          // Browsers say whether a modifier is down, not which side: both sides count as down.
          function flagKeys(event) {
            const keys = [];
            if (event.shiftKey) keys.push("shift", "right-shift");
            if (event.ctrlKey) keys.push("control", "right-control");
            if (event.altKey) keys.push("option", "right-option");
            if (event.metaKey) keys.push("command", "right-command");
            return keys;
          }

          // Apple's keyboards have Command where a PC's have the Windows key.
          const isApple = (platform) => /^(Mac|iPhone|iPad|iPod)/.test(String(platform || ""));

          // Mac Style from an Apple keyboard, as the remote window gives it; PC Style's Windows key is the guest's.
          function shortcutStyle(system, apple) {
            if (system === "macOS") return null;
            return apple ? "mac" : "pc";
          }

          // A Mac's browser tells each change of Caps Lock as a key down or up; another tells a press as its key down.
          function keyEvent(type, code, repeat, typed, apple) {
            const key = KEYS[code];
            if (!key) return null;
            const isDown = type === "keydown";
            if (key === "caps-lock") return isDown || apple ? { type: "modifier", key, down: isDown } : null;
            if (MODIFIERS[key]) return repeat ? null : { type: "modifier", key, down: isDown };
            if (isDown) {
              const characters = typeof typed === "string" && Array.from(typed).length === 1 ? typed : null;
              return { type: "keyDown", key, repeat: !!repeat, characters };
            }
            return { type: "keyUp", key };
          }

          // The machine window's KeyRouter; keys pressed with Command go up with it, as a Mac's browsers give no release.
          function keyRouter(style, system) {
            const modifierOf = (key) => MODIFIERS[key] || null;
            const order = (a, b) => (a < b ? -1 : a > b ? 1 : 0);
            const sorted = (set) => Array.from(set).sort(order);
            const down = (key) => ({ kind: "keyDown", key });
            const up = (key) => ({ kind: "keyUp", key });
            const newChord = () => ({ down: new Set(), hasControl: false, hasOption: false, isSpoiled: false });
            let commands = [], isDecided = false, role = new Set(), commandStyle = null;
            let waitingControl = null, personModifiers = new Set(), guestKeys = new Set();
            let pressedWithCommand = new Set(), dropsRelease = new Set(), buttons = new Set();
            let chord = newChord(), heldOption = null;

            const isChordKey = (key) => modifierOf(key) === "control" || modifierOf(key) === "option";
            function chordDown(key, modifier, othersDown) {
              if (modifier !== "control" && modifier !== "option") { chord.isSpoiled = true; return; }
              if (chord.down.size === 0) { chord.hasControl = false; chord.hasOption = false; chord.isSpoiled = othersDown; }
              chord.down.add(key);
              if (modifier === "control") chord.hasControl = true; else chord.hasOption = true;
            }
            const chordIsWhole = () => chord.hasControl && chord.hasOption && !chord.isSpoiled;
            function chordUp(key) {
              if (!chord.down.delete(key) || chord.down.size !== 0) return false;
              const whole = chordIsWhole();
              chord = newChord();
              return whole;
            }

            function guestModifiers() {
              const all = new Set([...personModifiers, ...role]);
              if (heldOption !== null) all.add(heldOption);
              return all;
            }
            const isDownInGuest = (key) => guestModifiers().has(key);
            const isAnyDownInGuest = (modifier) => Array.from(guestModifiers()).some((key) => modifierOf(key) === modifier);
            function press(key, set) {
              const was = isDownInGuest(key);
              set.add(key);
              return was ? [] : [down(key)];
            }
            const release = (key) => (isDownInGuest(key) ? [] : [up(key)]);
            const releaseFrom = (key, set) => (set.delete(key) ? release(key) : []);

            function sendWaitingControl() {
              if (!waitingControl) return [];
              const key = waitingControl.key;
              waitingControl = null;
              return press(key, personModifiers);
            }

            function liftPressedWithCommand() {
              const steps = [];
              for (const key of sorted(pressedWithCommand)) if (guestKeys.delete(key)) steps.push(up(key));
              pressedWithCommand = new Set();
              return steps;
            }

            function endCommand() {
              const steps = liftPressedWithCommand();
              for (const key of sorted(role)) steps.push(...releaseFrom(key, role));
              isDecided = false;
              commandStyle = null;
              return steps;
            }

            const types = (characters, letter) => typeof characters === "string" && characters.toLowerCase() === letter;

            // What an undecided Command becomes, from the key that follows it or a click or scroll (null).
            function decide(key, characters) {
              if (!commands.length || isDecided) return { steps: [], took: false };
              const control = sendWaitingControl();
              if (commandStyle === "pc") {
                isDecided = true;
                for (const command of commands) control.push(...press(command, role));
                return { steps: control, took: false };
              }
              if (commandStyle === "mac") {
                const others = Array.from(personModifiers);
                if (key === "tab" && others.every((other) => other === "shift" || other === "right-shift")) {
                  isDecided = true;
                  return { steps: control.concat(press("option", role)), took: false };
                }
                if (key === "space" && !others.length) {
                  dropsRelease.add("space");
                  return { steps: [down("command"), up("command")], took: true };
                }
                if (key && types(characters, "q") && !others.length && system === "windows") {
                  dropsRelease.add(key);
                  return { steps: [down("option"), down("f4"), up("f4"), up("option")], took: true };
                }
                isDecided = true;
                return { steps: control.concat(press("control", role)), took: false };
              }
              return { steps: control, took: false };
            }

            function keyDown(key, isRepeat, characters) {
              chord.isSpoiled = true;
              // The guest repeats a key it holds itself.
              if (isRepeat) return [];
              dropsRelease.delete(key);
              const control = sendWaitingControl();
              const decision = decide(key, characters);
              if (decision.took) return control.concat(decision.steps);
              guestKeys.add(key);
              if (isAnyDownInGuest("command") || commands.length) pressedWithCommand.add(key);
              return control.concat(decision.steps, [down(key)]);
            }

            function keyUp(key) {
              if (dropsRelease.delete(key)) return [];
              if (!guestKeys.delete(key)) return [];
              pressedWithCommand.delete(key);
              return [up(key)];
            }

            function commandDown(key) {
              chord.isSpoiled = true;
              if (commands.includes(key)) return [];
              if (!commands.length) { commandStyle = style; isDecided = false; }
              commands.push(key);
              // In PC Style a Command pressed once the others decided is its side's Windows key at once.
              return commandStyle === "pc" && isDecided ? press(key, role) : [];
            }

            function commandUp(key) {
              const index = commands.indexOf(key);
              if (index < 0) return [];
              let steps = [];
              // A lone tap, as Windows opens Start and GNOME the overview on. Mac Style sends nothing for it.
              if (!isDecided && commandStyle === "pc") steps = steps.concat(decide(null, null).steps);
              commands.splice(index, 1);
              if (!commands.length) steps = steps.concat(liftPressedWithCommand());
              if (isDecided && commandStyle === "pc") steps = steps.concat(releaseFrom(key, role));
              if (!commands.length) steps = steps.concat(endCommand());
              return steps;
            }

            function modifierDown(key) {
              const modifier = modifierOf(key);
              if (!modifier || (waitingControl && waitingControl.key === key)) return [];
              const othersDown = commands.length > 0 || Array.from(personModifiers).some((other) => !isChordKey(other));
              chordDown(key, modifier, othersDown);
              if (modifier === "control" && style === "mac" && !waitingControl && guestModifiers().size === 0) {
                waitingControl = { key, isUsed: false };
                return [];
              }
              return sendWaitingControl().concat(press(key, personModifiers));
            }

            // A waiting Control let go unused is a tap; used by a secondary click, nothing.
            function modifierUp(key) {
              if (waitingControl && waitingControl.key === key) {
                const used = waitingControl.isUsed;
                waitingControl = null;
                chordUp(key);
                return used ? [] : [down(key), up(key)];
              }
              const modifier = modifierOf(key);
              if (!modifier || !personModifiers.has(key)) return [];
              // Windows shows its menus' key tips when Alt goes up before Control, so a whole chord's Option waits.
              if (modifier === "option" && chordIsWhole() && isAnyDownInGuest("control")) {
                chordUp(key);
                personModifiers.delete(key);
                heldOption = key;
                return [];
              }
              let steps = [];
              const otherCommand = Array.from(guestModifiers()).some((other) => other !== key && modifierOf(other) === "command");
              if (modifier === "command" && !commands.length && !otherCommand) steps = steps.concat(liftPressedWithCommand());
              steps = steps.concat(releaseFrom(key, personModifiers));
              if (modifier === "control" && !isAnyDownInGuest("control") && heldOption !== null) {
                const option = heldOption;
                heldOption = null;
                steps = steps.concat(release(option));
              }
              chordUp(key);
              return steps;
            }

            // The keys the browser no longer has down go up in the guest; a Command that hasn't reached it goes nowhere.
            function sync(mac, event) {
              const own = event && event.type === "modifier" ? event.key : null;
              let steps = [];
              for (const command of commands.slice()) {
                if (mac.has(command) || command === own) continue;
                commands = commands.filter((other) => other !== command);
                if (!commands.length) steps = steps.concat(liftPressedWithCommand());
                if (isDecided && commandStyle === "pc") steps = steps.concat(releaseFrom(command, role));
                if (!commands.length) steps = steps.concat(endCommand());
              }
              for (const key of sorted(personModifiers)) {
                if (mac.has(key) || key === own) continue;
                steps = steps.concat(releaseFrom(key, personModifiers));
                chord = newChord();
              }
              if (waitingControl && !mac.has(waitingControl.key) && waitingControl.key !== own) {
                waitingControl = null;
                chord = newChord();
              }
              if (heldOption !== null && !mac.has(heldOption) && !isAnyDownInGuest("control")) {
                const option = heldOption;
                heldOption = null;
                steps = steps.concat(release(option));
              }
              return steps;
            }

            function routed(event) {
              switch (event.type) {
                case "keyDown": return keyDown(event.key, !!event.repeat, event.characters === undefined ? null : event.characters);
                case "keyUp": return keyUp(event.key);
                case "modifier":
                  // Each change of the Caps Lock flag is a press of the key.
                  if (event.key === "caps-lock") {
                    chord.isSpoiled = true;
                    return sendWaitingControl().concat([down("caps-lock"), up("caps-lock")]);
                  }
                  if (modifierOf(event.key) === "command" && style !== null) {
                    return event.down ? commandDown(event.key) : commandUp(event.key);
                  }
                  return event.down ? modifierDown(event.key) : modifierUp(event.key);
                case "pointer": {
                  chord.isSpoiled = true;
                  const steps = sendWaitingControl().concat(decide(null, null).steps);
                  if (event.button) buttons.add(event.button);
                  return steps;
                }
                case "secondaryClick":
                  chord.isSpoiled = true;
                  if (waitingControl) waitingControl.isUsed = true;
                  buttons.add("right");
                  return [];
                default:
                  return [];
              }
            }

            return {
              // The key changes for the guest, in order; `mac`, the modifiers the browser had down at the event.
              route(event, mac) {
                let steps = mac ? sync(new Set(mac), event) : [];
                const isControlRelease = event.type === "modifier" && !event.down && modifierOf(event.key) === "control";
                if (heldOption !== null && !isControlRelease) {
                  const option = heldOption;
                  heldOption = null;
                  steps = steps.concat(release(option));
                }
                return steps.concat(routed(event));
              },
              // In Mac Style a left press with Control alone, waiting or down, is the right button's.
              isSecondaryClick(mods) {
                return style === "mac" && !commands.length && guestModifiers().size === 0 && mods.length > 0
                  && mods.every((key) => modifierOf(key) === "control");
              },
              buttonUp(button) { buttons.delete(button); },
              // What the guest has down goes up there; a Command that never reached it goes nowhere.
              captureEnded() {
                const lifted = { keys: sorted(guestKeys).concat(sorted(guestModifiers())), buttons: sorted(buttons) };
                commands = []; isDecided = false; role = new Set(); commandStyle = null; waitingControl = null;
                personModifiers = new Set(); guestKeys = new Set(); pressedWithCommand = new Set();
                dropsRelease = new Set(); buttons = new Set(); chord = newChord(); heldOption = null;
                return lifted;
              },
            };
          }

          // The remote window's Machine menu, in its order; the lease's commands need the open view.
          function machineCommands(state) {
            const lease = state.lease, open = state.open, machine = state.machine;
            const off = machine.state === "stopped" || machine.state === "failed" || machine.state === "suspended";
            const on = machine.state === "running" || machine.state === "paused";
            const idle = !state.powering;
            const signs = machine.system === "macOS" || machine.system === "windows";
            const commands = [
              [
                { action: machine.state === "suspended" ? "resume" : "start", enabled: idle && off },
                { action: "suspend", enabled: idle && on },
                { action: "shutDown", enabled: idle && on },
              ],
              [
                { action: "takeControl", enabled: open && !!lease && !lease.paused },
                { action: "resumeAgent", enabled: open && !!lease && lease.paused },
                { action: "endAgentSession", enabled: open && !!lease },
                { action: "undoAgentSession", enabled: open && !!lease && !state.undoing },
              ],
            ];
            if (signs) commands.push([{ action: "signIn", enabled: open && !state.signingIn }]);
            return commands;
          }

          const TITLES = {
            start: "Start", resume: "Resume", suspend: "Suspend", shutDown: "Shut Down", takeControl: "Take Control",
            resumeAgent: "Resume Agent", endAgentSession: "End Agent Session", undoAgentSession: "Undo Agent Session…",
            signIn: "Sign In",
          };

          // The remote window's words for a command the Mac didn't do.
          function failureTitle(action, machine) {
            switch (action) {
              case "signIn": return "“" + machine + "” was not signed in";
              case "takeControl": return "Control was not taken";
              case "resumeAgent": return "The agent was not resumed";
              case "endAgentSession": return "The agent’s session did not end";
              case "undoAgentSession": return "The agent’s session was not undone";
              case "start": case "resume": return "“" + machine + "” did not start";
              case "shutDown": return "“" + machine + "” did not shut down";
              case "suspend": return "“" + machine + "” was not suspended";
              default: return "“" + machine + "” didn’t do that";
            }
          }

          const SIGN_IN_FAILED = "The machine didn’t take the password. Sign in at the machine’s window on its own Mac.";
          const noSessionSnapshot = (machine) => "“" + machine + "” has no snapshot of an agent’s session to return to.";

          // `agent`, the lease's name, stands in for a snapshot that names no agent.
          function undoQuestion(undo, machine, mac, time, agent) {
            const running = machine.state === "running" || machine.state === "paused" || machine.state === "stopping";
            const lines = [
              "The disks of “" + machine.name + "” return to " + time + ". Changes since then are lost, yours included.",
              running ? "It’s turned off without shutting down, and writes to shared folders it hadn’t finished are lost too." : null,
              "Copies on “" + mac + "” stay as they are.",
              undo.savedFirst || null,
            ];
            return {
              title: "Undo " + (undo.agent || agent || "the agent") + "’s session on “" + machine.name + "”?",
              message: lines.filter(Boolean).join(" "),
              action: "Undo Session",
            };
          }

          // What each command's answer carries; a stream cut short parses as an answer without it.
          const ANSWERS = {
            "/v1/web/control": "controlled", "/v1/web/sign-in": "status", "/v1/web/session-undo": "undo",
            "/v1/web/undo": "undone", "/v1/web/power": "powered",
          };
          const answered = (path, answer) => !Object.hasOwn(ANSWERS, path)
            || (answer !== null && typeof answer === "object" && ANSWERS[path] in answer);

          return { encode64, decode64, utf8, text, KEYS, BUTTONS, BUTTON_NAMES, ENDS, encodeInput, encodeAck, alive,
            keyFrame, decode, heldWords, codec, placement, video, displayPoint, inside, videoPoint, ARROW, motion,
            agentPointer, leaseWords, keyChanges, pieces, allowance, viewerInput, frameAcks, opening, flagKeys, isApple,
            shortcutStyle, keyEvent, keyRouter, machineCommands, TITLES, failureTitle, SIGN_IN_FAILED, noSessionSnapshot,
            undoQuestion, answered };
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

          // What a view leaves running, which the next page ends.
          let teardown = [];

          function leave() {
            for (const end of teardown.splice(0)) end();
          }

          function show(...nodes) {
            leave();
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
            // A long command's answer streams as 200, its refusal in the body.
            if (!response.ok || typeof answer.error === "string" || !OSM.answered(path, answer)) {
              const error = new Error(answer.error || "This Mac didn't answer.");
              error.status = response.status;
              error.code = answer.code;
              throw error;
            }
            return answer;
          }

          // The dialog itself takes the focus, so no button is the default and Return does nothing; Escape cancels.
          function ask(title, message, buttons) {
            return new Promise((resolve) => {
              const dialog = el("dialog", { "aria-label": title, tabindex: "-1" });
              const done = (value) => {
                dialog.close();
                dialog.remove();
                resolve(value);
              };
              dialog.addEventListener("cancel", (event) => { event.preventDefault(); done(null); });
              dialog.append(el("h2", { text: title }), el("p", { text: message }),
                el("div", { class: "actions" }, ...buttons.map((button) =>
                  el("button", { type: "button", text: button.title, onclick: () => done(button.value) }))));
              document.body.append(dialog);
              dialog.showModal();
              dialog.focus();
            });
          }

          const tell = (title, message) => ask(title, message, [{ title: "OK", value: true }]);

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
              list.append(el("li", {}, el("div", {}, el("div", { text: machine.name }), el("div", { class: "detail", text: detail })),
                view || startButton(machine)));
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

          // Start, or Resume a suspended machine, from the list; the Mac opens no window for it.
          function startButton(machine) {
            const action = OSM.machineCommands({ machine, open: false })[0][0];
            if (!action.enabled) return null;
            const button = el("button", { type: "button", text: OSM.TITLES[action.action], onclick: async () => {
              button.disabled = true;
              try {
                await api("/v1/web/power", { machine: machine.id, action: "start" });
              } catch (error) {
                if (error.status === 401) return signIn();
                await tell(OSM.failureTitle(action.action, machine.name), error.message);
              }
              if (location.pathname === "/") home();
            } });
            return button;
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

          const PROFILES = [["read-only", "Read Only"], ["operator", "Operator"], ["full", "Full"]];

          // A cloud client's request: who asks, where its code goes and the profile it gets, then the Mac's own
          // approval; the client's redirect carries the code or the refusal.
          async function authorize() {
            if (!me.cloud) return show(el("p", { text: "This Mac serves no cloud clients." }));
            let step;
            try {
              step = await api("/v1/web/oauth/request", { query: location.search.replace(/^\?/, "") });
            } catch (error) {
              if (error.status === 401) return signIn();
              return show(el("h2", { text: "This request can't go on" }), failed(error));
            }
            if (step.redirect) return location.assign(step.redirect);
            const ask = step.ask;
            const status = el("div");
            const profile = el("select", { "aria-label": "Profile" });
            for (const [value, label] of PROFILES) {
              const option = el("option", { value, text: label });
              if (value === "operator") option.selected = true;
              profile.append(option);
            }
            const buttons = [];
            const send = (allow) => async () => {
              for (const button of buttons) button.disabled = true;
              status.replaceChildren(el("p", { text: allow ? "Approve it on " + me.mac + " too. OSMates shows the request there." : "Telling the client..." }));
              try {
                let answer = await api("/v1/web/oauth/answer", { request: ask.request, allow, profile: profile.value });
                const until = Date.now() + 6 * 60 * 1000;
                while (answer.waiting && Date.now() < until) {
                  await new Promise((resolve) => setTimeout(resolve, 2000));
                  answer = await api("/v1/web/oauth/poll", { request: ask.request });
                }
                if (answer.redirect) location.assign(answer.redirect);
                else status.replaceChildren(failed(new Error("Your Mac didn't answer. Start again from the client.")));
              } catch (error) {
                status.replaceChildren(failed(error));
              }
            };
            buttons.push(el("button", { type: "button", class: "primary", text: "Continue", onclick: send(true) }),
              el("button", { type: "button", text: "Don't Allow", onclick: send(false) }));
            show(el("h2", { text: ask.client + " asks to use OSMates on " + me.mac }),
              el("p", { text: "Its codes go to " + ask.redirectHost + "." }),
              ask.documentHost ? el("p", { class: "detail", text: "Its details come from " + ask.documentHost + "." }) : null,
              ask.localhostOnly ? el("p", { class: "error", text: "It sends codes only to a computer's own address, which any program there can take. Continue only if you started this on that computer." }) : null,
              el("label", {}, "Profile ", profile),
              el("div", { class: "actions" }, ...buttons), status);
          }

          // One view of a machine; the box's text goes a piece at a time, each once the input before it is done.
          async function viewer(id) {
            leave();
            if (!me.view || !("VideoDecoder" in window)) return show(el("p", { text: "This browser can't show the machine." }), el("a", { href: "/", text: "Back" }));
            let current;
            try {
              current = (await api("/v1/web/machines")).find((machine) => machine.id === id);
            } catch (error) {
              if (error.status === 401) return signIn();
              return show(failed(error), el("a", { href: "/", text: "Back" }));
            }
            if (!current) return show(el("h2", { text: "This Machine Isn’t Listed" }), el("p", { text: me.mac + " doesn’t list it now. Open it again from your machines." }), el("a", { href: "/", text: "Back" }));
            main.className = "viewer";
            const canvas = el("canvas");
            const noteText = el("span");
            const noteDetail = el("span", { class: "detail" });
            const noteActions = el("span", { class: "actions" });
            const note = el("div", { class: "note", role: "status" }, noteText, noteDetail, noteActions);
            const arrow = el("canvas", { class: "arrow" });
            const tag = el("span", { class: "tag" });
            const agent = el("div", { class: "agent", "aria-hidden": "true", hidden: "" }, arrow, tag);
            const stage = el("div", { class: "stage", tabindex: "0" }, canvas, agent, note);
            const typed = el("input", { type: "text", maxlength: "256", placeholder: "Type here, then press Return to send", "aria-label": "Text to send" });
            const driver = el("p", { class: "lease", hidden: "" });
            const control = el("button", { type: "button", hidden: "" });
            const menu = el("select", { "aria-label": "Machine" });
            const keys = el("select", { "aria-label": "Send Keys" });
            const toolbar = el("div", { class: "toolbar" }, el("a", { href: "/", text: "Done" }), control, menu, keys, typed, driver);
            main.replaceChildren(toolbar, stage);
            const context = canvas.getContext("2d");
            const pointer = OSM.agentPointer();
            const reduceMotion = matchMedia("(prefers-reduced-motion: reduce)");
            const apple = OSM.isApple(navigator.platform);
            const router = OSM.keyRouter(OSM.shortcutStyle(current.system, apple), current.system);
            let drawn = null, resting = null, lease = null, held = null;
            let powering = null, signingIn = false, undoing = false, keyEntries = [];
            function say(text, ...actions) { explain(text, "", ...actions); }
            function explain(text, detail, ...actions) {
              noteText.textContent = text;
              noteDetail.textContent = detail;
              noteActions.replaceChildren(...actions);
            }
            say("Opening the view...");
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
            // The menus are made again only when what they offer changed, so an open picker stays as it is.
            let offered = "";
            function fillCommands() {
              const open = opened && !ended;
              const groups = OSM.machineCommands({ machine: current, lease, open, powering, signingIn, undoing });
              const sendsKeys = open && input.ready() && current.state === "running";
              const offer = JSON.stringify([groups, current.keys, sendsKeys]);
              if (offer === offered) return;
              offered = offer;
              const options = [el("option", { value: "", text: "Machine", selected: "", disabled: "" })];
              groups.forEach((group, index) => {
                if (index) options.push(el("hr"));
                for (const command of group) {
                  const option = el("option", { value: command.action, text: OSM.TITLES[command.action] });
                  option.disabled = !command.enabled;
                  options.push(option);
                }
              });
              menu.replaceChildren(...options);
              const quick = groups[1].find((command) => (command.action === "takeControl" || command.action === "resumeAgent") && command.enabled);
              control.hidden = !quick;
              if (quick) {
                control.textContent = OSM.TITLES[quick.action];
                control.dataset.action = quick.action;
              }
              keyEntries = [];
              const entries = [el("option", { value: "", text: "Keys", selected: "", disabled: "" })];
              const add = (entry, into) => {
                const option = el("option", { value: String(keyEntries.length), text: entry.title });
                if (entry.help) option.title = entry.help;
                into.push(option);
                keyEntries.push(entry);
              };
              current.keys.groups.forEach((group, index) => {
                if (index) entries.push(el("hr"));
                for (const entry of group) add(entry, entries);
              });
              if (current.keys.lacking.length) {
                const lacking = [];
                for (const entry of current.keys.lacking) add(entry, lacking);
                entries.push(el("optgroup", { label: "Keys a Mac Keyboard Lacks" }, ...lacking));
              }
              keys.replaceChildren(...entries);
              keys.disabled = !sendsKeys;
            }
            function readLease(message) {
              pointer.read(message);
              lease = message.lease;
              driver.textContent = OSM.leaseWords(message.lease);
              driver.hidden = !message.lease;
              drawPointer();
              fillCommands();
            }
            async function refreshMachine() {
              try {
                const found = (await api("/v1/web/machines")).find((machine) => machine.id === id);
                if (found) current = found;
              } catch (error) {
                if (error.status === 401) return signIn();
              }
              fillCommands();
              if (ended) offerAfterEnd();
            }
            paintArrow();
            const resized = () => { paintArrow(); drawPointer(); };
            addEventListener("resize", resized);
            const socket = new WebSocket("wss://" + location.host + "/v1/web/view?machine=" + encodeURIComponent(id));
            socket.binaryType = "arraybuffer";
            const started = performance.now();
            const now = () => performance.now() - started;
            const input = OSM.viewerInput();
            const typing = [];
            let opened = false, ended = false, endedReason = "", decoder = null, stream = null, needsKey = true, askedKey = false;
            let last = null, ticks = 0, secondary = false, lastPoint = null;
            const send = (bytes) => { if (socket.readyState === 1) socket.send(bytes); };
            const acks = OSM.frameAcks(send);
            const polling = setInterval(() => { if (!document.hidden) refreshMachine(); }, 5000);
            teardown.push(() => {
              clearInterval(polling);
              removeEventListener("resize", resized);
              ended = true;
              socket.close();
            });
            // A view that ended offers to open it again, and Start once the machine is off.
            function offerAfterEnd() {
              const actions = [el("button", { type: "button", text: "Open Again", onclick: () => viewer(id) })];
              const start = OSM.machineCommands({ machine: current, open: false, powering })[0][0];
              if (start.enabled) actions.push(el("button", { type: "button", text: OSM.TITLES[start.action], onclick: () => run(start.action) }));
              say(endedReason, ...actions);
            }
            function end(reason) {
              if (ended) return;
              ended = true;
              endedReason = reason;
              hidePointer();
              driver.hidden = true;
              lease = null;
              input.drop();
              typing.length = 0;
              router.captureEnded();
              if (decoder && decoder.state !== "closed") decoder.close();
              socket.close();
              fillCommands();
              offerAfterEnd();
              refreshMachine();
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
            // A key the machine's keyboard lacks goes nowhere, as on its own Mac.
            function keySteps(steps) {
              const lacks = new Set(current.keys.missing);
              for (const step of steps) if (!lacks.has(step.key)) make(step);
            }
            // What the machine holds of the person's goes up there.
            function liftHeld() {
              const lifted = router.captureEnded();
              keySteps(lifted.keys.map((key) => ({ kind: "keyUp", key })));
              if (!lastPoint) return;
              for (const button of lifted.buttons) make({ kind: "buttonUp", button: OSM.BUTTON_NAMES.indexOf(button), point: lastPoint });
            }
            // Reverts only to the snapshot the person confirmed; a newer one asks again.
            async function undoSession() {
              for (;;) {
                const { undo } = await api("/v1/web/session-undo", { machine: id });
                if (!undo) return tell(OSM.failureTitle("undoAgentSession", current.name), OSM.noSessionSnapshot(current.name));
                const time = new Date(undo.createdAt).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
                const words = OSM.undoQuestion(undo, current, me.mac, time, lease && lease.name);
                const chosen = await ask(words.title, words.message, [{ title: "Cancel", value: false }, { title: words.action, value: true }]);
                if (!chosen) return;
                try {
                  await api("/v1/web/undo", { machine: id, snapshot: undo.snapshot });
                  return;
                } catch (error) {
                  if (error.code !== "sessionSnapshotChanged") throw error;
                }
              }
            }
            const POWER = ["start", "resume", "shutDown", "suspend"];
            // A second click before the Mac answers goes nowhere, so the first keeps its flag until its answer.
            async function run(action) {
              const name = current.name;
              const power = POWER.includes(action);
              if ((power && powering) || (action === "signIn" && signingIn) || (action === "undoAgentSession" && undoing)) return;
              try {
                switch (action) {
                  case "takeControl": await api("/v1/web/control", { machine: id, change: "pause" }); break;
                  case "resumeAgent": await api("/v1/web/control", { machine: id, change: "resume" }); break;
                  case "endAgentSession": await api("/v1/web/control", { machine: id, change: "end" }); break;
                  case "undoAgentSession":
                    undoing = true;
                    fillCommands();
                    await undoSession();
                    break;
                  case "signIn": {
                    signingIn = true;
                    fillCommands();
                    const answer = await api("/v1/web/sign-in", { machine: id, assumingLocked: held === 6 });
                    if (answer.status === "failed") await tell(OSM.failureTitle("signIn", name), OSM.SIGN_IN_FAILED);
                    break;
                  }
                  case "start": case "resume": case "shutDown": case "suspend": {
                    powering = action;
                    fillCommands();
                    await api("/v1/web/power", { machine: id, action: action === "resume" ? "start" : action });
                    // Once the machine runs, the page views it again, unless it went to another page meanwhile.
                    if ((action === "start" || action === "resume") && ended && main.contains(stage)) return viewer(id);
                    break;
                  }
                  default: return;
                }
              } catch (error) {
                if (error.status === 401) return signIn();
                await tell(OSM.failureTitle(action, name), error.message);
              } finally {
                if (power) powering = null;
                if (action === "signIn") signingIn = false;
                if (action === "undoAgentSession") undoing = false;
              }
              refreshMachine();
            }
            control.addEventListener("click", () => run(control.dataset.action));
            menu.addEventListener("change", () => {
              const action = menu.value;
              menu.value = "";
              run(action);
            });
            // Each entry goes as the view's key changes, the modifiers down in order, the key, then up the other way.
            keys.addEventListener("change", () => {
              const entry = keyEntries[Number(keys.value)];
              keys.value = "";
              if (!entry) return;
              for (const key of entry.keys) make({ kind: "keyDown", key });
              for (const key of entry.keys.slice().reverse()) make({ kind: "keyUp", key });
            });
            fillCommands();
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
            // The last frame dims under why the screen can't be sent; a held login window or lock is what Sign In ends.
            function readHeld(code) {
              held = code;
              stage.classList.add("held");
              const words = OSM.heldWords(code, current.name);
              const signs = (code === 5 || code === 6) && (current.system === "macOS" || current.system === "windows");
              explain(words.problem, words.suggestion, ...(signs ? [el("button", { type: "button", text: OSM.TITLES.signIn, onclick: () => run("signIn") })] : []));
            }
            socket.onmessage = (event) => {
              if (ended) return;
              if (typeof event.data === "string") {
                const answer = OSM.opening(event.data);
                if (opened || !answer.opened) return end(opened ? OSM.ENDS[5] : answer.error);
                opened = true;
                say("");
                fillCommands();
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
                case "mark": {
                  const first = !input.ready();
                  if (!input.read(message.milliseconds)) return end(OSM.ENDS[5]);
                  if (first) fillCommands();
                  flush();
                  pump();
                  break;
                }
                case "inputDone":
                  if (!input.done(message.through)) return end(OSM.ENDS[5]);
                  flush();
                  pump();
                  break;
                case "held": readHeld(message.code); break;
                case "resumed": held = null; stage.classList.remove("held"); say(""); break;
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
            teardown.push(() => clearInterval(timer));
            socket.onclose = () => {
              clearInterval(timer);
              if (ended) return;
              if (opened) return end(OSM.ENDS[1]);
              ended = true;
              hidePointer();
              driver.hidden = true;
              // No opening came: the upgrade was refused, and a session that ended asks to sign in again.
              api("/v1/web/me").then((answer) => {
                me = answer;
                if (!answer.signedIn) return signIn();
                endedReason = "This Mac didn't open the view.";
                offerAfterEnd();
              }, (error) => { endedReason = error.message; offerAfterEnd(); });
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
            const buttonOf = (event) => OSM.BUTTON_NAMES[OSM.BUTTONS[event.button] || 0];
            // In Mac Style a Control-click is the right button's, its press and release both.
            stage.addEventListener("pointerdown", (event) => {
              const point = at(event, false);
              if (!point) return;
              stage.focus();
              stage.setPointerCapture(event.pointerId);
              const modifiers = OSM.flagKeys(event);
              let button = buttonOf(event);
              secondary = button === "left" && router.isSecondaryClick(modifiers);
              if (secondary) button = "right";
              keySteps(router.route(secondary ? { type: "secondaryClick" } : { type: "pointer", button }, modifiers));
              lastPoint = point;
              make({ kind: "buttonDown", button: OSM.BUTTON_NAMES.indexOf(button), point });
              event.preventDefault();
            });
            stage.addEventListener("pointerup", (event) => {
              let button = buttonOf(event);
              if (secondary && button === "left") button = "right";
              if (button === "right") secondary = false;
              router.buttonUp(button);
              const point = at(event, true);
              if (!point) return;
              lastPoint = point;
              make({ kind: "buttonUp", button: OSM.BUTTON_NAMES.indexOf(button), point });
            });
            stage.addEventListener("pointermove", (event) => {
              const point = at(event, true);
              if (!point) return;
              lastPoint = point;
              make({ kind: "move", point });
            });
            stage.addEventListener("wheel", (event) => {
              const point = at(event, false);
              if (!point) return;
              keySteps(router.route({ type: "pointer", button: null }, OSM.flagKeys(event)));
              const scale = event.deltaMode === 1 ? 1 : 1 / 40;
              make({ kind: "scroll", point, dx: Math.max(-50, Math.min(50, -event.deltaX * scale)), dy: Math.max(-50, Math.min(50, -event.deltaY * scale)) });
              event.preventDefault();
            }, { passive: false });
            stage.addEventListener("contextmenu", (event) => event.preventDefault());
            for (const type of ["keydown", "keyup"]) {
              stage.addEventListener(type, (event) => {
                if (event.isComposing || !OSM.KEYS[event.code]) return;
                event.preventDefault();
                const routed = OSM.keyEvent(type, event.code, event.repeat, event.key, apple);
                if (routed) keySteps(router.route(routed, OSM.flagKeys(event)));
              });
            }
            stage.addEventListener("blur", liftHeld);
            typed.addEventListener("keydown", (event) => {
              if (event.key !== "Enter" || event.isComposing) return;
              event.preventDefault();
              if (!typed.value) {
                typing.push({ kind: "keyDown", key: "return" }, { kind: "keyUp", key: "return" });
              } else {
                const cut = OSM.pieces(typed.value);
                if (!cut) { say("That text has a character the machine can't type."); return; }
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
            if (path === "/oauth/authorize") return authorize();
            return home();
          }

          signOut.addEventListener("click", async () => { await api("/v1/web/session/end", {}).catch(() => {}); route(); });
          if ("serviceWorker" in navigator) navigator.serviceWorker.register("/sw.js").catch(() => {});
          document.addEventListener("visibilitychange", () => { if (!document.hidden && location.pathname === "/") route(); });
          route();
        }

        """#

    // Each reason's problem and suggestion as the app words them, U+0001 standing for the machine's name.
    static let heldWords: String = {
        let placeholder = "\u{1}"
        let words = Dictionary(
            uniqueKeysWithValues: RemoteViewReason.allCases.map { reason in
                let explanation = Explanation(ServiceError.remoteViewUnavailable(machine: placeholder, reason: reason))
                return (String(reason.code), [explanation.problem.description, explanation.suggestion ?? ""])
            })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let json = try? encoder.encode(words) else { preconditionFailure("strings always encode") }
        return String(decoding: json, as: UTF8.self)
    }()
}
