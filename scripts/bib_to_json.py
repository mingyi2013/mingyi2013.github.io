#!/usr/bin/env python3
# --------------------------------------------------------------
# bib_to_json.py
#   Convert a BibTeX file exported from ORCID (or any other source)
#   into the JSON format expected by the GitHub-Pages site.
#
#   Expected output fields:
#       title, authors, venue, year, doi, url, tags
# --------------------------------------------------------------

import json
import pathlib
import re
import sys
from typing import Dict, List

import bibtexparser
from bibtexparser.model import Entry

# ------------------------------------------------------------------
# CONFIGURATION – change ONLY these two lines if needed
# ------------------------------------------------------------------
BIB_FILE = pathlib.Path("my_works.bib")          # the BibTeX file you placed in the repo root
OUTPUT_JSON = pathlib.Path("publications.json")  # will be created / overwritten
# ------------------------------------------------------------------


def _field_value(entry: Entry, key: str) -> str:
    """Return a stripped string value for an Entry field (case-insensitive), or '' if absent."""
    target = key.lower()
    for field in entry.fields:
        if field.key.lower() == target and field.value is not None:
            return str(field.value).strip()
    return ""


def _clean_authors(raw_authors: str) -> str:
    """
    Convert a BibTeX author string, e.g.

        "Myhre V and Yang M and Kaarbø M"

    into a comma-separated list:

        "Myhre V, Yang M, Kaarbø M"
    """
    parts = re.split(r"\s+and\s+", raw_authors, flags=re.IGNORECASE)
    clean = [p.strip() for p in parts if p.strip()]
    return ", ".join(clean)


def _normalize_doi(raw_doi: str) -> str:
    """Strip any doi.org URL prefix so `doi` holds the bare DOI."""
    if not raw_doi:
        return ""
    return re.sub(r"^https?://(dx\.)?doi\.org/", "", raw_doi.strip(), flags=re.IGNORECASE).strip()


def _make_url(doi: str) -> str:
    """Return a full DOI URL; empty string if DOI missing."""
    return f"https://doi.org/{doi}" if doi else ""


def _record_from_entry(entry: Entry) -> Dict[str, object]:
    """
    Build the JSON object for a single BibTeX entry.
    Missing fields become empty strings (or an empty tag list).
    """
    title = _field_value(entry, "title").rstrip(".")

    authors_raw = _field_value(entry, "author")
    authors = _clean_authors(authors_raw) if authors_raw else ""

    # Venue – prefer journal, fall back to booktitle (conference papers)
    venue = _field_value(entry, "journal") or _field_value(entry, "booktitle")

    year = _field_value(entry, "year")
    doi = _normalize_doi(_field_value(entry, "doi"))
    url = _make_url(doi)

    tags: List[str] = []

    return {
        "title": title,
        "authors": authors,
        "venue": venue,
        "year": year,
        "doi": doi,
        "url": url,
        "tags": tags,
    }


def _collect_entries(library: bibtexparser.Library) -> List[Entry]:
    """Gather parsed Entry objects and recover Entry blocks from failed_blocks if present."""
    entries: List[Entry] = list(library.entries)

    for failed in library.failed_blocks:
        recovered = getattr(failed, "ignore_error_block", None)
        if isinstance(recovered, Entry):
            entries.append(recovered)
        else:
            start_line = getattr(failed, "start_line", "?")
            err = getattr(failed, "error", failed)
            print(f"⚠️ Skipped unrecoverable BibTeX block at line {start_line}: {err}", file=sys.stderr)

    return entries


def main() -> None:
    if not BIB_FILE.is_file():
        print(f"❌ BibTeX file not found: {BIB_FILE}", file=sys.stderr)
        sys.exit(1)

    bib_content = BIB_FILE.read_text(encoding="utf-8")

    try:
        library = bibtexparser.parse_string(bib_content)
    except Exception as exc:  # pragma: no cover – defensive programming
        print(f"❌ Failed to parse BibTeX: {exc}", file=sys.stderr)
        sys.exit(1)

    entries = _collect_entries(library)
    records = [
        rec
        for rec in (_record_from_entry(entry) for entry in entries)
        if rec["title"] or rec["authors"]
    ]

    # Sort newest -> oldest (by numeric year descending, then title)
    def sort_key(rec: Dict[str, object]):
        try:
            y = int(str(rec["year"]))
        except (ValueError, TypeError):
            y = 0
        return (y, str(rec["title"]))

    records.sort(key=sort_key, reverse=True)

    OUTPUT_JSON.write_text(json.dumps(records, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"✅ Wrote {len(records)} records to {OUTPUT_JSON}")


if __name__ == "__main__":
    main()