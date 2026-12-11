import sys

rows = []
resources = {}
for line in open(sys.argv[1]):
    parts = line.split()
    if len(parts) >= 11 and parts[1] == "resources" and parts[2] == "cpu":
        resources[parts[0]] = {
            "cpu": float(parts[3]),
            "rss-peak": float(parts[6]),
            "rss-avg": float(parts[9]),
        }
        continue
    if len(parts) < 12 or parts[3] != "req/s":
        continue
    rows.append({
        "name": parts[0],
        "workload": parts[1],
        "rps": float(parts[2]),
        "p99": float(parts[8]),
        "errors": parts[11],
    })

names = []
workloads = []
for row in rows:
    if row["name"] not in names:
        names.append(row["name"])
    if row["workload"] not in workloads:
        workloads.append(row["workload"])
by = {(r["workload"], r["name"]): r for r in rows}


def table(title, field, fmt):
    print(title)
    head = f"{'workload':<26}" + "".join(f"{n:>12}" for n in names)
    print(head)
    print("-" * len(head))
    for workload in workloads:
        cells = []
        for name in names:
            row = by.get((workload, name))
            cells.append(format(row[field], fmt) if row else f"{'—':>12}")
        print(f"{workload:<26}" + "".join(f"{cell:>12}" for cell in cells))
    print()


table("req/s", "rps", ".0f")
table("p99 ms", "p99", ".2f")
print("errors")
head = f"{'workload':<26}" + "".join(f"{n:>12}" for n in names)
print(head)
print("-" * len(head))
for workload in workloads:
    cells = []
    for name in names:
        row = by.get((workload, name))
        cells.append(f"{row['errors']:>12}" if row else f"{'—':>12}")
    print(f"{workload:<26}" + "".join(cells))

if resources:
    print()
    head = f"{'server tree':<26}" + "".join(f"{n:>12}" for n in names)
    print("resources while serving (cpu 100% = one core, rss summed over the process tree)")
    print(head)
    print("-" * len(head))
    for label, key, fmt in (
        ("cpu %", "cpu", ".1f"),
        ("rss peak MB", "rss-peak", ".1f"),
        ("rss avg MB", "rss-avg", ".1f"),
    ):
        cells = []
        for name in names:
            r = resources.get(name)
            cells.append(f"{format(r[key], fmt):>12}" if r else f"{'—':>12}")
        print(f"{label:<26}" + "".join(cells))
