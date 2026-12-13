#!/bin/bash
# Court Rulings Pipeline — canonical entry point (run by the Monday cron).
#
# Steps, in order. Order is load-bearing: pull_scc_text depends on the feed records
# that pull_rulings writes, and analyze_rulings merges everything at the end.
#
#   1. pull_rulings.py     SCC feed  -> data/rulings_*.jsonl      (metadata)
#   2. pull_canlii_api.py  Ontario   -> data/canlii_*.jsonl       (metadata + keywords synopsis)
#   3. pull_federal.py     FCA/FCT   -> data/federal_*.jsonl      (+ full judgment text)
#   4. pull_scc_text.py    SCC       -> data/scc_*.jsonl          (+ full judgment text)
#   5. backfill_text.py    SCC/FCA/FCT -> text + data/*_backfill_*.jsonl (English only)
#   6. pull_hansard.py     Ontario legislature -> data/hansard_*.jsonl
#   7. analyze_rulings.py  -> reports/briefing_*.txt
#
# COMPLIANCE: canlii.org and ontariocourts.ca both disallow automated retrieval. Ontario
# data comes from the sanctioned CanLII REST API (metadata + synopsis only, never the
# judgment). Full text comes only from courts whose robots.txt permits it (SCC, FCA, FCT).
# Do not add a step that fetches a ruling's text from a host that forbids it.
#
# Sources are independent: a failure in one is reported and the pipeline continues, so a
# single dead API still produces a briefing from the tiers that worked. Only a failure in
# the final briefing step is fatal.
set -uo pipefail

DIR="$HOME/.hermes/court-rulings"
TIMESTAMP=$(date "+%Y-%m-%d %H:%M:%S")

# Interpreter: MUST be /usr/bin/python3, because PyMuPDF (fitz) lives only there.
# `python3` on the gateway PATH resolves to a Hermes venv on 3.14 with no fitz, which
# silently degraded every full-text tier to "synopsis only" (found 2026-10-25).
# `env -u PYTHONPATH` stops the inherited Hermes site-packages from shadowing this one.
PY="env -u PYTHONPATH /usr/bin/python3"

# Hard check: fail loudly at the top rather than emitting a pipeline whose full-text
# steps quietly return nothing.
if ! $PY -c "import fitz" >/dev/null 2>&1; then
  echo "FATAL: $PY cannot import PyMuPDF (fitz) — full judgment text would be empty." >&2
  exit 3
fi


# CanLII REST API key (metadata API). Kept outside any repo at ~/.hermes/canlii_api_key.txt
# (chmod 600). Plan limits: 5,000 queries/day, 2 req/s, 1 concurrent request;
# metadata only (no document text, no full-text search).
if [ -f "$HOME/.hermes/canlii_api_key.txt" ]; then
  export CANLII_API_KEY="$(tr -d '\n' < "$HOME/.hermes/canlii_api_key.txt")"
else
  echo "WARNING: CanLII API key file missing — Ontario pull will be skipped."
fi

FAILED=()
step() {
  local label="$1"; shift
  echo "=== $label ==="
  if "$@"; then
    echo ""
    # Politeness gap between stages: each script spaces its own requests, but the
    # handoff between them would otherwise be a back-to-back pair.
    sleep 3
  else
    echo "!! FAILED: $label (continuing; briefing will use the sources that succeeded)"
    echo ""
    FAILED+=("$label")
    sleep 2
  fi
}

echo "[$TIMESTAMP] === Court Rulings Pipeline ==="
echo ""
cd "$DIR" || exit 1

step "Step 1/7: SCC feed + federal list" $PY pull_rulings.py
step "Step 2/7: Ontario rulings (CanLII API)" $PY pull_canlii_api.py --criminal-only
step "Step 3/7: Federal courts (FCA/FCT) + full text" $PY pull_federal.py
step "Step 4/7: SCC full judgment text" $PY pull_scc_text.py
# Retries archived records whose document 404'd in an earlier week, and any case the
# per-court --limit skipped. English only: a French-language decision is marked
# fr_only and never re-requested (see backfill_text.py). 40 fetches = ~2 min at 3 s.
step "Step 5/7: English full-text backfill" $PY backfill_text.py --limit 40
step "Step 6/7: Ontario Hansard debates" $PY pull_hansard.py

echo "=== Step 7/7: Generating briefing ==="
BRIEF_LOG=$(mktemp)
if ! $PY analyze_rulings.py 2>&1 | tee "$BRIEF_LOG"; then
  echo "!! FATAL: briefing generation failed."
  rm -f "$BRIEF_LOG"
  exit 1
fi

# Plan B (2026-12-12): analyze_rulings.py exits 0 even when it wrote nothing, so the
# wrapper verifies the deliverable it was just told about. It names the file itself
# ("Briefing saved to: <path>"), which avoids guessing between the .txt and .md copies.
# A quiet week is NOT a failure — the script says "Briefing skipped" and advances the
# marker, and asserting a file then would fire a false alarm every slow week.
BRIEF_PATH=$(sed -n 's/^Briefing saved to: //p' "$BRIEF_LOG" | tail -1 | tr -d '\r' | sed 's/[[:space:]]*$//')
if grep -q "Briefing skipped" "$BRIEF_LOG"; then
  echo "NOTE: quiet week — no briefing written (marker advanced)."
elif [ -z "$BRIEF_PATH" ]; then
  echo "!! FATAL: analyze_rulings.py exited 0 but never reported saving a briefing." >&2
  rm -f "$BRIEF_LOG"
  exit 4
elif ! "$HOME/.hermes/scripts/assert_output_file.sh" "$BRIEF_PATH" "Court Rulings briefing"; then
  rm -f "$BRIEF_LOG"
  exit 4
fi
rm -f "$BRIEF_LOG"

echo ""
if [ ${#FAILED[@]} -gt 0 ]; then
  echo "[$TIMESTAMP] Pipeline completed WITH FAILURES: ${FAILED[*]}"
  exit 2
fi
echo "[$TIMESTAMP] Pipeline complete."
