"""Summarize simultaneous Docker samples, excluding the host load generator."""
import collections
import re
from pathlib import Path
rows = collections.defaultdict(list)
for line in Path("state/stats.txt").read_text().splitlines():
    match = re.search(r"classic-apim-(\S+)-1\s+([\d.]+)%\s+([\d.]+)([KMGT]?i?B)", line)
    if match:
        name, cpu, memory, unit = match.groups()
        rows[name].append((float(cpu)/100, float(memory)*{"B":2**-20, "KiB":2**-10, "MiB":1, "GiB":1024}[unit]))
assert len(rows) == 10 and min(map(len,rows.values())) >= 2, "Insufficient monitoring samples"
def report(name, samples):
    cpu, mem = zip(*samples)
    print(f"{name:16} {len(cpu):3} {sum(cpu)/len(cpu):6.3f} {max(cpu):6.3f} {sum(mem)/len(mem):7.1f} {max(mem):7.1f}")
print("service          n   CPUavg CPUmax  MiBavg  MiBmax")
for name in sorted(rows):
    report(name, rows[name])
report("total", [tuple(map(sum,zip(*sample))) for sample in zip(*rows.values())])
