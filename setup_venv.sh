#!/usr/bin/env python3
# --------------------------------------------------------------
# orcid_crossref_export.py
#   Pulls every work from a public ORCID record,
#   enriches DOI‑linked works with Crossref,
#   and writes publications.json for the GitHub‑Pages site.
# --------------------------------------------------------------

import json
import pathlib
import sys
import time
from typing import List, Dict

import requests
from tqdm import tqdm

# ------------------------------------------------------------------
# USER SETTINGS – change ONLY these two lines
# ------------------------------------------------------------------
ORCID = "0000-0003-4347-6239"                 # ← YOUR ORCID (no https://… prefix)
OUTPUT_JSON = pathlib.Path("publications.json")   # file that the site reads
# ------------------------------------------------------------------

# ------------------------------------------------------------------
# 1️⃣  Helpers for safe navigation of nested dicts
# ------------------------------------------------------------------
def _safe_get(d: dict, *keys, default=""):
    """
    Walk a nested dict safely.
    Example: _safe_get(work, "work-summary", 0, "journal-title", "value")
    Returns `default` if any level is missing or not a dict.
    """
    cur = d
    for k in keys:
        if isinstance(cur, dict):
            cur = cur.get(k, default)
        elif isinstance(cur, list) and isinstance(k, int):
            # allow integer index into a list
            cur = cur[k] if 0 <= k < len(cur) else default
        else:
            return default
    return cur if cur is not None else default

def _extract_authors(work: dict) -> str:
    """Build a single string “First Last, Another One, …” from contributors."""
    contributors = _safe_get(work, "contributors", "contributor", default=[])
    names = []
    for c in contributors:
        given = _safe_get(c, "credit-name", "value") or _safe_get(c, "given-names", "value")
        family = _safe_get(c, "family-name", "value")
        full = " ".join(filter(None, [given, family]))
        if full:
            names.append(full)
    return ", ".join(names)

def _extract_doi(work: dict) -> str:
    """Return the DOI *without* a URL prefix (or empty string)."""
    for ext in _safe_get(work, "external-ids", "external-id", default=[]):
        if ext.get("external-id-type", "").lower() == "doi":
            raw = ext.get("external-id-value", "").strip()
            # strip any leading URL part
            raw = raw.replace("https://doi.org/", "").replace("http://doi.org/", "")
            return raw
    return ""

def _extract_from_summary(work: dict, field: str) -> str:
    """
    Pull a simple string from the first `work-summary` element.
    `field` can be: "title", "journal-title", "short-description", "conference-title".
    """
    return _safe_get(work, "work-summary", 0, field, "value")

def _extract_year_from_summary(work: dict) -> str:
    """Year comes from `work-summary[0].publication-date.year.value`."""
    return _safe_get(work, "work-summary", 0, "publication-date", "year", "value")

# ------------------------------------------------------------------
# 2️⃣  ORCID API – fetch *all* works (handles pagination)
# ------------------------------------------------------------------
ORCID_API_ROOT = "https://pub.orcid.org/v3.0"
HEADERS = {"Accept": "application/json"}

def fetch_orcid_works(orcid_id: str) -> List[dict]:
    """
    Walks the paginated `/works` endpoint and returns a flat list of
    the raw `group` objects (each group = one work).
    """
    works: List[dict] = []
    url = f"{ORCID_API_ROOT}/{orcid_id}/works"

    while url:
        resp = requests.get(url, headers=HEADERS, timeout=15)
        if resp.status_code != 200:
            raise RuntimeError(f"ORCID error {resp.status_code}: {resp.text}")

        payload = resp.json()
        works.extend(payload.get("group", []))

        # pagination – look for a link with rel="next"
        next_link = None
        for link in payload.get("links", []):
            if link.get("rel") == "next":
                next_link = link.get("href")
                break
        url = next_link
        time.sleep(0.1)  # be polite to the public API
    return works

