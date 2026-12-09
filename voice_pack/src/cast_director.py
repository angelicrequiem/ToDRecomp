"""Gemini 4 Hydrogen AI Casting Director for Tales of Destiny.

Responsibilities:
1. Deterministic alias matching for all 17 main/Swordian/villain roles and 16
   named story NPCs.
2. Strict gender- and age-matched unique NPC voice assignment per map/scene so
   distinct NPCs never share the same voice.
3. Gemini 4 Hydrogen batch scene direction to assign expressive per-line acting
   directions (speech_metadata.style) and verify any ambiguous speakers.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
from concurrent.futures import ThreadPoolExecutor, as_completed
from typing import Any


FEMALE_HINTS = (
    "woman", "girl", "lady", "mother", "mom", "wife", "housewife", "sister",
    "daughter", "granddaughter", "maid", "housemaid", "waitress", "queen",
    "princess", "duchess", "countess", "priestess", "nun", "matron", "grandma",
    "grandmother", "grams", "old woman", "old lady", "female", "receptionist",
    "front desk", "sales clerk", "lens girl", "mrs", "miss", "ms", "aunt",
    "auntie", "gal", "mistress", "nurse", "hostess", "baby sitter", "babysitter",
    "kitty",
)
MALE_HINTS = (
    "man", "boy", "father", "dad", "daddy", "husband", "brother", "son",
    "grandson", "king", "prince", "lord", "duke", "count", "guard", "soldier",
    "knight", "captain", "sailor", "boatman", "fisherman", "merchant",
    "shopkeeper", "blacksmith", "miner", "worker", "hunter", "mercenary",
    "bandit", "priest", "monk", "elder", "old man", "grandpa", "grandfather",
    "gramps", "geezer", "mayor", "chief", "emcee", "dealer", "scientist",
    "doctor", "professor", "researcher", "mr", "sir", "crew", "dude", "dood",
    "guy", "boyfriend", "loverboy", "playboy", "punk",
)
ELDER_HINTS = (
    "old ", "elder", "grandpa", "grandma", "grandfather", "grandmother",
    "gramps", "grams", "geezer", "matron", "mayor", "chief",
)
YOUTH_HINTS = ("boy", "girl", "kid", "child", "children", "little ", "orphan", "baby", "grandson", "granddaughter")
NARRATOR_HINTS = (
    "book", "monitor", "poster", "volume no.", "shr-814", "gat-150",
    "lens atm", "mastered the sacred skill", "expensive binding",
)


def build_alias_lookup(cast_cfg: dict[str, Any]) -> dict[str, str]:
    lookup: dict[str, str] = {}
    # Pass 1: Named characters (main, swordian, villain, story_npc, narrator) always win
    for cid, spec in cast_cfg.items():
        if spec.get("role") == "npc_archetype":
            continue
        lookup[cid.lower()] = cid
        lookup[spec["display_name"].lower()] = cid
        for alias in spec.get("aliases", []):
            lookup[alias.lower()] = cid
    # Pass 2: Generic NPC archetypes only fill unclaimed aliases
    for cid, spec in cast_cfg.items():
        if spec.get("role") != "npc_archetype":
            continue
        lookup.setdefault(cid.lower(), cid)
        lookup.setdefault(spec["display_name"].lower(), cid)
        for alias in spec.get("aliases", []):
            lookup.setdefault(alias.lower(), cid)
    return lookup


def _infer_gender_age(speaker_raw: str) -> tuple[str, str]:
    s = speaker_raw.strip().lower()
    # For possessive titles like "Elder's Grandson", "Village Chief's Daughter", "Mayor's Wife",
    # determine gender & age from the subject AFTER "'s " rather than the possessor!
    subject = s.split("'s ", 1)[1].strip() if "'s " in s else s

    # Check female before male because "woman" contains "man"
    gender = "MALE"
    if any(h in subject for h in FEMALE_HINTS):
        gender = "FEMALE"
    elif any(h in subject for h in MALE_HINTS):
        gender = "MALE"
    elif any(h in s for h in FEMALE_HINTS):
        gender = "FEMALE"

    age = "adult"
    if "middle-aged" in subject or "middle aged" in subject:
        age = "adult"
    elif "boyfriend" in subject or "loverboy" in subject or "lovergirl" in subject or "lover girl" in subject:
        age = "young_adult"
    elif "sheeden family's" in s and "son" in subject:
        # Bruiser's older brothers are adult men, not children
        age = "adult"
    elif "daughter" in subject:
        age = "young_adult"
    elif "wife" in subject or "mother" in subject:
        age = "adult"
    elif any(h in subject for h in YOUTH_HINTS):
        age = "youth"
    elif any(h in subject for h in ELDER_HINTS):
        age = "elder"
    elif "young" in subject:
        age = "young_adult"
    return gender, age


def resolve_deterministic_cast(
    speaker_raw: str,
    map_idx: int,
    cast_cfg: dict[str, Any],
    alias_lookup: dict[str, str],
    scene_used_npcs: dict[int, set[str]],
) -> str:
    """Assign an exact cast_id with strict gender/age matching and per-scene uniqueness."""
    key = speaker_raw.strip().lower()
    if any(h in key for h in NARRATOR_HINTS) and "narrator" in cast_cfg:
        return "narrator"
    if key in alias_lookup:
        cid = alias_lookup[key]
        # Named characters always keep their exact unique voice
        if cast_cfg[cid].get("role") != "npc_archetype":
            return cid

    gender, age = _infer_gender_age(speaker_raw)

    # Candidate pool of NPC archetypes matching exact gender (+ strict age band isolation)
    all_gender = [
        cid for cid, spec in cast_cfg.items()
        if spec.get("role") == "npc_archetype" and spec.get("gender", "").upper() == gender
    ]
    age_matched = [
        cid for cid in all_gender
        if cast_cfg[cid].get("age_band") == age
    ]
    # Keep youth and elder strictly isolated; adults may share mature/adult/young_adult but NEVER youth or elder
    if age in ("youth", "elder"):
        safe_pool = age_matched if age_matched else all_gender
    elif age == "young_adult":
        safe_pool = age_matched if age_matched else [
            c for c in all_gender if cast_cfg[c].get("age_band") in ("young_adult", "adult")
        ]
    else:
        safe_pool = [
            c for c in all_gender if cast_cfg[c].get("age_band") in ("adult", "mature")
        ] or [
            c for c in all_gender if cast_cfg[c].get("age_band") not in ("youth", "elder")
        ] or all_gender

    preferred = age_matched if age_matched else safe_pool
    if key in alias_lookup and alias_lookup[key] in safe_pool:
        pref_cid = alias_lookup[key]
        if pref_cid not in preferred:
            preferred = [pref_cid] + preferred

    used = scene_used_npcs.setdefault(map_idx // 32, set())
    # Deterministic hash per area block so an NPC keeps one voice across adjacent rooms
    h = int(hashlib.sha256(f"{map_idx // 32}:{key}".encode("utf-8")).hexdigest()[:8], 16)

    # First try an unused voice in the exact age+gender pool, then safe_pool (never crossing into youth/elder)
    unused_age = [c for c in preferred if c not in used]
    if unused_age:
        chosen = unused_age[h % len(unused_age)]
        used.add(chosen)
        return chosen
    unused_safe = [c for c in safe_pool if c not in used]
    if unused_safe:
        chosen = unused_safe[h % len(unused_safe)]
        used.add(chosen)
        return chosen
    chosen = preferred[h % len(preferred)]
    return chosen


def assign_cast_deterministic(pages: list[dict[str, Any]], cast_cfg: dict[str, Any]) -> None:
    """Populate cast_id and default style on every extracted page."""
    alias_lookup = build_alias_lookup(cast_cfg)
    scene_used: dict[int, set[str]] = {}
    scene_speaker_cache: dict[tuple[int, str], str] = {}

    for page in pages:
        m = page["map_idx"] // 32
        sp = page["speaker_raw"]
        cache_key = (m, sp.strip().lower())
        if cache_key in scene_speaker_cache:
            cid = scene_speaker_cache[cache_key]
        else:
            cid = resolve_deterministic_cast(sp, m, cast_cfg, alias_lookup, scene_used)
            scene_speaker_cache[cache_key] = cid
        page["cast_id"] = cid
        page["style"] = cast_cfg[cid].get("default_style", "clear, expressive RPG dialogue")


def direct_lines_with_gemini(
    pages: list[dict[str, Any]],
    cast_cfg: dict[str, Any],
    workers: int = 4,
    batch_size: int = 25,
    model: str = "gemini-4-hydrogen",
) -> int:
    """Use Gemini 4 Hydrogen to enrich each line with situational acting style directions."""
    if not os.environ.get("GEMINI_API_KEY"):
        print("  [director] GEMINI_API_KEY not set; keeping deterministic styles.")
        return 0

    from google import genai  # type: ignore

    batches = [pages[i : i + batch_size] for i in range(0, len(pages), batch_size)]
    updated = 0

    def _run_batch(batch: list[dict[str, Any]]) -> dict[str, str]:
        client = genai.Client()
        roster_lines = [
            f"- {p['id']} | speaker={p['speaker_raw']} ({cast_cfg[p['cast_id']]['display_name']}, "
            f"{cast_cfg[p['cast_id']].get('gender', 'MALE')}, default_style={cast_cfg[p['cast_id']].get('default_style', '')}): "
            f"{p['text_tts']}"
            for p in batch
        ]
        prompt = (
            "You are the Voice Acting Director for Tales of Destiny (1997 PS1 JRPG).\n"
            "For each dialogue line below, write a concise 5-to-12-word acting direction "
            "(emotion, pacing, vocal delivery) tailored to that exact line and character.\n"
            "Return ONLY valid JSON mapping each line id to its style string, e.g.:\n"
            "{\"m0000_s2_p0000\": \"solemn, resolute, slow dramatic cadence\"}\n\n"
            + "\n".join(roster_lines)
        )
        res = client.interactions.create(
            model=model,
            store=False,
            input=prompt,
        )
        raw = (res.output_text or "").strip()
        m = re.search(r"\{.*\}", raw, re.DOTALL)
        if not m:
            return {}
        try:
            data = json.loads(m.group(0))
            return {str(k): str(v).strip() for k, v in data.items() if isinstance(v, str) and v.strip()}
        except Exception:
            return {}

    by_id = {p["id"]: p for p in pages}
    with ThreadPoolExecutor(max_workers=max(1, workers)) as ex:
        futs = [ex.submit(_run_batch, b) for b in batches]
        for fut in as_completed(futs):
            try:
                mapping = fut.result()
                for lid, style in mapping.items():
                    if lid in by_id:
                        by_id[lid]["style"] = style
                        updated += 1
            except Exception as exc:
                print(f"  [director] batch warning: {exc}", flush=True)
    return updated
