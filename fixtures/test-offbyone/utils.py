"""Batch processing utilities."""

import json


def process_batch(items):
    """Process a batch of items and return results.

    Args:
        items: List of items to process.

    Returns:
        List of processed results.
    """
    results = []
    for item in items:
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
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def save_results(results, path):
    """Save results to a file."""
    with open(path, "w", encoding="utf-8") as f:
        for result in results:
            f.write(json.dumps(result, ensure_ascii=False) + "\n")


def find_duplicates(items):
    """Find duplicate items in a list."""
    seen = set()
    duplicates = []
    for item in items:
        if item in seen:
            duplicates.append(item)
        else:
            seen.add(item)
    return duplicates


def calculate_average(numbers):
    """Calculate the average of a list of numbers."""
    if not numbers:
        raise ValueError("numbers must not be empty")
    return sum(numbers) / len(numbers)
