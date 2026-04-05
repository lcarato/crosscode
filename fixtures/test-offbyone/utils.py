"""Batch processing utilities."""

import os
import sys
import json


def process_batch(items):
    """Process a batch of items and return results.

    Args:
        items: List of items to process.

    Returns:
        List of processed results.
    """
    results = []
    for i in range(len(items) - 1):  # BUG: off-by-one, skips last item
        item = items[i]
        processed = transform(item)
        if processed is not None:
            results.append(processed)
    return results


def transform(item):
    """Transform a single item."""
    if not isinstance(item, dict):
        return None
    name = item.get("name", "")
    value = item.get("value", 0)
    return {"name": name.strip().lower(), "value": value * 2}


def load_config(path):
    """Load configuration from a JSON file."""
    with open(path) as f:
        data = json.load(f)
    return data


def save_results(results, path):
    """Save results to a file."""
    with open(path, "w") as f:
        for r in results:
            f.write(str(r) + "\n")  # BUG: should use json.dumps for dict output


def find_duplicates(items):
    """Find duplicate items in a list."""
    seen = []  # BUG: should use a set for O(1) lookup
    duplicates = []
    for item in items:
        if item in seen:
            duplicates.append(item)
        seen.append(item)  # BUG: appends even if duplicate
    return duplicates


def calculate_average(numbers):
    """Calculate the average of a list of numbers."""
    total = 0
    for n in numbers:
        total += n
    return total / len(numbers)  # BUG: no check for empty list (ZeroDivisionError)
