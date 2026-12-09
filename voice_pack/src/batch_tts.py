"""Gemini Batch API TTS runner for Tales of Destiny voice pack generation.

Uses POST /v1beta/models/gemini-3.8-flash-tts:batchGenerateContent:
  - Bypasses the Tier-1 synchronous 10 RPM cap for gemini-3.8-flash-tts.
  - 50% Batch API discount.
  - Full compatibility with persistent Gemini 3.8 Voice Design personas (`voice_...`)
    and situational `speechMetadata.style`.
  - Outputs 16-bit PCM WAV files directly and auto-installs into
    build-release/mods/voice_packs/en/ when --install is passed.

Usage:
  python voice_pack/src/batch_tts.py run --slice opening_slice --chunk-size 400 --max-inflight 3 --install
  python voice_pack/src/batch_tts.py run --slice full_game --chunk-size 400 --max-inflight 3 --install
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import os
import shutil
import sys
import time
import urllib.error
import urllib.request
import wave
from pathlib import Path
from typing import Any

SRC_DIR = Path(__file__).resolve().parent
PACK_ROOT = SRC_DIR.parent
PROJECT_ROOT = PACK_ROOT.parent
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

from tts_gemini import GeminiVoiceEngine, line_cache_signature, load_dotenv_if_present  # noqa: E402

API_ROOT = "https://generativelanguage.googleapis.com"
DEFAULT_MODEL = "gemini-3.8-flash-tts"

BUILD_DIR = PACK_ROOT / "build"
CAST_PATH = PACK_ROOT / "config" / "cast.json"
VOICE_CACHE_PATH = BUILD_DIR / "voice_cache.json"
PREVIEWS_DIR = BUILD_DIR / "previews"
CLIPS_DIR = BUILD_DIR / "clips"
SIG_PATH = BUILD_DIR / "clip_sigs.json"
INSTALL_DIR = PROJECT_ROOT / "build-release" / "mods" / "voice_packs" / "en"

SUCCEEDED_STATES = {"JOB_STATE_SUCCEEDED", "BATCH_STATE_SUCCEEDED"}
FAILED_STATES = {
    "JOB_STATE_FAILED",
    "JOB_STATE_CANCELLED",
    "JOB_STATE_EXPIRED",
    "BATCH_STATE_FAILED",
    "BATCH_STATE_CANCELLED",
    "BATCH_STATE_EXPIRED",
}
TERMINAL_STATES = SUCCEEDED_STATES | FAILED_STATES


def get_api_key() -> str:
    load_dotenv_if_present(PACK_ROOT)
    key = os.environ.get("GEMINI_API_KEY") or os.environ.get("GOOGLE_API_KEY") or ""
    if not key:
        raise RuntimeError("GEMINI_API_KEY is not set in environment or .env")
    return key


def save_json(path: Path, obj: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(obj, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    tmp.replace(path)


def api_json(
    method: str,
    url: str,
    api_key: str,
    body: dict[str, Any] | None = None,
    timeout: int = 120,
) -> dict[str, Any]:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"x-goog-api-key": api_key}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return json.loads(raw) if raw.strip() else {}
    except urllib.error.HTTPError as err:
        detail = err.read().decode("utf-8", errors="replace")[:800]
        raise RuntimeError(f"HTTP {err.code} on {method} {url}: {detail}") from err


def upload_jsonl_file(jsonl_path: Path, display_name: str, api_key: str) -> str:
    file_bytes = jsonl_path.read_bytes()
    num_bytes = len(file_bytes)
    start_body = json.dumps({"file": {"display_name": display_name}}).encode("utf-8")
    start_req = urllib.request.Request(
        f"{API_ROOT}/upload/v1beta/files",
        data=start_body,
        headers={
            "x-goog-api-key": api_key,
            "X-Goog-Upload-Protocol": "resumable",
            "X-Goog-Upload-Command": "start",
            "X-Goog-Upload-Header-Content-Length": str(num_bytes),
            "X-Goog-Upload-Header-Content-Type": "application/jsonl",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    with urllib.request.urlopen(start_req, timeout=60) as resp:
        upload_url = resp.headers.get("X-Goog-Upload-URL") or resp.headers.get("x-goog-upload-url")
    if not upload_url:
        raise RuntimeError("Files API resumable start did not return X-Goog-Upload-URL.")

    up_req = urllib.request.Request(
        upload_url,
        data=file_bytes,
        headers={
            "Content-Length": str(num_bytes),
            "X-Goog-Upload-Offset": "0",
            "X-Goog-Upload-Command": "upload, finalize",
        },
        method="POST",
    )
    with urllib.request.urlopen(up_req, timeout=180) as resp:
        info = json.loads(resp.read().decode("utf-8"))
    file_obj = info.get("file", info)
    file_name = file_obj.get("name", "")
    if not file_name:
        raise RuntimeError(f"Unexpected Files API response: {str(info)[:400]}")
    return file_name


def delete_remote_file(file_name: str, api_key: str) -> None:
    if not file_name:
        return
    try:
        api_json("DELETE", f"{API_ROOT}/v1beta/{file_name}", api_key, timeout=30)
    except Exception:
        pass


def create_batch_job(file_name: str, display_name: str, model: str, api_key: str) -> dict[str, Any]:
    url = f"{API_ROOT}/v1beta/models/{model}:batchGenerateContent"
    payload = {
        "batch": {
            "display_name": display_name,
            "input_config": {"file_name": file_name},
        }
    }
    return api_json("POST", url, api_key, body=payload, timeout=120)


def get_batch_status(batch_name: str, api_key: str) -> dict[str, Any]:
    return api_json("GET", f"{API_ROOT}/v1beta/{batch_name}", api_key, timeout=60)


def parse_job_state(op: dict[str, Any]) -> tuple[str, dict[str, Any], str]:
    meta = op.get("metadata") or {}
    state = meta.get("state") or op.get("state") or "BATCH_STATE_UNSPECIFIED"
    stats = meta.get("batchStats") or op.get("batchStats") or {}
    resp = op.get("response") or op.get("output") or {}
    resp_file = resp.get("responsesFile") or resp.get("responses_file") or ""
    if op.get("done") is True and state not in TERMINAL_STATES:
        state = "BATCH_STATE_FAILED" if op.get("error") else "BATCH_STATE_SUCCEEDED"
    return state, stats, resp_file


def download_file_streaming(file_name: str, dest: Path, api_key: str) -> int:
    url = f"{API_ROOT}/download/v1beta/{file_name}:download?alt=media"
    req = urllib.request.Request(url, headers={"x-goog-api-key": api_key}, method="GET")
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    total = 0
    with urllib.request.urlopen(req, timeout=600) as resp, tmp.open("wb") as out:
        while True:
            buf = resp.read(1024 * 512)
            if not buf:
                break
            out.write(buf)
            total += len(buf)
    tmp.replace(dest)
    return total


def _pcm16_to_wav_bytes(pcm: bytes, sample_rate: int = 24000, channels: int = 1) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(channels)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm)
    return buf.getvalue()


def extract_wav_bytes_from_response(resp_obj: dict[str, Any]) -> bytes:
    for cand in resp_obj.get("candidates") or []:
        content = cand.get("content") or {}
        for part in content.get("parts") or []:
            inline = part.get("inlineData") or part.get("inline_data")
            if isinstance(inline, dict) and inline.get("data"):
                raw = base64.b64decode(inline["data"])
                mime = (inline.get("mimeType") or inline.get("mime_type") or "").lower()
                if "wav" in mime or raw[:4] == b"RIFF":
                    return raw
                rate = 24000
                if "rate=" in mime:
                    try:
                        rate = int(mime.split("rate=")[1].split(";")[0])
                    except ValueError:
                        pass
                return _pcm16_to_wav_bytes(raw, sample_rate=rate, channels=1)
    raise RuntimeError(f"Response contained no audio inlineData: {str(resp_obj)[:300]}")


def build_batch_jsonl_line(key: str, text: str, style: str, voice_id: str) -> dict[str, Any]:
    if voice_id.startswith(("voice_", "voicekey_")):
        voice_cfg: dict[str, Any] = {"voice": voice_id}
    else:
        voice_cfg = {"prebuiltVoiceConfig": {"voiceName": voice_id}}
    return {
        "key": key,
        "request": {
            "contents": [
                {
                    "role": "user",
                    "parts": [
                        {
                            "text": text,
                            "speechMetadata": {"style": style},
                        }
                    ],
                }
            ],
            "generationConfig": {
                "responseModalities": ["AUDIO"],
                "speechConfig": {"voiceConfig": voice_cfg},
            },
        },
    }


def install_slice_clips(clips: list[dict[str, Any]]) -> int:
    INSTALL_DIR.mkdir(parents=True, exist_ok=True)
    clips_out = INSTALL_DIR / "clips"
    clips_out.mkdir(parents=True, exist_ok=True)

    index_path = INSTALL_DIR / "voice_index.tsv"
    existing_by_key: dict[str, str] = {}
    if index_path.is_file():
        for ln in index_path.read_text(encoding="utf-8").splitlines()[1:]:
            parts = ln.split("\t")
            if len(parts) >= 5:
                existing_by_key[parts[1]] = ln

    installed = 0
    for c in clips:
        src = CLIPS_DIR / f"{c['clip_id']}.wav"
        if not src.is_file() or src.stat().st_size < 128:
            continue
        dst = clips_out / src.name
        if not dst.is_file() or dst.stat().st_size != src.stat().st_size:
            shutil.copy2(src, dst)
        rel = f"clips/{src.name}"
        clean_txt = c["text_norm"].replace("\t", " ")
        existing_by_key[c["hash_speaker_text"]] = (
            f"{c['hash_text']}\t{c['hash_speaker_text']}\t{c['speaker_raw']}\t{c['cast_id']}\t{rel}\t{clean_txt}"
        )
        installed += 1

    rows = ["hash_text\thash_speaker_text\tspeaker\tcast_id\trel_path\ttext"] + list(existing_by_key.values())
    index_path.write_text("\n".join(rows) + "\n", encoding="utf-8")
    print(f"[batch] Installed {installed} slice clips (total index: {len(existing_by_key)} clips) -> {index_path}", flush=True)
    return installed


def run_batch(
    slice_name: str,
    model: str,
    voice_mode: str,
    chunk_size: int,
    max_inflight: int,
    poll_sec: int,
    do_install: bool,
) -> int:
    api_key = get_api_key()
    cast_cfg = json.loads(CAST_PATH.read_text(encoding="utf-8"))
    manifest_path = BUILD_DIR / f"manifest_{slice_name}.json"
    if not manifest_path.is_file():
        raise SystemExit(f"Manifest not found: {manifest_path}. Run build_pack.py extract first.")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    clips: list[dict[str, Any]] = manifest["clips"]

    sigs: dict[str, str] = (
        json.loads(SIG_PATH.read_text(encoding="utf-8")) if SIG_PATH.is_file() else {}
    )

    needed_cast = sorted({c["cast_id"] for c in clips})
    engine = GeminiVoiceEngine(model=model)
    voice_ids = engine.resolve_cast_voices(
        cast_cfg=cast_cfg,
        needed_cast_ids=needed_cast,
        voice_cache_path=VOICE_CACHE_PATH,
        previews_dir=PREVIEWS_DIR,
        mode=voice_mode,
    )

    CLIPS_DIR.mkdir(parents=True, exist_ok=True)
    missing: list[tuple[dict[str, Any], str, str, str]] = []
    for c in clips:
        cid = c["clip_id"]
        vid = voice_ids[c["cast_id"]]
        style = c.get("style") or cast_cfg[c["cast_id"]].get("default_style", "expressive JRPG dialogue")
        sig = line_cache_signature(c["text_tts"], style, vid, model)
        out_wav = CLIPS_DIR / f"{cid}.wav"
        if out_wav.is_file() and out_wav.stat().st_size > 128 and sigs.get(cid) == sig:
            continue
        missing.append((c, vid, style, sig))

    print(
        f"[batch] Slice '{slice_name}' ({model}, mode={voice_mode}): {len(missing)} missing / {len(clips)} unique clips.",
        flush=True,
    )
    if not missing:
        if do_install:
            install_slice_clips(clips)
        return 0

    work_dir = BUILD_DIR / "batch_work" / slice_name
    work_dir.mkdir(parents=True, exist_ok=True)
    chunks = [missing[i : i + chunk_size] for i in range(0, len(missing), chunk_size)]
    inflight: list[dict[str, Any]] = []
    next_idx = 0
    total_ok = 0
    total_err = 0

    while next_idx < len(chunks) or inflight:
        while next_idx < len(chunks) and len(inflight) < max_inflight:
            chunk = chunks[next_idx]
            tag = f"tod_{slice_name}_c{next_idx + 1:03d}of{len(chunks):03d}_{int(time.time())}"
            jsonl = work_dir / f"{tag}.jsonl"
            key_map: dict[str, tuple[dict[str, Any], str]] = {}
            with jsonl.open("w", encoding="utf-8") as f:
                for c, vid, style, sig in chunk:
                    k = c["clip_id"]
                    key_map[k] = (c, sig)
                    f.write(json.dumps(build_batch_jsonl_line(k, c["text_tts"], style, vid), ensure_ascii=False) + "\n")
            print(f"  [submit {next_idx + 1}/{len(chunks)}] Uploading {len(chunk)} requests ({jsonl.name})...", flush=True)
            remote_in = upload_jsonl_file(jsonl, tag, api_key)
            op = create_batch_job(remote_in, tag, model, api_key)
            batch_name = op.get("name", "")
            print(f"  [submit {next_idx + 1}/{len(chunks)}] Batch created: {batch_name}", flush=True)
            inflight.append({"tag": tag, "name": batch_name, "remote_in": remote_in, "key_map": key_map})
            next_idx += 1

        time.sleep(poll_sec)
        still_running = []
        for job in inflight:
            op = get_batch_status(job["name"], api_key)
            state, stats, resp_file = parse_job_state(op)
            print(f"  [poll] {job['tag']} -> {state} stats={stats}", flush=True)
            if state in TERMINAL_STATES:
                if state in SUCCEEDED_STATES and resp_file:
                    out_jsonl = work_dir / f"{job['tag']}_out.jsonl"
                    download_file_streaming(resp_file, out_jsonl, api_key)
                    with out_jsonl.open("r", encoding="utf-8") as rf:
                        for raw_line in rf:
                            if not raw_line.strip():
                                continue
                            rec = json.loads(raw_line)
                            k = rec.get("key")
                            if k not in job["key_map"]:
                                continue
                            c, sig = job["key_map"][k]
                            try:
                                wav_bytes = extract_wav_bytes_from_response(rec.get("response") or {})
                                out_wav = CLIPS_DIR / f"{k}.wav"
                                out_wav.write_bytes(wav_bytes)
                                sigs[k] = sig
                                total_ok += 1
                            except Exception as exc:
                                total_err += 1
                                print(f"    [err] {k}: {exc}", flush=True)
                    save_json(SIG_PATH, sigs)
                    out_jsonl.unlink(missing_ok=True)
                else:
                    total_err += len(job["key_map"])
                    print(f"  [FAIL] {job['tag']} ended with {state}: {op.get('error')}", flush=True)
                delete_remote_file(job["remote_in"], api_key)
                if resp_file:
                    delete_remote_file(resp_file, api_key)
            else:
                still_running.append(job)
        inflight = still_running

    print(f"[batch] Done: {total_ok} OK, {total_err} errors.", flush=True)
    if do_install:
        install_slice_clips(clips)
    return 0 if total_err == 0 else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="Tales of Destiny Gemini Batch API TTS runner")
    ap.add_argument("action", choices=("run",))
    ap.add_argument("--slice", default="opening_slice")
    ap.add_argument("--model", default=DEFAULT_MODEL)
    ap.add_argument("--voice-mode", choices=("design", "prebuilt"), default="design")
    ap.add_argument("--chunk-size", type=int, default=400)
    ap.add_argument("--max-inflight", type=int, default=3)
    ap.add_argument("--poll-sec", type=int, default=20)
    ap.add_argument("--install", action="store_true")
    args = ap.parse_args()
    return run_batch(
        slice_name=args.slice,
        model=args.model,
        voice_mode=args.voice_mode,
        chunk_size=args.chunk_size,
        max_inflight=args.max_inflight,
        poll_sec=args.poll_sec,
        do_install=args.install,
    )


if __name__ == "__main__":
    raise SystemExit(main())
