#!/usr/bin/env python3
"""Oura importer: sleep, daily readiness, daily activity, heart-rate summaries and workouts into the health log.

Oura API v2 with OAuth2 (the authentication page documents no personal access tokens). Each run
asks for the days since the last good run, with a week of overlap because the ring syncs late;
the first run asks for the whole history. Every record is written with its Oura id, so a re-run
adds nothing and a changed record (a day's steps) is restated. Sleep is one event per sleep
period, plus a heart event per period with its lowest and average heart rate and HRV taken from the same record: no
raw heart-rate stream is pulled. Run through the instance's health run.sh (IMPORTERS.md).
"""
from __future__ import annotations

from datetime import date, datetime, timedelta
import re
import sys

sys.dont_write_bytecode = True
import oauth  # noqa: E402

API = "https://api.ouraring.com"
FIRST_DAY = date(2016, 1, 1)
OVERLAP_DAYS = 7
WINDOW_DAYS = 90
ENDPOINTS = ("sleep", "daily_sleep", "daily_readiness", "daily_activity", "workout")


def present(doc: dict, names: dict) -> dict:
    return {out: doc[key] for out, key in names.items() if doc.get(key) is not None}


def event(domain: str, kind: str, occurred_at: str, day: str, external_id: str, payload: dict) -> dict:
    return {"domain": domain, "type": kind, "occurredAt": occurred_at, "day": day, "source": "oura", "externalId": external_id, "payload": payload}


def sleep_events(doc: dict) -> list[dict]:
    if doc.get("type") in ("deleted", "rest"):
        return []  # removed by the owner in the app, or rejected as not really sleep
    payload = {"sleepType": doc.get("type"), "bedtimeStart": doc["bedtime_start"], "bedtimeEnd": doc["bedtime_end"],
               **present(doc, {"totalSleepSeconds": "total_sleep_duration", "deepSleepSeconds": "deep_sleep_duration",
                               "remSleepSeconds": "rem_sleep_duration", "lightSleepSeconds": "light_sleep_duration",
                               "awakeSeconds": "awake_time", "timeInBedSeconds": "time_in_bed", "latencySeconds": "latency",
                               "efficiency": "efficiency", "restlessPeriods": "restless_periods", "averageBreath": "average_breath"})}
    events = [event("sleep", "period", doc["bedtime_start"], doc["day"], f"sleep:{doc['id']}", payload)]
    heart = present(doc, {"restingHeartRate": "lowest_heart_rate", "averageHeartRate": "average_heart_rate", "averageHrv": "average_hrv"})
    if heart:
        events.append(event("heart", "sleep_summary", doc["bedtime_end"], doc["day"], f"sleep_heart:{doc['id']}", heart))
    return events


def sleep_score_events(doc: dict) -> list[dict]:
    payload = present(doc, {"score": "score"})
    payload["contributors"] = doc.get("contributors") or {}
    return [event("sleep", "score", doc["timestamp"], doc["day"], f"daily_sleep:{doc['id']}", payload)]


def readiness_events(doc: dict) -> list[dict]:
    payload = {**present(doc, {"score": "score", "temperatureDeviation": "temperature_deviation",
                               "temperatureTrendDeviation": "temperature_trend_deviation"}), "contributors": doc.get("contributors") or {}}
    return [event("readiness", "daily", doc["timestamp"], doc["day"], f"daily_readiness:{doc['id']}", payload)]


def activity_events(doc: dict) -> list[dict]:
    payload = present(doc, {"score": "score", "steps": "steps", "activeCalories": "active_calories", "totalCalories": "total_calories",
                            "targetCalories": "target_calories", "equivalentWalkingDistanceMeters": "equivalent_walking_distance",
                            "sedentaryTimeSeconds": "sedentary_time", "restingTimeSeconds": "resting_time",
                            "lowActivityTimeSeconds": "low_activity_time", "mediumActivityTimeSeconds": "medium_activity_time",
                            "highActivityTimeSeconds": "high_activity_time", "nonWearTimeSeconds": "non_wear_time"})
    return [event("activity", "daily", doc["timestamp"], doc["day"], f"daily_activity:{doc['id']}", payload)]


def moment(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def workout_events(doc: dict) -> list[dict]:
    payload = {**present(doc, {"activity": "activity", "label": "label", "intensity": "intensity", "calories": "calories",
                               "distanceMeters": "distance", "workoutSource": "source"}),
               "startDatetime": doc["start_datetime"], "endDatetime": doc["end_datetime"],
               "durationSeconds": int((moment(doc["end_datetime"]) - moment(doc["start_datetime"])).total_seconds())}
    kind = re.sub(r"[^a-z0-9]+", "_", str(doc.get("activity", "")).lower()).strip("_")[:40] or "workout"
    return [event("workout", kind, doc["start_datetime"], doc["day"], f"workout:{doc['id']}", payload)]


MAPPERS = {"sleep": sleep_events, "daily_sleep": sleep_score_events, "daily_readiness": readiness_events,
           "daily_activity": activity_events, "workout": workout_events}


def windows(first: date, last: date):
    while first <= last:
        end = min(first + timedelta(days=WINDOW_DAYS - 1), last)
        yield first.isoformat(), end.isoformat()
        first = end + timedelta(days=1)


class Oura(oauth.Provider):
    name = "oura"
    authorize_url = "https://cloud.ouraring.com/oauth/authorize"
    scope = "daily workout"
    pkce = True

    def authorize_params(self, client_id, redirect_uri):
        return {"scope": self.scope}

    def token_request(self, fields):
        return f"{API}/oauth/token", dict(fields)

    def tokens(self, response):
        if not isinstance(response, dict) or not response.get("access_token"):
            raise oauth.ProviderError("no access token in the response")
        return {"access_token": response["access_token"], "refresh_token": response.get("refresh_token")}

    def pull(self, access_token, state, transport, now, zone, since):
        today = now.astimezone(zone).date()
        if since:
            start = date.fromisoformat(since)
        elif state.get("cursorDay"):
            start = date.fromisoformat(state["cursorDay"]) - timedelta(days=OVERLAP_DAYS)
        else:
            start = FIRST_DAY
        start = min(start, today)
        headers = {"Authorization": f"Bearer {access_token}"}
        events, skipped = [], []
        for endpoint in ENDPOINTS:
            # One day past today, because the provider's end date may or may not count its own day.
            for first, last in windows(start, today + timedelta(days=1)):
                token = None
                while True:
                    query = {"start_date": first, "end_date": last, **({"next_token": token} if token else {})}
                    page = transport("GET", f"{API}/v2/usercollection/{endpoint}", headers=headers, query=query)
                    for doc in page.get("data") or []:
                        try:
                            events.extend(MAPPERS[endpoint](doc))
                        except (KeyError, TypeError, ValueError) as error:
                            skipped.append(f"{endpoint}:{doc.get('id') if isinstance(doc, dict) else '?'}: unreadable record ({type(error).__name__})")
                    token = page.get("next_token")
                    if not token:
                        break
        return events, {**state, "cursorDay": today.isoformat()}, skipped


if __name__ == "__main__":
    raise SystemExit(oauth.cli(Oura()))