# ------------------------------------------------------------------
# 3️⃣  Crossref enrichment (only when a DOI is present)
# ------------------------------------------------------------------
CROSSREF_BASE = "https://api.crossref.org/works"

def enrich_by_crossref(doi: str) -> dict:
    """
    Query Crossref for a DOI (without the leading https://doi.org/)
    and return a dict with clean fields.  If anything fails we return {}.
    """
    url = f"{CROSSREF_BASE}/{doi}"
    try:
        resp = requests.get(url, timeout=10)
        if resp.status_code == 200:
            data = resp.json()["message"]
            # Year can be in printed or online date
            year = ""
            date_part = data.get("published-print") or data.get("published-online")
            if date_part and date_part.get("date-parts"):
                year = str(date_part["date-parts"][0][0])

            return {
                "title": data.get("title", [""])[0],
                "venue": data.get("container-title", [""])[0],
                "year": year,
                "doi": doi,
                "url": f"https://doi.org/{doi}",
            }
    except Exception:
        pass
    return {}   # fallback → use ORCID fields

# ------------------------------------------------------------------
# 4️⃣  Convert a raw ORCID work into the final record schema
# ------------------------------------------------------------------
def work_to_record(work: dict) -> dict:
    """
    Returns a dict with the exact keys that the JavaScript renderer expects:
    title, authors, venue, year, doi, url, tags.
    """
    doi = _extract_doi(work)

    # --------------------------------------------------------------
    # 4A – If we have a DOI, try to enrich via Crossref first
    # --------------------------------------------------------------
    if doi:
        enriched = enrich_by_crossref(doi)
        if enriched:                     # enrichment succeeded
            return {
                "title": enriched["title"],
                "authors": _extract_authors(work),
                "venue": enriched["venue"],
                "year": enriched["year"],
                "doi": enriched["doi"],
                "url": enriched["url"],
                "tags": [],               # you can edit tags manually later
            }

    # --------------------------------------------------------------
    # 4B – No DOI or Crossref failed → fall back to whatever ORCID gives us
    # --------------------------------------------------------------
    # Title (may live in work-summary or directly under "title")
    title = _extract_from_summary(work, "title") or \
            _safe_get(work, "title", "title", "value") or ""

    # Venue – try journal‑title, then short‑description, then conference‑title
    venue = (
        _extract_from_summary(work, "journal-title")
        or _extract_from_summary(work, "short-description")
        or _extract_from_summary(work, "conference-title")
        or ""
    )

    year = _extract_year_from_summary(work)

    return {
        "title": title,
        "authors": _extract_authors(work),
        "venue": venue,
        "year": year,
        "doi": doi,
        "url": f"https://doi.org/{doi}" if doi else "",
        "tags": [],     # fill in later if you want colour‑coded topics
    }

# ------------------------------------------------------------------
# 5️⃣  Main driver – fetch, convert, write JSON
# ------------------------------------------------------------------
def main() -> None:
    print(f"🔎 Querying ORCID for {ORCID} …")
    raw_works = fetch_orcid_works(ORCID)
    print(f"   • total raw works = {len(raw_works)}")

    records: List[Dict] = []
    for work in tqdm(raw_works, desc="Processing works"):
        rec = work_to_record(work)
        if rec["title"]:                 # skip completely empty entries
            records.append(rec)

    # Sort newest → oldest (year descending, then title)
    records.sort(key=lambda r: (r["year"], r["title"]), reverse=True)

    print(f"💾 Writing {len(records)} records → {OUTPUT_JSON}")
    OUTPUT_JSON.write_text(json.dumps(records, indent=2, ensure_ascii=False))
    print("✅ Done!")

if __name__ == "__main__":
    # quick sanity check – if `requests` is missing we give a friendly message
    try:
        import requests   # noqa: F401
    except ImportError:
        print("Please install the `requests` package first: pip install requests")
        sys.exit(1)

    main()
