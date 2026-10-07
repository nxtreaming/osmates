#!/usr/bin/env python3
"""Drive a QEMU machine over QMP for spike S6: screenshots, and keyboard and pointer input through its emulated
USB HID devices (usb-kbd, usb-tablet).

Usage: qmp.py <socket> screenshot <file.png>
       qmp.py <socket> keys <combo> [<combo>...]      e.g. ctrl-alt-delete ret spc meta_l-r
       qmp.py <socket> type <text>
       qmp.py <socket> click <x> <y> [left|right] [width height]
       qmp.py <socket> status
"""
import json, socket, sys, time

def connect(path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(path)
    f = s.makefile("rw")
    json.loads(f.readline())  # greeting
    def call(command, **arguments):
        f.write(json.dumps({"execute": command, "arguments": arguments} if arguments else {"execute": command}) + "\n")
        f.flush()
        while True:
            reply = json.loads(f.readline())
            if "return" in reply or "error" in reply:
                if "error" in reply:
                    raise SystemExit(f"{command}: {reply['error']}")
                return reply["return"]
    call("qmp_capabilities")
    return call

SHIFTED = {'!': '1', '@': '2', '#': '3', '$': '4', '%': '5', '^': '6', '&': '7', '*': '8', '(': '9', ')': '0',
           '_': 'minus', '+': 'equal', '{': 'bracket_left', '}': 'bracket_right', '|': 'backslash', ':': 'semicolon',
           '"': 'apostrophe', '<': 'comma', '>': 'dot', '?': 'slash', '~': 'grave_accent'}
PLAIN = {' ': 'spc', '-': 'minus', '=': 'equal', '[': 'bracket_left', ']': 'bracket_right', '\\': 'backslash',
         ';': 'semicolon', "'": 'apostrophe', ',': 'comma', '.': 'dot', '/': 'slash', '`': 'grave_accent', '\n': 'ret'}

def qcodes(character):
    if character.isalpha():
        return (['shift'] if character.isupper() else []) + [character.lower()]
    if character.isdigit():
        return [character]
    if character in PLAIN:
        return [PLAIN[character]]
    if character in SHIFTED:
        return ['shift', SHIFTED[character]]
    raise SystemExit(f"cannot type {character!r}")

def main():
    call = connect(sys.argv[1])
    action, rest = sys.argv[2], sys.argv[3:]
    if action == "screenshot":
        call("screendump", filename=rest[0], format="png")
    elif action == "keys":
        for combo in rest:
            call("send-key", keys=[{"type": "qcode", "data": k} for k in combo.split("-")], **{"hold-time": 100})
            time.sleep(0.3)
    elif action == "type":
        for character in rest[0]:
            call("send-key", keys=[{"type": "qcode", "data": k} for k in qcodes(character)], **{"hold-time": 50})
            time.sleep(0.05)
    elif action == "click":
        x, y = int(rest[0]), int(rest[1])
        button = rest[2] if len(rest) > 2 else "left"
        width, height = (int(rest[3]), int(rest[4])) if len(rest) > 4 else (1024, 768)
        absolute = [{"type": "abs", "data": {"axis": "x", "value": x * 32767 // (width - 1)}},
                    {"type": "abs", "data": {"axis": "y", "value": y * 32767 // (height - 1)}}]
        call("input-send-event", events=absolute)
        time.sleep(0.1)
        call("input-send-event", events=[{"type": "btn", "data": {"down": True, "button": button}}])
        time.sleep(0.1)
        call("input-send-event", events=[{"type": "btn", "data": {"down": False, "button": button}}])
    elif action == "status":
        print(call("query-status"))

main()
