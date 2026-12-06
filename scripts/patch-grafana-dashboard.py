#!/usr/bin/env python3
"""Apply repository patches to a downloaded Grafana dashboard."""
import json
import re
import sys
from pathlib import Path


def add_label_to_expr(expr: str, metric_prefix: str, label: str, value: str) -> str:
    pattern = re.compile(
        rf"\b({re.escape(metric_prefix)}[A-Za-z0-9_]+)(\{{[^}}]*\}})?"
    )

    def repl(match: re.Match) -> str:
        name = match.group(1)
        braces = match.group(2)
        if braces:
            if re.search(rf"(?<![\w]){re.escape(label)}\s*=", braces):
                return match.group(0)
            inner = braces[1:-1].strip()
            if inner:
                return f'{name}{{{inner},{label}="{value}"}}'
            return f'{name}{{{label}="{value}"}}'
        return f'{name}{{{label}="{value}"}}'

    return pattern.sub(repl, expr)


def apply_operation(node, operation: dict) -> None:
    if operation.get("type") != "promql-add-label":
        raise ValueError(f"unknown patch operation: {operation.get('type')!r}")

    metric_prefix = operation["metric_prefix"]
    label = operation["label"]
    value = operation["value"]

    def patch(value_node) -> None:
        if isinstance(value_node, dict):
            for key, child in value_node.items():
                if key in ("expr", "query", "definition") and isinstance(child, str):
                    value_node[key] = add_label_to_expr(
                        child, metric_prefix, label, value
                    )
                else:
                    patch(child)
        elif isinstance(value_node, list):
            for item in value_node:
                patch(item)

    patch(node)


def main() -> int:
    if len(sys.argv) != 3:
        print(
            f"Usage: {sys.argv[0]} <dashboard-id> <dashboard.json>",
            file=sys.stderr,
        )
        return 1

    dashboard_id, dashboard_path = sys.argv[1], Path(sys.argv[2])
    if not dashboard_id.isdigit():
        print(f"error: dashboard id must be numeric: {dashboard_id}", file=sys.stderr)
        return 1

    repo_root = Path(__file__).resolve().parent.parent
    patch_path = repo_root / "config" / "grafana-dashboard-patches" / dashboard_id / "patch.json"

    if not patch_path.is_file():
        print(f"==> no dashboard patch for {dashboard_id}", file=sys.stderr)
        return 0

    with patch_path.open(encoding="utf-8") as handle:
        patch_spec = json.load(handle)

    with dashboard_path.open(encoding="utf-8") as handle:
        dashboard = json.load(handle)

    for operation in patch_spec.get("operations", []):
        apply_operation(dashboard, operation)

    with dashboard_path.open("w", encoding="utf-8") as handle:
        json.dump(dashboard, handle, indent=2)
        handle.write("\n")

    print(f"==> applied {patch_path} to dashboard {dashboard_id}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
