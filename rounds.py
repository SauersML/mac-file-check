"""All rounds of cutcheck, each one alone under the watcher, with a time limit of its own.
rounds.py [HOW OFTEN]. Everything it says is in rounds.txt, too. The last line names the slowest."""
import os, re, subprocess, sys

times = int(sys.argv[1]) if len(sys.argv) > 1 else 4
out = open('rounds.txt', 'w')


def say(text):
    for f in (sys.stdout, out):
        print(text, file=f, flush=True)


os.makedirs('work', exist_ok=True)
runs = [(r, m) for _ in range(times) for m in (0, 0, 0, 0, 0, 300) for r in range(1, 7)]
slow, bad = (0.0, 'none'), []
for n, (r, m) in enumerate(runs, 1):
    name = 'round %d, %s' % (r, '300 MB' if m else 'small')
    say('== run %d of %d: %s' % (n, len(runs), name))
    w = subprocess.run([sys.executable, '-I', 'watch.py', '--elsewhere', '--sec', '120', '--still', '40', '--gb', '1.5',
                        '--rest', '1', '--', './cutcheck', 'work/f%d' % n, str(r), str(m)], capture_output=True, text=True)
    body = open('canary-output.txt', errors='replace').read() if os.path.exists('canary-output.txt') else ''
    say(body.rstrip())
    t = re.search(r'ended after ([0-9.]+) s', w.stdout)
    if t:
        slow = max(slow, (float(t[1]), name))
        say('took %s s' % t[1])
    if w.returncode or not body.endswith('all is well\n'):
        say(w.stdout + w.stderr)
        bad.append('run %d, %s: %d' % (n, name, w.returncode))
        if w.returncode not in (1, 4):
            break
if not bad and os.listdir('work'):
    bad.append('left behind: %s' % os.listdir('work'))
slowest = 'the slowest: %s, %.1f s' % (slow[1], slow[0])
say('NOT GOOD: %s; %s' % ('; '.join(bad), slowest) if bad else 'ALL %d GOOD, %s' % (len(runs), slowest))
sys.exit(1 if bad else 0)
