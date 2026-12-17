"""canary.py [--sec 60] [--gb 1.5] [--still 10] [--elsewhere] -- PROGRAM ARGS...
Runs ONE test program under watch and says whether the next one may run.

Before:  no process stuck in the kernel, small programs start quickly, load
         under 14, enough memory, cable in, no backup reading.
         (--elsewhere: only the first two.)
During:  every 0.2 s: time, memory, state. Over SEC seconds or GB: ended.
         No processor time for 10 s in a row (--still): ended, it hangs.
After:   the program is really gone, nothing is stuck, starts are as quick as
         before; the same again 60 s later.
Exit: 0 GOOD, 1 the test itself failed, 2 not started, 3 STUCK IN THE KERNEL
      (nothing can end it; this script does nothing more and says so),
      4 ended by the limits, 5 something on the Mac is slower than before.

"Stuck": the same process in state U in every one of 16 looks over 8 s,
without using any processor time. Short waits for the disk are normal."""
import ctypes, os, re, signal, subprocess, sys, time

a = sys.argv[1:]
if '--' not in a:
    sys.exit(__doc__)
opt, cmd = a[:a.index('--')], a[a.index('--') + 1:]
SEC = float(opt[opt.index('--sec') + 1]) if '--sec' in opt else 60
GB = float(opt[opt.index('--gb') + 1]) if '--gb' in opt else 1.5
STILL = float(opt[opt.index('--still') + 1]) if '--still' in opt else 10
HOME_MAC = '--elsewhere' not in opt
REST = float(opt[opt.index('--rest') + 1]) if '--rest' in opt else 60
lib = ctypes.CDLL('/usr/lib/libproc.dylib')
say = lambda *x: print(time.strftime('%T'), *x, flush=True)


def sh(*c):
    try:
        return subprocess.run(c, capture_output=True, text=True, errors='replace', timeout=20).stdout
    except (OSError, subprocess.SubprocessError):
        return ''


def table():
    o = {}
    for l in sh('/bin/ps', '-axo', 'pid=,stat=,time=,comm=').splitlines():
        p = l.split(None, 3)
        if len(p) == 4:
            o[int(p[0])] = (p[1], p[2], p[3])
    return o


def stuck():
    c = None
    for _ in range(16):
        t = table()
        now = {(p, v[1], v[2]) for p, v in t.items() if v[0][0] == 'U'}
        c = now if c is None else c & now
        if not c:
            return []
        time.sleep(.5)
    return sorted(c)


def start_ms():
    v = []
    for _ in range(9):
        t = time.time()
        subprocess.run(['/usr/bin/true'], timeout=20)
        v.append((time.time() - t) * 1000)
        time.sleep(.1)
    return sorted(v)[4]


def usage(pid):
    """memory in GB, processor time in s; None when it's gone"""
    b = (ctypes.c_uint64 * 80)()
    if lib.proc_pid_rusage(pid, 4, ctypes.byref(b)):
        return None
    return b[9] / 1e9, (b[2] + b[3]) * 125 / 3 / 1e9


def before():
    if not HOME_MAC:
        return None
    if os.getloadavg()[0] > 14:
        return 'load %.0f' % os.getloadavg()[0]
    b = sh('/usr/bin/pmset', '-g', 'batt')
    if 'AC Power' not in b or int((re.search(r'(\d+)%', b) or [0, 0])[1]) < 30:
        return 'battery or cable'
    o = sh('/bin/ps', '-axo', 'stat=,command=')
    if any(re.search(r'(^|/)restic ', l.split(None, 1)[-1]) and l[0] != 'T' for l in o.splitlines()):
        return 'the backup is reading'
    v = sh('/usr/bin/vm_stat')
    n = sum(int((re.search(k + r':\s+(\d+)', v) or [0, 0])[1]) for k in (
        'Pages free', 'Pages speculative', 'Pages purgeable', 'File-backed pages'))
    if n * 16384 / 1e9 < 8:
        return 'only %.1f GB of memory available' % (n * 16384 / 1e9)
    return None


w = before()
if w:
    say('NOT STARTED:', w)
    sys.exit(2)
s = stuck()
if s:
    say('NOT STARTED, stuck in the kernel already:', s[:5])
    sys.exit(2)
ms = start_ms()
if ms > 50:
    say('NOT STARTED, small programs take %.0f ms to start' % ms)
    sys.exit(2)
say('before: nothing stuck, small programs start in %.1f ms' % ms)
out = open('canary-output.txt', 'wb')
p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                     start_new_session=True, preexec_fn=lambda: os.nice(10))
t0, top, why, cpu = time.time(), 0.0, None, 0.0
moved, seen = t0, 0.0
while p.poll() is None:
    u, t = usage(p.pid), time.time() - t0
    if u:
        top, cpu = max(top, u[0]), max(cpu, u[1])
        if cpu - seen > .001:
            moved, seen = time.time(), cpu
    why = ('over %.0f s' % SEC if t > SEC else 'over %.1f GB' % GB if top > GB
           else 'no processor time for %.0f s' % STILL if time.time() - moved > STILL else None)
    if why:
        break
    time.sleep(.2)
took = time.time() - t0
if why:
    say('ENDING IT:', why)
    for sig, wait in ((signal.SIGTERM, 3), (signal.SIGKILL, 10)):
        try:
            os.killpg(p.pid, sig)
        except ProcessLookupError:
            pass
        e = time.time() + wait
        while p.poll() is None and time.time() < e:
            time.sleep(.2)
        if p.poll() is not None:
            break
    if p.poll() is None:
        say('STUCK IN THE KERNEL: process %d stays after SIGKILL, state %s. Do nothing more: no second try, '
            'nobody opens its files. Only a restart ends it.' % (p.pid, table().get(p.pid, ('gone',))[0]))
        os._exit(3)
say('program ended after %.1f s, exit code %s, at most %.2f GB, %.1f s of processor time' % (
    took, p.returncode, top, cpu))
for pause in (0, REST):
    time.sleep(pause)
    s, m2 = stuck(), start_ms()
    if s or m2 > max(50, 4 * ms):
        say('NOT GOOD: stuck %s, small programs start in %.1f ms' % (s[:5], m2))
        sys.exit(5)
    say('after %.0f s: nothing stuck, small programs start in %.1f ms' % (pause, m2))
if why:
    say('ENDED BY THE LIMITS, the Mac is fine')
    sys.exit(4)
say('GOOD, the next one may run' if p.returncode == 0 else 'THE TEST FAILED, the Mac is fine')
sys.exit(0 if p.returncode == 0 else 1)
