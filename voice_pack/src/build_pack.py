"""Turnkey CLI for building & installing the Tales of Destiny Gemini Voice Pack.

Subcommands:
  extract   Extract dialogue manifest from DAT/M.DAT (opening_slice or full_game)
  direct    Run Gemini 4 Hydrogen AI Casting Director for per-line acting styles
  audition  Design & cache unique Gemini 3.8 TTS voices (main, story, npcs, all)
  generate  Synthesize WAV voice clips with Gemini 3.8 Flash / Flash-Lite TTS
  install   Install WAV clips + voice_index.tsv into build-release/mods/voice_packs/en/
  verify    Verify installed index and WAV integrity
"""

from __future__ import annotations

import argparse
import json
import shutil
import sys
import wave
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from typing import Any

SRC_DIR = Path(__file__).resolve().parent
PACK_ROOT = SRC_DIR.parent
PROJECT_ROOT = PACK_ROOT.parent
sys.path.insert(0, str(SRC_DIR))

import build_cast_config  # noqa: E402
import cast_director  # noqa: E402
import tod_spec  # noqa: E402
from tts_gemini import GeminiVoiceEngine, line_cache_signature, load_dotenv_if_present  # noqa: E402

CAST_PATH = PACK_ROOT / "config" / "cast.json"
BUILD_DIR = PACK_ROOT / "build"
VOICE_CACHE_PATH = BUILD_DIR / "voice_cache.json"
PREVIEWS_DIR = BUILD_DIR / "previews"
CLIPS_DIR = BUILD_DIR / "clips"
INSTALL_DIR = PROJECT_ROOT / "build-release" / "mods" / "voice_packs" / "en"


def _ensure_cast() -> dict[str, Any]:
    if not CAST_PATH.is_file():
        build_cast_config.main()
    return json.loads(CAST_PATH.read_text(encoding="utf-8"))


def _manifest_path(slice_name: str) -> Path:
    return BUILD_DIR / f"manifest_{slice_name}.json"


def _select_slice_pages(all_pages: list[dict[str, Any]], slice_name: str) -> list[dict[str, Any]]:
    if slice_name == "prologue":
        return [p for p in all_pages if p["map_idx"] == 0]
    if slice_name == "draconis_opening":
        return [p for p in all_pages if p["map_idx"] == 0 or (585 <= p["map_idx"] <= 625)]
    if slice_name == "opening_slice":
        # Prologue (map 0) + Draconis opening (585..625) + opening Seinegald maps (1..30)
        return [
            p for p in all_pages
            if p["map_idx"] <= 30 or (585 <= p["map_idx"] <= 625)
        ]
    return all_pages


def cmd_extract(args: argparse.Namespace) -> int:
    cast_cfg = _ensure_cast()
    max_maps = 1 if args.slice == "prologue" else (630 if args.slice in ("draconis_opening", "opening_slice") else None)
    print(f"Extracting Tales of Destiny dialogue ({args.slice}) from {tod_spec.DEFAULT_DISC_BIN.name}...")
    all_pages = tod_spec.extract_all_dialogue(max_maps=max_maps)
    pages = _select_slice_pages(all_pages, args.slice)
    cast_director.assign_cast_deterministic(pages, cast_cfg)

    # Deduplicate by hash_speaker_text while keeping all page references
    unique_clips: dict[str, dict[str, Any]] = {}
    for p in pages:
        h = p["hash_speaker_text"]
        if h not in unique_clips:
            unique_clips[h] = {
                "clip_id": h,
                "hash_text": p["hash_text"],
                "hash_speaker_text": h,
                "speaker_raw": p["speaker_raw"],
                "cast_id": p["cast_id"],
                "style": p["style"],
                "text_tts": p["text_tts"],
                "text_norm": p["text_norm"],
                "map_idx": p["map_idx"],
            }

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    out_path = _manifest_path(args.slice)
    payload = {
        "slice": args.slice,
        "total_pages": len(pages),
        "unique_clips": len(unique_clips),
        "clips": list(unique_clips.values()),
    }
    out_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Wrote {out_path} ({len(pages)} pages -> {len(unique_clips)} unique clips)")
    return 0


