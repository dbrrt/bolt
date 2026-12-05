import sys

rows = []
for line in open(sys.argv[1]):
    parts = line.split()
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
