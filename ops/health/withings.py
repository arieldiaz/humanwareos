#!/usr/bin/env python3
"""Withings importer: weight, body composition and blood pressure into the health log.

Withings OAuth2, scope user.metrics, the Measure getmeas service. Each run asks for the measure
groups changed since the last good run (with a day of overlap); the first run asks for everything.
A group's own id keys its events, so a re-run adds nothing and a corrected group is restated.
Groups Withings marks as possibly belonging to another person on a shared device (attrib 1) or
entered during account creation (attrib 4) are skipped and reported. A group deleted at Withings
is not removed here. The owner connects the account on the page services/withings/withings_connect.py serves; run the importer through the instance's health run.sh (IMPORTERS.md).
"""
from __future__ import annotations

from datetime import datetime, timedelta, timezone
import sys

sys.dont_write_bytecode = True
import oauth  # noqa: E402

API = "https://wbsapi.withings.net"
OVERLAP_SECONDS = 86_400
UNTRUSTED_ATTRIB = (1, 4)
# Withings measure types: weight 1, fat-free mass 5, fat ratio 6, fat mass 8, diastolic 9, systolic 10,
# pulse 11, muscle mass 76, hydration 77, bone mass 88.
COMPOSITION = {5: "fatFreeMassKg", 6: "fatRatioPct", 8: "fatMassKg", 76: "muscleMassKg", 77: "hydrationKg", 88: "boneMassKg"}
MEASURE_TYPES = (1, 5, 6, 8, 9, 10, 11, 76, 77, 88)


def unwrap(response) -> dict:
    """Withings answers HTTP 200 with a status in the body; anything but 0 is a failure."""
    if not isinstance(response, dict) or response.get("status") != 0:
        status = response.get("status") if isinstance(response, dict) else None
        raise oauth.ProviderError(f"withings status {status}")
    return response.get("body") or {}


def group_events(group: dict) -> list[dict]:
    values = {}
    for measure in group["measures"]:
        values[measure["type"]] = round(measure["value"] * 10 ** measure["unit"], 4)
    occurred = datetime.fromtimestamp(group["date"], tz=timezone.utc).isoformat()
    base = {"source": "withings", "occurredAt": occurred}
    key = group["grpid"]
    events = []
    if 1 in values:
        events.append({**base, "domain": "weight", "type": "weigh_in", "externalId": f"{key}:weight",
                       "payload": {"weightKg": values[1], "attrib": group.get("attrib")}})
    composition = {name: values[kind] for kind, name in COMPOSITION.items() if kind in values}
    if composition:
        events.append({**base, "domain": "body_measurement", "type": "composition", "externalId": f"{key}:composition", "payload": composition})
    if 9 in values or 10 in values:
        events.append({**base, "domain": "blood_pressure", "type": "reading", "externalId": f"{key}:bp",
                       "payload": {"systolic": values.get(10), "diastolic": values.get(9), **({"pulseBpm": values[11]} if 11 in values else {}),
                                   "attrib": group.get("attrib")}})
    elif 11 in values:
        events.append({**base, "domain": "heart", "type": "pulse", "externalId": f"{key}:pulse", "payload": {"pulseBpm": values[11]}})
    return events


class Withings(oauth.Provider):
    name = "withings"
    authorize_url = "https://account.withings.com/oauth2_user/authorize2"
    scope = "user.metrics"

    def authorize_params(self, client_id, redirect_uri):
        return {"scope": self.scope}

    def token_request(self, fields):
        return f"{API}/v2/oauth2", {"action": "requesttoken", **fields}

    def tokens(self, response):
        body = unwrap(response)
        if not body.get("access_token"):
            raise oauth.ProviderError("no access token in the response")
        return {"access_token": body["access_token"], "refresh_token": body.get("refresh_token")}

    def pull(self, access_token, state, transport, now, zone, since):
        headers = {"Authorization": f"Bearer {access_token}"}
        started = int(now.timestamp())
        if since:
            window = {"startdate": int(datetime.fromisoformat(since).replace(tzinfo=zone).timestamp()), "enddate": started}
        elif state.get("lastUpdate"):
            window = {"lastupdate": max(int(state["lastUpdate"]) - OVERLAP_SECONDS, 0)}
        else:
            window = {"startdate": 0, "enddate": started}
        events, skipped, offset, cursor = [], [], None, None
        while True:
            form = {"action": "getmeas", "category": 1, "meastypes": ",".join(str(t) for t in MEASURE_TYPES), **window,
                    **({"offset": offset} if offset else {})}
            body = unwrap(transport("POST", f"{API}/measure", headers=headers, form=form))
            if cursor is None:
                try:
                    cursor = int(body.get("updatetime"))
                except (TypeError, ValueError):
                    cursor = started
            for group in body.get("measuregrps") or []:
                try:
                    if group.get("attrib") in UNTRUSTED_ATTRIB:
                        skipped.append(f"group {group.get('grpid')}: attribution {group.get('attrib')} is not certainly the owner's")
                        continue
                    events.extend(group_events(group))
                except (KeyError, TypeError, ValueError) as error:
                    skipped.append(f"group {group.get('grpid') if isinstance(group, dict) else '?'}: unreadable ({type(error).__name__})")
            if not body.get("more"):
                break
            offset = body.get("offset")
            if not offset:
                break
        return events, {**state, "lastUpdate": cursor}, skipped


if __name__ == "__main__":
    raise SystemExit(oauth.cli(Withings()))
