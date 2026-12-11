"""Create three CSV and two Parquet files with 30 orders each."""
import csv
import io
from pathlib import Path

import pyarrow as pa
import pyarrow.parquet as pq

source = Path("source/30-orders")
source.mkdir(parents=True, exist_ok=True)
columns = ["order_id", "product", "quantity"]
samples = {
    "orders_01.csv": [(1001, "NOTEBOOK", 2), (1002, "PEN", 5), (1003, "FOLDER", 3)],
    "orders_02.csv": [(1004, "PENCIL", 4), (1005, "RULER", 1)],
    "orders_03.csv": [(1006, "ERASER", 6), (1007, "CLIP", 8)],
    "orders_04.parquet": [(1008, "TAPE", 2), (1009, "PAPER", 7)],
    "orders_05.parquet": [(1010, "CARD", 3), (1011, "LABEL", 9)],
}
products = ["NOTEBOOK", "PEN", "FOLDER", "PENCIL", "RULER", "ERASER", "CLIP",
            "TAPE", "PAPER", "CARD", "LABEL", "MARKER", "BINDER"]
next_order_id = 1012
for name, rows in samples.items():
    # 기존 주문을 유지하고, 새 주문 ID가 파일 전체에서 한 번만 나오도록 채운다.
    while len(rows) < 30:
        index = next_order_id - 1012
        rows.append((next_order_id, products[index % len(products)], 1 + index % 9))
        next_order_id += 1
    if name.endswith(".csv"):
        out = io.StringIO()
        csv.writer(out, lineterminator="\n").writerows([columns, *rows])
        body = out.getvalue().encode("utf-8")
    else:
        buf = io.BytesIO()
        pq.write_table(pa.table(dict(zip(columns, zip(*rows)))), buf, compression="snappy")
        body = buf.getvalue()
    path = source / name
    if path.exists():
        if path.read_bytes() != body:
            raise SystemExit(f"Existing source differs: {path}")
    else:
        with path.open("xb") as handle:
            handle.write(body)
    print(name, len(rows), "orders", len(body), "bytes")
