#!/usr/bin/env python3
"""Summarize receipt-to-completion time from a local resident trace on stdin."""
from __future__ import annotations

import json
import math
import sys


def summarize(data):
    samples = {}
    invalid = 0
    for event in data['events']:
        if event.get('kind') != 'completion':
            continue
        start, end = event.get('source_receipt_uptime_ns'), event.get('uptime_ns')
        if type(start) is not int or type(end) is not int or not 0 < start <= end:
            invalid += 1
            continue
        # Never copy free-form action names, request IDs, titles or reasons.
        origin = event.get('origin')
        if origin == 'input':
            origin = 'keyboard'
        if origin not in ('pointer', 'keyboard', 'internal_reconcile', 'menu', 'socket'):
            origin = 'other'
        # Effector completions can carry only the terminal status.
        ok = event.get('ok')
        if ok is None:
            ok = event.get('status') in ('accepted', 'noop')
        outcome = 'success' if ok is True else 'unsuccessful'
        samples.setdefault((origin, outcome), []).append((end - start) / 1_000_000)
    rows = []
    for (origin, outcome), times in sorted(samples.items()):
        times.sort()
        row = {'origin': origin, 'outcome': outcome, 'count': len(times)}
        for percentile in (50, 95, 99):
            row[f'p{percentile}_ms'] = round(times[math.ceil(percentile * len(times) / 100) - 1], 3)
        rows.append(row)
    return {'boundary': 'receipt_to_controller_completion', 'physical_visibility_measured': False,
            'invalid_timestamps': invalid, 'dropped_events': data.get('dropped_events'), 'groups': rows}


if __name__ == '__main__':
    try:
        print(json.dumps(summarize(json.load(sys.stdin)['data']), indent=2))
    except (ValueError, TypeError, KeyError, AttributeError):
        sys.exit('Expected a successful resident trace envelope on stdin')