def cmd_direct(args: argparse.Namespace) -> int:
    load_dotenv_if_present(PACK_ROOT)
    cast_cfg = _ensure_cast()
    mpath = _manifest_path(args.slice)
    if not mpath.is_file():
        print(f"Manifest missing: {mpath}. Run 'extract --slice {args.slice}' first.")
        return 1
    data = json.loads(mpath.read_text(encoding="utf-8"))
    clips = data["clips"]
    # Format ids for director
    for idx, c in enumerate(clips):
        c.setdefault("id", f"c{idx:05d}")
    print(f"Running Gemini 4 Hydrogen AI Casting Director on {len(clips)} clips ({args.workers} workers)...")
    n = cast_director.direct_lines_with_gemini(clips, cast_cfg, workers=args.workers)
    mpath.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Directed {n}/{len(clips)} clips -> {mpath}")
    return 0


def cmd_audition(args: argparse.Namespace) -> int:
    load_dotenv_if_present(PACK_ROOT)
    cast_cfg = _ensure_cast()
    if args.cast == "main":
        ids = [k for k, v in cast_cfg.items() if v["role"] in ("main", "swordian", "villain")]
    elif args.cast == "story":
        ids = [k for k, v in cast_cfg.items() if v["role"] in ("story_npc", "narrator")]
    elif args.cast == "npcs":
        ids = [k for k, v in cast_cfg.items() if v["role"] == "npc_archetype"]
    else:
        ids = list(cast_cfg.keys())

    engine = GeminiVoiceEngine(model="gemini-3.8-flash-tts")
    print(f"Designing/resolving {len(ids)} unique Gemini 3.8 voices (group={args.cast})...")
    resolved = engine.resolve_cast_voices(cast_cfg, ids, VOICE_CACHE_PATH, PREVIEWS_DIR, mode="design")
    print(f"Resolved {len(resolved)} voices -> {VOICE_CACHE_PATH}")
    return 0


def cmd_generate(args: argparse.Namespace) -> int:
    load_dotenv_if_present(PACK_ROOT)
    cast_cfg = _ensure_cast()
    mpath = _manifest_path(args.slice)
    if not mpath.is_file():
        print(f"Manifest missing: {mpath}. Run 'extract --slice {args.slice}' first.")
        return 1
    data = json.loads(mpath.read_text(encoding="utf-8"))
    clips: list[dict[str, Any]] = data["clips"]
    if args.limit and args.limit > 0:
        clips = clips[: args.limit]

    model = "gemini-3.8-flash-lite-tts" if args.fast else "gemini-3.8-flash-tts"
    engine = GeminiVoiceEngine(model=model)
    needed_ids = sorted({c["cast_id"] for c in clips})
    voice_map = engine.resolve_cast_voices(
        cast_cfg, needed_ids, VOICE_CACHE_PATH, PREVIEWS_DIR, mode=args.voice_mode
    )

    sig_path = BUILD_DIR / "clip_sigs.json"
    sigs: dict[str, str] = json.loads(sig_path.read_text(encoding="utf-8")) if sig_path.is_file() else {}

    CLIPS_DIR.mkdir(parents=True, exist_ok=True)
    todo: list[tuple[dict[str, Any], str, str, Path]] = []
    for c in clips:
        cid = c["clip_id"]
        vid = voice_map[c["cast_id"]]
        sig = line_cache_signature(c["text_tts"], c["style"], vid, model)
        out_wav = CLIPS_DIR / f"{cid}.wav"
        if out_wav.is_file() and sigs.get(cid) == sig and out_wav.stat().st_size > 128:
            continue
        todo.append((c, vid, sig, out_wav))

    print(f"Synthesizing {len(todo)}/{len(clips)} WAV clips with {model} (mode={args.voice_mode}, workers={args.workers})...")
    done = 0
    errors = 0

    def _synth(item: tuple[dict[str, Any], str, str, Path]):
        c, vid, sig, out_wav = item
        res = engine.synthesize_line(c["text_tts"], vid, c["style"], out_wav)
        return c["clip_id"], sig, c["speaker_raw"], c["text_tts"][:48], res["wav_bytes"]

    with ThreadPoolExecutor(max_workers=max(1, args.workers)) as ex:
        futs = [ex.submit(_synth, item) for item in todo]
        for fut in as_completed(futs):
            try:
                clip_id, sig, spk, preview, nbytes = fut.result()
                sigs[clip_id] = sig
                done += 1
                print(f"  [{done}/{len(todo)}] {spk:<12} {clip_id}.wav ({nbytes:,} B)  {preview}", flush=True)
            except Exception as exc:
                errors += 1
                print(f"  [ERROR] {exc}", flush=True)

    sig_path.write_text(json.dumps(sigs, indent=2) + "\n", encoding="utf-8")
    print(f"Generation complete: {done} synthesized, {len(clips) - len(todo)} cached, {errors} errors.")
    return 0 if errors == 0 else 1


