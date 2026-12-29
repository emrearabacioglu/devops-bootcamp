"""The open Prometheus alerts as an MCP server. Both tools only read.

Alertmanager says which alerts are open, Prometheus says what the rule behind an alert checks.
"""

import json
import os
from urllib.parse import urlencode
from urllib.request import urlopen

from mcp.server.mcpserver import MCPServer
from mcp.types import ToolAnnotations

ALERTMANAGER = os.environ.get("ALERTMANAGER_URL", "http://localhost:9093")
PROMETHEUS = os.environ.get("PROMETHEUS_URL", "http://localhost:9090")
READ_ONLY = ToolAnnotations(readOnlyHint=True)

mcp = MCPServer("prometheus-alerts", instructions="The open alerts of the cluster and the rules behind them. Read only.")


def get(url: str, **query) -> dict | list:
    with urlopen(f"{url}?{urlencode(query)}", timeout=10) as response:
        return json.load(response)


@mcp.tool(annotations=READ_ONLY)
def open_alerts() -> str:
    """List the alerts that are open now, with their labels, description and start time. Start here when something is broken.

    The always-on Watchdog alert is left out, so an empty list means that nothing is open.
    """
    alerts = get(f"{ALERTMANAGER}/api/v2/alerts", active="true", silenced="false", inhibited="false")
    return json.dumps([
        {"alert": alert["labels"]["alertname"], "since": alert["startsAt"], "labels": alert["labels"],
         "annotations": alert["annotations"]}
        for alert in alerts
        if alert["labels"].get("severity") != "none"  # Watchdog is always on, it only shows that alerting works
    ])


@mcp.tool(annotations=READ_ONLY)
def alert_rule(alert: str) -> str:
    """Show the rule behind an alert: its PromQL expression, how long it has to hold, and the values it sees now. Take the name from open_alerts."""
    groups = get(f"{PROMETHEUS}/api/v1/rules", **{"type": "alert", "rule_name[]": alert})["data"]["groups"]
    rules = [
        {"alert": rule["name"], "expression": rule["query"], "for_seconds": rule["duration"], "state": rule["state"],
         "annotations": rule["annotations"],
         "now": [{"labels": one["labels"], "state": one["state"], "value": one["value"]} for one in rule["alerts"]]}
        for group in groups for rule in group["rules"]
    ]
    return json.dumps(rules) if rules else f"There is no alert rule {alert}. Take the name from open_alerts."


if __name__ == "__main__":
    mcp.run()
