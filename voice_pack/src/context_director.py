"""Scene-Aware Context Direction Pass for Tales of Destiny Reborn (Gemini 2.5 Flash Batch API).

Reads manifest_full_game.json in exact map/scene order, groups conversations into
overlapping scene chunks (~45 lines each), and runs a single Gemini 2.5 Flash Batch API
job (50% off, ~$0.60 total) to generate:
  - Per-line situational acting direction (`style`) grounded in the surrounding conversation.
  - Cleaned spoken `text_tts` (consistent "Dimloss" pronunciation, real chuckles instead of
    "(Chuckle)", spoken curses for grawlix like "*#$%@" / "%#$*!", natural pauses & emphasis).
  - Accurate `cast_id` resolution for mystery `????` speakers from scene context.

Usage:
  python voice_pack/src/context_director.py --slice full_game
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

SRC_DIR = Path(__file__).resolve().parent
PACK_ROOT = SRC_DIR.parent
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

from batch_tts import (  # noqa: E402
    API_ROOT,
    BUILD_DIR,
    CAST_PATH,
    FAILED_STATES,
    SUCCEEDED_STATES,
    TERMINAL_STATES,
    VOICE_CACHE_PATH,
    api_json,
    delete_remote_file,
    get_api_key,
    save_json,
    upload_jsonl_file,
)

DEFAULT_TEXT_MODEL = "gemini-3.5-flash-lite"

SYSTEM_PROMPT = """You are the English Voice Director for the PS1 JRPG 'Tales of Destiny Reborn'.
You will receive a sequential scene of dialogue lines from a single map/event, plus up to 4 preceding context lines.
For EACH line in `lines`, output a JSON object with:
  - "id": exact clip_id from input
  - "style": 8-18 word acting/voice direction tailored to BOTH the character's base persona AND the exact emotion/pacing of this moment in the conversation (e.g. sarcasm, frantic bridge alarm, quiet grief, warm amusement, panicked shout, booming fury, whispered tension).
  - "text_tts": spoken text for Gemini TTS:
      * Keep the exact dialogue wording — NEVER add or remove story sentences.
      * Replace grawlix curses (*#$%@, %#$*!, etc.) with natural spoken curses ("Fuck", "Shit").
      * Replace stage directions like "(Chuckle)" with natural vocalizations ("Heh, heh...") — never literally say the word "chuckle".
      * Spell "Dymlos" as "Dimloss" and "Aeth'er" as "Aether" so pronunciation is 100% consistent.
      * For monster roars like "Grrwarrggkkkkk!!!", write a roarable phonetic like "GrrrWAAAH!!".
      * Preserve or subtly add dramatic pauses ("...") or ALL-CAPS emphasis on key words when the scene clearly calls for it (e.g. "steal IT", "Th... ... they're monsters!!").
  - "cast_id": ONLY include if the input speaker is "????" or "???" AND you can identify the true speaker from the surrounding scene using one of the provided valid cast_ids (e.g. "garr", "alba", "leon", "hugo", "miktran", "greybum", "ilena", "rutee", "philia", "mary", "stahn", "dymlos", "atwight", "chaltier", "clemente", "igtenos"). Otherwise omit or return the input cast_id unchanged.

Return ONLY a JSON array of objects, one per item in `lines`, in the exact same order."""


def build_scene_chunks(clips: list[dict[str, Any]], chunk_size: int = 45) -> list[dict[str, Any]]:
    by_map: dict[int, list[dict[str, Any]]] = {}
    for c in clips:
        mi = int(c.get("map_idx", 0))
        by_map.setdefault(mi, []).append(c)

    chunks: list[dict[str, Any]] = []
    cid = 0
    for mi in sorted(by_map.keys()):
        scene = by_map[mi]
        for start in range(0, len(scene), chunk_size):
            end = min(len(scene), start + chunk_size)
            ctx_start = max(0, start - 4)
            chunks.append(
                {
                    "chunk_key": f"scene_{cid:04d}_m{mi:04d}",
                    "map_idx": mi,
                    "context": scene[ctx_start:start],
                    "lines": scene[start:end],
                }
            )
            cid += 1
    return chunks


def download_remote_text(file_name: str, api_key: str) -> str:
    url = f"{API_ROOT}/download/v1beta/{file_name}:download?alt=media"
    req = urllib.request.Request(url, headers={"x-goog-api-key": api_key})
    with urllib.request.urlopen(req, timeout=300) as resp:
        return resp.read().decode("utf-8", errors="replace")


def parse_json_array(raw_text: str) -> list[dict[str, Any]]:
    s = raw_text.strip()
    if s.startswith("```"):
        s = re.sub(r"^```[a-zA-Z]*\s*", "", s)
        s = re.sub(r"\s*```$", "", s).strip()
    try:
        obj = json.loads(s)
        if isinstance(obj, list):
            return obj
        if isinstance(obj, dict):
            for v in obj.values():
                if isinstance(v, list):
                    return v
    except json.JSONDecodeError:
        m = re.search(r"\[.*\]", s, re.DOTALL)
        if m:
            try:
                obj = json.loads(m.group(0))
                if isinstance(obj, list):
                    return obj
            except json.JSONDecodeError:
                pass
    return []


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--slice", default="full_game")
    ap.add_argument("--model", default=DEFAULT_TEXT_MODEL)
    ap.add_argument("--chunk-size", type=int, default=45)
    ap.add_argument("--poll-seconds", type=int, default=15)
    args = ap.parse_args()

    api_key = get_api_key()
    manifest_path = BUILD_DIR / f"manifest_{args.slice}.json"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"Manifest not found: {manifest_path}")

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    clips: list[dict[str, Any]] = manifest.get("clips", [])
    cast_cfg = json.loads(CAST_PATH.read_text(encoding="utf-8"))
    voice_cache = json.loads(VOICE_CACHE_PATH.read_text(encoding="utf-8")) if VOICE_CACHE_PATH.is_file() else {}
    valid_cast_ids = set(cast_cfg.get("characters", {}).keys()) & set(voice_cache.keys())

    # Backup original manifest before modifying
    backup_path = BUILD_DIR / f"manifest_{args.slice}.pre_context.json"
    if not backup_path.is_file():
        shutil.copy2(manifest_path, backup_path)

    chunks = build_scene_chunks(clips, chunk_size=args.chunk_size)
    print(f"Context Director: {len(clips)} clips grouped into {len(chunks)} scene chunks ({args.model} Batch API)", flush=True)

    work_dir = BUILD_DIR / "context_work"
    work_dir.mkdir(parents=True, exist_ok=True)
    jsonl_path = work_dir / f"context_{args.slice}.jsonl"

    with jsonl_path.open("w", encoding="utf-8", newline="\n") as f:
        for ch in chunks:
            payload = {
                "map_idx": ch["map_idx"],
                "preceding_context": [
                    {"speaker": c["speaker_raw"], "text": c["text_norm"]}
                    for c in ch["context"]
                ],
                "lines": [
                    {
                        "id": c["clip_id"],
                        "speaker": c["speaker_raw"],
                        "cast_id": c["cast_id"],
                        "base_style": c["style"],
                        "text": c["text_norm"],
                    }
                    for c in ch["lines"]
                ],
            }
            req_line = {
                "key": ch["chunk_key"],
                "request": {
                    "systemInstruction": {"parts": [{"text": SYSTEM_PROMPT}]},
                    "contents": [{"role": "user", "parts": [{"text": json.dumps(payload, ensure_ascii=False)}]}],
                    "generationConfig": {
                        "temperature": 0.3,
                        "responseMimeType": "application/json",
                    },
                },
            }
            f.write(json.dumps(req_line, ensure_ascii=False) + "\n")

    print(f"Uploading {jsonl_path.name} ({jsonl_path.stat().st_size / 1024:.1f} KB)...", flush=True)
    remote_in = upload_jsonl_file(jsonl_path, f"tod-context-{args.slice}", api_key)

    print(f"Submitting Gemini Batch job on {args.model}...", flush=True)
    job = api_json(
        "POST",
        f"{API_ROOT}/v1beta/models/{args.model}:batchGenerateContent",
        api_key,
        {
            "batch": {
                "display_name": f"tod-context-{args.slice}",
                "input_config": {"file_name": remote_in},
            }
        },
    )
    job_name = job.get("name", "")
    if not job_name:
        raise RuntimeError(f"Batch submit failed: {job}")
    print(f"Batch job created: {job_name}", flush=True)

    # Poll until terminal
    while True:
        time.sleep(args.poll_seconds)
        status = api_json("GET", f"{API_ROOT}/v1beta/{job_name}", api_key)
        meta = status.get("metadata", {})
        state = status.get("state") or meta.get("state") or "UNKNOWN"
        stats = meta.get("batchStats", {})
        done_n = stats.get("successfulRequestCount", 0)
        tot_n = stats.get("requestCount", len(chunks))
        print(f"  [{state}] {done_n}/{tot_n} scene chunks complete...", flush=True)
        if state in TERMINAL_STATES or status.get("done"):
            if state in FAILED_STATES or status.get("error"):
                raise RuntimeError(f"Context batch job failed ({state}): {status.get('error')}")
            resp_obj = status.get("response") or meta.get("output") or {}
            out_file = resp_obj.get("responsesFile") or resp_obj.get("responses_file") or ""
            if not out_file:
                raise RuntimeError(f"No responsesFile in completed batch: {status}")
            break

    print(f"Downloading results from {out_file}...", flush=True)
    out_text = download_remote_text(out_file, api_key)
    (work_dir / f"context_{args.slice}_out.jsonl").write_text(out_text, encoding="utf-8")

    # Parse all per-line directions
    by_id: dict[str, dict[str, Any]] = {}
    parse_ok = 0
    parse_fail = 0
    for raw_line in out_text.splitlines():
        if not raw_line.strip():
            continue
        rec = json.loads(raw_line)
        resp = rec.get("response", {})
        cands = resp.get("candidates", [])
        if not cands:
            parse_fail += 1
            continue
        parts = cands[0].get("content", {}).get("parts", [])
        txt = "".join(p.get("text", "") for p in parts if isinstance(p, dict))
        arr = parse_json_array(txt)
        if not arr:
            parse_fail += 1
            continue
        parse_ok += 1
        for item in arr:
            if isinstance(item, dict) and item.get("id"):
                by_id[str(item["id"])] = item

    # Merge into manifest clips
    updated_style = 0
    updated_tts = 0
    resolved_mystery = 0
    for c in clips:
        d = by_id.get(c["clip_id"])
        if not d:
            continue
        new_style = str(d.get("style", "")).strip()
        if new_style and len(new_style) >= 6:
            c["style"] = new_style
            updated_style += 1
        new_tts = str(d.get("text_tts", "")).strip()
        if new_tts and len(new_tts) >= 2:
            # Always guarantee consistent Dimloss pronunciation
            new_tts = re.sub(r"\bDymlos\b", "Dimloss", new_tts)
            c["text_tts"] = new_tts
            updated_tts += 1
        if c.get("speaker_raw", "").strip("?") == "" and d.get("cast_id"):
            cand_cid = str(d["cast_id"]).strip().lower()
            if cand_cid in valid_cast_ids:
                c["cast_id"] = cand_cid
                resolved_mystery += 1

    save_json(manifest_path, manifest)
    try:
        delete_remote_file(remote_in, api_key)
    except Exception:
        pass

    print(
        f"\nContext Direction COMPLETE! Chunks parsed: {parse_ok}/{len(chunks)} (failed: {parse_fail})\n"
        f"  Updated styles    : {updated_style}/{len(clips)}\n"
        f"  Updated text_tts  : {updated_tts}/{len(clips)}\n"
        f"  Resolved ???? spk : {resolved_mystery}",
        flush=True,
    )


if __name__ == "__main__":
    main()
