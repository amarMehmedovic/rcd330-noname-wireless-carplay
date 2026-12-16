#!/usr/bin/env python3
"""A stand-in for radio/vmf/wcp-vmf AND the radio behind it (connect_mgr, HMI), for testing the translator's
WCP_RADIO_HOOK=vmf on the build machine. wcpd starts it as its VMF helper (WCP_VMF_HELPER) and talks the same
line protocol (radio/vmf/wcp-vmf.c). Written from the emulator runs of docs/design/phase3-airplay-server.md §12-§15
(M4, M5, C1, R1); NOT from the radio's code, and nothing here proves the real radio behaves so.

What the pretend radio does:
  - prints "ready", acknowledges every send with "sent G S LEN 0"; "quit" ends it (noted, not a send);
  - 200:1 add with USB mode 1: stores it; 0.3 s later connect_mgr's own answers to the HMI's 130:2 / 130:3: a name
    of 20 zero bytes "msg 201 3 20 00 ..." and, 0.05 s later, the empty serial "msg 201 4 1 00" (runs V2/R1);
  - 201:3: stores the name shown in the App-Connect tile (UTF-8, up to the zero byte; noted as an event);
  - 201:4: stores the serial (text up to the zero byte);
  - 201:8 [5,1] with USB mode 1 and apps bit 16: a serial in its phone list -> 129:14, then 129:20 ("page 113",
    the HMI starts CarPlay itself); a new serial -> "page 115": the pretend user presses Connect after
    control['user_delay'] s (control['user'] == 'connect') or does nothing ('ignore'); Connect adds the serial
    to the list (at most 10, most recent first) and starts CarPlay the same way;
  - on 129:20 it creates control['listen_file'] (mock_radio_airplay.py --listen-after waits for it: the AirPlay
    server "comes up" only then) and notes whether the plug-in flag (WCP_WIRELESS_FLAG) exists with pid= in it;
  - 200:1 [1,1,...] (iOS-typed remove) clears its state;
  - control['echo']: every message wcpd sends comes back as a spied message too (whether real VMF does that is
    unknown); control['hmi_off']: the HMI never starts CarPlay (as if CarPlay were switched off).
Driven by files in $MOCK_VMF_DIR, read every 0.1 s: control.json (the settings above), inject (lines printed as
spied messages, e.g. a cable add "msg 200 1 5 00 01 01 18 00"; removed after use), die (exit at once, removed).
It also prints the HMI's heartbeat 129:19 every second (not recorded). Every send and every emitted message goes to events.jsonl {t, kind: send|emit|note, line}; spawns counts starts.
"""
import json, os, sys, threading, time

D = os.environ['MOCK_VMF_DIR']
FLAG = os.environ.get('WCP_WIRELESS_FLAG', '')
out_lock = threading.Lock()
st = {'usb_mode': 0, 'apps': 0, 'serial': None, 'list': []}
lst = os.path.join(D, 'hmi-list.json')
if os.path.exists(lst): st['list'] = json.load(open(lst))
open(os.path.join(D, 'spawns'), 'a').write('x')

def control():
    try: return json.load(open(os.path.join(D, 'control.json')))
    except (OSError, ValueError): return {}

def event(kind, line):
    with open(os.path.join(D, 'events.jsonl'), 'a') as f:
        f.write(json.dumps({'t': time.time(), 'kind': kind, 'line': line}) + '\n')

def emit(line):
    with out_lock:
        sys.stdout.write(line + '\n'); sys.stdout.flush()
    event('emit', line)

def later(s, fn): threading.Timer(s, fn).start()

def start_carplay():
    c = control()
    flag = open(FLAG).read() if FLAG and os.path.exists(FLAG) else ''
    event('note', f'129:20; plug-in flag {"present" if "pid=" in flag else "MISSING"}')
    emit('msg 129 14 0')
    def go():
        emit('msg 129 20 0')
        if c.get('listen_file'): open(c['listen_file'], 'w').write('up')
    later(0.5, go)

def remember(serial):
    if serial in st['list']: st['list'].remove(serial)
    st['list'].insert(0, serial); del st['list'][10:]
    json.dump(st['list'], open(lst, 'w'))

def on_send(g, s, data):
    c = control()
    if c.get('echo'): emit(f'msg {g} {s} {len(data)}' + ''.join(f' {b:02x}' for b in data))
    if (g, s) == (200, 1) and len(data) >= 5:
        st['usb_mode'] = data[2]; st['apps'] = data[3]
        if data[0] == 0 and data[2] == 1:   # connect_mgr's empty name, then its empty serial
            later(0.3, lambda: emit('msg 201 3 20' + ' 00' * 20))
            later(0.35, lambda: emit('msg 201 4 1 00'))
        if data[0] == 1 and data[1] == 1: st.update(serial=None, usb_mode=0)
    elif (g, s) == (201, 3):
        st['name'] = bytes(data).split(b'\0')[0].decode('utf-8', 'replace')
        event('note', f'tile name {st["name"]!r} ({len(data)} bytes)')
    elif (g, s) == (201, 4):
        st['serial'] = bytes(data).split(b'\0')[0].decode('latin1')
    elif (g, s) == (201, 8) and data[:1] == [5]:
        if c.get('hmi_off') or st['usb_mode'] != 1 or not st['apps'] & 16 or not st['serial']:
            event('note', 'step 5: HMI does not start CarPlay'); return
        if st['serial'] in st['list']:
            event('note', f'page 113 for known {st["serial"]}'); remember(st['serial']); later(0.3, start_carplay)
        else:
            event('note', f'page 115 for new {st["serial"]}')
            if c.get('user', 'connect') == 'connect':
                serial = st['serial']
                def press():
                    event('note', f'user pressed Connect for {serial}; page 113'); remember(serial); start_carplay()
                later(float(c.get('user_delay', 1)), press)

def reader():
    for line in sys.stdin:
        line = line.strip()
        if not line: continue
        if line == 'quit':   # wcpd's clean stop, after the helper answered every send (radio/vmf/wcp-vmf.c)
            event('note', 'quit'); os._exit(0)
        event('send', line)
        w = line.split()
        if w[0] != 'send' or len(w) < 3:
            emit('err unknown command'); continue
        try: g, s, data = int(w[1]), int(w[2]), [int(x) for x in w[3:]]
        except ValueError: emit('err bad line'); continue
        emit(f'sent {g} {s} {len(data)} 0')
        on_send(g, s, data)
    event('note', 'stdin closed'); os._exit(0)

emit(f'ready rx=0 tx=1 groups={len(sys.argv) - 1} register=0')
print('mock wcp-vmf: started, groups', sys.argv[1:], file=sys.stderr, flush=True)
threading.Thread(target=reader, daemon=True).start()
beat = time.time()
while True:
    time.sleep(0.1)
    if time.time() - beat >= 1:   # the HMI's heartbeat to carplay_App, every second on the radio
        beat = time.time()
        with out_lock: sys.stdout.write('msg 129 19 4 00 00 00 00\n'); sys.stdout.flush()
    p = os.path.join(D, 'inject')
    if os.path.exists(p):
        lines = open(p).read().splitlines(); os.remove(p)
        for l in lines:
            if l.strip(): emit(l.strip())
    if os.path.exists(os.path.join(D, 'die')):
        os.remove(os.path.join(D, 'die')); event('note', 'dying'); os._exit(3)