def cmd_install(args: argparse.Namespace) -> int:
    mpath = _manifest_path(args.slice)
    if not mpath.is_file():
        print(f"Manifest missing: {mpath}")
        return 1
    data = json.loads(mpath.read_text(encoding="utf-8"))
    clips = data["clips"]

    INSTALL_DIR.mkdir(parents=True, exist_ok=True)
    clips_out = INSTALL_DIR / "clips"
    clips_out.mkdir(parents=True, exist_ok=True)

    rows: list[str] = ["hash_text\thash_speaker_text\tspeaker\tcast_id\trel_path\ttext"]
    installed = 0
    for c in clips:
        src = CLIPS_DIR / f"{c['clip_id']}.wav"
        if not src.is_file():
            continue
        dst = clips_out / src.name
        if not dst.is_file() or dst.stat().st_size != src.stat().st_size:
            shutil.copy2(src, dst)
        rel = f"clips/{src.name}"
        clean_txt = c["text_norm"].replace("\t", " ")
        rows.append(
            f"{c['hash_text']}\t{c['hash_speaker_text']}\t{c['speaker_raw']}\t{c['cast_id']}\t{rel}\t{clean_txt}"
        )
        installed += 1

    index_path = INSTALL_DIR / "voice_index.tsv"
    index_path.write_text("\n".join(rows) + "\n", encoding="utf-8")
    print(f"Installed {installed} WAV clips + {index_path}")
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    index_path = INSTALL_DIR / "voice_index.tsv"
    if not index_path.is_file():
        print(f"Missing {index_path}")
        return 1
    lines = index_path.read_text(encoding="utf-8").splitlines()[1:]
    ok = 0
    bad = 0
    for ln in lines:
        parts = ln.split("\t")
        if len(parts) < 5:
            continue
        wav_path = INSTALL_DIR / parts[4]
        try:
            with wave.open(str(wav_path), "rb") as wf:
                if wf.getnframes() > 0:
                    ok += 1
                else:
                    bad += 1
        except Exception:
            bad += 1
    print(f"Verified {ok} valid WAV clips, {bad} invalid/missing in {INSTALL_DIR}")
    return 0 if bad == 0 else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="Tales of Destiny Gemini 3.8 Voice Pack Builder")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_ext = sub.add_parser("extract")
    p_ext.add_argument("--slice", default="prologue", choices=["prologue", "draconis_opening", "opening_slice", "full_game"])
    p_ext.set_defaults(fn=cmd_extract)

    p_dir = sub.add_parser("direct")
    p_dir.add_argument("--slice", default="prologue", choices=["prologue", "draconis_opening", "opening_slice", "full_game"])
    p_dir.add_argument("--workers", type=int, default=4)
    p_dir.set_defaults(fn=cmd_direct)

    p_aud = sub.add_parser("audition")
    p_aud.add_argument("--cast", default="main", choices=["main", "story", "npcs", "all"])
    p_aud.set_defaults(fn=cmd_audition)

    p_gen = sub.add_parser("generate")
    p_gen.add_argument("--slice", default="prologue", choices=["prologue", "draconis_opening", "opening_slice", "full_game"])
    p_gen.add_argument("--workers", type=int, default=4)
    p_gen.add_argument("--limit", type=int, default=0)
    p_gen.add_argument("--fast", action="store_true", help="Use gemini-3.8-flash-lite-tts")
    p_gen.add_argument("--voice-mode", default="design", choices=["design", "prebuilt"])
    p_gen.set_defaults(fn=cmd_generate)

    p_ins = sub.add_parser("install")
    p_ins.add_argument("--slice", default="prologue", choices=["prologue", "draconis_opening", "opening_slice", "full_game"])
    p_ins.set_defaults(fn=cmd_install)

    p_ver = sub.add_parser("verify")
    p_ver.add_argument("--slice", default="prologue", choices=["prologue", "draconis_opening", "opening_slice", "full_game"])
    p_ver.set_defaults(fn=cmd_verify)

    args = ap.parse_args()
    return args.fn(args)


if __name__ == "__main__":
    raise SystemExit(main())
